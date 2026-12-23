// =============================================================================
// lz4_comp.v - SYNTHESIZABLE LZ4 block compressor
// =============================================================================
//
// Same algorithm as the behavioural model design_11.v, rebuilt so that every
// memory maps to FPGA RAM and every loop runs over clock cycles:
//
//   * window     : one 64 KB block in a dual-port block RAM (not the whole file)
//   * dictionary : 2**HASH_BITS rows x NUM_WAYS entries {word, pos} in
//                  block RAM. A per-row write pointer + valid count replace the
//                  64-entry shift register; candidates are read newest-first,
//                  so the search order is identical to design_11.
//   * clearing   : only the per-row counts are cleared (one row per cycle at
//                  the start of each block), never the dictionary RAM itself
//   * search     : one candidate per clock; verified candidates are extended
//                  forward and backward one byte per clock (pipelined reads)
//   * output     : sequences are written straight into an output FIFO and
//                  streamed out with valid/ready - no output buffer
//
// With HASH_BITS = 8 and NUM_WAYS = 64 the output is byte-identical to
// design_11. Other values trade compression ratio against search cycles.
//
// Interface
//   in_data/in_valid/in_ready : one input byte per handshake
//   in_eof                    : raise after the last byte, hold until done
//   out_data/out_valid/out_ready : one compressed byte per handshake
//   done                      : file finished and every output byte taken
//
// =============================================================================

