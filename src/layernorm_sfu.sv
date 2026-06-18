`timescale 1ns/1ps

module layernorm_sfu (
    input  logic                    clk,
    input  logic                    rst_n,
    
    // Upstream AXI-Stream Interface
    input  logic                    s_axis_tvalid,
    output logic                    s_axis_tready,
    input  logic [63:0]             s_axis_tdata, // 4 lanes of Q8.8
    input  logic                    s_axis_tlast,
    
    // Downstream AXI-Stream Interface
    output logic                    m_axis_tvalid,
    input  logic                    m_axis_tready,
    output logic [63:0]             m_axis_tdata,
    output logic                    m_axis_tlast,
    
    // Affine parameters (aligned with input lanes)
    input  logic [63:0]             in_gamma, // 4 lanes of Q8.8
    input  logic [63:0]             in_beta,  // 4 lanes of Q8.8
    
    // Interface to Shared PLF Unit 4 (for 1/sqrt(x))
    output logic                    plf4_req_valid,
    output logic signed [15:0]      plf4_req_x,
    input  logic                    plf4_grant,
    input  logic                    plf4_resp_valid,
    input  logic signed [15:0]      plf4_resp_y
);

    import sfu_pkg::*;

    // Ping-Pong Buffer structure (size 8 elements each, hardcoded to 8)
    typedef enum logic [2:0] {
        BUF_IDLE    = 3'd0,
        BUF_WRITING = 3'd1,
        BUF_READY   = 3'd2,
        BUF_RSQRT   = 3'd3,
        BUF_AFFINE  = 3'd4
    } buf_state_t;

    // --------------------------------------------------------------------------
    // Ping-Pong SRAM instances (dual-port block RAM, 2 entries of 64-bit each)
    // --------------------------------------------------------------------------
    logic        buf0_wen,  buf1_wen;
    logic        buf0_waddr, buf1_waddr;
    logic [63:0] buf0_wdata, buf1_wdata;
    logic        buf0_ren,  buf1_ren;
    logic        buf0_raddr, buf1_raddr;
    logic [63:0] buf0_rdata, buf1_rdata;

    sram_dual_port #(.DATA_WIDTH(64), .DEPTH(2), .ADDR_WIDTH(1)) u_buf0 (
        .clk_a   (clk),      .rst_a_n (rst_n),
        .wen_a   (buf0_wen), .addr_a  (buf0_waddr), .wdata_a (buf0_wdata),
        .clk_b   (clk),
        .ren_b   (buf0_ren), .addr_b  (buf0_raddr), .rdata_b (buf0_rdata)
    );

    sram_dual_port #(.DATA_WIDTH(64), .DEPTH(2), .ADDR_WIDTH(1)) u_buf1 (
        .clk_a   (clk),      .rst_a_n (rst_n),
        .wen_a   (buf1_wen), .addr_a  (buf1_waddr), .wdata_a (buf1_wdata),
        .clk_b   (clk),
        .ren_b   (buf1_ren), .addr_b  (buf1_raddr), .rdata_b (buf1_rdata)
    );

    // Buffer metadata registers
    buf_state_t         buf0_state;
    buf_state_t         buf1_state;

    // 48-bit Accumulators for sums
    logic signed [47:0] buf0_sum;    // QX.8 format
    logic signed [47:0] buf1_sum;    // QX.8 format
    logic signed [47:0] buf0_sq_sum; // QX.16 format
    logic signed [47:0] buf1_sq_sum; // QX.16 format

    // Statistics calculated at the end of Stage 1
    logic signed [15:0] buf0_mean;
    logic signed [15:0] buf1_mean;
    logic signed [15:0] buf0_var;
    logic signed [15:0] buf1_var;

    // Reciprocal square root values
    logic signed [15:0] buf0_rsqrt;
    logic signed [15:0] buf1_rsqrt;

    // Buffer selection pointers
    logic write_buf_sel; // 0 or 1
    logic read_buf_sel;  // 0 or 1
    logic write_slice;   // 0 or 1 (2 slices of 4 elements = 8 elements)

    // Forward declared to avoid compilation errors
    logic        m_out_valid;
    logic        m_out_ready;
    logic [63:0] m_out_data;
    logic        m_out_last;

    // --------------------------------------------------------------------------
    // Skid buffer at input (s_axis -> internal)
    // --------------------------------------------------------------------------
    logic        int_tvalid, int_tready;
    logic [63:0] int_tdata;
    logic        int_tlast;

    skid_buffer #(.DATA_WIDTH(65)) u_in_skid (
        .clk      (clk),     .rst_n   (rst_n),
        .s_valid  (s_axis_tvalid), .s_ready (s_axis_tready),
        .s_data   ({s_axis_tlast, s_axis_tdata}), .s_last (1'b0),
        .m_valid  (int_tvalid),    .m_ready (int_tready),
        .m_data   ({int_tlast, int_tdata}),       .m_last (/* unused */)
    );

    // Handshake logic
    assign int_tready = (write_buf_sel == 0) ? (buf0_state == BUF_IDLE || buf0_state == BUF_WRITING) :
                                               (buf1_state == BUF_IDLE || buf1_state == BUF_WRITING);

    // Temporary variables for incoming slice
    logic signed [15:0] in_x[0:3];
    logic signed [31:0] x2[0:3];     // Q16.16 format
    logic signed [47:0] slice_sum;
    logic signed [47:0] slice_sq_sum;

    // Parallel Adder Trees for statistics
    always_comb begin
        for (int i = 0; i < 4; i++) begin
            in_x[i] = int_tdata[i*16 +: 16];
            // Compute square in full precision Q16.16 to prevent overflow
            x2[i]   = $signed(in_x[i]) * $signed(in_x[i]);
        end
        
        // Adder Tree 1: Sum (Q...8)
        slice_sum = $signed(in_x[0]) + $signed(in_x[1]) + $signed(in_x[2]) + $signed(in_x[3]);
        
        // Adder Tree 0: Square Sum (Q...16)
        slice_sq_sum = $signed(x2[0]) + $signed(x2[1]) + $signed(x2[2]) + $signed(x2[3]);
    end

    // Helper variables for statistics calculation at TLAST
    logic signed [47:0] sum_all;
    logic signed [47:0] sq_sum_all;
    logic signed [15:0] mean_val;
    logic signed [31:0] mean_sq;
    logic signed [47:0] var_val_q16;
    logic signed [47:0] temp_var_q8;
    logic signed [15:0] var_val;

    always_comb begin
        sum_all    = (write_buf_sel == 0) ? (buf0_sum + slice_sum) : (buf1_sum + slice_sum);
        sq_sum_all = (write_buf_sel == 0) ? (buf0_sq_sum + slice_sq_sum) : (buf1_sq_sum + slice_sq_sum);
        
        // C = 8, dividing by 8 is shifting right by 3
        mean_val   = (sum_all >>> 3); // Extracts down to 16 bits
        mean_sq    = $signed(mean_val) * $signed(mean_val); // Q16.16 format
        
        var_val_q16 = (sq_sum_all >>> 3) - $signed(mean_sq); // Q...16 format
        
        // Convert Q...16 variance back to Q8.8
        temp_var_q8 = var_val_q16 >>> 8;
        if (var_val_q16 < 0) begin
            var_val = 0; // clamp negative variance
        end else if (temp_var_q8 > 48'h000000007FFF) begin
            var_val = 16'h7FFF; // clamp to max Q8.8
        end else begin
            var_val = temp_var_q8[15:0];
        end
    end

    // SRAM write-side control
    always_comb begin
        buf0_wen   = 1'b0;
        buf0_waddr = write_slice;
        buf0_wdata = int_tdata;
        buf1_wen   = 1'b0;
        buf1_waddr = write_slice;
        buf1_wdata = int_tdata;
        
        if (int_tvalid && int_tready) begin
            if (write_buf_sel == 0) begin
                buf0_wen = 1'b1;
            end else begin
                buf1_wen = 1'b1;
            end
        end
    end

    // Buffer Write / Stage 1 FSM (Online Statistics)
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            buf0_state    <= BUF_IDLE;
            buf1_state    <= BUF_IDLE;
            write_buf_sel <= 1'b0;
            write_slice   <= 1'b0;
            buf0_sum      <= '0;
            buf1_sum      <= '0;
            buf0_sq_sum   <= '0;
            buf1_sq_sum   <= '0;
            buf0_mean     <= '0;
            buf1_mean     <= '0;
            buf0_var      <= '0;
            buf1_var      <= '0;
        end else begin
            // Upstream Write handshake
            if (int_tvalid && int_tready) begin
                if (write_buf_sel == 0) begin
                    buf0_state <= BUF_WRITING;
                    if (write_slice == 0) begin
                        buf0_sum     <= slice_sum;
                        buf0_sq_sum  <= slice_sq_sum;
                        write_slice  <= 1'b1;
                    end else begin
                        buf0_mean    <= mean_val;
                        buf0_var     <= var_val;
                        
                        buf0_state    <= BUF_READY;
                        write_slice   <= 1'b0;
                        write_buf_sel <= 1'b1; // toggle write buffer
                    end
                end else begin
                    buf1_state <= BUF_WRITING;
                    if (write_slice == 0) begin
                        buf1_sum     <= slice_sum;
                        buf1_sq_sum  <= slice_sq_sum;
                        write_slice  <= 1'b1;
                    end else begin
                        buf1_mean    <= mean_val;
                        buf1_var     <= var_val;
                        
                        buf1_state    <= BUF_READY;
                        write_slice   <= 1'b0;
                        write_buf_sel <= 1'b0; // toggle write buffer
                    end
                end
            end
            
            // Post-read clear
            if (buf0_state == BUF_AFFINE && m_out_valid && m_out_ready && m_out_last && (read_buf_sel == 0)) begin
                buf0_state <= BUF_IDLE;
                buf0_sum   <= '0;
                buf0_sq_sum<= '0;
            end
            if (buf1_state == BUF_AFFINE && m_out_valid && m_out_ready && m_out_last && (read_buf_sel == 1)) begin
                buf1_state <= BUF_IDLE;
                buf1_sum   <= '0;
                buf1_sq_sum<= '0;
            end
            
            // Handle PLF Unit 4 transitions (RSQRT Bridge)
            if (buf0_state == BUF_READY && plf4_grant) begin
                buf0_state <= BUF_RSQRT;
            end
            if (buf1_state == BUF_READY && plf4_grant && (buf0_state != BUF_READY)) begin
                buf1_state <= BUF_RSQRT;
            end
            
            // Handle RSQRT response
            if (buf0_state == BUF_RSQRT && plf4_resp_valid) begin
                buf0_rsqrt <= plf4_resp_y;
                buf0_state <= BUF_AFFINE;
            end
            if (buf1_state == BUF_RSQRT && plf4_resp_valid) begin
                buf1_rsqrt <= plf4_resp_y;
                buf1_state <= BUF_AFFINE;
            end
        end
    end

    // PLF Unit 4 request generation
    always_comb begin
        plf4_req_valid = 1'b0;
        plf4_req_x     = '0;
        if (buf0_state == BUF_READY) begin
            plf4_req_valid = 1'b1;
            plf4_req_x     = buf0_var + 16'h0001;
        end else if (buf1_state == BUF_READY) begin
            plf4_req_valid = 1'b1;
            plf4_req_x     = buf1_var + 16'h0001;
        end
        
        if (plf4_req_x > 16'h1000) begin
            plf4_req_x = 16'h1000;
        end
    end

    // Read pipeline registers
    logic        rd_slice;   // 0 or 1
    logic        sram_rdata_valid;
    logic        sram_rdata_last;

    // SRAM Read controls
    assign buf0_ren   = (read_buf_sel == 0) && (buf0_state == BUF_AFFINE) && (!sram_rdata_valid || m_out_ready);
    assign buf0_raddr = rd_slice;

    assign buf1_ren   = (read_buf_sel == 1) && (buf1_state == BUF_AFFINE) && (!sram_rdata_valid || m_out_ready);
    assign buf1_raddr = rd_slice;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_slice         <= 1'b0;
            sram_rdata_valid <= 1'b0;
            sram_rdata_last  <= 1'b0;
            read_buf_sel     <= 1'b0;
        end else begin
            logic active_affine;
            active_affine = (read_buf_sel == 0) ? (buf0_state == BUF_AFFINE) : (buf1_state == BUF_AFFINE);

            if (active_affine) begin
                if (!sram_rdata_valid || m_out_ready) begin
                    if (sram_rdata_valid && sram_rdata_last) begin
                        sram_rdata_valid <= 1'b0;
                        sram_rdata_last  <= 1'b0;
                        rd_slice         <= 1'b0;
                    end else if (rd_slice == 1'b0) begin
                        sram_rdata_valid <= 1'b1;
                        sram_rdata_last  <= 1'b0;
                        rd_slice         <= 1'b1;
                    end else begin
                        sram_rdata_valid <= 1'b1;
                        sram_rdata_last  <= 1'b1;
                        rd_slice         <= 1'b0;
                    end
                end
            end else begin
                sram_rdata_valid <= 1'b0;
                sram_rdata_last  <= 1'b0;
                rd_slice         <= 1'b0;
            end

            // Toggle read buffer ONLY when the entire readout of the active buffer completes
            if (m_out_valid && m_out_ready && m_out_last) begin
                read_buf_sel <= ~read_buf_sel;
            end
        end
    end

    // Affine pipeline variables
    logic signed [15:0] active_data[0:3];
    logic signed [15:0] active_mean;
    logic signed [15:0] active_rsqrt;
    logic [63:0]        active_sram_rdata;
    assign active_sram_rdata = (read_buf_sel == 0) ? buf0_rdata : buf1_rdata;
    assign active_mean       = (read_buf_sel == 0) ? buf0_mean : buf1_mean;
    assign active_rsqrt      = (read_buf_sel == 0) ? buf0_rsqrt : buf1_rsqrt;
    
    always_comb begin
        for (int i = 0; i < 4; i++) begin
            active_data[i] = active_sram_rdata[i*16 +: 16];
        end
    end

    assign m_out_valid = sram_rdata_valid;
    assign m_out_last  = sram_rdata_last;

    // Streaming Affine calculation: y = (x - mean) * rsqrt * gamma + beta
    always_comb begin
        m_out_data = '0;
        for (int i = 0; i < 4; i++) begin
            logic signed [15:0] diff;
            logic signed [15:0] norm_val;
            logic signed [15:0] scale_val;
            logic signed [15:0] gamma_val;
            logic signed [15:0] beta_val;
            
            diff       = active_data[i] - active_mean;
            norm_val   = fp_mul(diff, active_rsqrt);
            
            gamma_val  = in_gamma[i*16 +: 16];
            beta_val   = in_beta[i*16 +: 16];
            
            scale_val  = fp_mul(norm_val, gamma_val);
            m_out_data[i*16 +: 16] = scale_val + beta_val;
        end
    end

    // --------------------------------------------------------------------------
    // Output skid buffer
    // --------------------------------------------------------------------------
    skid_buffer #(.DATA_WIDTH(65)) u_out_skid (
        .clk      (clk),       .rst_n   (rst_n),
        .s_valid  (m_out_valid), .s_ready (m_out_ready),
        .s_data   ({m_out_last, m_out_data}), .s_last (1'b0),
        .m_valid  (m_axis_tvalid), .m_ready (m_axis_tready),
        .m_data   ({m_axis_tlast, m_axis_tdata}), .m_last (/* unused */)
    );

endmodule
