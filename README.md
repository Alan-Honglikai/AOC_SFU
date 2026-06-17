# Special Function Units (SFUs) Hardware Accelerator

This repository contains a high-throughput, hardware-friendly, and fully synthesizable SystemVerilog implementation of three Deep Learning Special Function Units (SFUs): **GELU**, **Softmax**, and **LayerNorm**.

The design avoids complex transcendental function hardware (like exponential or error functions) by leveraging **Non-uniform Piecewise Linear Approximation (NPLA)** and **Online Re-normalization**.

---

## 1. Microarchitecture & Dataflow Overview

Below is the system architecture showing how the three SFUs interface with the external data streams and reuse the **PLF Unit 4** resource.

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

### GELU (NPLA)
* **Datapath**: Operates as a pure element-wise 2-stage pipeline.
* **Stage 1**: Computes non-uniform interval index $i$ in parallel via a comparator tree. Fetches boundaries, slopes ($k_i$), and intercepts ($r_i$) from a LUT.
* **Stage 2**: Evaluates $y(x) = (x - b_i) \times k_i + r_i$ using a single-cycle multiplier-accumulator (MAC).
* **Parallelism**: Instantiates 4 independent PLF Units ([plf_unit_gelu.sv](file:///home/alan/Desktop/aoc/src/plf_unit_gelu.sv)) to process 4 lanes of Q8.8 data per cycle.

### Softmax (Softermax Base-2)
* **Algorithm**: Implements online max/sum tracking to avoid floating-point overflow. Forces integer ceilings on the running maximum ($m$) to restrict differences $\Delta = m_{old} - m_{new}$ to integer values.
* **Exponentiation**: Splits $x_i - m$ into an integer $I \le 0$ and fractional part $F \in [0, 1)$. Calculates $2^F$ using a 4-segment linear approximation and shifts the result arithmetically right by $-I$ bits.
* **Dynamic Renormalization**: If the incoming slice introduces a larger maximum ($m_{new} > m_{old}$), all previously buffered exponents and the running sum register are right-shifted by $m_{new} - m_{old}$ in a single cycle.
* **Reciprocal & Scaling**: When a vector completes, its denominator sum is sent to the shared **PLF Unit 4** to approximate $1/x$. Buffered exponents are then multiplied by the reciprocal.

### LayerNorm (Two-Stage)
* **Algorithm**: Computes mean $\mu$ and variance $\sigma^2$ using two parallel adder trees (one for $\sum x_i$ and one for $\sum x_i^2$). This eliminates the loop-carried dependencies found in iterative statistical algorithms (like Welford's algorithm).
* **Standardization**: Sends the variance $\sigma^2 + \epsilon$ to the shared **PLF Unit 4** (configured in RSQRT mode) to approximate the reciprocal square root $1/\sqrt{\sigma^2 + \epsilon}$.
* **Affine Transform**: Reads original data from the local buffer and evaluates $y_i = (x_i - \mu) \times \text{RSQRT} \times \gamma_i + \beta_i$.

### Shared Hardware (PLF Unit 4)
* **PLF Unit 4** ([plf_unit_shared.sv](file:///home/alan/Desktop/aoc/src/plf_unit_shared.sv)) is shared between Softmax and LayerNorm. 
* **Arbiter**: The top-level wrapper ([sfu_top.sv](file:///home/alan/Desktop/aoc/src/sfu_top.sv)) arbitrates requests and routes the 2-cycle pipelined response back to the requesting module by tracking the command request mode in a matching 2-stage pipeline register.

---

## 2. Usage Guide

### Prerequisites
* **Python 3**: To run reference models and generate test vectors.
* **Synopsys VCS**: For compiling and running SystemVerilog simulations (optional, if locally available).
* **Verdi / nWave**: For viewing `.fsdb` waveforms (optional).

### 2.1 Test Data Generation (Python)
Before running SystemVerilog simulations, generate the reference input/output hex files:
```bash
python3 python/generate_test_data.py
```
This generates the following files in the `sim/` folder:
* `gelu_in.hex` & `gelu_out.hex`
* `softmax_in.hex` & `softmax_out.hex`
* `layernorm_in.hex` & `layernorm_out.hex`

### 2.2 Simulation Commands (VCS)
To compile and simulate the SystemVerilog design, use the provided [Makefile](file:///home/alan/Desktop/aoc/Makefile):

* **Run all tests (Default)**:
  ```bash
  make vcs
  ```
  *This compiles and runs GELU, Softmax, and LayerNorm simulation checks simultaneously.*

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

* **Run all tests sequentially via target**:
  ```bash
  make vcs_all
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

* [Makefile](file:///home/alan/Desktop/aoc/Makefile): VCS simulation build script.
* [TODO.md](file:///home/alan/Desktop/aoc/TODO.md): Project checklist and task tracker.
* `python/`
  * [generate_test_data.py](file:///home/alan/Desktop/aoc/python/generate_test_data.py): Generates golden reference datasets.
* `src/`
  * [sfu_pkg.sv](file:///home/alan/Desktop/aoc/src/sfu_pkg.sv): Contains global types, LUT arrays, and fixed-point math routines.
  * [skid_buffer.sv](file:///home/alan/Desktop/aoc/src/skid_buffer.sv): Pipelined skid register slice for timing isolation.
  * [plf_unit_gelu.sv](file:///home/alan/Desktop/aoc/src/plf_unit_gelu.sv): Single NPLA evaluation block for GELU.
  * [plf_unit_shared.sv](file:///home/alan/Desktop/aoc/src/plf_unit_shared.sv): Shared PLF Unit 4 evaluating $1/x$ or $1/\sqrt{x}$.
  * [gelu_sfu.sv](file:///home/alan/Desktop/aoc/src/gelu_sfu.sv): Pipelined GELU wrapper with 4 parallel lanes.
  * [softmax_sfu.sv](file:///home/alan/Desktop/aoc/src/softmax_sfu.sv): Online Softmax FSM & exponential data path.
  * [layernorm_sfu.sv](file:///home/alan/Desktop/aoc/src/layernorm_sfu.sv): LayerNorm FSM, parallel adder trees, and affine MACs.
  * [sfu_top.sv](file:///home/alan/Desktop/aoc/src/sfu_top.sv): Top-level module coordinating shared PLF arbitration.
* `sim/`
  * [tb_sfu_top.sv](file:///home/alan/Desktop/aoc/sim/tb_sfu_top.sv): Testbench supporting conditional compilation macro sweeps.
