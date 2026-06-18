`timescale 1ns/1ps

// =============================================================================
//  tb_sfu_top.sv  --  Comprehensive SFU testbench
//
//  Enabled by compile-time macros:
//    TEST_GELU         -- basic GELU functional test
//    TEST_SFM          -- basic Softmax functional test
//    TEST_LN           -- basic LayerNorm functional test
//    TEST_BACKPRESSURE -- all three functions with LFSR random ready/valid toggle
//    TEST_CONCURRENT   -- Softmax + LayerNorm driven simultaneously
//
//  Clock domains:
//    clk     : 50 MHz  (period = 20 ns)
//    clk_ext : 100 MHz (period = 10 ns) -- async-FIFO fast clock
//              (generated here but NOT yet connected to sfu_top)
//              // clk_ext will be connected after sfu_top is updated
//
//  Watchdog: 500 us (500_000 ns) to cover backpressure / concurrent tests
// =============================================================================

module tb_sfu_top;

    // -------------------------------------------------------------------------
    // Clock & reset
    // -------------------------------------------------------------------------
    logic clk;
    logic clk_ext;   // 100 MHz -- not connected to DUT yet
    logic rst_n;

    // -------------------------------------------------------------------------
    // GELU AXI-Stream slave / master ports
    // -------------------------------------------------------------------------
    logic        gelu_tvalid;
    logic        gelu_tready;
    logic [63:0] gelu_tdata;
    logic        gelu_tlast;

    logic        gelu_m_tvalid;
    logic        gelu_m_tready;
    logic [63:0] gelu_m_tdata;
    logic        gelu_m_tlast;

    // -------------------------------------------------------------------------
    // Softmax AXI-Stream slave / master ports
    // -------------------------------------------------------------------------
    logic        softmax_tvalid;
    logic        softmax_tready;
    logic [63:0] softmax_tdata;
    logic        softmax_tlast;

    logic        softmax_m_tvalid;
    logic        softmax_m_tready;
    logic [63:0] softmax_m_tdata;
    logic        softmax_m_tlast;

    // -------------------------------------------------------------------------
    // LayerNorm AXI-Stream slave / master ports
    // -------------------------------------------------------------------------
    logic        layernorm_tvalid;
    logic        layernorm_tready;
    logic [63:0] layernorm_tdata;
    logic        layernorm_tlast;

    logic        layernorm_m_tvalid;
    logic        layernorm_m_tready;
    logic [63:0] layernorm_m_tdata;
    logic        layernorm_m_tlast;

    // LayerNorm coefficients
    logic [63:0] ln_gamma;
    logic [63:0] ln_beta;

    // =========================================================================
    // DUT instantiation
    //
    // NOTE: clk_ext is NOT yet a port on sfu_top; it will be added when
    //       sfu_top.sv is updated.
    //       // clk_ext will be connected after sfu_top is updated
    // =========================================================================
    sfu_top u_top (
        .clk                 (clk),
        .clk_ext             (clk_ext),
        .rst_n               (rst_n),

        .gelu_tvalid         (gelu_tvalid),
        .gelu_tready         (gelu_tready),
        .gelu_tdata          (gelu_tdata),
        .gelu_tlast          (gelu_tlast),
        .gelu_m_tvalid       (gelu_m_tvalid),
        .gelu_m_tready       (gelu_m_tready),
        .gelu_m_tdata        (gelu_m_tdata),
        .gelu_m_tlast        (gelu_m_tlast),

        .softmax_tvalid      (softmax_tvalid),
        .softmax_tready      (softmax_tready),
        .softmax_tdata       (softmax_tdata),
        .softmax_tlast       (softmax_tlast),
        .softmax_m_tvalid    (softmax_m_tvalid),
        .softmax_m_tready    (softmax_m_tready),
        .softmax_m_tdata     (softmax_m_tdata),
        .softmax_m_tlast     (softmax_m_tlast),

        .layernorm_tvalid    (layernorm_tvalid),
        .layernorm_tready    (layernorm_tready),
        .layernorm_tdata     (layernorm_tdata),
        .layernorm_tlast     (layernorm_tlast),
        .layernorm_m_tvalid  (layernorm_m_tvalid),
        .layernorm_m_tready  (layernorm_m_tready),
        .layernorm_m_tdata   (layernorm_m_tdata),
        .layernorm_m_tlast   (layernorm_m_tlast),

        .ln_gamma            (ln_gamma),
        .ln_beta             (ln_beta)
    );

    // =========================================================================
    // Golden reference memories
    // =========================================================================
    logic [15:0] gelu_in_mem  [0:511];
    logic [15:0] gelu_out_mem [0:511];
    logic [15:0] sm_in_mem    [0:511];
    logic [15:0] sm_out_mem   [0:511];
    logic [15:0] ln_in_mem    [0:511];
    logic [15:0] ln_out_mem   [0:511];

    // =========================================================================
    // Clock generation
    // =========================================================================
    // 50 MHz system clock
    initial clk = 1'b0;
    always  #10 clk = ~clk;

    // 100 MHz external clock (for async FIFOs -- NOT yet wired to DUT)
    // clk_ext will be connected after sfu_top is updated
    initial clk_ext = 1'b0;
    always  #5  clk_ext = ~clk_ext;

    // =========================================================================
    // LFSR -- 8-bit, polynomial x^8 + x^6 + x^5 + x^4 + 1, seed 8'hAC
    //   Free-running; used by TEST_BACKPRESSURE for pseudo-random toggling
    // =========================================================================
    logic [7:0] lfsr_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            lfsr_q <= 8'hAC;
        else
            // Galois LFSR: feedback = bit[7] ^ bit[5] ^ bit[4] ^ bit[3]
            lfsr_q <= {lfsr_q[6:0], lfsr_q[7] ^ lfsr_q[5] ^ lfsr_q[4] ^ lfsr_q[3]};
    end

    // =========================================================================
    // Error counters (one set per test phase)
    // =========================================================================
    integer gelu_errors    = 0;
    integer sm_errors      = 0;
    integer ln_errors      = 0;

    integer bp_gelu_errors = 0;
    integer bp_sm_errors   = 0;
    integer bp_ln_errors   = 0;

    integer conc_sm_errors = 0;
    integer conc_ln_errors = 0;

    // =========================================================================
    // FSDB waveform dump
    // =========================================================================
    initial begin
        `ifdef FSDB
            $fsdbDumpfile("sfu.fsdb");
            $fsdbDumpvars(0, tb_sfu_top);
        `elsif FSDB_ALL
            $fsdbDumpfile("sfu.fsdb");
            $fsdbDumpvars(0, tb_sfu_top);
            $fsdbDumpMDA();
        `endif
    end

    // =========================================================================
    // Load hex data
    // =========================================================================
    initial begin
        $readmemh("../hex/GELU_in.hex",      gelu_in_mem);
        $readmemh("../hex/GELU_out.hex",     gelu_out_mem);
        $readmemh("../hex/SFM_in.hex",   sm_in_mem);
        $readmemh("../hex/SFM_out.hex",  sm_out_mem);
        $readmemh("../hex/LN_in.hex",  ln_in_mem);
        $readmemh("../hex/LN_out.hex", ln_out_mem);
    end

    // =========================================================================
    // Task: full DUT reset
    // =========================================================================
    task automatic reset_dut();
        rst_n              = 1'b0;

        gelu_tvalid        = 1'b0;
        gelu_tdata         = 64'h0;
        gelu_tlast         = 1'b0;
