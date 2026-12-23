# DATA COMPRESSOR (LZ4-style)

A streaming, LZ4-style lossless compressor written in synthesizable Verilog and packaged as a Vivado IP. It is designed for AMD/Xilinx FPGAs and was developed and checked with Vivado 2024.2 on the Alveo U50 device.

## Features

- Streaming valid/ready interface for input and output
- 64 KB independent blocks
- Hash-based match search with configurable table size and candidates
- Byte-identical output to the behavioural reference model at default settings
- Packaged as a Vivado IP with a customization GUI

## Repository contents

| Path | Description |
|---|---|
| `component.xml` | Vivado IP definition |
| `src/design_code.v` | Synthesizable compressor RTL |
| `xgui/` | Customization GUI for Vivado |
| `testbench.v` | Self-checking testbench for the Calgary corpus |
| `LICENSE` | MIT license |

## Parameters

| Parameter | Default | Range | Meaning |
|---|---|---|---|
| `HASH_BITS` | 8 | 1–16 | Hash rows = 2^HASH_BITS |
| `NUM_WAYS` | 64 | 1, 2, 4, 8, 16, 32, 64 | Match candidates kept per hash row |
| `FIFO_AW` | 6 | 1–16 | Output FIFO depth = 2^FIFO_AW bytes |

## Ports

| Port | Direction | Description |
|---|---|---|
| `clk` | in | Clock |
| `rst_n` | in | Synchronous reset, active low |
| `in_data[7:0]` | in | Input byte |
| `in_valid` | in | Input byte is valid |
| `in_ready` | out | Core accepts a byte |
| `in_eof` | in | Raise after the last byte, with `in_valid` low; hold until `done` |
| `out_data[7:0]` | out | Compressed output byte |
| `out_valid` | out | Output byte is valid |
| `out_ready` | in | Consumer accepts an output byte |
| `busy` | out | Compression in progress |
| `done` | out | File finished and all output taken |

## Results

Calgary corpus, default settings (HASH_BITS = 8, NUM_WAYS = 64):

- Overall compression ratio: **2.20**
- Average compression ratio: **2.44**
- Round-trip check in simulation: **18 / 18 PASS**

Timing and utilization are from an out-of-context run on `xcu50-fsvh2104-2-e` at 300 MHz: [fill in after the final run].

## Known limitations

- The output does **not** yet follow all LZ4 end-of-block rules. Standard LZ4 decompressors, such as the `lz4` library, may reject it. Use a decoder that matches this format.
- Throughput is well below published FPGA designs (about 48 cycles per input byte at default settings).
- Not yet verified on a physical board.

## Using the IP

1. Download or clone this repository.
2. In Vivado, go to **Settings > IP > Repository**, click **+**, and select the folder containing `component.xml`.
3. In the IP Catalog, search for **DATA COMPRESSOR** and add it to a block design.
4. Connect the ports as described above. Drive `in_eof` from your own logic.

## Running the testbench

1. Put the Calgary corpus hex files in a folder of your choice.
2. In `testbench.v`, set `DATA_DIR` to that folder.
3. Run the testbench in Vivado simulation, or with Icarus Verilog.
4. Expect `ROUND-TRIP CHECK : PASS` for all 18 files.

## License

MIT. See `LICENSE`.

## Author

Chanikya Sai
Linkedin- https://www.linkedin.com/in/chanikya-sai-1a663a275
Gmail- chanikyasai07@gmail.com
