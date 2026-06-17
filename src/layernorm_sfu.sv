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

    // Buffers and status
    logic signed [15:0] buf0_data[0:7];
    logic signed [15:0] buf1_data[0:7];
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

    // Handshake logic
    assign s_axis_tready = (write_buf_sel == 0) ? (buf0_state == BUF_IDLE || buf0_state == BUF_WRITING) :
                                                  (buf1_state == BUF_IDLE || buf1_state == BUF_WRITING);

    // Temporary variables for incoming slice
    logic signed [15:0] in_x[0:3];
    logic signed [31:0] x2[0:3];     // Q16.16 format
    logic signed [47:0] slice_sum;
    logic signed [47:0] slice_sq_sum;

    // Parallel Adder Trees for statistics
    always_comb begin
        for (int i = 0; i < 4; i++) begin
            in_x[i] = s_axis_tdata[i*16 +: 16];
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
            for (int i = 0; i < 8; i++) begin
                buf0_data[i] <= '0;
                buf1_data[i] <= '0;
            end
        end else begin
            // Upstream Write handshake
            if (s_axis_tvalid && s_axis_tready) begin
                if (write_buf_sel == 0) begin
                    buf0_state <= BUF_WRITING;
                    if (write_slice == 0) begin
                        buf0_data[0] <= in_x[0];
                        buf0_data[1] <= in_x[1];
                        buf0_data[2] <= in_x[2];
                        buf0_data[3] <= in_x[3];
                        buf0_sum     <= slice_sum;
                        buf0_sq_sum  <= slice_sq_sum;
                        write_slice  <= 1'b1;
                    end else begin
                        buf0_data[4] <= in_x[0];
                        buf0_data[5] <= in_x[1];
                        buf0_data[6] <= in_x[2];
                        buf0_data[7] <= in_x[3];
                        buf0_mean    <= mean_val;
                        buf0_var     <= var_val;
                        
                        buf0_state    <= BUF_READY;
                        write_slice   <= 1'b0;
                        write_buf_sel <= 1'b1; // toggle write buffer
                    end
                end else begin
                    buf1_state <= BUF_WRITING;
                    if (write_slice == 0) begin
                        buf1_data[0] <= in_x[0];
                        buf1_data[1] <= in_x[1];
                        buf1_data[2] <= in_x[2];
                        buf1_data[3] <= in_x[3];
                        buf1_sum     <= slice_sum;
                        buf1_sq_sum  <= slice_sq_sum;
                        write_slice  <= 1'b1;
                    end else begin
                        buf1_data[4] <= in_x[0];
                        buf1_data[5] <= in_x[1];
                        buf1_data[6] <= in_x[2];
                        buf1_data[7] <= in_x[3];
                        buf1_mean    <= mean_val;
                        buf1_var     <= var_val;
                        
                        buf1_state    <= BUF_READY;
                        write_slice   <= 1'b0;
                        write_buf_sel <= 1'b0; // toggle write buffer
                    end
                end
            end
            
            // Post-read clear
            if (buf0_state == BUF_AFFINE && m_axis_tvalid && m_axis_tready && m_axis_tlast) begin
                buf0_state <= BUF_IDLE;
                buf0_sum   <= '0;
                buf0_sq_sum<= '0;
            end
            if (buf1_state == BUF_AFFINE && m_axis_tvalid && m_axis_tready && m_axis_tlast) begin
                buf1_state <= BUF_IDLE;
                buf1_sum   <= '0;
                buf1_sq_sum<= '0;
            end
            
            // Handle PLF Unit 4 transitions (RSQRT Bridge)
            // Transition directly if the buffer is READY and we are granting plf4_req
            if (buf0_state == BUF_READY) begin
                buf0_state <= BUF_RSQRT;
            end
            if (buf1_state == BUF_READY && buf0_state != BUF_READY) begin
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
            // Add epsilon to prevent division by zero: in Q8.8, 16'h0001 is 1/256
            plf4_req_x     = buf0_var + 16'h0001;
        end else if (buf1_state == BUF_READY) begin
            plf4_req_valid = 1'b1;
            plf4_req_x     = buf1_var + 16'h0001;
        end
        
        // Clamp plf4_req_x to 16.0 (16'h1000) to prevent out-of-bounds negative extrapolation
        if (plf4_req_x > 16'h1000) begin
            plf4_req_x = 16'h1000;
        end
    end

    // Stage 2: Readout / Streaming Affine Datapath
    logic read_slice; // 0 or 1
    
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            read_buf_sel <= 1'b0;
            read_slice   <= 1'b0;
        end else begin
            if (m_axis_tvalid && m_axis_tready) begin
                if (read_slice == 0) begin
                    read_slice <= 1'b1;
                end else begin
                    read_slice   <= 1'b0;
                    read_buf_sel <= ~read_buf_sel; // toggle readout buffer
                end
            end
        end
    end

    // Affine pipeline variables
    logic signed [15:0] active_data[0:3];
    logic signed [15:0] active_mean;
    logic signed [15:0] active_rsqrt;
    
    always_comb begin
        m_axis_tvalid = 1'b0;
        m_axis_tdata  = '0;
        m_axis_tlast  = 1'b0;
        active_mean   = '0;
        active_rsqrt  = '0;
        for (int i = 0; i < 4; i++) active_data[i] = '0;
        
        if (read_buf_sel == 0 && buf0_state == BUF_AFFINE) begin
            m_axis_tvalid = 1'b1;
            active_mean   = buf0_mean;
            active_rsqrt  = buf0_rsqrt;
            m_axis_tlast  = read_slice;
            if (read_slice == 0) begin
                for (int i = 0; i < 4; i++) active_data[i] = buf0_data[i];
            end else begin
                for (int i = 0; i < 4; i++) active_data[i] = buf0_data[i+4];
            end
        end else if (read_buf_sel == 1 && buf1_state == BUF_AFFINE) begin
            m_axis_tvalid = 1'b1;
            active_mean   = buf1_mean;
            active_rsqrt  = buf1_rsqrt;
            m_axis_tlast  = read_slice;
            if (read_slice == 0) begin
                for (int i = 0; i < 4; i++) active_data[i] = buf1_data[i];
            end else begin
                for (int i = 0; i < 4; i++) active_data[i] = buf1_data[i+4];
            end
        end
        
        // Streaming Affine calculation: y = (x - mean) * rsqrt * gamma + beta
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
            m_axis_tdata[i*16 +: 16] = scale_val + beta_val;
        end
    end

endmodule