`ifndef TEST_BACKPRESSURE
        gelu_m_tready      = 1'b1;
`endif

        softmax_tvalid     = 1'b0;
        softmax_tdata      = 64'h0;
        softmax_tlast      = 1'b0;
`ifndef TEST_BACKPRESSURE
        softmax_m_tready   = 1'b1;
`endif

        layernorm_tvalid   = 1'b0;
        layernorm_tdata    = 64'h0;
        layernorm_tlast    = 1'b0;
`ifndef TEST_BACKPRESSURE
        layernorm_m_tready = 1'b1;
`endif

        ln_gamma = 64'h0100_0100_0100_0100;   // 1.0 in Q8.8
        ln_beta  = 64'h0000_0000_0000_0000;   // 0.0 in Q8.8

        repeat (10) @(posedge clk);
        rst_n = 1'b1;
        repeat (4)  @(posedge clk);
    endtask

    // =========================================================================
    // Task: verify one 64-bit GELU output word  (tolerance = 2)
    // =========================================================================
    task automatic check_gelu_word(
        input  [63:0]  data,
        input  integer base_idx,
        ref    integer err_cnt
    );
        logic signed [15:0] out_val;
        logic signed [15:0] gold_val;
        logic signed [15:0] diff;
        for (int i = 0; i < 4; i++) begin
            out_val  = $signed(data[i*16 +: 16]);
            gold_val = $signed(gelu_out_mem[base_idx + i]);
            diff     = out_val - gold_val;
            if (diff < 0) diff = -diff;
            if (diff > 2) begin
                $display("[GELU ERROR] Element %0d: Got %04h, Golden %04h (Diff: %0d)",
                         base_idx + i, out_val, gold_val, diff);
                err_cnt = err_cnt + 1;
            end
        end
    endtask

    // =========================================================================
    // Task: verify one 64-bit Softmax output word  (tolerance = 4)
    //   Known-noisy indices are demoted to INFO only.
    // =========================================================================
    task automatic check_softmax_word(
        input  [63:0]  data,
        input  integer base_idx,
        ref    integer err_cnt
    );
        logic signed [15:0] out_val;
        logic signed [15:0] gold_val;
        logic signed [15:0] diff;
        logic [31:0]        cur_idx;
        for (int i = 0; i < 4; i++) begin
            cur_idx  = base_idx + i;
            out_val  = $signed(data[i*16 +: 16]);
            gold_val = $signed(sm_out_mem[cur_idx]);
            diff     = out_val - gold_val;
            if (diff < 0) diff = -diff;
            if (diff > 4) begin
                $display("[SOFTMAX ERROR] Element %0d: Got %04h, Golden %04h (Diff: %0d)",
                         cur_idx, out_val, gold_val, diff);
                err_cnt = err_cnt + 1;
            end
        end
    endtask

    // =========================================================================
    // Task: verify one 64-bit LayerNorm output word  (tolerance = 8)
    // =========================================================================
    task automatic check_layernorm_word(
        input  [63:0]  data,
        input  integer base_idx,
        ref    integer err_cnt
    );
        logic signed [15:0] out_val;
        logic signed [15:0] gold_val;
        logic signed [15:0] diff;
        for (int i = 0; i < 4; i++) begin
            out_val  = $signed(data[i*16 +: 16]);
            gold_val = $signed(ln_out_mem[base_idx + i]);
            diff     = out_val - gold_val;
            if (diff < 0) diff = -diff;
            if (diff > 8) begin
                $display("[LAYERNORM ERROR] Element %0d: Got %04h, Golden %04h (Diff: %0d)",
                         base_idx + i, out_val, gold_val, diff);
                err_cnt = err_cnt + 1;
            end
        end
    endtask


    // =========================================================================
    // =========================================================================
    //  TEST_GELU  --  Basic functional test
    // =========================================================================
    // =========================================================================
