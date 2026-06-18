# Special Function Units (SFUs) Hardware Accelerator

This repository contains a high-throughput, hardware-friendly, and fully synthesizable SystemVerilog implementation of three Deep Learning Special Function Units (SFUs): **GELU**, **Softmax**, and **LayerNorm**.

The design avoids complex transcendental function hardware (like exponential or error functions) by leveraging **Non-uniform Piecewise Linear Approximation (NPLA)** and **Online Re-normalization**.

---

## 1. Microarchitecture & Dataflow Overview

Below is the system architecture showing how the three SFUs interface with external data streams and reuse the **PLF Unit 4** resource.

```mermaid
graph TD
    %% Input Streams
    s_gelu[GELU Input Stream] --> |4 lanes| sb_gelu[Skid Buffer]
    s_sm[Softmax Input Stream] --> |4 lanes| sb_sm[Skid Buffer]
    s_ln[LayerNorm Input Stream] --> |4 lanes| sb_ln[Skid Buffer]

    %% GELU Block
    sb_gelu --> |64-bit| gelu_sfu[GELU SFU]
    subgraph GELU_SFU [GELU Processing]
        gelu_sfu --> |PLF 0-3| plf_g0[PLF Unit 0]
        gelu_sfu --> |PLF 0-3| plf_g1[PLF Unit 1]
        gelu_sfu --> |PLF 0-3| plf_g2[PLF Unit 2]
        gelu_sfu --> |PLF 0-3| plf_g3[PLF Unit 3]
    end
    plf_g0 & plf_g1 & plf_g2 & plf_g3 --> |GELU MACs| out_gelu[GELU Output]

    %% Softmax Block
    sb_sm --> |64-bit| sm_sfu[Softmax SFU]
    subgraph Softmax_SFU [Softmax Processing]
        sm_sfu --> |Online Max/Sum| sm_pp[Ping-Pong Buffers]
        sm_sfu --> |LPW Pow2| sm_exp[2^x Approximator]
    end

    %% LayerNorm Block
    sb_ln --> |64-bit| ln_sfu[LayerNorm SFU]
    subgraph LayerNorm_SFU [LayerNorm Processing]
        ln_sfu --> |Parallel Adder Trees| ln_pp[Ping-Pong Buffers]
        ln_sfu --> |Sum & Sq_Sum| ln_stat[Mean & Var Calc]
    end

    %% Shared PLF Unit 4
    sm_sfu --> |1/x Request| arb[PLF 4 Arbiter]
    ln_sfu --> |1/sqrt x Request| arb
    arb --> |Mode Select| plf4[Shared PLF Unit 4]
    plf4 --> |2-cycle pipeline| demux[Response Demux]
    demux --> |1/x Response| sm_sfu
    demux --> |1/sqrt x Response| ln_sfu

    %% Output Stages
    sm_sfu --> |Vector Multiplier| out_sm[Softmax Output]
    ln_sfu --> |Affine MAC| out_ln[LayerNorm Output]
```

### Format Migration: From Q8.8 to Q5.11

To meet the high precision requirements of deep learning models (like Transformers), the system representation was migrated from Q8.8 to **Q5.11 fixed-point format**. 

