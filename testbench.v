`timescale 1ns/1ps

// ============================================================================
// testbench_lz4_comp - SELF-CHECKING TESTBENCH FOR THE SYNTHESIZABLE DESIGN
// ============================================================================
//
// Same checker as testbench_11 (golden_mem, comp_mem, in-simulation LZ4
// decoder, PASS/FAIL per file, CORRUPT_BYTE). What changed is how the design
// is driven, because lz4_comp has a streaming valid/ready interface:
//
//   in_data / in_valid / in_ready : a byte is taken only when in_ready is high
//   in_eof                        : raised after the last byte, held to done
//   out_data / out_valid / out_ready : a byte leaves only when out_ready high
//   done                          : file finished, every output byte taken
//
// Timing rule used everywhere: the testbench changes inputs and samples
// outputs at the NEGATIVE clock edge; the design acts at the POSITIVE edge.
// Signals are therefore always stable when the design samples them, so the
// testbench behaves the same in Vivado XSIM and Icarus Verilog.
//
// New options:
//   BP_PCT    : 0 = no stalls. N = withhold in_valid and out_ready on about
//               N% of cycles, to test the handshakes. Output must not change.
//   HASH_BITS, NUM_WAYS : design configuration. 8 and 64 reproduce
//               design_11 byte for byte.
//   The run also reports clock cycles per file and per byte.
//
// File paths: Icarus needs strip_nul() (`ifdef __ICARUS__); XSIM does not.
//
// ============================================================================