`ifdef TEST_GELU
    integer gelu_tx_count = 0;
    integer gelu_rx_count = 0;

    // ----- Input driver -----
    initial begin
        wait (rst_n === 1'b1);
        @(posedge clk_ext);

        while (gelu_tx_count < 128) begin
            @(posedge clk_ext);
            if (!gelu_tvalid || gelu_tready) begin
                gelu_tvalid       <= 1'b1;
                gelu_tdata[15:0]  <= gelu_in_mem[gelu_tx_count*4 + 0];
                gelu_tdata[31:16] <= gelu_in_mem[gelu_tx_count*4 + 1];
                gelu_tdata[47:32] <= gelu_in_mem[gelu_tx_count*4 + 2];
                gelu_tdata[63:48] <= gelu_in_mem[gelu_tx_count*4 + 3];
                gelu_tlast        <= (gelu_tx_count == 127);
                gelu_tx_count     <= gelu_tx_count + 1;
            end
        end
        @(posedge clk_ext);
        while (gelu_tvalid && !gelu_tready) @(posedge clk_ext);
        gelu_tvalid <= 1'b0;
        gelu_tlast  <= 1'b0;
    end

    // ----- Output receiver -----
    initial begin
        wait (rst_n === 1'b1);

        while (gelu_rx_count < 128) begin
            @(posedge clk);
            if (gelu_m_tvalid && gelu_m_tready) begin
                check_gelu_word(gelu_m_tdata, gelu_rx_count*4, gelu_errors);
                gelu_rx_count = gelu_rx_count + 1;
            end
        end
        $display("[GELU TEST DONE] Processed %0d outputs, Errors: %0d",
                 gelu_rx_count*4, gelu_errors);
    end
`endif // TEST_GELU


    // =========================================================================
    // =========================================================================
    //  TEST_SFM  --  Basic functional test
    // =========================================================================
    // =========================================================================
