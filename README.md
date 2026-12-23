# DATA COMPRESSOR (LZ4-style)

A streaming, LZ4-style lossless compressor written in synthesizable Verilog and packaged as a Vivado IP. It targets AMD/Xilinx FPGAs and was developed and checked with Vivado 2024.2 on the Alveo U50 (`xcu50-fsvh2104-2-e`).

## Features

- Streaming valid/ready interface for input and output
- 64 KB independent blocks
- Hash-based match search with configurable table size and candidates
- Output matches the behavioural reference model (design_11) at default settings
- Packaged as a Vivado IP with a customization GUI

## Module and IP names

| Name | Where it is used | Value |
|---|---|---|
| IP / Component Name | Vivado Customize IP field, instance name | `data_compressor` |
| Top module of the IP | `sim/` and `synth/` wrapper files | `data_compressor` |
| RTL module | `src/design_code.v` | `lz4_comp` (inside the wrapper) |
| Testbench module | `src/testbench.v` | `testbench_lz4_comp` |

Always use `data_compressor` as the component name. If Vivado shows `data_compressor_0`, see Troubleshooting below.

## Repository layout

The folder you add to Vivado must contain these four files in exactly this layout:

```
data-compressor-LZ4/
├── component.xml              IP definition (top level)
├── src/
│   ├── design_code.v          Compressor RTL (module lz4_comp)
│   └── testbench.v            Self-checking testbench (module testbench_lz4_comp)
├── xgui/
│   └── data_compressor_v1_0.tcl   Customization GUI
├── README.md
└── LICENSE
```

| Path | Description |
|---|---|
| `component.xml` | Vivado IP definition. Must be at the top level. |
| `src/design_code.v` | Synthesizable compressor RTL |
| `src/testbench.v` | Self-checking testbench for the Calgary corpus |
| `xgui/data_compressor_v1_0.tcl` | Customization GUI. Without it the Component Name field does not appear. |
| `LICENSE` | MIT license |

## Parameters

| Parameter | Default | Allowed values | Meaning |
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
- Full 18-file round-trip run in simulation: [pending]

Timing and utilization (out-of-context, `xcu50-fsvh2104-2-e`, 300 MHz): [fill in after the final run]

## Known limitations

- The output does **not** yet follow all LZ4 end-of-block rules. Standard LZ4 decoders, such as the `lz4` library, may reject it. Use a decoder that matches this format.
- Throughput is about 48 cycles per input byte at default settings.
- Not yet verified on a physical board.

## Using the IP in Vivado

1. Clone or download this repository. Keep the folder layout above.
2. In Vivado, go to **Settings > IP > Repository**, click **+**, and select the top-level folder that contains `component.xml`. Do not select `src/` or `xgui/`.
3. Click **Apply**, then **OK**.
4. In the IP Catalog, search for **DATA COMPRESSOR** and double-click it.
5. Check that the **Component Name** field shows `data_compressor`. Click **OK**.
6. Connect the ports as described above. Drive `in_eof` from your own logic.

## Running the testbench

1. Put the Calgary corpus hex files in a folder, for example `calgary_hex_files`.
2. Open `src/testbench.v` and set `DATA_DIR` to that folder. Use forward slashes, for example `"C:/work/calgary_hex_files"`, or a relative name if the simulation runs from the folder that contains it.
3. Set `testbench_lz4_comp` as the simulation top module and run the simulation in Vivado, or with Icarus Verilog.
4. Expect `ROUND-TRIP CHECK : PASS` for each file.

## Troubleshooting

| Problem | Cause | Fix |
|---|---|---|
| The IP appears as `data_compressor_0` | The Component Name field is hidden, or an older copy of the IP is still in a repository | Make sure `xgui/data_compressor_v1_0.tcl` exists and the Component Name parameter is in `component.xml`. Remove any old repository path, then run **Tools > Refresh** or `update_ip_catalog -rebuild`. |
| The Component Name field is missing | The `xgui/` folder is missing or in the wrong place | Place the file at `xgui/data_compressor_v1_0.tcl` in the same folder as `component.xml`. |
| `design_code.v` does not exist during generation | The file is not in `src/` | Place it at `src/design_code.v`. |
| `Module <data_compressor> not found` in simulation | The instance name does not match the IP | Use `data_compressor` as the component name and instance name, then run **Reset Output Products** and **Generate Output Products**. |
| `Module <lz4_comp> not found` in synthesis | `design_code.v` was packaged with the `isIncludeFile` flag set | Open **Edit in IP Packager**, untick **Is Include** on `design_code.v`, and re-package. |
| `boost::filesystem::remove ... simulate.log` is locked | Vivado still holds the simulation folder | Close Vivado, delete the `sim_1\behav\xsim` folder, and run the simulation again. |
| Vivado warns that the project path is over 80 characters | The project folder path is too long | Move the project to a short path such as `C:\ip_test`. |

## License

MIT. See `LICENSE`.

## Author

Chanikya Sai
LinkedIn: https://www.linkedin.com/in/chanikya-sai-1a663a275
Email: chanikyasai07@gmail.com