`timescale 1ns/1ps

module lz4_comp #(
    parameter HASH_BITS = 8,          // hash rows = 2**HASH_BITS (design_11 uses 8)
    parameter NUM_WAYS  = 64,         // candidates kept per row (power of 2, 1..64)
    parameter FIFO_AW   = 6           // output FIFO depth = 2**FIFO_AW
)(
    input  wire       clk,
    input  wire       rst_n,          // synchronous, active low

    input  wire [7:0] in_data,
    input  wire       in_valid,
    output wire       in_ready,
    input  wire       in_eof,

    output wire [7:0] out_data,
    output wire       out_valid,
    input  wire       out_ready,

    output wire       busy,
    output wire       done
);

    // -------------------------------------------------------------------------
    // Sizes
    // -------------------------------------------------------------------------

    localparam BLOCK_AW   = 16;
    localparam BLOCK_SIZE = 1 << BLOCK_AW;              // 65536
    localparam PW         = BLOCK_AW + 2;               // position arithmetic width
    localparam WB         = (NUM_WAYS > 1) ? $clog2(NUM_WAYS) : 0;
    localparam WBX        = (WB > 0) ? WB : 1;          // write-pointer width
    localparam CW         = WB + 1;                     // count 0..NUM_WAYS
    localparam HB         = HASH_BITS;
    localparam ROWS       = 1 << HB;
    localparam DAW        = HB + WB;                    // dictionary address width
    localparam MW         = CW + WBX;                   // per-row metadata width

    localparam [31:0] HASH_K = 32'h9E3779B1;

    // -------------------------------------------------------------------------
    // States
    // -------------------------------------------------------------------------

    localparam [5:0]
        // main control
        M_LOAD         = 6'd0,  M_CLR          = 6'd1,  M_SRCH_CALL    = 6'd2,
        M_SRCH_RET     = 6'd3,  M_NOM_INS      = 6'd4,  M_NOM_ADV      = 6'd5,
        M_LAZY_INS     = 6'd6,  M_LAZY_SRCH    = 6'd7,  M_LAZY_RET     = 6'd8,
        M_ENC          = 6'd9,  M_ENC_INS_INIT = 6'd10, M_ENC_INS      = 6'd11,
        M_ENC_INS_NEXT = 6'd12, M_ENC_FIN      = 6'd13, M_FLUSH        = 6'd14,
        M_BLK_DONE     = 6'd15, M_DONE         = 6'd16,
        // search engine
        S_START        = 6'd17, S_W1           = 6'd18, S_W2           = 6'd19,
        S_H1           = 6'd20, S_H2           = 6'd21, S_H3           = 6'd22,
        S_CAND_ISSUE   = 6'd23, S_CAND_CHK     = 6'd24, S_FWD_START    = 6'd25,
        S_FWD_RUN      = 6'd26, S_BWD_START    = 6'd27, S_BWD_RUN      = 6'd28,
        S_EVAL         = 6'd29,
        // insert engine
        I_START        = 6'd30, I_W1           = 6'd31, I_W2           = 6'd32,
        I_H1           = 6'd33, I_H2           = 6'd34, I_WR           = 6'd35,
        // sequence encoder
        E_START        = 6'd36, E_TOKEN        = 6'd37, E_LEXT         = 6'd38,
        E_LIT_INIT     = 6'd39, E_LIT_RD       = 6'd40, E_LIT_WR       = 6'd41,
        E_AFTER_LIT    = 6'd42, E_OFF0         = 6'd43, E_OFF1         = 6'd44,
        E_MEXT_INIT    = 6'd45, E_MEXT         = 6'd46;

    reg [5:0] st;
    reg [5:0] ret_st;                 // where a search / insert / encode returns to

    // -------------------------------------------------------------------------
    // Registers
    // -------------------------------------------------------------------------

    reg [PW-1:0]  load_cnt;
    reg [PW-1:0]  block_len;
    reg [PW-1:0]  ptr;
    reg [PW-1:0]  lit_start;
    reg [HB-1:0]  clr_idx;

    // match chosen at ptr
    reg [PW-1:0]  m_start, m_len, m_off, m_end;
    reg [PW-1:0]  j;

    // 4-byte word fetch and hash pipeline (shared by search and insert)
    reg [31:0]    w_word;
    reg [31:0]    mul_s1, mul_s2;
    reg [HB-1:0]  w_hh;

    // search engine
    reg [PW-1:0]  s_sp;               // search position
    reg [CW-1:0]  s_cnt, s_c;         // valid entries in row, candidate index
    reg [WBX-1:0] s_wp;               // row write pointer
    reg [PW-1:0]  s_cpos;             // candidate position
    reg [PW-1:0]  s_fl, s_bl;         // forward / backward length
    reg [PW-1:0]  s_st, s_cs;         // backward-extended start, candidate start
    reg           b_found;            // best result so far
    reg [PW-1:0]  b_len, b_cand, b_start, b_off;

    // insert engine
    reg [PW-1:0]  i_p;

    // encoder
    reg           e_lit_only;
    reg [PW-1:0]  e_lit_len, e_rem, e_idx;
    reg [3:0]     e_tlit, e_tmat;

    wire [PW-1:0] s_tot = s_fl + s_bl;

    // -------------------------------------------------------------------------
    // Memories
    // -------------------------------------------------------------------------

    // window: 64 KB, port A read/write, port B read
    reg  [BLOCK_AW-1:0] wa_addr, wb_addr;
    reg                 wa_we;
    wire [7:0]          wa_dout, wb_dout;

    lz4_win_ram #(.AW(BLOCK_AW)) u_win (
        .clk    (clk),
        .a_addr (wa_addr), .a_we (wa_we), .a_din (in_data), .a_dout (wa_dout),
        .b_addr (wb_addr), .b_dout (wb_dout)
    );

    // dictionary: 256*NUM_WAYS x 48, single port
    reg  [DAW-1:0] d_addr;
    reg            d_we;
    wire [47:0]    d_dout;
    wire [31:0]    d_word = d_dout[47:16];
    wire [PW-1:0]  d_cpos = {{(PW-16){1'b0}}, d_dout[15:0]};

    lz4_dict_ram #(.AW(DAW)) u_dict (
        .clk (clk), .addr (d_addr), .we (d_we),
        .din ({w_word, i_p[15:0]}), .dout (d_dout)
    );

    // per-row metadata {count, write pointer}: distributed RAM, async read
    reg  [MW-1:0] meta [0:ROWS-1];
    reg  [HB-1:0] meta_wa;
    reg           meta_we;
    reg  [MW-1:0] meta_wd;
    wire [HB-1:0] meta_ra  = mul_s2[31:32-HB];
    wire [MW-1:0] meta_rd  = meta[meta_ra];
    wire [CW-1:0] meta_cnt = meta_rd[MW-1:WBX];
    wire [WBX-1:0] meta_wp = meta_rd[WBX-1:0];

    wire [CW-1:0]  cnt_next = (meta_cnt == NUM_WAYS) ? meta_cnt : meta_cnt + 1'b1;
    wire [WBX-1:0] wp_next  = (meta_wp + 1'b1) & (NUM_WAYS - 1);

    always @(posedge clk)
        if (meta_we)
            meta[meta_wa] <= meta_wd;

    // output FIFO
    reg        f_push;
    reg  [7:0] f_din;
    wire       f_full, f_empty;

    lz4_fifo #(.AW(FIFO_AW)) u_fifo (
        .clk (clk), .rst_n (rst_n),
        .push (f_push), .din (f_din), .full (f_full),
        .pop (out_valid & out_ready), .dout (out_data), .empty (f_empty)
    );

    assign out_valid = ~f_empty;
    assign in_ready  = (st == M_LOAD) && (load_cnt < BLOCK_SIZE);
    assign done      = (st == M_DONE) && f_empty;
    assign busy      = (st != M_LOAD) && !done;

    // slot of the c-th newest entry: (wp - 1 - c) mod NUM_WAYS
    function [7:0] slot_of;
        input [7:0] wp;
        input [7:0] c;
        begin
            slot_of = (wp - 8'd1 - c) & (NUM_WAYS - 1);
        end
    endfunction

    // -------------------------------------------------------------------------
    // Memory port and FIFO control (combinational, by state)
    // -------------------------------------------------------------------------

    always @(*) begin
        wa_addr = load_cnt[BLOCK_AW-1:0];
        wa_we   = 1'b0;
        wb_addr = {BLOCK_AW{1'b0}};
        d_addr  = {DAW{1'b0}};
        d_we    = 1'b0;
        meta_wa = meta_ra;
        meta_we = 1'b0;
        meta_wd = {cnt_next, wp_next};
        f_push  = 1'b0;
        f_din   = 8'h00;

        case (st)
            M_LOAD: begin
                wa_addr = load_cnt[BLOCK_AW-1:0];
                wa_we   = in_valid & in_ready;
            end
            M_CLR: begin
                meta_wa = clr_idx;
                meta_we = 1'b1;
                meta_wd = {MW{1'b0}};
            end

            // 4-byte word fetch
            S_START: begin wa_addr = s_sp[BLOCK_AW-1:0];       wb_addr = s_sp[BLOCK_AW-1:0] + 1'b1; end
            S_W1:    begin wa_addr = s_sp[BLOCK_AW-1:0] + 2'd2; wb_addr = s_sp[BLOCK_AW-1:0] + 2'd3; end
            I_START: begin wa_addr = i_p[BLOCK_AW-1:0];        wb_addr = i_p[BLOCK_AW-1:0] + 1'b1; end
            I_W1:    begin wa_addr = i_p[BLOCK_AW-1:0] + 2'd2;  wb_addr = i_p[BLOCK_AW-1:0] + 2'd3; end

            // candidate reads: issue c, then c+1 while checking c
            S_CAND_ISSUE: d_addr = w_hh * NUM_WAYS + slot_of(s_wp, s_c);
            S_CAND_CHK:   d_addr = w_hh * NUM_WAYS + slot_of(s_wp, s_c + 1'b1);

            // forward extension: compare byte fl, fetch fl+1
            S_FWD_START: begin wa_addr = s_sp + 3'd4;           wb_addr = s_cpos + 3'd4; end
            S_FWD_RUN:   begin wa_addr = s_sp + s_fl + 1'b1;    wb_addr = s_cpos + s_fl + 1'b1; end

            // backward extension: compare st-1, fetch st-2
            S_BWD_START: begin wa_addr = s_sp - 1'b1;           wb_addr = s_cpos - 1'b1; end
            S_BWD_RUN:   begin wa_addr = s_st - 2'd2;           wb_addr = s_cs - 2'd2; end

            // insert: write dictionary entry and bump row metadata
            I_WR: begin
                d_addr  = meta_ra * NUM_WAYS + (meta_wp & (NUM_WAYS - 1));
                d_we    = 1'b1;
                meta_wa = meta_ra;
                meta_we = 1'b1;
                meta_wd = {cnt_next, wp_next};
            end

            // encoder output
            E_TOKEN: begin
                f_push = ~f_full;
                f_din  = {e_tlit, e_tmat};
            end
            E_LEXT, E_MEXT: begin
                f_push = ~f_full;
                f_din  = (e_rem >= 255) ? 8'hFF : e_rem[7:0];
            end
            E_LIT_RD: begin
                wa_addr = lit_start + e_idx;
            end
            E_LIT_WR: begin
                f_push  = ~f_full;
                f_din   = wa_dout;
                wa_addr = lit_start + e_idx + (f_full ? 1'b0 : 1'b1);
            end
            E_OFF0: begin f_push = ~f_full; f_din = m_off[7:0];  end
            E_OFF1: begin f_push = ~f_full; f_din = m_off[15:8]; end
            default: ;
        endcase
    end

    // -------------------------------------------------------------------------
    // Main FSM
    // -------------------------------------------------------------------------

    always @(posedge clk) begin

        // free-running hash pipeline: mul_s2 = hash input of 2 cycles ago
        mul_s1 <= w_word * HASH_K;
        mul_s2 <= mul_s1;

        if (!rst_n) begin
            st         <= M_LOAD;
            ret_st     <= M_LOAD;
            load_cnt   <= {PW{1'b0}};
            block_len  <= {PW{1'b0}};
            ptr        <= {PW{1'b0}};
            lit_start  <= {PW{1'b0}};
            clr_idx    <= {HB{1'b0}};
            m_start    <= {PW{1'b0}};
            m_len      <= {PW{1'b0}};
            m_off      <= {PW{1'b0}};
            m_end      <= {PW{1'b0}};
            j          <= {PW{1'b0}};
            w_word     <= 32'd0;
            w_hh       <= {HB{1'b0}};
            s_sp       <= {PW{1'b0}};
            s_cnt      <= {CW{1'b0}};
            s_c        <= {CW{1'b0}};
            s_wp       <= {WBX{1'b0}};
            s_cpos     <= {PW{1'b0}};
            s_fl       <= {PW{1'b0}};
            s_bl       <= {PW{1'b0}};
            s_st       <= {PW{1'b0}};
            s_cs       <= {PW{1'b0}};
            b_found    <= 1'b0;
            b_len      <= {PW{1'b0}};
            b_cand     <= {PW{1'b0}};
            b_start    <= {PW{1'b0}};
            b_off      <= {PW{1'b0}};
            i_p        <= {PW{1'b0}};
            e_lit_only <= 1'b0;
            e_lit_len  <= {PW{1'b0}};
            e_rem      <= {PW{1'b0}};
            e_idx      <= {PW{1'b0}};
            e_tlit     <= 4'd0;
            e_tmat     <= 4'd0;
        end
        else begin

            case (st)

                // =============================================================
                // LOAD ONE BLOCK
                // =============================================================
                M_LOAD: begin
                    if (in_valid && in_ready)
                        load_cnt <= load_cnt + 1'b1;
                    else if (load_cnt == BLOCK_SIZE) begin
                        block_len <= load_cnt;
                        clr_idx   <= {HB{1'b0}};
                        st        <= M_CLR;
                    end
                    else if (in_eof && !in_valid) begin
                        if (load_cnt == 0)
                            st <= M_DONE;
                        else begin
                            block_len <= load_cnt;
                            clr_idx   <= {HB{1'b0}};
                            st        <= M_CLR;
                        end
                    end
                end

                // clear every row count: an empty dictionary for this block
                M_CLR: begin
                    clr_idx <= clr_idx + 1'b1;
                    if (clr_idx == ROWS - 1) begin
                        ptr       <= {PW{1'b0}};
                        lit_start <= {PW{1'b0}};
                        st        <= M_SRCH_CALL;
                    end
                end

                // =============================================================
                // MAIN LOOP (same decisions as design_11)
                // =============================================================
                M_SRCH_CALL: begin
                    s_sp   <= ptr;
                    ret_st <= M_SRCH_RET;
                    st     <= S_START;
                end

                M_SRCH_RET: begin
                    if (b_found && (b_len >= 4)) begin
                        m_start <= b_start;
                        m_len   <= b_len;
                        m_off   <= b_off;
                        st      <= M_LAZY_INS;
                    end
                    else
                        st <= M_NOM_INS;
                end

                // no match: record ptr, move on
                M_NOM_INS: begin
                    i_p    <= ptr;
                    ret_st <= M_NOM_ADV;
                    st     <= I_START;
                end

                M_NOM_ADV: begin
                    ptr <= ptr + 1'b1;
                    st  <= (ptr + 5 <= block_len) ? M_SRCH_CALL : M_FLUSH;
                end

                // lazy matching: record ptr, then try ptr+1
                M_LAZY_INS: begin
                    i_p    <= ptr;
                    ret_st <= M_LAZY_SRCH;
                    st     <= I_START;
                end

                M_LAZY_SRCH: begin
                    s_sp   <= ptr + 1'b1;
                    ret_st <= M_LAZY_RET;
                    st     <= S_START;
                end

                M_LAZY_RET: begin
                    if (b_found && (b_len > m_len)) begin
                        // the better match one byte ahead becomes the match at
                        // ptr+1; design_11 re-searches ptr+1 here and gets the
                        // identical result, so reusing it saves a full search
                        m_start <= b_start;
                        m_len   <= b_len;
                        m_off   <= b_off;
                        ptr     <= ptr + 1'b1;
                        st      <= (ptr + 5 <= block_len) ? M_LAZY_INS : M_FLUSH;
                    end
                    else
                        st <= M_ENC;
                end

                // emit the sequence, then record every position it covers
                M_ENC: begin
                    e_lit_only <= 1'b0;
                    ret_st     <= M_ENC_INS_INIT;
                    st         <= E_START;
                end

                M_ENC_INS_INIT: begin
                    j     <= ptr;
                    m_end <= m_start + m_len;
                    st    <= M_ENC_INS;
                end

                M_ENC_INS: begin
                    if (j < m_end) begin
                        i_p    <= j;
                        ret_st <= M_ENC_INS_NEXT;
                        st     <= I_START;
                    end
                    else
                        st <= M_ENC_FIN;
                end

                M_ENC_INS_NEXT: begin
                    j  <= j + 1'b1;
                    st <= M_ENC_INS;
                end

                M_ENC_FIN: begin
                    ptr       <= m_end;
                    lit_start <= m_end;
                    st        <= (m_end + 4 <= block_len) ? M_SRCH_CALL : M_FLUSH;
                end

                // trailing literals of the block
                M_FLUSH: begin
                    if (lit_start < block_len) begin
                        e_lit_only <= 1'b1;
                        ret_st     <= M_BLK_DONE;
                        st         <= E_START;
                    end
                    else
                        st <= M_BLK_DONE;
                end

                M_BLK_DONE: begin
                    load_cnt <= {PW{1'b0}};
                    st       <= M_LOAD;
                end

                M_DONE: ;

                // =============================================================
                // SEARCH ENGINE: best match at s_sp
                // =============================================================
                S_START: begin
                    b_found <= 1'b0;
                    b_len   <= {PW{1'b0}};
                    b_cand  <= {PW{1'b0}};
                    b_start <= {PW{1'b0}};
                    b_off   <= {PW{1'b0}};
                    st      <= (s_sp + 4 <= block_len) ? S_W1 : ret_st;
                end

                S_W1: begin w_word[31:16] <= {wa_dout, wb_dout}; st <= S_W2; end
                S_W2: begin w_word[15:0]  <= {wa_dout, wb_dout}; st <= S_H1; end
                S_H1: st <= S_H2;
                S_H2: st <= S_H3;

                S_H3: begin
                    w_hh  <= mul_s2[31:32-HB];
                    s_cnt <= meta_cnt;
                    s_wp  <= meta_wp;
                    s_c   <= {CW{1'b0}};
                    st    <= S_CAND_ISSUE;
                end

                S_CAND_ISSUE: begin
                    st <= (s_c >= s_cnt) ? ret_st : S_CAND_CHK;
                end

                // d_dout holds candidate s_c; candidate s_c+1 is already
                // being read, so a rejected candidate costs one clock
                S_CAND_CHK: begin
                    if ((d_cpos < s_sp) &&
                        ((s_sp - d_cpos) <= 65535) &&
                        (d_word == w_word)) begin
                        s_cpos <= d_cpos;
                        st     <= S_FWD_START;
                    end
                    else begin
                        s_c <= s_c + 1'b1;
                        if (s_c + 1'b1 >= s_cnt)
                            st <= ret_st;
                    end
                end

                S_FWD_START: begin
                    s_fl <= 4;
                    st   <= ((s_sp + 4 < block_len) && (s_cpos + 4 < block_len))
                            ? S_FWD_RUN : S_BWD_START;
                end

                S_FWD_RUN: begin
                    if (wa_dout == wb_dout) begin
                        s_fl <= s_fl + 1'b1;
                        if ((s_sp + s_fl + 1 < block_len) && (s_cpos + s_fl + 1 < block_len))
                            st <= S_FWD_RUN;
                        else
                            st <= S_BWD_START;
                    end
                    else
                        st <= S_BWD_START;
                end

                S_BWD_START: begin
                    s_st <= s_sp;
                    s_cs <= s_cpos;
                    s_bl <= {PW{1'b0}};
                    st   <= ((s_sp > lit_start) && (s_cpos > 0)) ? S_BWD_RUN : S_EVAL;
                end

                S_BWD_RUN: begin
                    if (wa_dout == wb_dout) begin
                        s_st <= s_st - 1'b1;
                        s_cs <= s_cs - 1'b1;
                        s_bl <= s_bl + 1'b1;
                        if ((s_st - 1 > lit_start) && (s_cs - 1 > 0))
                            st <= S_BWD_RUN;
                        else
                            st <= S_EVAL;
                    end
                    else
                        st <= S_EVAL;
                end

                // longest wins; on a tie the later candidate wins (design_11 rule)
                S_EVAL: begin
                    if ((s_tot > b_len) || ((s_tot == b_len) && (s_cpos > b_cand))) begin
                        b_found <= 1'b1;
                        b_len   <= s_tot;
                        b_cand  <= s_cs;
                        b_start <= s_st;
                        b_off   <= s_st - s_cs;
                    end
                    s_c <= s_c + 1'b1;
                    st  <= S_CAND_ISSUE;
                end

                // =============================================================
                // INSERT ENGINE: record position i_p in its hash row
                // =============================================================
                I_START: st <= (i_p + 4 <= block_len) ? I_W1 : ret_st;
                I_W1:    begin w_word[31:16] <= {wa_dout, wb_dout}; st <= I_W2; end
                I_W2:    begin w_word[15:0]  <= {wa_dout, wb_dout}; st <= I_H1; end
                I_H1:    st <= I_H2;
                I_H2:    st <= I_WR;
                I_WR:    st <= ret_st;      // RAM + metadata written this cycle

                // =============================================================
                // ENCODER: one LZ4 sequence (or the literal-only tail)
                // =============================================================
                E_START: begin
                    if (e_lit_only) begin
                        e_lit_len <= block_len - lit_start;
                        e_tlit    <= (block_len - lit_start > 15) ? 4'd15 : (block_len - lit_start);
                        e_tmat    <= 4'd0;
                    end
                    else begin
                        e_lit_len <= m_start - lit_start;
                        e_tlit    <= (m_start - lit_start > 15) ? 4'd15 : (m_start - lit_start);
                        e_tmat    <= (m_len - 4 > 15) ? 4'd15 : (m_len - 4);
                    end
                    st <= E_TOKEN;
                end

                E_TOKEN: if (!f_full) begin
                    e_rem <= e_lit_len - 15;
                    st    <= (e_tlit == 4'd15) ? E_LEXT : E_LIT_INIT;
                end

                E_LEXT: if (!f_full) begin
                    if (e_rem >= 255)
                        e_rem <= e_rem - 255;
                    else
                        st <= E_LIT_INIT;
                end

                E_LIT_INIT: begin
                    e_idx <= {PW{1'b0}};
                    st    <= (e_lit_len != 0) ? E_LIT_RD : E_AFTER_LIT;
                end

                E_LIT_RD: st <= E_LIT_WR;

                E_LIT_WR: if (!f_full) begin
                    e_idx <= e_idx + 1'b1;
                    if (e_idx + 1 >= e_lit_len)
                        st <= E_AFTER_LIT;
                end

                E_AFTER_LIT: st <= e_lit_only ? ret_st : E_OFF0;
                E_OFF0:      if (!f_full) st <= E_OFF1;
                E_OFF1:      if (!f_full) st <= (e_tmat == 4'd15) ? E_MEXT_INIT : ret_st;

                E_MEXT_INIT: begin
                    e_rem <= m_len - 19;          // (len - 4) - 15
                    st    <= E_MEXT;
                end

                E_MEXT: if (!f_full) begin
                    if (e_rem >= 255)
                        e_rem <= e_rem - 255;
                    else
                        st <= ret_st;
                end

                default: st <= M_LOAD;

            endcase
        end
    end

endmodule


// =============================================================================
// Window RAM: port A read/write, port B read, registered outputs (block RAM)
// =============================================================================
module lz4_win_ram #(
    parameter AW = 16
)(
    input  wire          clk,
    input  wire [AW-1:0] a_addr,
    input  wire          a_we,
    input  wire [7:0]    a_din,
    output reg  [7:0]    a_dout,
    input  wire [AW-1:0] b_addr,
    output reg  [7:0]    b_dout
);
    (* ram_style = "block" *)
    reg [7:0] mem [0:(1<<AW)-1];

    always @(posedge clk) begin
        if (a_we)
            mem[a_addr] <= a_din;
        a_dout <= mem[a_addr];
    end

    always @(posedge clk)
        b_dout <= mem[b_addr];
endmodule


// =============================================================================
// Dictionary RAM: single port, registered output (block RAM / UltraRAM)
// =============================================================================
module lz4_dict_ram #(
    parameter AW = 14
)(
    input  wire          clk,
    input  wire [AW-1:0] addr,
    input  wire          we,
    input  wire [47:0]   din,
    output reg  [47:0]   dout
);
    (* ram_style = "block" *)
    reg [47:0] mem [0:(1<<AW)-1];

    always @(posedge clk) begin
        if (we)
            mem[addr] <= din;
        dout <= mem[addr];
    end
endmodule


// =============================================================================
// Output FIFO: distributed RAM, first word falls through
// =============================================================================
module lz4_fifo #(
    parameter AW = 6
)(
    input  wire       clk,
    input  wire       rst_n,
    input  wire       push,
    input  wire [7:0] din,
    output wire       full,
    input  wire       pop,
    output wire [7:0] dout,
    output wire       empty
);
    (* ram_style = "distributed" *)
    reg [7:0]  mem [0:(1<<AW)-1];
    reg [AW-1:0] wp, rp;
    reg [AW:0]   cnt;

    wire do_push = push & ~full;
    wire do_pop  = pop  & ~empty;

    assign full  = (cnt == (1 << AW));
    assign empty = (cnt == 0);
    assign dout  = mem[rp];

    always @(posedge clk)
        if (do_push)
            mem[wp] <= din;

    always @(posedge clk) begin
        if (!rst_n) begin
            wp  <= {AW{1'b0}};
            rp  <= {AW{1'b0}};
            cnt <= {(AW+1){1'b0}};
        end
        else begin
            if (do_push) wp <= wp + 1'b1;
            if (do_pop)  rp <= rp + 1'b1;
            case ({do_push, do_pop})
                2'b10:   cnt <= cnt + 1'b1;
                2'b01:   cnt <= cnt - 1'b1;
                default: ;
            endcase
        end
    end
endmodule
