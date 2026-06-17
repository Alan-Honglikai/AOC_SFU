`timescale 1ns/1ps

module softmax_sfu (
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
    
    // Interface to Shared PLF Unit 4 (for 1/x)
    output logic                    plf4_req_valid,
    output logic signed [15:0]      plf4_req_x,
    input  logic                    plf4_resp_valid,
    input  logic signed [15:0]      plf4_resp_y
);

    import sfu_pkg::*;

    // Q8.8 Ceiling function
    function automatic signed [15:0] q8_8_ceil(input signed [15:0] val);
        logic [7:0] frac_part;
        logic signed [15:0] int_part;
        begin
            int_part = val >>> 8;
            frac_part = val[7:0];
            if (frac_part != 8'h00) begin
                q8_8_ceil = (int_part + 1) <<< 8;
            end else begin
                q8_8_ceil = int_part <<< 8;
            end
        end
    endfunction

    // 4-segment LPW Pow2 approximation for F in [0, 1)
    function automatic signed [15:0] lpw_pow2_frac(input logic [7:0] F);
        logic [1:0] seg;
        logic [7:0] frac_scaled;
        logic signed [15:0] k, r;
        logic signed [15:0] prod;
        begin
            seg = F[7:6];
            frac_scaled = {F[5:0], 2'b00};
            k = LPW_LUT_K[seg];
            r = LPW_LUT_R[seg];
            prod = fp_mul({8'h00, frac_scaled}, k);
            lpw_pow2_frac = prod + r;
        end
    endfunction

    // Complete 2^x computation for x <= 0
    function automatic signed [15:0] pow2_approx(input signed [15:0] x);
        logic signed [15:0] I;
        logic [7:0] F;
        logic signed [15:0] frac_val;
        logic [3:0] shift_amt;
        begin
            I = x >>> 8;
            F = x[7:0];
            frac_val = lpw_pow2_frac(F);
            // shift left by I (since I <= 0, this is a right shift by -I)
            shift_amt = (-I > 15) ? 15 : -I;
            pow2_approx = frac_val >>> shift_amt;
        end
    endfunction

    // Ping-Pong Buffer structure (size 8 elements each)
    typedef enum logic [2:0] {
        BUF_IDLE    = 3'd0,
        BUF_WRITING = 3'd1,
        BUF_READY   = 3'd2,
        BUF_DIV     = 3'd3,
        BUF_READING = 3'd4
    } buf_state_t;

    // Buffers and status
    logic signed [15:0] buf0_data[0:7];
    logic signed [15:0] buf1_data[0:7];
    logic signed [15:0] buf0_sum;
    logic signed [15:0] buf1_sum;
    logic signed [15:0] buf0_m;
    logic signed [15:0] buf1_m;
    buf_state_t         buf0_state;
    buf_state_t         buf1_state;

    // Buffer selection pointers
    logic write_buf_sel; // 0 or 1
    logic read_buf_sel;  // 0 or 1
    
    // Reciprocal registers
    logic signed [15:0] buf0_recip;
    logic signed [15:0] buf1_recip;

    // Slice counter for writing: 0 or 1 (since vector length is 8 and we write 4 elements per cycle)
    logic write_slice;

    // Handshake logic
    assign s_axis_tready = (write_buf_sel == 0) ? (buf0_state == BUF_IDLE || buf0_state == BUF_WRITING) :
                                                  (buf1_state == BUF_IDLE || buf1_state == BUF_WRITING);

    // Temp variables for incoming slice
    logic signed [15:0] in_x[0:3];
    logic signed [15:0] max_in_slice;
    logic signed [15:0] max_in_slice_ceil;
    logic signed [15:0] m_old;
    logic signed [15:0] m_new;
    logic signed [15:0] diff_m; // integer difference
    logic [3:0]         shift_diff;
    logic         buf0_req_active;
    logic         buf1_req_active;

    always_comb begin
        for (int i = 0; i < 4; i++) begin
            in_x[i] = s_axis_tdata[i*16 +: 16];
        end
        
        // Find max of the 4 inputs
        max_in_slice = in_x[0];
        for (int i = 1; i < 4; i++) begin
            if (in_x[i] > max_in_slice) begin
                max_in_slice = in_x[i];
            end
        end
        max_in_slice_ceil = q8_8_ceil(max_in_slice);
        
        m_old = (write_buf_sel == 0) ? buf0_m : buf1_m;
        
        // Determine new max
        if (write_slice == 0) begin
            m_new = max_in_slice_ceil;
        end else begin
            m_new = (max_in_slice_ceil > m_old) ? max_in_slice_ceil : m_old;
        end
        
        diff_m = m_new - m_old;
        shift_diff = (diff_m >>> 8 > 15) ? 15 : (diff_m >>> 8);
    end

    // Compute pow2 values for the incoming slice relative to m_new
    logic signed [15:0] pow2_vals[0:3];
    logic signed [15:0] slice_sum;
    always_comb begin
        slice_sum = '0;
        for (int i = 0; i < 4; i++) begin
            pow2_vals[i] = pow2_approx(in_x[i] - m_new);
            slice_sum = slice_sum + pow2_vals[i];
        end
    end

    // Buffer Write / Update FSM
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            buf0_state  <= BUF_IDLE;
            buf1_state  <= BUF_IDLE;
            write_buf_sel <= 1'b0;
            write_slice   <= 1'b0;
            buf0_m        <= MIN_FIXED;
            buf1_m        <= MIN_FIXED;
            buf0_sum      <= '0;
            buf1_sum      <= '0;
            for (int i = 0; i < 8; i++) begin
                buf0_data[i] <= '0;
                buf1_data[i] <= '0;
            end
        end else begin
            // Upstream Write handshake
            if (s_axis_tvalid && s_axis_tready) begin
                if (write_buf_sel == 0) begin
                    buf0_state <= BUF_WRITING;
                    buf0_m     <= m_new;
                    
                    if (write_slice == 0) begin
                        // First slice
                        buf0_data[0] <= pow2_vals[0];
                        buf0_data[1] <= pow2_vals[1];
                        buf0_data[2] <= pow2_vals[2];
                        buf0_data[3] <= pow2_vals[3];
                        buf0_sum     <= slice_sum;
                        write_slice  <= 1'b1;
                    end else begin
                        // Second slice (tlast should be high)
                        // Scale previous 4 elements if max changed
                        if (m_new > m_old) begin
                            buf0_data[0] <= buf0_data[0] >>> shift_diff;
                            buf0_data[1] <= buf0_data[1] >>> shift_diff;
                            buf0_data[2] <= buf0_data[2] >>> shift_diff;
                            buf0_data[3] <= buf0_data[3] >>> shift_diff;
                            buf0_sum     <= (buf0_sum >>> shift_diff) + slice_sum;
                        end else begin
                            buf0_sum     <= buf0_sum + slice_sum;
                        end
                        buf0_data[4] <= pow2_vals[0];
                        buf0_data[5] <= pow2_vals[1];
                        buf0_data[6] <= pow2_vals[2];
                        buf0_data[7] <= pow2_vals[3];
                        
                        buf0_state    <= BUF_READY;
                        write_slice   <= 1'b0;
                        write_buf_sel <= 1'b1; // toggle write buffer
                    end
                end else begin
                    buf1_state <= BUF_WRITING;
                    buf1_m     <= m_new;
                    
                    if (write_slice == 0) begin
                        buf1_data[0] <= pow2_vals[0];
                        buf1_data[1] <= pow2_vals[1];
                        buf1_data[2] <= pow2_vals[2];
                        buf1_data[3] <= pow2_vals[3];
                        buf1_sum     <= slice_sum;
                        write_slice  <= 1'b1;
                    end else begin
                        if (m_new > m_old) begin
                            buf1_data[0] <= buf1_data[0] >>> shift_diff;
                            buf1_data[1] <= buf1_data[1] >>> shift_diff;
                            buf1_data[2] <= buf1_data[2] >>> shift_diff;
                            buf1_data[3] <= buf1_data[3] >>> shift_diff;
                            buf1_sum     <= (buf1_sum >>> shift_diff) + slice_sum;
                        end else begin
                            buf1_sum     <= buf1_sum + slice_sum;
                        end
                        buf1_data[4] <= pow2_vals[0];
                        buf1_data[5] <= pow2_vals[1];
                        buf1_data[6] <= pow2_vals[2];
                        buf1_data[7] <= pow2_vals[3];
                        
                        buf1_state    <= BUF_READY;
                        write_slice   <= 1'b0;
                        write_buf_sel <= 1'b0; // toggle write buffer
                    end
                end
            end
            
            // Post-read clear
            if (buf0_state == BUF_READING && m_axis_tvalid && m_axis_tready && m_axis_tlast) begin
                buf0_state <= BUF_IDLE;
                buf0_m     <= MIN_FIXED;
                buf0_sum   <= '0;
            end
            if (buf1_state == BUF_READING && m_axis_tvalid && m_axis_tready && m_axis_tlast) begin
                buf1_state <= BUF_IDLE;
                buf1_m     <= MIN_FIXED;
                buf1_sum   <= '0;
            end
            
            // Handle division transitions
            if (buf0_state == BUF_READY && buf0_req_active) begin
                buf0_state <= BUF_DIV;
            end
            if (buf1_state == BUF_READY && buf1_req_active) begin
                buf1_state <= BUF_DIV;
            end
            
            // Handle reciprocal outputs
            if (buf0_state == BUF_DIV && plf4_resp_valid) begin
                buf0_recip <= plf4_resp_y;
                buf0_state <= BUF_READING;
            end
            if (buf1_state == BUF_DIV && plf4_resp_valid) begin
                buf1_recip <= plf4_resp_y;
                buf1_state <= BUF_READING;
            end
        end
    end

    // Shared PLF Request logic
    // We send request when one of the buffers is in BUF_READY state
    always_comb begin
        plf4_req_valid = 1'b0;
        plf4_req_x     = '0;
        buf0_req_active = 1'b0;
        buf1_req_active = 1'b0;
        if (buf0_state == BUF_READY) begin
            plf4_req_valid = 1'b1;
            plf4_req_x     = buf0_sum;
            buf0_req_active = 1'b1;
        end else if (buf1_state == BUF_READY) begin
            plf4_req_valid = 1'b1;
            plf4_req_x     = buf1_sum;
            buf1_req_active = 1'b1;
        end
    end


    // Master Readout / Division FSM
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

    // Output Data Generation
    logic signed [15:0] active_buf_data[0:3];
    logic signed [15:0] active_recip;
    
    always_comb begin
        m_axis_tvalid = 1'b0;
        m_axis_tdata  = '0;
        m_axis_tlast  = 1'b0;
        active_recip  = '0;
        for (int i = 0; i < 4; i++) active_buf_data[i] = '0;
        
        if (read_buf_sel == 0 && buf0_state == BUF_READING) begin
            m_axis_tvalid = 1'b1;
            active_recip  = buf0_recip;
            m_axis_tlast  = read_slice;
            if (read_slice == 0) begin
                for (int i = 0; i < 4; i++) active_buf_data[i] = buf0_data[i];
            end else begin
                for (int i = 0; i < 4; i++) active_buf_data[i] = buf0_data[i+4];
            end
        end else if (read_buf_sel == 1 && buf1_state == BUF_READING) begin
            m_axis_tvalid = 1'b1;
            active_recip  = buf1_recip;
            m_axis_tlast  = read_slice;
            if (read_slice == 0) begin
                for (int i = 0; i < 4; i++) active_buf_data[i] = buf1_data[i];
            end else begin
                for (int i = 0; i < 4; i++) active_buf_data[i] = buf1_data[i+4];
            end
        end
        
        // Compute output: multiply unnormalized exponentials by reciprocal
        for (int i = 0; i < 4; i++) begin
            m_axis_tdata[i*16 +: 16] = fp_mul(active_buf_data[i], active_recip);
        end
    end

endmodule