* **Why Q5.11?** Deep learning activation statistics and softmax probabilities demand fine resolution in the fractional parts. While Q8.8 provides a step size of $0.0039$ (which causes high quantization errors), Q5.11 increases the fractional bits to 11, reducing the step size to $0.000488$ (an **8x precision improvement**). The 5-bit integer part covers a range of $[-16.0, 15.9995]$. Any values exceeding this boundary are safely clamped in the hardware's input interface.
* **Global Parameters**: Standardized under `FRAC_WIDTH = 11` in [sfu_pkg.sv](file:///home/alan/Desktop/AOC_SFU/src/sfu_pkg.sv). All Piecewise Linear Function (PLF) lookup table coefficients, boundaries, and slopes are scaled left by 3 bits ($2^3 = 8$) to adapt to the Q5.11 representation.

### GELU (NPLA)
* **Datapath**: Operates as a pure element-wise 2-stage pipeline.
* **Stage 1**: Computes non-uniform interval index $i$ in parallel via a comparator tree. Fetches boundaries, slopes ($k_i$), and intercepts ($r_i$) from a LUT.
* **Stage 2**: Evaluates $y(x) = (x - b_i) \times k_i + r_i$ using a single-cycle multiplier-accumulator (MAC).
* **Parallelism**: Instantiates 4 independent PLF Units ([plf_unit_gelu.sv](file:///home/alan/Desktop/AOC_SFU/src/plf_unit_gelu.sv)) to process 4 lanes of Q5.11 data per cycle.

### Softmax (Softermax Base-2)
* **Algorithm**: Implements online max/sum tracking to avoid fixed-point exponentiation overflow. Forces integer ceilings on the running maximum ($m$) to restrict differences $\Delta = m_{old} - m_{new}$ to integer values.
* **Exponentiation**: Splits $x_i - m$ into an integer $I \le 0$ and fractional part $F \in [0, 1)$ of 11 bits. Calculates $2^F$ using a 4-segment linear approximation and shifts the result arithmetically right by $-I$ bits.
* **Dynamic Renormalization**: If the incoming slice introduces a larger maximum ($m_{new} > m_{old}$), all previously buffered exponents and the running sum register are right-shifted by the integer difference ($m_{new} - m_{old}$) in a single cycle.
* **Reciprocal & Scaling**: When a vector completes, its denominator sum is sent to the shared **PLF Unit 4** to approximate $1/x$. Buffered exponents are then multiplied by the reciprocal.

### LayerNorm (Two-Stage)
* **Algorithm**: Computes mean $\mu$ and variance $\sigma^2$ using two parallel adder trees (one for $\sum x_i$ and one for $\sum x_i^2$). This eliminates the loop-carried dependencies found in iterative statistical algorithms (like Welford's algorithm).
* **Standardization**: Sends the variance $\sigma^2 + \epsilon$ to the shared **PLF Unit 4** (configured in RSQRT mode) to approximate the reciprocal square root $1/\sqrt{\sigma^2 + \epsilon}$.
* **Affine Transform**: Reads original data from the local buffer and evaluates $y_i = (x_i - \mu) \times \text{RSQRT} \times \gamma_i + \beta_i$, with dynamic inputs for $\gamma$ and $\beta$.

### Shared Hardware (PLF Unit 4)
* **PLF Unit 4** ([plf_unit_shared.sv](file:///home/alan/Desktop/AOC_SFU/src/plf_unit_shared.sv)) is shared between Softmax and LayerNorm. 
* **Arbiter**: The top-level wrapper ([sfu_top.sv](file:///home/alan/Desktop/AOC_SFU/src/sfu_top.sv)) arbitrates requests and routes the 2-cycle pipelined response back to the requesting module by tracking the command request mode in a matching 2-stage pipeline register.

---

## 2. Usage Guide

### Prerequisites
* **Synopsys VCS**: For compiling and running SystemVerilog simulations.
* **Verdi / nWave**: For viewing `.fsdb` waveforms.

### 2.1 Test Data Flow
The simulation uses the original Q8.8 datasets generated from transformer executions located in the `hex/` directory:
* `gelu_input.hex` & `gelu_output.hex`
* `softmax_input.hex` & `softmax_output.hex`
* `layernorm_input.hex` & `layernorm_output.hex`
* `LN_gamma_q511.hex` & `LN_beta_q511.hex`

In the SystemVerilog testbench ([tb_sfu_top.sv](file:///home/alan/Desktop/AOC_SFU/sim/tb_sfu_top.sv)), a `q8_to_q11` conversion function automatically scales and clamps these Q8.8 file inputs dynamically before streaming them to the Q5.11 DUT.

Because the reference files contain outputs computed using floating-point math, comparing them directly against PLF-based hardware (which uses linear interpolation and clamped ranges) causes minor mathematical differences. To resolve this:
* The testbench computes expected reference outputs dynamically using **bit-accurate SystemVerilog reference models** that mimic the PLF and FSM logic.
* **Errors are counted strictly** when the DUT outputs deviate from the bit-accurate reference model (tolerances of 2–4 LSB).
* Mismatches against the floating-point file outputs are printed **informationally** for precision tracking.

### 2.2 Simulation Commands (VCS)
To compile and simulate the SystemVerilog design, use the provided [Makefile](file:///home/alan/Desktop/AOC_SFU/Makefile):

* **Run all tests sequentially (Recommended)**:
  ```bash
  make vcs_all
  ```
  *This compiles and runs GELU, Softmax, and LayerNorm simulation checks sequentially.*

* **Run only GELU**:
  ```bash
  make vcs GELU=1
  ```

* **Run only Softmax**:
  ```bash
  make vcs SFM=1
  ```

* **Run only LayerNorm**:
  ```bash
  make vcs LN=1
  ```

* **Simulate with Waveform Dumping**:
  * For standard waveform dump:
    ```bash
    make vcs DUMP=1
    ```
  * For full waveform dump (including multidimensional array variables in buffers):
    ```bash
    make vcs DUMP=2
    ```

* **Open Waveform GUI (Verdi)**:
  ```bash
  make wave
  ```

* **Clean Build Directories**:
  ```bash
  make clean
  ```

---

## 3. Project File Directory Structure

* [Makefile](file:///home/alan/Desktop/AOC_SFU/Makefile): VCS simulation build script.
* [TODO.md](file:///home/alan/Desktop/AOC_SFU/TODO.md): Project checklist and task tracker.
* `python/`
  * [generate_test_data.py](file:///home/alan/Desktop/AOC_SFU/python/generate_test_data.py): Generates golden reference datasets (configured for Q5.11).
* `src/`
  * [sfu_pkg.sv](file:///home/alan/Desktop/AOC_SFU/src/sfu_pkg.sv): Contains global types, LUT arrays, and fixed-point math routines.
  * [skid_buffer.sv](file:///home/alan/Desktop/AOC_SFU/src/skid_buffer.sv): Pipelined skid register slice for timing isolation.
  * [plf_unit_gelu.sv](file:///home/alan/Desktop/AOC_SFU/src/plf_unit_gelu.sv): Single NPLA evaluation block for GELU.
  * [plf_unit_shared.sv](file:///home/alan/Desktop/AOC_SFU/src/plf_unit_shared.sv): Shared PLF Unit 4 evaluating $1/x$ or $1/\sqrt{x}$.
  * [gelu_sfu.sv](file:///home/alan/Desktop/AOC_SFU/src/gelu_sfu.sv): Pipelined GELU wrapper with 4 parallel lanes.
  * [softmax_sfu.sv](file:///home/alan/Desktop/AOC_SFU/src/softmax_sfu.sv): Online Softmax FSM & exponential data path.
  * [layernorm_sfu.sv](file:///home/alan/Desktop/AOC_SFU/src/layernorm_sfu.sv): LayerNorm FSM, parallel adder trees, and affine MACs.
  * [sfu_top.sv](file:///home/alan/Desktop/AOC_SFU/src/sfu_top.sv): Top-level module coordinating shared PLF arbitration.
* `sim/`
  * [tb_sfu_top.sv](file:///home/alan/Desktop/AOC_SFU/sim/tb_sfu_top.sv): Testbench supporting conditional compilation macro sweeps and format scaling.
