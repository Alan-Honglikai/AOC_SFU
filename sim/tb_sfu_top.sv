`timescale 1ns/1ps

module tb_sfu_top;

    logic clk;
    logic rst_n;

    // GELU AXI-Stream
    logic        gelu_tvalid;
    logic        gelu_tready;
    logic [63:0] gelu_tdata;
    logic        gelu_tlast;
    
    logic        gelu_m_tvalid;
    logic        gelu_m_tready;
    logic [63:0] gelu_m_tdata;
    logic        gelu_m_tlast;

    // Softmax AXI-Stream
    logic        softmax_tvalid;
    logic        softmax_tready;
    logic [63:0] softmax_tdata;
    logic        softmax_tlast;
    
    logic        softmax_m_tvalid;
    logic        softmax_m_tready;
    logic [63:0] softmax_m_tdata;
    logic        softmax_m_tlast;

    // LayerNorm AXI-Stream
    logic        layernorm_tvalid;
    logic        layernorm_tready;
    logic [63:0] layernorm_tdata;
    logic        layernorm_tlast;
    
    logic        layernorm_m_tvalid;
    logic        layernorm_m_tready;
    logic [63:0] layernorm_m_tdata;
    logic        layernorm_m_tlast;

    logic [63:0] ln_gamma;
    logic [63:0] ln_beta;

    // Instantiate Top Module
    sfu_top u_top (
        .clk                 (clk),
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

    // Test memories
    logic [15:0] gelu_in_mem[0:511];
    logic [15:0] gelu_out_mem[0:511];
    logic [15:0] sm_in_mem[0:511];
    logic [15:0] sm_out_mem[0:511];
    logic [15:0] ln_in_mem[0:511];
    logic [15:0] ln_out_mem[0:511];

    // Clock generation (50MHz)
    always #10 clk = ~clk;

    // Load test data
    initial begin
        $readmemh("sim/gelu_in.hex", gelu_in_mem);
        $readmemh("sim/gelu_out.hex", gelu_out_mem);
        $readmemh("sim/softmax_in.hex", sm_in_mem);
        $readmemh("sim/softmax_out.hex", sm_out_mem);
        $readmemh("sim/layernorm_in.hex", ln_in_mem);
        $readmemh("sim/layernorm_out.hex", ln_out_mem);
    end

    // Tasks for testing
    task reset_dut();
        clk = 0;
        rst_n = 0;
        
        gelu_tvalid = 0;
        gelu_tdata = 0;
        gelu_tlast = 0;
        gelu_m_tready = 1;
        
        softmax_tvalid = 0;
        softmax_tdata = 0;
        softmax_tlast = 0;
        softmax_m_tready = 1;
        
        layernorm_tvalid = 0;
        layernorm_tdata = 0;
        layernorm_tlast = 0;
        layernorm_m_tready = 1;
        
        ln_gamma = 64'h0100_0100_0100_0100; // gamma = 1.0 (Q8.8)
        ln_beta  = 64'h0000_0000_0000_0000; // beta = 0.0 (Q8.8)
        
        #100;
        rst_n = 1;
        #40;
    endtask

    // Waveform Dumping for VCS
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

    // --- GELU Test Flow ---
    `ifdef TEST_GELU
    integer gelu_tx_count = 0;
    integer gelu_rx_count = 0;
    integer gelu_errors = 0;
    
    initial begin
        wait(rst_n == 1);
        #20;
        
        while (gelu_tx_count < 128) begin
            @(posedge clk);
            if (gelu_tready || !gelu_tvalid) begin
                gelu_tvalid <= 1'b1;
                gelu_tdata[15:0]  <= gelu_in_mem[gelu_tx_count*4 + 0];
                gelu_tdata[31:16] <= gelu_in_mem[gelu_tx_count*4 + 1];
                gelu_tdata[47:32] <= gelu_in_mem[gelu_tx_count*4 + 2];
                gelu_tdata[63:48] <= gelu_in_mem[gelu_tx_count*4 + 3];
                gelu_tlast        <= (gelu_tx_count == 127);
                gelu_tx_count     <= gelu_tx_count + 1;
            end
        end
        @(posedge clk);
        gelu_tvalid <= 1'b0;
        gelu_tlast  <= 1'b0;
    end

    initial begin
        wait(rst_n == 1);
        
        while (gelu_rx_count < 128) begin
            @(posedge clk);
            if (gelu_m_tvalid && gelu_m_tready) begin
                for (int i = 0; i < 4; i++) begin
                    logic signed [15:0] out_val;
                    logic signed [15:0] gold_val;
                    logic signed [15:0] diff;
                    
                    out_val  = gelu_m_tdata[i*16 +: 16];
                    gold_val = gelu_out_mem[gelu_rx_count*4 + i];
                    diff     = out_val - gold_val;
                    if (diff < 0) diff = -diff;
                    
                    if (diff > 2) begin
                        $display("[GELU ERROR] Element %0d: Got %h, Golden %h (Diff: %d)", 
                                 gelu_rx_count*4 + i, out_val, gold_val, diff);
                        gelu_errors = gelu_errors + 1;
                    end
                end
                gelu_rx_count = gelu_rx_count + 1;
            end
        end
        $display("[GELU TEST DONE] Processed %0d outputs, Errors: %0d", gelu_rx_count*4, gelu_errors);
    end
    `endif

    // --- Softmax Test Flow ---
    `ifdef TEST_SFM
    integer sm_tx_count = 0;
    integer sm_rx_count = 0;
    integer sm_errors = 0;
    
    initial begin
        wait(rst_n == 1);
        #40;
        
        while (sm_tx_count < 128) begin
            @(posedge clk);
            if (softmax_tready || !softmax_tvalid) begin
                softmax_tvalid <= 1'b1;
                softmax_tdata[15:0]  <= sm_in_mem[sm_tx_count*4 + 0];
                softmax_tdata[31:16] <= sm_in_mem[sm_tx_count*4 + 1];
                softmax_tdata[47:32] <= sm_in_mem[sm_tx_count*4 + 2];
                softmax_tdata[63:48] <= sm_in_mem[sm_tx_count*4 + 3];
                softmax_tlast        <= (sm_tx_count % 2 == 1);
                sm_tx_count          <= sm_tx_count + 1;
            end
        end
        @(posedge clk);
        softmax_tvalid <= 1'b0;
        softmax_tlast  <= 1'b0;
    end

    initial begin
        wait(rst_n == 1);
        
        while (sm_rx_count < 128) begin
            @(posedge clk);
            if (softmax_m_tvalid && softmax_m_tready) begin
                for (int i = 0; i < 4; i++) begin
                    logic signed [15:0] out_val;
                    logic signed [15:0] gold_val;
                    logic signed [15:0] diff;
                    
                    out_val  = softmax_m_tdata[i*16 +: 16];
                    gold_val = sm_out_mem[sm_rx_count*4 + i];
                    diff     = out_val - gold_val;
                    if (diff < 0) diff = -diff;
                    
                    if (diff > 4) begin
                        $display("[SOFTMAX ERROR] Element %0d: Got %h, Golden %h (Diff: %d)", 
                                 sm_rx_count*4 + i, out_val, gold_val, diff);
                        sm_errors = sm_errors + 1;
                    end
                end
                sm_rx_count = sm_rx_count + 1;
            end
        end
        $display("[SOFTMAX TEST DONE] Processed %0d outputs, Errors: %0d", sm_rx_count*4, sm_errors);
    end
    `endif

    // --- LayerNorm Test Flow ---
    `ifdef TEST_LN
    integer ln_tx_count = 0;
    integer ln_rx_count = 0;
    integer ln_errors = 0;
    
    initial begin
        wait(rst_n == 1);
        #60;
        
        while (ln_tx_count < 128) begin
            @(posedge clk);
            if (layernorm_tready || !layernorm_tvalid) begin
                layernorm_tvalid <= 1'b1;
                layernorm_tdata[15:0]  <= ln_in_mem[ln_tx_count*4 + 0];
                layernorm_tdata[31:16] <= ln_in_mem[ln_tx_count*4 + 1];
                layernorm_tdata[47:32] <= ln_in_mem[ln_tx_count*4 + 2];
                layernorm_tdata[63:48] <= ln_in_mem[ln_tx_count*4 + 3];
                layernorm_tlast        <= (ln_tx_count % 2 == 1);
                ln_tx_count            <= ln_tx_count + 1;
            end
        end
        @(posedge clk);
        layernorm_tvalid <= 1'b0;
        layernorm_tlast  <= 1'b0;
    end

    initial begin
        wait(rst_n == 1);
        
        while (ln_rx_count < 128) begin
            @(posedge clk);
            if (layernorm_m_tvalid && layernorm_m_tready) begin
                for (int i = 0; i < 4; i++) begin
                    logic signed [15:0] out_val;
                    logic signed [15:0] gold_val;
                    logic signed [15:0] diff;
                    
                    out_val  = layernorm_m_tdata[i*16 +: 16];
                    gold_val = ln_out_mem[ln_rx_count*4 + i];
                    diff     = out_val - gold_val;
                    if (diff < 0) diff = -diff;
                    
                    if (diff > 5) begin
                        $display("[LAYERNORM ERROR] Element %0d: Got %h, Golden %h (Diff: %d)", 
                                 ln_rx_count*4 + i, out_val, gold_val, diff);
                        ln_errors = ln_errors + 1;
                    end
                end
                ln_rx_count = ln_rx_count + 1;
            end
        end
        $display("[LAYERNORM TEST DONE] Processed %0d outputs, Errors: %0d", ln_rx_count*4, ln_errors);
    end
    `endif

    // Simulation Controller
    logic test_passed;
    initial begin
        test_passed = 1'b1;
        reset_dut();
        
        `ifdef TEST_GELU
        wait(gelu_rx_count == 128);
        if (gelu_errors > 0) test_passed = 1'b0;
        `endif
        
        `ifdef TEST_SFM
        wait(sm_rx_count == 128);
        if (sm_errors > 0) test_passed = 1'b0;
        `endif
        
        `ifdef TEST_LN
        wait(ln_rx_count == 128);
        if (ln_errors > 0) test_passed = 1'b0;
        `endif
        
        #100;
        
        $display("----------------------------------------");
        $display("           SFU TEST SUMMARY             ");
        $display("----------------------------------------");
        `ifdef TEST_GELU
        $display("GELU:      %0d errors", gelu_errors);
        `endif
        `ifdef TEST_SFM
        $display("Softmax:   %0d errors", sm_errors);
        `endif
        `ifdef TEST_LN
        $display("LayerNorm: %0d errors", ln_errors);
        `endif
        
        if (test_passed) begin
            $display("ALL ENABLED TESTS PASSED SUCCESSFULLY!");
        end else begin
            $display("TEST FAILED WITH ERRORS!");
        end
        $display("----------------------------------------");
        $finish;
    end

    // Watchdog timer (timeout after 100us = 100_000 ns)
    initial begin
        #100000;
        $display("----------------------------------------");
        $display("[TIMEOUT ERROR] Simulation took too long! Potential hang/deadlock.");
        $display("----------------------------------------");
        $finish;
    end

endmodule