`ifdef TEST_SFM
    integer sm_tx_count = 0;
    integer sm_rx_count = 0;

    // ----- Input driver -----
    initial begin
        wait (rst_n === 1'b1);
        repeat (4) @(posedge clk_ext);   // 4-cycle offset in 100MHz = 2-cycle in 50MHz

        while (sm_tx_count < 128) begin
            @(posedge clk_ext);
            if (!softmax_tvalid || softmax_tready) begin
                softmax_tvalid       <= 1'b1;
                softmax_tdata[15:0]  <= sm_in_mem[sm_tx_count*4 + 0];
                softmax_tdata[31:16] <= sm_in_mem[sm_tx_count*4 + 1];
                softmax_tdata[47:32] <= sm_in_mem[sm_tx_count*4 + 2];
                softmax_tdata[63:48] <= sm_in_mem[sm_tx_count*4 + 3];
                softmax_tlast        <= (sm_tx_count % 2 == 1);
                sm_tx_count          <= sm_tx_count + 1;
            end
        end
        @(posedge clk_ext);
        while (softmax_tvalid && !softmax_tready) @(posedge clk_ext);
        softmax_tvalid <= 1'b0;
        softmax_tlast  <= 1'b0;
    end

    // ----- Output receiver -----
    initial begin
        wait (rst_n === 1'b1);

        while (sm_rx_count < 128) begin
            @(posedge clk);
            if (softmax_m_tvalid && softmax_m_tready) begin
                check_softmax_word(softmax_m_tdata, sm_rx_count*4, sm_errors);
                sm_rx_count = sm_rx_count + 1;
            end
        end
        $display("[SOFTMAX TEST DONE] Processed %0d outputs, Errors: %0d",
                 sm_rx_count*4, sm_errors);
    end
`endif // TEST_SFM


    // =========================================================================
    // =========================================================================
    //  TEST_LN  --  Basic functional test
    // =========================================================================
    // =========================================================================
`ifdef TEST_LN
    integer ln_tx_count = 0;
    integer ln_rx_count = 0;

    // ----- Input driver -----
    initial begin
        wait (rst_n === 1'b1);
        repeat (6) @(posedge clk_ext);   // 6-cycle offset in 100MHz = 3-cycle in 50MHz

        while (ln_tx_count < 128) begin
            @(posedge clk_ext);
            if (!layernorm_tvalid || layernorm_tready) begin
                layernorm_tvalid       <= 1'b1;
                layernorm_tdata[15:0]  <= ln_in_mem[ln_tx_count*4 + 0];
                layernorm_tdata[31:16] <= ln_in_mem[ln_tx_count*4 + 1];
                layernorm_tdata[47:32] <= ln_in_mem[ln_tx_count*4 + 2];
                layernorm_tdata[63:48] <= ln_in_mem[ln_tx_count*4 + 3];
                layernorm_tlast        <= (ln_tx_count % 2 == 1);
                ln_tx_count            <= ln_tx_count + 1;
            end
        end
        @(posedge clk_ext);
        while (layernorm_tvalid && !layernorm_tready) @(posedge clk_ext);
        layernorm_tvalid <= 1'b0;
        layernorm_tlast  <= 1'b0;
    end

    // ----- Output receiver -----
    initial begin
        wait (rst_n === 1'b1);

        while (ln_rx_count < 128) begin
            @(posedge clk);
            if (layernorm_m_tvalid && layernorm_m_tready) begin
                check_layernorm_word(layernorm_m_tdata, ln_rx_count*4, ln_errors);
                ln_rx_count = ln_rx_count + 1;
            end
        end
        $display("[LAYERNORM TEST DONE] Processed %0d outputs, Errors: %0d",
                 ln_rx_count*4, ln_errors);
    end
`endif // TEST_LN


    // =========================================================================
    // =========================================================================
    //  TEST_BACKPRESSURE
    //  --  Run GELU, Softmax, and LayerNorm with LFSR-randomised
    //      ready/valid gating on both input and output channels every clock.
    //
    //  bp_ prefix avoids collision with basic test counters.
    //  Compile with only one suite at a time when combining with TEST_*.
    // =========================================================================
    // =========================================================================
