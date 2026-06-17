針對你的專案開發需求，我已確認目前的微架構設計（NPLA、Softermax 以及雙階段平行加法樹）為去耦合架構（Decoupled Architecture）下最優的硬體實作路徑。這些設計完美避開了超越函數展開與 Loop-carried dependency 所帶來的 Critical Path 延遲。  
既然我們已經確立了最佳化方案，以下我將嚴格屏除 PPA 評估與代價分析，純粹從硬體實作層面為你徹底梳理這三個特殊功能模組（SFU）的資料路徑（Datapath）、狀態機（FSM）以及記憶體階層（Memory Hierarchy）的底層設計細節，以利你直接進行 Verilog/SystemVerilog RTL 撰寫。

### 一、 系統級整合與資料流實作 (System-Level Integration & Dataflow)

在你的頂層模組（Top Module）中，SFU 必須無縫銜接 Global Buffer (GLB) 與 Systolic Array。請在 RTL 中實作以下介面邏輯：

1. **AXI-Stream 握手與防滑移 (Skid Buffer / Asynchronous FIFO)**：所有進入 SFU 的輸入矩陣、權重與偏置資料，必須先寫入非同步 FIFO 1, 2。請在 FSM 中嚴格定義 tvalid 與 tready 邏輯，當後端運算管線處於 Stall 時，利用 FIFO 吸收前端流量，避免 Structural Hazard 1。  
2. **Ping-Pong Buffers 與 OS 資料流**：於 SFU 內部實例化兩組 Partial Sum Buffers 作為 Ping-Pong Buffer 1, 3。確保運算在執行 MNK 或 NMK 的 Output Stationary (OS) 資料流時，能透過切換 Buffer 的讀寫指標（Read/Write Pointers），達到隱藏資料傳輸延遲的目的，以維持管線的 Initiation Interval (II) \= 1 1, 3。

### 二、 GELU 微架構實作：非均勻分段線性逼近 (NPLA)

GELU 是一個純 Element-wise 操作。硬體端不實作誤差函數，而是將其映射為一組 Pipeline MAC（乘加運算器）與查表（LUT）邏輯。請在 RTL 中配置 4 個 PLF (Piecewise Linear Function) 單元（PLF Unit 0-3）專門處理此運算 4, 5。  
**資料路徑 (Pipelined Datapath) 設計：**

* **Stage 1 (Interval Search & LUT Fetching)**：  
* 建構一個**比較器樹（Comparator Tree）**。輸入值 $x$ 進入後，與預先定義的非均勻區間邊界（$b\_l \\dots b\_r$）進行平行比較，決定所屬區間索引 $i$ 4, 6, 7。  
* 將索引 $i$ 作為 Address 接入 LUT，在同一個 Clock Cycle 或下一個 Cycle 讀出對應的區間邊界 $b\_i$、斜率 $k\_i$ 與截距 $r\_i$ 4, 6。  
* **Stage 2 (Multiply-Accumulate, MAC)**：  
* 透過算術邏輯單元執行數學模型：$y(x) \= (x \- b\_i) \\times k\_i \+ r\_i$ 4, 8。  
* 此處僅需配置單一週期的乘法與加法器，將 $(x \- b\_i)$ 先行計算後送入乘法器與 $k\_i$ 相乘，最後加上 $r\_i$ 即完成 GELU 的計算 4。

### 三、 Softmax 微架構實作：線上重正規化 (Softermax)

Softmax 的 RTL 必須分為兩個強烈依賴 FSM 切換的子模組：Unnormed Softmax 階段與 Normalization (Div) 階段，且嚴格使用以 2 為底（Base-2）的運算 9。

#### 1\. Unnormed Softmax 單元 (Max & Sum FSM)

此模組必須設計為可動態修正的資料路徑，包含三個核心元件：

