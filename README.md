# 3x3 Systolic Array GEMM on Zynq-7020 (Vitis HLS)

A small matrix-multiply accelerator I wrote in Vitis HLS while learning how systolic arrays map to FPGA hardware.
It multiplies two 3x3 fixed-point matrices (C = A x B) on a 3x3 grid of processing elements (PEs), and I took it
from C simulation all the way to a Vivado bitstream for the PYNQ-Z2 (xc7z020clg400-1).

Status: verified in C simulation and C/RTL co-simulation; bitstream generated with timing met at 100 MHz.
**It has not been run on the board yet.**

Tools: Vitis HLS 2025.2, Vivado 2025.2.

## How it works

- Operands are `ap_fixed<16,8>` and the accumulator is `ap_fixed<32,16>`.
- A and B come in on two AXI4-Stream ports (`in_A`, `in_B`, 9 beats each). C goes out on `out_C`
  (9 beats, TLAST on the last one). Start/done is over AXI-Lite (`s_axi_CTRL`).
- The array is output-stationary: each PE(i,j) keeps its own C(i,j). Values of A move right, values of B move down,
  and each PE does one multiply-accumulate per pair of inputs.
- Each PE is its own HLS `DATAFLOW` process. PEs are connected only by `hls::stream` FIFOs, so a PE works as soon as
  its two input values arrive. The multiply-accumulate in each PE maps to one DSP48E1, which gives 9 DSPs.

The top function runs in three steps: read A and B from the streams, run the array, then stream C out.

## Waveforms (from C/RTL co-simulation)

I dumped a VCD from the xsim co-simulation and plotted the handshake signals. All cycle numbers below come from
that simulation (10 ns clock).

![Whole transaction](docs/cosim_overview.png)

One multiply takes 50 cycles in co-simulation. The input streams are read first, the array computes from cycle 15
to 30, and C is streamed out in cycles 41-49 with TLAST on the final beat.

![Inside the array](docs/systolic_wavefront.png)

This is the systolic part. PE(i,j) does its first MAC at cycle 17 + i + j, so the computation sweeps across the
array diagonally (the grid on the right). The results follow the same diagonal: C(i,j) is written at cycle 26 + i + j.

The plot also shows the main limit of this version. The feeders write one value per cycle and take turns between the
three rows, so each PE gets new data only every 2-3 cycles instead of every cycle (PE(0,0) fires at cycles 17, 19
and 22). The array is correct but under-fed.

## Results

| Step | Result | Report |
|---|---|---|
| C simulation | TEST PASSED, RMS error 0% (A = B = [[1,2,3],[4,5,6],[7,8,9]], checked against a C++ reference) | [reports/csim_result.txt](reports/csim_result.txt) |
| HLS synthesis | Latency 46 cycles, estimated clock 7.299 ns (target 10 ns) | [reports/hls_csynth.rpt](reports/hls_csynth.rpt) |
| C/RTL co-simulation | Verilog: Pass, latency 50 cycles | [reports/hls_cosim.rpt](reports/hls_cosim.rpt) |
| Timing (routed) | WNS +1.667 ns, WHS +0.021 ns, clk_fpga_0 = 100 MHz, all constraints met | [reports/vivado_timing_summary_routed.rpt](reports/vivado_timing_summary_routed.rpt) |
| Utilization (placed, full system) | LUT 4,824 (9.07%), FF 7,056 (6.63%), DSP 9 (4.09%), BRAM 3 tiles (2.14%) | [reports/vivado_utilization_placed.rpt](reports/vivado_utilization_placed.rpt) |

The accelerator itself uses no BRAM. The 3 BRAM tiles belong to the two AXI DMAs.

## Vivado block design

![Block design](docs/block_design.png)

- The Zynq PS uses the PYNQ-Z2 board preset, with FCLK_CLK0 at 100 MHz and S_AXI_HP0 enabled.
- `axi_dma_0` (MM2S + S2MM, no scatter-gather) feeds `in_A` and receives `out_C`.
- `axi_dma_1` (MM2S only) feeds `in_B`. Two DMAs are needed because the HLS code reads A and B in the same loop.
- The PS reaches the accelerator and both DMAs over M_AXI_GP0, and the DMAs reach DDR over S_AXI_HP0.
- Addresses: accelerator 0x4000_0000, axi_dma_0 0x41E0_0000, axi_dma_1 0x41E1_0000.

## Files

```
og_systolic_gemm/
  og_systolic_gemm.cpp / .h    HLS design (top function: og_systolic_gemm)
  tb_og_systolic_gemm.cpp      C test bench
  hls_config.cfg               HLS settings (part, flow, IP packaging)
vivado/build_vivado.tcl        builds the block design, bitstream and reports
reports/                       the reports the numbers above come from
docs/                          waveform and block design images
```

## Building it

From the top of the repo:

```
cd og_systolic_gemm
vitis-run --mode hls --csim    --config hls_config.cfg --work_dir og_systolic_gemm_rebuild
v++ -c    --mode hls           --config hls_config.cfg --work_dir og_systolic_gemm_rebuild
vitis-run --mode hls --cosim   --config hls_config.cfg --work_dir og_systolic_gemm_rebuild
vitis-run --mode hls --package --config hls_config.cfg --work_dir og_systolic_gemm_rebuild
cd ..
vivado -mode batch -source vivado/build_vivado.tcl
```

The Vivado project is created in `vivado/build/`. The PYNQ-Z2 board files need to be installed in Vivado for the
board preset; otherwise the script falls back to the bare part.

## Next steps

- Feed all three rows of A and all three columns of B every cycle, so each PE does one MAC per cycle.
- Overlap reading, computing and writing instead of running them one after another.
- Run it on the PYNQ-Z2 and measure the real latency, including the DMA transfers.
