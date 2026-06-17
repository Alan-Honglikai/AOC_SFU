# TODO: Special Function Units (SFUs) Hardware Implementation Plan

This document outlines the detailed roadmap for implementing the three Special Function Units (SFUs): **GELU**, **Softmax**, and **LayerNorm**, based on the [SFU_Hardware_Guide.md](file:///home/alan/Desktop/aoc/SFU_Hardware_Guide.md).

---

## Phase 1: Test Data & Reference Models (Python)
- [x] **1.1 Define Fixed-Point Specifications**
  - Standardize on **16-bit signed fixed-point** representation (`Q8.8` or `Q6.10` depending on dynamic range requirements, with custom parameterization in SV).
  - Write python helper functions for float-to-fixed and fixed-to-float conversion.
- [x] **1.2 Develop Python Reference Models**
  - **GELU (NPLA)**: Implement the Piecewise Linear Function (PLF) approximation reference using non-uniform intervals.
  - **Softmax (Softermax)**: Implement the online base-2 max/sum tracking, LPW Pow2 fractional approximation, and division.
  - **LayerNorm (Two-Stage)**: Implement mean, variance, and reciprocal square root (RSQRT) approximations.
- [x] **1.3 Generate Test Vectors**
  - Generate input vectors representing normal distribution, extreme positive/negative values, and edge cases.
  - Compute golden output vectors for GELU, Softmax, and LayerNorm.
  - Save vectors in hex formats compatible with SystemVerilog `$readmemh` (e.g., `gelu_in.hex`, `gelu_out.hex`, etc.) in the `sim/` directory.

---

## Phase 2: Hardware Interface & Port Definitions
- [x] **2.1 Parameter definitions**
  - Define `DATA_WIDTH` (default 16) and `FRAC_WIDTH` (default 8) in a global configuration file or package.
- [x] **2.2 Design AXI-Stream Skid Buffer / FIFO**
  - Implement a helper module `skid_buffer` supporting AXI-Stream handshake (`tvalid`, `tready`, `tdata`, `tlast`).
- [x] **2.3 Initialize SFU Module Port Lists**
  - Initialize the three top-level SFU RTL files in `src/`:
    - `gelu_sfu.sv`
    - `softmax_sfu.sv`
    - `layernorm_sfu.sv`
  - Define ports for global clock/reset, AXI-Stream interfaces, configuration inputs (boundaries/LUT values), and control signals.

---

## Phase 3: Testbenches Development (SystemVerilog)
- [x] **3.1 Write Unit Testbenches**
  - Create `tb_sfu_top.sv` in `sim/` with conditional compilation macros (`TEST_GELU`, `TEST_SFM`, `TEST_LN`) matching user instructions.
  - Implement file reading capability using `$readmemh`.
  - Add logic to verify outputs against golden reference data, reporting error rates and differences.
- [x] **3.2 Write Flow & Handshake Testbenches**
  - Test backpressure/stall scenarios and verify that AXI-stream handshake logic behaves correctly.
  - Supports waveform dumping via `DUMP=1` or `DUMP=2` (with MDA dumping).

---

## Phase 4: RTL Design & Implementation
- [x] **4.1 GELU Module (`gelu_sfu.sv`)**
  - Implement the **Stage 1 (Interval Search & LUT Fetching)**: Comparator tree to locate interval index $i$, lookup tables for boundary $b_i$, slope $k_i$, and intercept $r_i$.
  - Implement the **Stage 2 (MAC Pipeline)**: Execute $y(x) = (x - b_i) \times k_i + r_i$.
- [x] **4.2 Softmax Module (`softmax_sfu.sv`)**
  - Implement the **Unnormed Softmax Unit**:
    - `IntMax` tracking with Ceiling to enforce integer differences $\Delta = m_{old} - m_{new}$.
    - LPW Pow2 unit: separate integer/fractional parts, scale fractional part by 4, fetch linear interpolators from LUT, perform linear approximation and dynamic right-shift.
  - Implement the **Normalization Unit**:
    - Integrate **PLF Unit 4** to approximate $1/x$.
    - Perform vector division (vector-scalar multiplication) using buffered values and reciprocal outputs.
- [x] **4.3 LayerNorm Module (`layernorm_sfu.sv`)**
  - Implement **Stage 1 FSM (Parallel statistics)**:
    - Parallel adder trees for $\sum x_i$ and $\sum x_i^2$.
    - Calculate mean $\mu$ and variance $\sigma^2$.
  - Implement **Stage 2 FSM (Standardization & Affine Transform)**:
    - Reuse **PLF Unit 4** (shared with Softmax) to compute square root reciprocal $1/\sqrt{\sigma^2 + \epsilon}$.
    - Affine transform: $(x_i - \mu) \times \text{RSQRT} \times \gamma + \beta$.
- [x] **4.4 Top-Level Integrator & Resource Sharing**
  - Create a top-level wrapper or coordinate the sharing of PLF Unit 4 between Softmax and LayerNorm.
  - Enable parallel execution of LayerNorm Stage 2 and GELU.