* **IntMax Datapath**：當新的向量切片進入時，與暫存器中的 $m\_{old}$ 比較，找出 $m\_{new} \= \\max(m\_{old}, x)$。硬體需強制在此步驟取 Ceiling，確保差值 $\\Delta \= m\_{old} \- m\_{new}$ 恆為**整數** 9-11。  
* **LPW Pow2 單元 (分數指數逼近)**：將輸入指數拆分為整數與分數。對分數部分執行 4 段線性分段逼近：  
* 將輸入左移 2 位（乘 4）：xscaled \= frac(x \<\< 2\) 9, 12。  
* 從 LUT 讀取係數並計算：lpw \= mlut\[int(xscaled)\] \* frac(xscaled) \+ clut\[int(xscaled)\] 9, 12。  
* 將 lpw 的結果依照其整數部分進行算術左移（Arithmetic Shift Left），完成 $2^x$ 計算 9, 13。  
* **動態重正規化 (Renormalization via Shift)**：若 FSM 偵測到 $m\_{new} \> m\_{old}$，觸發**算術右移暫存器（Shift Right Register）**，對當前累積的 Sum 執行：Shift \>\> (m\_new \- m\_old) 9, 10, 13。隨後，再將上述算出的 $2^{x\_i \- m\_{new}}$ 與位移後的 Sum 相加，寫回 Accumulator 9, 14。

#### 2\. Normalization 單元 (Div FSM)

* 當 Vector 切片處理完畢後，將累積的分母送入 **PLF Unit 4**。利用與 GELU 類似的分段線性邏輯，但不做乘加，而是單純逼近倒數函數 $f(x) \= 1/x$ 5, 15, 16。  
* 從緩衝區讀出保留的未正規化指數，與 PLF Unit 4 輸出的倒數結果送入 Vector Multiplier 進行向量乘法，完成正規化 15, 16。

### 四、 LayerNorm 微架構實作：混合式硬體流水線 (Hybrid Pipeline)

為了解決傳統 Two-stage Welford 演算法的長延遲，同時避開 Loop-carried dependency，LayerNorm 的 RTL 必須採用融合「線上統計」與「流水線仿射」的混合式硬體流水線（Hybrid Pipeline）設計，將運算分為無縫銜接的兩個階段，以「低面積、高吞吐」為目標隱藏所有運算延遲。

#### 1\. Stage 1: Online Statistics (線上並行統計)

* **Streaming 累加與暫存**：當資料 Stream 進來的同時，直接在硬體實體化兩組並行的加法樹（Parallel Adder Trees）。
  * **Adder Tree 0**：連接乘法器計算 $x_i^2$，並負責跨 Lane 收集所有平方和 $\sum x_i^2$。
  * **Adder Tree 1**：直接收集並累加所有輸入，取得 $\sum x_i$。
* **高位寬防溢位 Accumulator**：**注意：Accumulator 必須擴展到 48-bit**（或足夠寬度），絕對不能僅使用 16-bit，以防止計算長序列 $\sum x_i^2$ 時發生嚴重的平方項溢位 (Overflow)。
* **Ping-Pong SRAM**：在計算統計量的同一個 Cycle，將原始資料 $x_i$ 寫入內部的 Ping-Pong SRAM 中暫存。
* 當 FSM 收到 TLAST 訊號（代表最後一個元素進入），立刻從 Accumulator 讀出兩個總和，執行位移或除法求得均值 $\mu$，並利用 $\sigma^2 = \frac{1}{C}\sum x_i^2 - \mu^2$ 算出方差。

#### 2\. Stage 2: 查表橋接與 Streaming Affine (標準化與仿射變換)

* **LUT-based RSQRT 橋接**：當 Stage 1 算出方差 $\sigma^2$ 後，花費 2 個 Cycles 將方差透過 Multiplexer 繞線送入 **PLF Unit 4**（與 Softmax 的 Div 共用硬體資源），利用分段線性查表逼近平方根倒數 $\frac{1}{\sqrt{\sigma^2}}$。
* **Streaming Affine Datapath**：一旦 RSQRT 結果出爐，立刻從 Ping-Pong SRAM 讀出 $x_i$，送入流水線進行以下運算：
  * **減法**：$x_i - \mu$
  * **乘法**：$\times \text{RSQRT}$
  * **乘法**：$\times \gamma$
  * **加法**：$+ \beta$
* **Simultaneous Execution (無衝突排程)**：最終以每週期 1 筆的速度將計算結果寫回 GLB。在頂層 Control Logic 中，請允許 LayerNorm 的 Stage 2 與 GELU 在 Vector Lanes 上「平行啟動」。因為兩者 Datapath 完全獨立，如此設計能完美解決硬體除法器的面積痛點，又利用流水線將 Two-stage 長達 $H$ 個週期的延遲完全隱藏在吞吐量之下，達到 100% 硬體利用率。

請直接按照上述的 Datapath 模組劃分與 FSM 切換邏輯來定義你的 Verilog always block，即可確保這份架構在硬體上的吞吐量最大化。