module testbench_lz4_comp;

    // ========================================================================
    // PARAMETERS
    // ========================================================================

    // Design configuration (HASH_BITS=8, NUM_WAYS=64 matches design_11)
    parameter HASH_BITS      = 8;
    parameter NUM_WAYS       = 64;
    parameter FIFO_AW        = 6;

    parameter MIN_MATCH      = 4;       // used by the checker
    parameter BLOCK_SIZE     = 65536;   // used by the checker

    // Largest Calgary file is book1 = 768,771 bytes, so 1,000,000 is
    // enough for every file. Smaller arrays = much less XSIM memory.
    parameter MAX_FILE_BYTES = 1000000;
    parameter MAX_OUT_BYTES  = 1000000;

    parameter CLK_PERIOD     = 10;

    parameter NUM_FILES      = 18;

    // Self-check options
    parameter CORRUPT_BYTE   = -1;    // -1 = off, N = flip one bit of byte N
    parameter SHOW_BLOCKS    = 1;     // 1 = print per-block sizes
    parameter BP_PCT         = 0;     // 0 = no stalls, N = stall ~N% of cycles


    // ========================================================================
    // DIRECTORY
    // ========================================================================

    localparam DATA_DIR =
        "C:/Users/chani/Downloads/Compressor/calgary_hex_files";


    // ========================================================================
    // ROUND-TRIP CHECK ERROR CODES
    // ========================================================================

    localparam E_NONE      = 0;
    localparam E_NO_TOKEN  = 1;
    localparam E_LIT_EXT   = 2;
    localparam E_LIT_TRUNC = 3;
    localparam E_LIT_OVER  = 4;
    localparam E_NO_OFFSET = 5;
    localparam E_OFF_ZERO  = 6;
    localparam E_OFF_RANGE = 7;
    localparam E_MAT_EXT   = 8;
    localparam E_MAT_OVER  = 9;
    localparam E_UNUSED    = 10;
    localparam E_IN_OVF    = 11;
    localparam E_OUT_OVF   = 12;
    localparam E_XBYTE     = 13;


    // ========================================================================
    // DUT SIGNALS
    // ========================================================================

    reg       clk;
    reg       rst_n;

    reg [7:0] in_data;
    reg       in_valid;
    wire      in_ready;
    reg       in_eof;

    wire [7:0] out_data;
    wire       out_valid;
    reg        out_ready;

    wire       busy;
    wire       done;


    // ========================================================================
    // DUT
    // ========================================================================

    lz4_comp #(
        .HASH_BITS      (HASH_BITS),
        .NUM_WAYS       (NUM_WAYS),
        .FIFO_AW        (FIFO_AW)
    ) dut (
        .clk            (clk),
        .rst_n          (rst_n),

        .in_data        (in_data),
        .in_valid       (in_valid),
        .in_ready       (in_ready),
        .in_eof         (in_eof),

        .out_data       (out_data),
        .out_valid      (out_valid),
        .out_ready      (out_ready),

        .busy           (busy),
        .done           (done)
    );


    // ========================================================================
    // CLOCK
    // ========================================================================

    initial begin
        clk = 1'b0;
    end

    always #(CLK_PERIOD / 2)
        clk = ~clk;


    // ========================================================================
    // FILE HANDLES
    // ========================================================================

    integer fd_in;
    integer fd_out;

    integer scan_val;

    reg [7:0] temp_byte;


    // ========================================================================
    // CURRENT FILE STATISTICS
    // ========================================================================

    integer current_input_bytes;
    integer current_compressed_bytes;

    time    t_start;                  // when the first byte was offered
    integer current_cycles;           // clock cycles from first byte to done

    real current_ratio;


    // ========================================================================
    // GLOBAL STATISTICS
    // ========================================================================

    integer files_attempted;
    integer files_input_opened;
    integer files_output_opened;
    integer files_processed;
    integer files_skipped;

    integer files_passed;
    integer files_failed;

    integer total_original_bytes;
    integer total_compressed_bytes;

    real    total_cycles;

    real ratio_sum;
    real average_ratio;
    real overall_ratio;


    // ========================================================================
    // CURRENT FILE STATUS
    // ========================================================================

    integer file_open_ok;
    integer output_open_ok;


    // ========================================================================
    // SELF-CHECK MEMORIES
    // ========================================================================
    //
    // golden_mem : exact bytes sent to the DUT (the "original")
    // comp_mem   : exact bytes received from the DUT (the "compressed")
    // dec_buf    : one decompressed block (64 KB). Matches never reach
    //              outside their own block, so one block of history is
    //              enough and the buffer is reused for every block.
    //
    // ========================================================================

    reg [7:0] golden_mem [0:MAX_FILE_BYTES-1];
    reg [7:0] comp_mem   [0:MAX_OUT_BYTES-1];
    reg [7:0] dec_buf    [0:BLOCK_SIZE-1];

    integer golden_overflow;
    integer comp_overflow;

    integer corrupt_idx;      // run-time copy of CORRUPT_BYTE


    // ========================================================================
    // SELF-CHECK RESULTS (filled by check_roundtrip)
    // ========================================================================

    integer chk_err;          // error code, E_NONE if decoding worked
    integer chk_err_block;    // block number where the error happened
    integer chk_err_pos;      // compressed byte position of that sequence
    integer chk_err_val;      // extra info (offset, unused bytes, ...)
    integer chk_err_val2;     // extra info (bytes decoded in block)

    integer chk_mismatch;     // first wrong byte (file index), -1 = none
    integer chk_mm_block;     // block of the first wrong byte
    reg [7:0] chk_got;        // decompressed value at chk_mismatch
    reg [7:0] chk_exp;        // original value at chk_mismatch

    integer chk_blocks;       // number of blocks decoded


    // ========================================================================
    // STALL GENERATOR
    // ========================================================================
    //
    // A 32-bit LFSR, advanced once per clock. stall_now decides, for the
    // coming clock edge, whether the testbench withholds in_valid / out_ready.
    //
    // ========================================================================

    reg [31:0] lfsr;

    function stall_now;
        input [31:0] r;
        begin
            stall_now = (BP_PCT > 0) && ((r[15:0] % 100) < BP_PCT);
        end
    endfunction


    // ========================================================================
    // OUTPUT CAPTURE
    // ========================================================================
    //
    // At each NEGEDGE: decide out_ready for the next posedge, then, if a byte
    // is on offer and out_ready is high, record it. That byte is the one the
    // design hands over at the next posedge, so nothing is missed or counted
    // twice.
    //
    // Each byte goes to the .bin file AND to comp_mem.
    //
    // ========================================================================

    always @(negedge clk) begin

        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};

        out_ready = ~stall_now(lfsr);

        if (rst_n === 1'b1) begin

            if ((out_valid === 1'b1) && (out_ready === 1'b1)) begin

                if (fd_out != 0) begin

                    $fwrite(
                        fd_out,
                        "%c",
                        out_data
                    );

                    if (current_compressed_bytes < MAX_OUT_BYTES)
                        comp_mem[current_compressed_bytes] = out_data;
                    else
                        comp_overflow = 1;

                    current_compressed_bytes =
                        current_compressed_bytes + 1;

                end

            end

        end

    end


    // ========================================================================
    // STRIP NUL BYTES FROM A PATH
    // ========================================================================
    //
    // base_name / output_name are fixed-width vectors, so short names are
    // padded with 0x00 bytes. Inside {DATA_DIR, "/", base_name, ".hex"}
    // those 0x00 bytes land in the MIDDLE of the path. XSIM ignores them,
    // Icarus does not. This function removes them, so the path works in
    // both simulators.
    //
    // ========================================================================

`ifdef __ICARUS__
    function [8*256-1:0] strip_nul;

        input [8*256-1:0] s;

        integer k;
        reg [8*256-1:0] r;

        begin

            r = 0;

            for (k = 255; k >= 0; k = k - 1)
                if (s[8*k +: 8] != 8'h00)
                    r = {r[8*255-1:0], s[8*k +: 8]};

            strip_nul = r;

        end

    endfunction
`endif


    // ========================================================================
    // ROUND-TRIP CHECK
    // ========================================================================
    //
    // Decompresses comp_mem[0 .. current_compressed_bytes-1] block by block
    // and compares every byte with golden_mem.
    //
    // Same rules as the Python verifier:
    //   - Block sizes come from the ORIGINAL size: 65536, 65536, ..., rest.
    //   - A block ends when its decoded size is reached, either right after
    //     the literals of a sequence or right after a match.
    //   - Offset must be 1 .. bytes already decoded in this block.
    //   - Matches are copied byte by byte (overlap is allowed).
    //   - No compressed bytes may be left over at the end.
    //
    // No "return", no "disable": every step is guarded by chk_err.
    //
    // ========================================================================

    task check_roundtrip;

        integer cpos;         // read position in comp_mem
        integer comp_len;     // number of compressed bytes
        integer file_pos;     // file index where the current block starts
        integer blk_num;
        integer blk_size;
        integer blk_out;      // bytes decoded in the current block
        integer blk_cstart;   // comp_mem position where the block started
        integer seq_pos;      // comp_mem position of the current token
        integer lit_len;
        integer mat_len;
        integer offset;
        integer ext_done;
        integer ext_val;
        integer k;

        reg [7:0] token;
        reg [7:0] b;

        begin

            // ---------------------------------------------------------------
            // Clear results
            // ---------------------------------------------------------------

            chk_err       = E_NONE;
            chk_err_block = 0;
            chk_err_pos   = 0;
            chk_err_val   = 0;
            chk_err_val2  = 0;

            chk_mismatch  = -1;
            chk_mm_block  = 0;
            chk_got       = 8'h00;
            chk_exp       = 8'h00;

            chk_blocks    = 0;

            comp_len = current_compressed_bytes;

            cpos     = 0;
            file_pos = 0;
            blk_num  = 0;

            token    = 8'h00;


            // ---------------------------------------------------------------
            // Capture problems
            // ---------------------------------------------------------------

            if (golden_overflow != 0)
                chk_err = E_IN_OVF;

            if ((chk_err == E_NONE) && (comp_overflow != 0))
                chk_err = E_OUT_OVF;


            // ---------------------------------------------------------------
            // Any X/Z byte in the compressed data?
            // ---------------------------------------------------------------

            for (k = 0; k < comp_len; k = k + 1) begin

                if ((chk_err == E_NONE) &&
                    ((^comp_mem[k]) === 1'bx)) begin

                    chk_err     = E_XBYTE;
                    chk_err_val = k;

                end

            end


            // ---------------------------------------------------------------
            // Decode every block
            // ---------------------------------------------------------------

            while ((chk_err == E_NONE) &&
                   (file_pos < current_input_bytes)) begin

                blk_num = blk_num + 1;

                blk_size = current_input_bytes - file_pos;

                if (blk_size > BLOCK_SIZE)
                    blk_size = BLOCK_SIZE;

                blk_out    = 0;
                blk_cstart = cpos;


                // -----------------------------------------------------------
                // Decode sequences until the block is full
                // -----------------------------------------------------------

                while ((chk_err == E_NONE) &&
                       (blk_out < blk_size)) begin

                    seq_pos = cpos;


                    // ------------------------- TOKEN -----------------------

                    if (cpos >= comp_len) begin

                        chk_err = E_NO_TOKEN;

                    end
                    else begin

                        token = comp_mem[cpos];
                        cpos  = cpos + 1;

                        lit_len = token[7:4];
                        mat_len = token[3:0] + MIN_MATCH;

                    end


                    // ---------------- LITERAL LENGTH EXTENSION -------------

                    if ((chk_err == E_NONE) &&
                        (token[7:4] == 4'hF)) begin

                        ext_done = 0;

                        while ((chk_err == E_NONE) &&
                               (ext_done == 0)) begin

                            if (cpos >= comp_len) begin

                                chk_err = E_LIT_EXT;

                            end
                            else begin

                                ext_val = comp_mem[cpos];
                                cpos    = cpos + 1;

                                lit_len = lit_len + ext_val;

                                if (ext_val != 255)
                                    ext_done = 1;

                            end

                        end

                    end


                    // --------------------- LITERAL CHECKS ------------------

                    if (chk_err == E_NONE) begin

                        if ((cpos + lit_len) > comp_len)
                            chk_err = E_LIT_TRUNC;
                        else if ((blk_out + lit_len) > blk_size)
                            chk_err = E_LIT_OVER;

                    end


                    // --------------------- COPY LITERALS -------------------

                    if (chk_err == E_NONE) begin

                        for (k = 0; k < lit_len; k = k + 1) begin

                            b    = comp_mem[cpos];
                            cpos = cpos + 1;

                            dec_buf[blk_out] = b;

                            if ((chk_mismatch < 0) &&
                                (b !== golden_mem[file_pos + blk_out])) begin

                                chk_mismatch = file_pos + blk_out;
                                chk_mm_block = blk_num;
                                chk_got      = b;
                                chk_exp      = golden_mem[file_pos + blk_out];

                            end

                            blk_out = blk_out + 1;

                        end

                    end


                    // ------------------------------------------------------
                    // If the block is now full, this was the last
                    // (literal-only) sequence. Otherwise a match follows.
                    // ------------------------------------------------------

                    if ((chk_err == E_NONE) &&
                        (blk_out < blk_size)) begin


                        // ----------------------- OFFSET --------------------

                        if ((cpos + 2) > comp_len) begin

                            chk_err = E_NO_OFFSET;

                        end
                        else begin

                            offset = {comp_mem[cpos+1], comp_mem[cpos]};
                            cpos   = cpos + 2;

                            if (offset == 0) begin

                                chk_err = E_OFF_ZERO;

                            end
                            else if (offset > blk_out) begin

                                chk_err      = E_OFF_RANGE;
                                chk_err_val  = offset;
                                chk_err_val2 = blk_out;

                            end

                        end


                        // ------------- MATCH LENGTH EXTENSION -------------

                        if ((chk_err == E_NONE) &&
                            (token[3:0] == 4'hF)) begin

                            ext_done = 0;

                            while ((chk_err == E_NONE) &&
                                   (ext_done == 0)) begin

                                if (cpos >= comp_len) begin

                                    chk_err = E_MAT_EXT;

                                end
                                else begin

                                    ext_val = comp_mem[cpos];
                                    cpos    = cpos + 1;

                                    mat_len = mat_len + ext_val;

                                    if (ext_val != 255)
                                        ext_done = 1;

                                end

                            end

                        end


                        // ------------------- MATCH CHECK -------------------

                        if ((chk_err == E_NONE) &&
                            ((blk_out + mat_len) > blk_size)) begin

                            chk_err = E_MAT_OVER;

                        end


                        // -------- COPY MATCH (byte by byte: overlap OK) ----

                        if (chk_err == E_NONE) begin

                            for (k = 0; k < mat_len; k = k + 1) begin

                                b = dec_buf[blk_out - offset];

                                dec_buf[blk_out] = b;

                                if ((chk_mismatch < 0) &&
                                    (b !== golden_mem[file_pos + blk_out])) begin

                                    chk_mismatch = file_pos + blk_out;
                                    chk_mm_block = blk_num;
                                    chk_got      = b;
                                    chk_exp      = golden_mem[file_pos + blk_out];

                                end

                                blk_out = blk_out + 1;

                            end

                        end

                    end


                    // ---------------- Remember where it failed -------------

                    if ((chk_err != E_NONE) &&
                        (chk_err_block == 0)) begin

                        chk_err_block = blk_num;
                        chk_err_pos   = seq_pos;

                    end

                end


                // -----------------------------------------------------------
                // Block finished
                // -----------------------------------------------------------

                if (chk_err == E_NONE) begin

                    if (SHOW_BLOCKS != 0) begin

                        if ((cpos - blk_cstart) > 0)
                            $display(
                                "  Block %2d: %6d -> %6d bytes (ratio = %f)",
                                blk_num,
                                blk_size,
                                cpos - blk_cstart,
                                blk_size * 1.0 / (cpos - blk_cstart)
                            );
                        else
                            $display(
                                "  Block %2d: %6d -> %6d bytes",
                                blk_num,
                                blk_size,
                                cpos - blk_cstart
                            );

                    end

                    file_pos   = file_pos + blk_size;
                    chk_blocks = blk_num;

                end

            end


            // ---------------------------------------------------------------
            // No compressed bytes may be left over
            // ---------------------------------------------------------------

            if ((chk_err == E_NONE) &&
                (cpos != comp_len)) begin

                chk_err     = E_UNUSED;
                chk_err_val = comp_len - cpos;
                chk_err_pos = cpos;

            end

        end

    endtask


    // ========================================================================
    // PRINT ROUND-TRIP RESULT AND UPDATE PASS/FAIL COUNTERS
    // ========================================================================

    task report_roundtrip;

        begin

            $display("------------------------------------------------------------");

            if ((chk_err == E_NONE) && (chk_mismatch < 0)) begin

                files_passed = files_passed + 1;

                $display(
                    "ROUND-TRIP CHECK : PASS  (%0d blocks, %0d bytes identical)",
                    chk_blocks,
                    current_input_bytes
                );

                $display(
                    "Decompressed data is EXACTLY identical to the input file."
                );

            end
            else if (chk_err != E_NONE) begin

                files_failed = files_failed + 1;

                $display("ROUND-TRIP CHECK : FAIL  (compressed data could not be decoded)");

                case (chk_err)

                    E_NO_TOKEN:
                        $display("Reason : unexpected end of compressed data before a token");

                    E_LIT_EXT:
                        $display("Reason : unexpected end of compressed data in literal length");

                    E_LIT_TRUNC:
                        $display("Reason : truncated literal data");

                    E_LIT_OVER:
                        $display("Reason : literal data exceeds block size");

                    E_NO_OFFSET:
                        $display("Reason : missing match offset");

                    E_OFF_ZERO:
                        $display("Reason : offset = 0");

                    E_OFF_RANGE:
                        $display(
                            "Reason : offset %0d but only %0d bytes decoded in this block",
                            chk_err_val,
                            chk_err_val2
                        );

                    E_MAT_EXT:
                        $display("Reason : unexpected end of compressed data in match length");

                    E_MAT_OVER:
                        $display("Reason : match exceeds block size");

                    E_UNUSED:
                        $display(
                            "Reason : %0d compressed bytes left unused (from byte %0d)",
                            chk_err_val,
                            chk_err_pos
                        );

                    E_IN_OVF:
                        $display("Reason : input file larger than MAX_FILE_BYTES");

                    E_OUT_OVF:
                        $display("Reason : compressed output larger than MAX_OUT_BYTES");

                    E_XBYTE:
                        $display(
                            "Reason : compressed byte %0d is X/Z (unknown value)",
                            chk_err_val
                        );

                    default:
                        $display("Reason : unknown error code %0d", chk_err);

                endcase

                if ((chk_err >= E_NO_TOKEN) && (chk_err <= E_MAT_OVER))
                    $display(
                        "Where  : block %0d, sequence starting at compressed byte %0d",
                        chk_err_block,
                        chk_err_pos
                    );

                if (chk_mismatch >= 0)
                    $display(
                        "Also   : first wrong byte before that was at byte %0d",
                        chk_mismatch
                    );

            end
            else begin

                files_failed = files_failed + 1;

                $display("ROUND-TRIP CHECK : FAIL  (decoded, but data is different)");

                $display(
                    "First mismatch at byte : %0d  (block %0d)",
                    chk_mismatch,
                    chk_mm_block
                );

                $display(
                    "Original byte          : 0x%02h",
                    chk_exp
                );

                $display(
                    "Decompressed byte      : 0x%02h",
                    chk_got
                );

            end

            $display("------------------------------------------------------------");

        end

    endtask


    // ========================================================================
    // PROCESS ONE FILE
    // ========================================================================
    //
    // IMPORTANT:
    //
    // No "return".
    // No "disable".
    // No named nested block.
    //
    // A file is processed only when both files successfully open.
    //
    // ========================================================================

    task process_file;

        input [8*32-1:0] base_name;
        input [8*64-1:0] output_name;

        begin

            // ---------------------------------------------------------------
            // Reset current-file status
            // ---------------------------------------------------------------

            current_input_bytes      = 0;
            current_compressed_bytes = 0;
            current_ratio            = 0.0;

            golden_overflow = 0;
            comp_overflow   = 0;

            fd_in  = 0;
            fd_out = 0;

            file_open_ok   = 0;
            output_open_ok = 0;


            // ---------------------------------------------------------------
            // Count attempt
            // ---------------------------------------------------------------

            files_attempted =
                files_attempted + 1;


            // ---------------------------------------------------------------
            // HARD RESET BEFORE NEW FILE
            // ---------------------------------------------------------------
            //
            // This guarantees that this file cannot use dictionary entries
            // from the previous file.
            // ---------------------------------------------------------------

            in_valid = 1'b0;
            in_eof   = 1'b0;

            rst_n <= 1'b0;

            repeat (4)
                @(posedge clk);


            // ---------------------------------------------------------------
            // OPEN INPUT
            // ---------------------------------------------------------------

`ifdef __ICARUS__
            fd_in = $fopen(
                strip_nul({DATA_DIR, "/", base_name, ".hex"}),
                "r"
            );
`else
            fd_in = $fopen(
                {DATA_DIR, "/", base_name, ".hex"},
                "r"
            );
`endif


            if (fd_in != 0) begin

                file_open_ok = 1;

                files_input_opened =
                    files_input_opened + 1;

            end
            else begin

                file_open_ok = 0;

            end


            // ---------------------------------------------------------------
            // OPEN OUTPUT ONLY IF INPUT OPENED
            // ---------------------------------------------------------------

            if (file_open_ok == 1) begin

`ifdef __ICARUS__
                fd_out = $fopen(
                    strip_nul({DATA_DIR, "/", output_name}),
                    "wb"
                );
`else
                fd_out = $fopen(
                    {DATA_DIR, "/", output_name},
                    "wb"
                );
`endif


                if (fd_out != 0) begin

                    output_open_ok = 1;

                    files_output_opened =
                        files_output_opened + 1;

                end
                else begin

                    output_open_ok = 0;

                end

            end


            // ---------------------------------------------------------------
            // FILE COULD NOT BE OPENED
            // ---------------------------------------------------------------

            if ((file_open_ok == 0) ||
                (output_open_ok == 0)) begin

                $display("");
                $display("============================================================");
                $display("SKIPPED FILE");
                $display("============================================================");

                if (file_open_ok == 0) begin

                    $display(
                        "INPUT OPEN FAILED : %s.hex",
                        base_name
                    );

                end
                else begin

                    $display(
                        "INPUT OPENED      : %s.hex",
                        base_name
                    );

                    $display(
                        "OUTPUT OPEN FAILED: %s",
                        output_name
                    );

                end

                $display("============================================================");
                $display("");


                // -----------------------------------------------------------
                // Close input if it was opened but output failed
                // -----------------------------------------------------------

                if (fd_in != 0) begin

                    $fclose(fd_in);

                    fd_in = 0;

                end


                if (fd_out != 0) begin

                    $fclose(fd_out);

                    fd_out = 0;

                end


                files_skipped =
                    files_skipped + 1;


                // -----------------------------------------------------------
                // Keep DUT reset.
                //
                // Then return naturally from this task by reaching end.
                // -----------------------------------------------------------

                rst_n <= 1'b0;

            end


            // ---------------------------------------------------------------
            // NORMAL PROCESSING
            // ---------------------------------------------------------------

            if ((file_open_ok == 1) &&
                (output_open_ok == 1)) begin

                // -----------------------------------------------------------
                // Release reset
                // -----------------------------------------------------------

                rst_n <= 1'b1;

                repeat (2)
                    @(posedge clk);


                // -----------------------------------------------------------
                // FILE HEADER
                // -----------------------------------------------------------

                $display("");
                $display("============================================================");
                $display(
                    "PROCESSING: %s.hex",
                    base_name
                );
                $display("============================================================");


                // -----------------------------------------------------------
                // FIRST BYTE
                // -----------------------------------------------------------

                scan_val =
                    $fscanf(
                        fd_in,
                        "%h",
                        temp_byte
                    );


                // -----------------------------------------------------------
                // STREAM FILE
                // -----------------------------------------------------------
                //
                // At a negedge the byte is offered (in_valid = 1). If
                // in_ready is high at that negedge, the design takes the
                // byte at the next posedge; otherwise wait a cycle and look
                // again. in_ready only changes at posedges, so it is stable
                // whenever the testbench reads it.
                //
                // Each byte is also saved in golden_mem for the self-check.
                // -----------------------------------------------------------

                @(negedge clk);

                t_start = $time;

                while (scan_val == 1) begin

                    // optional stall: hold the byte back for a while
                    while (stall_now(lfsr)) begin
                        in_valid = 1'b0;
                        @(negedge clk);
                    end

                    in_data  = temp_byte;
                    in_valid = 1'b1;

                    while (in_ready !== 1'b1)
                        @(negedge clk);

                    @(negedge clk);                 // posedge in between took it


                    if (current_input_bytes < MAX_FILE_BYTES)
                        golden_mem[current_input_bytes] = temp_byte;
                    else
                        golden_overflow = 1;


                    current_input_bytes =
                        current_input_bytes + 1;


                    scan_val =
                        $fscanf(
                            fd_in,
                            "%h",
                            temp_byte
                        );

                end


                // -----------------------------------------------------------
                // END INPUT
                // -----------------------------------------------------------
                //
                // No more bytes: drop in_valid and raise in_eof. in_eof stays
                // high until the next reset.
                // -----------------------------------------------------------

                in_valid = 1'b0;
                in_eof   = 1'b1;


                // -----------------------------------------------------------
                // PRINT INPUT SIZE
                // -----------------------------------------------------------

                $display(
                    "Input bytes = %0d",
                    current_input_bytes
                );


                // -----------------------------------------------------------
                // WAIT FOR DONE
                // -----------------------------------------------------------

                wait(done === 1'b1);

                current_cycles = ($time - t_start) / CLK_PERIOD;


                // -----------------------------------------------------------
                // FINAL OUTPUT CAPTURE
                // -----------------------------------------------------------

                @(negedge clk);


                // -----------------------------------------------------------
                // FLUSH/CLOSE
                // -----------------------------------------------------------

                $fflush(fd_out);

                $fclose(fd_in);

                $fclose(fd_out);

                fd_in  = 0;
                fd_out = 0;


                // -----------------------------------------------------------
                // CALCULATE RATIO
                // -----------------------------------------------------------

                if (current_compressed_bytes > 0) begin

                    current_ratio =
                        current_input_bytes * 1.0 /
                        current_compressed_bytes;

                end
                else begin

                    current_ratio = 0.0;

                end


                // -----------------------------------------------------------
                // GLOBAL TOTALS
                // -----------------------------------------------------------

                total_original_bytes =
                    total_original_bytes +
                    current_input_bytes;

                total_compressed_bytes =
                    total_compressed_bytes +
                    current_compressed_bytes;


                ratio_sum =
                    ratio_sum +
                    current_ratio;

                total_cycles =
                    total_cycles +
                    current_cycles;


                files_processed =
                    files_processed + 1;


                // -----------------------------------------------------------
                // RESULT
                // -----------------------------------------------------------

                $display(
                    "Compressed bytes = %0d",
                    current_compressed_bytes
                );

                $display(
                    "Compression ratio (Original/Compressed) = %f",
                    current_ratio
                );


                if (current_input_bytes > 0) begin

                    $display(
                        "Space reduction = %f %%",
                        100.0 *
                        (
                            1.0 -
                            (
                                current_compressed_bytes * 1.0 /
                                current_input_bytes
                            )
                        )
                    );

                end


                $display(
                    "Output = %s",
                    output_name
                );

                if (current_input_bytes > 0)
                    $display(
                        "Clock cycles = %0d  (%f cycles per input byte)",
                        current_cycles,
                        current_cycles * 1.0 / current_input_bytes
                    );


                // -----------------------------------------------------------
                // OPTIONAL: CORRUPT ONE BYTE TO TEST THE CHECKER
                // -----------------------------------------------------------
                //
                // Only the copy in comp_mem is changed, never the .bin file.
                // -----------------------------------------------------------

                // corrupt_idx is a variable, so the tool never sees a
                // constant index like comp_mem[-1] when the test is off.

                corrupt_idx = CORRUPT_BYTE;

                if ((corrupt_idx >= 0) &&
                    (corrupt_idx < current_compressed_bytes) &&
                    (corrupt_idx < MAX_OUT_BYTES)) begin

                    comp_mem[corrupt_idx] =
                        comp_mem[corrupt_idx] ^ 8'h01;

                    $display(
                        "NOTE: CORRUPT_BYTE test - flipped one bit of compressed byte %0d",
                        corrupt_idx
                    );

                end


                // -----------------------------------------------------------
                // SELF-CHECK: DECOMPRESS AND COMPARE
                // -----------------------------------------------------------

                check_roundtrip;

                report_roundtrip;


                // -----------------------------------------------------------
                // HARD RESET AFTER FILE
                // -----------------------------------------------------------
                //
                // The dictionary inside lz4_comp is already emptied whenever
                // M_CLR starts a new 64-KB block.
                //
                // This reset additionally makes the NEXT FILE independent
                // of THIS FILE.
                // -----------------------------------------------------------

                rst_n <= 1'b0;

                repeat (4)
                    @(posedge clk);

                rst_n <= 1'b1;

                @(posedge clk);

            end

        end

    endtask


    // ========================================================================
    // MAIN
    // ========================================================================

    initial begin

        clk = 1'b0;

        rst_n = 1'b0;

        in_data = 8'h00;

        in_valid = 1'b0;

        in_eof = 1'b0;

        out_ready = 1'b1;

        lfsr = 32'h1234_5678;

        total_cycles = 0.0;

        current_cycles = 0;

        t_start = 0;


        fd_in  = 0;
        fd_out = 0;


        current_input_bytes      = 0;
        current_compressed_bytes = 0;

        golden_overflow = 0;
        comp_overflow   = 0;


        files_attempted      = 0;
        files_input_opened  = 0;
        files_output_opened = 0;
        files_processed      = 0;
        files_skipped        = 0;

        files_passed         = 0;
        files_failed         = 0;


        total_original_bytes   = 0;
        total_compressed_bytes = 0;


        ratio_sum    = 0.0;
        average_ratio = 0.0;
        overall_ratio = 0.0;


        // ====================================================================
        // INITIAL RESET
        // ====================================================================

        repeat (5)
            @(posedge clk);

        rst_n <= 1'b1;


        // ====================================================================
        // CALGARY FILES
        // ====================================================================
        //
        // All 18 Calgary files. To run fewer, put "//" in front of the
        // calls you do not want.
        //
        // NOTE: the corpus files are named progc and progl
        //       (not prog and prog1).
        //
        // ====================================================================

        process_file(
            "bib",
            "bib_13sep_encoded.bin"
        );

        process_file(
            "book1",
            "book1_13sep_encoded.bin"
        );

        process_file(
            "book2",
            "book2_13sep_encoded.bin"
        );

        process_file(
            "geo",
            "geo_13sep_encoded.bin"
        );

        process_file(
            "news",
            "news_13sep_encoded.bin"
        );

        process_file(
            "obj1",
            "obj1_13sep_encoded.bin"
        );

        process_file(
            "obj2",
            "obj2_13sep_encoded.bin"
        );

        process_file(
            "paper1",
            "paper1_13sep_encoded.bin"
        );

        process_file(
            "paper2",
            "paper2_13sep_encoded.bin"
        );

        process_file(
            "paper3",
            "paper3_13sep_encoded.bin"
        );

        process_file(
            "paper4",
            "paper4_13sep_encoded.bin"
        );

        process_file(
            "paper5",
            "paper5_13sep_encoded.bin"
        );

        process_file(
            "paper6",
            "paper6_13sep_encoded.bin"
        );

        process_file(
            "pic",
            "pic_13sep_encoded.bin"
        );

        process_file(
            "progc",
            "progc_13sep_encoded.bin"
        );

        process_file(
            "progl",
            "progl_13sep_encoded.bin"
        );

        process_file(
            "progp",
            "progp_13sep_encoded.bin"
        );

        process_file(
            "trans",
            "trans_13sep_encoded.bin"
        );

        // Optional 19th file: 50,000 copies of 0x41 (expected 201 bytes)
//        process_file(
//            "tc_same",
//            "tc_same_encoded.bin"
//        );


        // ====================================================================
        // FINAL CALCULATIONS
        // ====================================================================

        if (files_processed > 0) begin

            average_ratio =
                ratio_sum /
                files_processed;

        end
        else begin

            average_ratio = 0.0;

        end


        if (total_compressed_bytes > 0) begin

            overall_ratio =
                total_original_bytes * 1.0 /
                total_compressed_bytes;

        end
        else begin

            overall_ratio = 0.0;

        end


        // ====================================================================
        // FINAL REPORT
        // ====================================================================

        $display("");
        $display("");
        $display("################################################################");
        $display("#                    FINAL CALGARY RESULTS                     #");
        $display("################################################################");

        $display("");

        $display(
            "Files attempted                 = %0d",
            files_attempted
        );

        $display(
            "Input files successfully opened = %0d",
            files_input_opened
        );

        $display(
            "Output files successfully opened= %0d",
            files_output_opened
        );

        $display(
            "Files successfully compressed   = %0d",
            files_processed
        );

        $display(
            "Files skipped                   = %0d",
            files_skipped
        );

        $display("");

        $display(
            "Round-trip check PASSED         = %0d",
            files_passed
        );

        $display(
            "Round-trip check FAILED         = %0d",
            files_failed
        );

        $display("");

        $display(
            "Total original bytes            = %0d",
            total_original_bytes
        );

        $display(
            "Total compressed bytes          = %0d",
            total_compressed_bytes
        );

        $display("");

        $display(
            "AVERAGE compression ratio       = %f",
            average_ratio
        );

        $display(
            "OVERALL compression ratio       = %f",
            overall_ratio
        );

        if (total_original_bytes > 0) begin

            $display(
                "Total clock cycles              = %0.0f",
                total_cycles
            );

            $display(
                "Cycles per input byte           = %f",
                total_cycles / total_original_bytes
            );

            $display(
                "Throughput at 300 MHz           = %f MB/s",
                300.0 * total_original_bytes / total_cycles
            );

        end


        if (total_original_bytes > 0) begin

            $display(
                "Overall space reduction          = %f %%",
                100.0 *
                (
                    1.0 -
                    (
                        total_compressed_bytes * 1.0 /
                        total_original_bytes
                    )
                )
            );

        end


        $display("");

        $display(
            "Output directory:"
        );

        $display(
            "%s",
            DATA_DIR
        );

        $display("");


        // ====================================================================
        // OVERALL VERDICT
        // ====================================================================
        if ((files_processed > 0) &&
            (files_failed == 0) &&
            (files_skipped == 0)) begin

            $display("################################################################");
            $display("#   ALL %0d FILE(S) PASS: output decompresses to the original   ",
                     files_processed);
            $display("################################################################");

        end
        else begin

            $display("################################################################");
            $display("#   NOT ALL FILES PASSED: see FAIL / SKIPPED messages above     ");
            $display("################################################################");

        end

        $display("");

        $display("################################################################");
        $display("#                       SIMULATION DONE                        #");
        $display("################################################################");

        $display("");


        $finish;

    end


    // ========================================================================
    // WATCHDOG
    // ========================================================================

    time WATCHDOG_TIME;


    initial begin

        // 180 seconds instead of 120 because this is a full 18-file
        // Calgary batch simulation.

        WATCHDOG_TIME =
            64'd180000000000;


        #(WATCHDOG_TIME);


        $display("");
        $display("============================================================");
        $display("WATCHDOG TIMEOUT");
        $display("============================================================");

        $display(
            "Files attempted   = %0d",
            files_attempted
        );

        $display(
            "Files processed   = %0d",
            files_processed
        );

        $display(
            "Files skipped     = %0d",
            files_skipped
        );

        $display(
            "Files passed      = %0d",
            files_passed
        );

        $display(
            "Files failed      = %0d",
            files_failed
        );

        $display(
            "Original bytes    = %0d",
            total_original_bytes
        );

        $display(
            "Compressed bytes  = %0d",
            total_compressed_bytes
        );

        $display("============================================================");


        if (fd_in != 0)
            $fclose(fd_in);

        if (fd_out != 0)
            $fclose(fd_out);


        $finish;

    end

endmodule