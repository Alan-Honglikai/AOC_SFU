# SFU Microarchitecture and File Overview

This document provides a detailed overview of all the SystemVerilog design files located in [src/](file:///home/alan/Desktop/AOC_SFU/src) and includes a block diagram detailing how these modules are integrated and wired together.

---

## 1. File Functions inside `src/`

| Filename | Purpose / Description |
| :--- | :--- |
| [sfu_pkg.sv](file:///home/alan/Desktop/AOC_SFU/src/sfu_pkg.sv) | **Package Definitions**: Configures standard design constants like `DATA_WIDTH` (16) and `FRAC_WIDTH` (8) for Q8.8 fixed-point arithmetic. Houses piecewise LUT constants (boundaries, slopes, intercepts) and helper functions like `fp_mul`. |
| [sfu_top.sv](file:///home/alan/Desktop/AOC_SFU/src/sfu_top.sv) | **Top Integrator**: Integrates GELU, Softmax, and LayerNorm engines. Handles clock-domain crossing (CDC) via asynchronous FIFOs, manages top-level AXI-Stream ports, and implements the arbiter that multiplexes access to the shared PLF Unit 4. |
| [fifo_async.sv](file:///home/alan/Desktop/AOC_SFU/src/fifo_async.sv) | **Asynchronous FIFO**: A dual-clock async FIFO parameterized for Gray-coded pointer synchronization. Used at top-level inputs to translate incoming data from `clk_ext` to internal `clk`. |
| [skid_buffer.sv](file:///home/alan/Desktop/AOC_SFU/src/skid_buffer.sv) | **AXI-Stream Skid Buffer**: Prevents timing path issues and structural hazards by buffering data inputs/outputs while managing AXI-Stream handshake (`tready`/`tvalid`). |
| [sram_dual_port.sv](file:///home/alan/Desktop/AOC_SFU/src/sram_dual_port.sv) | **Synchronous Dual-Port SRAM**: Inferred block RAM (BRAM) model used for internal ping-pong buffers inside Softmax and LayerNorm to store vector slices during multi-beat computations. |
| [gelu_sfu.sv](file:///home/alan/Desktop/AOC_SFU/src/gelu_sfu.sv) | **GELU SFU Core**: Pipelined execution module for the Element-wise GELU function. Integrates input/output skid buffers and passes incoming data slices to `plf_unit_gelu` for computation. |
| [plf_unit_gelu.sv](file:///home/alan/Desktop/AOC_SFU/src/plf_unit_gelu.sv) | **GELU Linear Approximator**: Finds which interval an element falls in using a non-uniform boundary comparator tree, fetches coefficients, and runs $y = (x - b_i) \cdot k_i + r_i$ in a 2-cycle pipeline. |
| [softmax_sfu.sv](file:///home/alan/Desktop/AOC_SFU/src/softmax_sfu.sv) | **Softmax SFU Core**: Implements the Base-2 online Softmax algorithm. Performs dynamic ceiling-based max tracking, LPW fractional power-of-2 exponentiation, dynamic denominator right-shifting, and vector multiplication with the computed reciprocal. |
| [layernorm_sfu.sv](file:///home/alan/Desktop/AOC_SFU/src/layernorm_sfu.sv) | **LayerNorm SFU Core**: A hybrid pipeline implementing mean/variance tracking (Stage 1) and scaling/shifting affine updates (Stage 2). Uses wide 48-bit accumulators to prevent squared value overflow. |
| [plf_unit_shared.sv](file:///home/alan/Desktop/AOC_SFU/src/plf_unit_shared.sv) | **Shared Reciprocal Core**: A dual-mode PLF unit. Performs segment-based division approximation ($1/x$) for Softmax, or segment-based square root reciprocal approximation ($1/\sqrt{x}$) for LayerNorm, based on control configuration. |

---

## 2. Microarchitectural Block Diagram

The diagram below maps the hardware integration, data path, and arbitration inside `sfu_top`.

```mermaid
graph TD
    %% Styling
    classDef ports fill:#3a3f58,stroke:#9fb4c7,stroke-width:1px,color:#fff;
    classDef fifos fill:#4f5d75,stroke:#ef8354,stroke-width:1px,color:#fff;
    classDef cores fill:#2d3142,stroke:#bfc0c0,stroke-width:1px,color:#fff;
    classDef shared fill:#ef8354,stroke:#bfc0c0,stroke-width:1px,color:#000;

    subgraph Inputs ["External Input Ports (clk_ext Domain)"]
        G_in["GELU Input<br/>tdata[63:0], tvalid, tready, tlast"]:::ports
        S_in["Softmax Input<br/>tdata[63:0], tvalid, tready, tlast"]:::ports
        L_in["LayerNorm Input<br/>tdata[63:0], tvalid, tready, tlast"]:::ports
        Gamma_Beta["LayerNorm Params<br/>ln_gamma, ln_beta"]:::ports
    end

    subgraph FIFOs ["Clock-Domain Crossing (CDC) / Input FIFOs"]
        G_fifo["GELU Async FIFO<br/>(fifo_async)"]:::fifos
        S_fifo["Softmax Async FIFO<br/>(fifo_async)"]:::fifos
        L_fifo["LayerNorm Async FIFO<br/>(fifo_async)"]:::fifos
    end

    subgraph CoreSFU ["SFU Engine Cores (clk Domain)"]
        subgraph GELU_Module ["GELU SFU Core"]
            G_core["gelu_sfu Core"]:::cores
            G_plf["GELU PLF Unit<br/>(plf_unit_gelu)"]:::cores
            G_core --- G_plf
        end

        subgraph Softmax_Module ["Softmax SFU Core"]
            S_core["softmax_sfu Core"]:::cores
            S_pp["Softmax Ping-Pong RAM<br/>(sram_dual_port x2)"]:::cores
            S_core --- S_pp
        end

        subgraph LayerNorm_Module ["LayerNorm SFU Core"]
            L_core["layernorm_sfu Core"]:::cores
            L_pp["LayerNorm Ping-Pong RAM<br/>(sram_dual_port x2)"]:::cores
            L_core --- L_pp
        end
    end

    subgraph SharedResource ["Shared Computational Unit"]
        Arbiter{"PLF4 Arbiter FSM<br/>(Priority: LN > SM)"}:::shared
        SharedPLF["Shared PLF Unit 4<br/>(plf_unit_shared)<br/>Mode 0: 1/x (SM)<br/>Mode 1: 1/sqrt(x) (LN)"]:::shared
        Arbiter --> SharedPLF
    end

    subgraph Outputs ["External Output Ports (clk Domain)"]
        G_out["GELU Output<br/>tdata, tvalid, tready, tlast"]:::ports
        S_out["Softmax Output<br/>tdata, tvalid, tready, tlast"]:::ports
        L_out["LayerNorm Output<br/>tdata, tvalid, tready, tlast"]:::ports
    end

    %% Wiring Connections
    G_in --> G_fifo --> G_core --> G_out
    S_in --> S_fifo --> S_core --> S_out
    L_in --> L_fifo --> L_core --> L_out
    Gamma_Beta --> L_core

    %% Sharing Handshake Wiring
    S_core == "plf4_req_valid<br/>plf4_req_x" ==> Arbiter
    L_core == "plf4_req_valid<br/>plf4_req_x" ==> Arbiter
    Arbiter == "plf4_grant" ==> S_core
    Arbiter == "plf4_grant" ==> L_core

    SharedPLF == "plf4_out_valid<br/>plf4_out_y" ==> S_core
    SharedPLF == "plf4_out_valid<br/>plf4_out_y" ==> L_core
```

---

## 3. Top-Level Integration & Interconnect Protocol

1. **Async FIFOs (`clk_ext` to `clk`)**: Incoming streams operate in a fast external system clock domain (`clk_ext`). The async FIFOs cross the clock domain, providing temporary storage and outputting to the internal processing cores in the slower operational clock domain (`clk`).
2. **Backpressure Propagation**: Structural hazards (such as PLF Unit 4 contention or stalling of output streams) are pushed back dynamically via `tready` through the input FIFOs to upstream modules.
3. **Shared PLF Unit 4 FSM Arbiter**:
   * If a request is received from both LayerNorm and Softmax, priority is given to LayerNorm to minimize pipeline bubbles.
   * On granting access (`plf4_grant` asserted), the arbiter routes the inputs to `plf_unit_shared` and configures the operation mode: **Mode 1** (1/sqrt) for LayerNorm, and **Mode 0** (1/x) for Softmax.
   * Once computation completes, the output handshakes return the response (`plf4_out_y`) directly back to the active SFU engine to resume its pipeline.