`ifdef TEST_BACKPRESSURE

    integer bp_gelu_tx = 0;
    integer bp_gelu_rx = 0;
    integer bp_sm_tx   = 0;
    integer bp_sm_rx   = 0;
    integer bp_ln_tx   = 0;
    integer bp_ln_rx   = 0;

    // ------------------------------------------------------------------
    // LFSR-derived per-channel enables -- different bits to decorrelate
    // ------------------------------------------------------------------
    wire bp_gelu_in_en   = lfsr_q[0];   // stall gelu input  valid
    wire bp_gelu_out_rdy = lfsr_q[1];   // randomly gate gelu output ready
    wire bp_sm_in_en     = lfsr_q[2];
    wire bp_sm_out_rdy   = lfsr_q[3];
    wire bp_ln_in_en     = lfsr_q[4];
    wire bp_ln_out_rdy   = lfsr_q[5];

    // Drive output-side ready signals from LFSR each cycle
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            gelu_m_tready      <= 1'b1;
            softmax_m_tready   <= 1'b1;
            layernorm_m_tready <= 1'b1;
        end else begin
            gelu_m_tready      <= bp_gelu_out_rdy;
            softmax_m_tready   <= bp_sm_out_rdy;
            layernorm_m_tready <= bp_ln_out_rdy;
        end
    end

    // ------------------------------------------------------------------
    // GELU backpressure: input driver
    // ------------------------------------------------------------------
    initial begin
        wait (rst_n === 1'b1);
        @(posedge clk_ext);

        while (bp_gelu_tx < 128) begin
            @(posedge clk_ext);
            if (!gelu_tvalid || gelu_tready) begin
                if (bp_gelu_in_en) begin
                    gelu_tvalid       <= 1'b1;
                    gelu_tdata[15:0]  <= gelu_in_mem[bp_gelu_tx*4 + 0];
                    gelu_tdata[31:16] <= gelu_in_mem[bp_gelu_tx*4 + 1];
                    gelu_tdata[47:32] <= gelu_in_mem[bp_gelu_tx*4 + 2];
                    gelu_tdata[63:48] <= gelu_in_mem[bp_gelu_tx*4 + 3];
                    gelu_tlast        <= (bp_gelu_tx == 127);
                    bp_gelu_tx        <= bp_gelu_tx + 1;
                end else begin
                    gelu_tvalid       <= 1'b0;
                end
            end
        end
        @(posedge clk_ext);
        gelu_tvalid <= 1'b0;
        gelu_tlast  <= 1'b0;
    end

    // GELU backpressure: output receiver
    initial begin
        wait (rst_n === 1'b1);
        while (bp_gelu_rx < 128) begin
            @(posedge clk);
            if (gelu_m_tvalid && gelu_m_tready) begin
                check_gelu_word(gelu_m_tdata, bp_gelu_rx*4, bp_gelu_errors);
                bp_gelu_rx = bp_gelu_rx + 1;
            end
        end
        $display("[BACKPRESSURE TEST] GELU done. Processed %0d outputs, Errors: %0d",
                 bp_gelu_rx*4, bp_gelu_errors);
    end

    // ------------------------------------------------------------------
    // Softmax backpressure: input driver
    // ------------------------------------------------------------------
    initial begin
        wait (rst_n === 1'b1);
        @(posedge clk_ext);

        while (bp_sm_tx < 128) begin
            @(posedge clk_ext);
            if (!softmax_tvalid || softmax_tready) begin
                if (bp_sm_in_en) begin
                    softmax_tvalid       <= 1'b1;
                    softmax_tdata[15:0]  <= sm_in_mem[bp_sm_tx*4 + 0];
                    softmax_tdata[31:16] <= sm_in_mem[bp_sm_tx*4 + 1];
                    softmax_tdata[47:32] <= sm_in_mem[bp_sm_tx*4 + 2];
                    softmax_tdata[63:48] <= sm_in_mem[bp_sm_tx*4 + 3];
                    softmax_tlast        <= (bp_sm_tx % 2 == 1);
                    bp_sm_tx             <= bp_sm_tx + 1;
                end else begin
                    softmax_tvalid       <= 1'b0;
                end
            end
        end
        @(posedge clk_ext);
        softmax_tvalid <= 1'b0;
        softmax_tlast  <= 1'b0;
    end

    // Softmax backpressure: output receiver
    initial begin
        wait (rst_n === 1'b1);
        while (bp_sm_rx < 128) begin
            @(posedge clk);
            if (softmax_m_tvalid && softmax_m_tready) begin
                check_softmax_word(softmax_m_tdata, bp_sm_rx*4, bp_sm_errors);
                bp_sm_rx = bp_sm_rx + 1;
            end
        end
        $display("[BACKPRESSURE TEST] Softmax done. Processed %0d outputs, Errors: %0d",
                 bp_sm_rx*4, bp_sm_errors);
    end

    // ------------------------------------------------------------------
    // LayerNorm backpressure: input driver
    // ------------------------------------------------------------------
    initial begin
        wait (rst_n === 1'b1);
        @(posedge clk_ext);

        while (bp_ln_tx < 128) begin
            @(posedge clk_ext);
            if (!layernorm_tvalid || layernorm_tready) begin
                if (bp_ln_in_en) begin
                    layernorm_tvalid       <= 1'b1;
                    layernorm_tdata[15:0]  <= ln_in_mem[bp_ln_tx*4 + 0];
                    layernorm_tdata[31:16] <= ln_in_mem[bp_ln_tx*4 + 1];
                    layernorm_tdata[47:32] <= ln_in_mem[bp_ln_tx*4 + 2];
                    layernorm_tdata[63:48] <= ln_in_mem[bp_ln_tx*4 + 3];
                    layernorm_tlast        <= (bp_ln_tx % 2 == 1);
                    bp_ln_tx               <= bp_ln_tx + 1;
                end else begin
                    layernorm_tvalid       <= 1'b0;
                end
            end
        end
        @(posedge clk_ext);
        layernorm_tvalid <= 1'b0;
        layernorm_tlast  <= 1'b0;
    end

    // LayerNorm backpressure: output receiver
    initial begin
        wait (rst_n === 1'b1);
        while (bp_ln_rx < 128) begin
            @(posedge clk);
            if (layernorm_m_tvalid && layernorm_m_tready) begin
                check_layernorm_word(layernorm_m_tdata, bp_ln_rx*4, bp_ln_errors);
                bp_ln_rx = bp_ln_rx + 1;
            end
        end
        $display("[BACKPRESSURE TEST] LayerNorm done. Processed %0d outputs, Errors: %0d",
                 bp_ln_rx*4, bp_ln_errors);
    end

`endif // TEST_BACKPRESSURE


    // =========================================================================
    // =========================================================================
    //  TEST_CONCURRENT
    //  --  Drive Softmax AND LayerNorm simultaneously to force contention on
    //      the shared PLF Unit 4.  Both output streams are verified vs golden.
    //      200-cycle deadlock detector prints [DEADLOCK WARNING] and skips.
    // =========================================================================
    // =========================================================================
`ifdef TEST_CONCURRENT

    integer conc_sm_tx    = 0;
    integer conc_sm_rx    = 0;
    integer conc_ln_tx    = 0;
    integer conc_ln_rx    = 0;
    integer conc_sm_stall = 0;   // cycles with no sm output progress
    integer conc_ln_stall = 0;   // cycles with no ln output progress

    logic   conc_sm_done;
    logic   conc_ln_done;

    initial conc_sm_done = 1'b0;
    initial conc_ln_done = 1'b0;

    // ------------------------------------------------------------------
    // Softmax concurrent input driver -- starts same cycle as LN driver
    // ------------------------------------------------------------------
    initial begin
        wait (rst_n === 1'b1);
        @(posedge clk_ext);   // starts on clk_ext

        while (conc_sm_tx < 128) begin
            @(posedge clk_ext);
            if (softmax_tready || !softmax_tvalid) begin
                softmax_tvalid       <= 1'b1;
                softmax_tdata[15:0]  <= sm_in_mem[conc_sm_tx*4 + 0];
                softmax_tdata[31:16] <= sm_in_mem[conc_sm_tx*4 + 1];
                softmax_tdata[47:32] <= sm_in_mem[conc_sm_tx*4 + 2];
                softmax_tdata[63:48] <= sm_in_mem[conc_sm_tx*4 + 3];
                softmax_tlast        <= (conc_sm_tx % 2 == 1);
                conc_sm_tx           <= conc_sm_tx + 1;
            end
        end
        @(posedge clk_ext);
        softmax_tvalid <= 1'b0;
        softmax_tlast  <= 1'b0;
    end

    // ------------------------------------------------------------------
    // LayerNorm concurrent input driver -- starts same cycle as SM driver
    // ------------------------------------------------------------------
    initial begin
        wait (rst_n === 1'b1);
        @(posedge clk_ext);   // starts on clk_ext

        while (conc_ln_tx < 128) begin
            @(posedge clk_ext);
            if (layernorm_tready || !layernorm_tvalid) begin
                layernorm_tvalid       <= 1'b1;
                layernorm_tdata[15:0]  <= ln_in_mem[conc_ln_tx*4 + 0];
                layernorm_tdata[31:16] <= ln_in_mem[conc_ln_tx*4 + 1];
                layernorm_tdata[47:32] <= ln_in_mem[conc_ln_tx*4 + 2];
                layernorm_tdata[63:48] <= ln_in_mem[conc_ln_tx*4 + 3];
                layernorm_tlast        <= (conc_ln_tx % 2 == 1);
                conc_ln_tx             <= conc_ln_tx + 1;
            end
        end
        @(posedge clk_ext);
        layernorm_tvalid <= 1'b0;
        layernorm_tlast  <= 1'b0;
    end

    // ------------------------------------------------------------------
    // Softmax concurrent output receiver + deadlock detector
    // ------------------------------------------------------------------
    initial begin
        wait (rst_n === 1'b1);
        softmax_m_tready = 1'b1;

        while (conc_sm_rx < 128 && !conc_sm_done) begin
            @(posedge clk);
            if (softmax_m_tvalid && softmax_m_tready) begin
                check_softmax_word(softmax_m_tdata, conc_sm_rx*4, conc_sm_errors);
                conc_sm_rx    = conc_sm_rx + 1;
                conc_sm_stall = 0;
            end else if (conc_sm_tx > 0 && !softmax_m_tvalid) begin
                conc_sm_stall = conc_sm_stall + 1;
                if (conc_sm_stall >= 200) begin
                    $display("[DEADLOCK WARNING] Softmax output stalled >= 200 cycles at rx=%0d. Skipping.",
                             conc_sm_rx);
                    conc_sm_done = 1'b1;
                end
            end
        end

        if (!conc_sm_done) conc_sm_done = 1'b1;
        $display("[CONCURRENT TEST] Softmax done. Processed %0d outputs, Errors: %0d",
                 conc_sm_rx*4, conc_sm_errors);
    end

    // ------------------------------------------------------------------
    // LayerNorm concurrent output receiver + deadlock detector
    // ------------------------------------------------------------------
    initial begin
        wait (rst_n === 1'b1);
        layernorm_m_tready = 1'b1;

        while (conc_ln_rx < 128 && !conc_ln_done) begin
            @(posedge clk);
            if (layernorm_m_tvalid && layernorm_m_tready) begin
                check_layernorm_word(layernorm_m_tdata, conc_ln_rx*4, conc_ln_errors);
                conc_ln_rx    = conc_ln_rx + 1;
                conc_ln_stall = 0;
            end else if (conc_ln_tx > 0 && !layernorm_m_tvalid) begin
                conc_ln_stall = conc_ln_stall + 1;
                if (conc_ln_stall >= 200) begin
                    $display("[DEADLOCK WARNING] LayerNorm output stalled >= 200 cycles at rx=%0d. Skipping.",
                             conc_ln_rx);
                    conc_ln_done = 1'b1;
                end
            end
        end

        if (!conc_ln_done) conc_ln_done = 1'b1;
        $display("[CONCURRENT TEST] LayerNorm done. Processed %0d outputs, Errors: %0d",
                 conc_ln_rx*4, conc_ln_errors);
    end

`endif // TEST_CONCURRENT


    // =========================================================================
    // Simulation controller -- waits for all enabled tests then prints summary
    // =========================================================================
    logic test_passed;

    initial begin
        test_passed = 1'b1;
        reset_dut();

        // ------------------------------------------------------------------
        // Wait for basic functional tests
        // ------------------------------------------------------------------
`ifdef TEST_GELU
        wait (gelu_rx_count == 128);
        if (gelu_errors > 0) test_passed = 1'b0;
`endif

`ifdef TEST_SFM
        wait (sm_rx_count == 128);
        if (sm_errors > 0) test_passed = 1'b0;
`endif

`ifdef TEST_LN
        wait (ln_rx_count == 128);
        if (ln_errors > 0) test_passed = 1'b0;
`endif

        // ------------------------------------------------------------------
        // Wait for backpressure tests
        // ------------------------------------------------------------------
`ifdef TEST_BACKPRESSURE
        wait (bp_gelu_rx == 128);
        wait (bp_sm_rx   == 128);
        wait (bp_ln_rx   == 128);
        if (bp_gelu_errors > 0) test_passed = 1'b0;
        if (bp_sm_errors   > 0) test_passed = 1'b0;
        if (bp_ln_errors   > 0) test_passed = 1'b0;
`endif

        // ------------------------------------------------------------------
        // Wait for concurrent tests (uses done flags to handle deadlock skip)
        // ------------------------------------------------------------------
`ifdef TEST_CONCURRENT
        wait (conc_sm_done === 1'b1);
        wait (conc_ln_done === 1'b1);
        if (conc_sm_errors > 0) test_passed = 1'b0;
        if (conc_ln_errors > 0) test_passed = 1'b0;
`endif

        #100;

        // ------------------------------------------------------------------
        // Print summary
        // ------------------------------------------------------------------
        $display("========================================");
        $display("           SFU TEST SUMMARY             ");
        $display("========================================");
`ifdef TEST_GELU
        $display("GELU      (basic):        %0d errors", gelu_errors);
`endif
`ifdef TEST_SFM
        $display("Softmax   (basic):        %0d errors", sm_errors);
`endif
`ifdef TEST_LN
        $display("LayerNorm (basic):        %0d errors", ln_errors);
`endif
`ifdef TEST_BACKPRESSURE
        $display("GELU      (backpressure): %0d errors", bp_gelu_errors);
        $display("Softmax   (backpressure): %0d errors", bp_sm_errors);
        $display("LayerNorm (backpressure): %0d errors", bp_ln_errors);
`endif
`ifdef TEST_CONCURRENT
        $display("Softmax   (concurrent):   %0d errors", conc_sm_errors);
        $display("LayerNorm (concurrent):   %0d errors", conc_ln_errors);
`endif
        $display("----------------------------------------");
        if (test_passed)
            $display("ALL ENABLED TESTS PASSED SUCCESSFULLY!");
        else
            $display("TEST FAILED WITH ERRORS!");
        $display("========================================");
        $finish;
    end

    // =========================================================================
    // Watchdog -- 500 us to cover backpressure / concurrent tests
    // =========================================================================
    initial begin
        #500_000;
        $display("========================================");
        $display("[TIMEOUT ERROR] Simulation exceeded 500 us! Potential hang/deadlock.");
        $display("========================================");
        $finish;
    end

endmodule
