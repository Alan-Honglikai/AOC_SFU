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
    input  logic                    plf4_grant,      // arbiter grants PLF4 access
    input  logic                    plf4_resp_valid,
    input  logic signed [15:0]      plf4_resp_y
);

    import sfu_pkg::*;

    // -----------------------------------------------------------------------
    // Q8.8 Ceiling function
    // -----------------------------------------------------------------------
    function automatic signed [15:0] q8_8_ceil(input signed [15:0] val);
        logic [7:0] frac_part;
        logic signed [15:0] int_part;
        begin
            int_part  = val >>> 8;
            frac_part = val[7:0];
            if (frac_part != 8'h00)
                q8_8_ceil = (int_part + 1) <<< 8;
            else
                q8_8_ceil = int_part <<< 8;
        end
    endfunction

    // -----------------------------------------------------------------------
    // 4-segment LPW Pow2 approximation for F in [0, 1)
    // -----------------------------------------------------------------------
    function automatic signed [15:0] lpw_pow2_frac(input logic [7:0] F);
        logic [1:0] seg;
        logic [7:0] frac_scaled;
        logic signed [15:0] k, r, prod;
        begin
            seg           = F[7:6];
            frac_scaled   = {F[5:0], 2'b00};
            k             = LPW_LUT_K[seg];
            r             = LPW_LUT_R[seg];
            prod          = fp_mul({8'h00, frac_scaled}, k);
            lpw_pow2_frac = prod + r;
        end
    endfunction

    // -----------------------------------------------------------------------
    // Complete 2^x for x <= 0
    // -----------------------------------------------------------------------
    function automatic signed [15:0] pow2_approx(input signed [15:0] x);
        logic signed [15:0] I;
        logic [7:0] F;
        logic signed [15:0] frac_val;
        logic [3:0] shift_amt;
        begin
            I           = x >>> 8;
            F           = x[7:0];
            frac_val    = lpw_pow2_frac(F);
            shift_amt   = (-I > 15) ? 4'd15 : -I;
            pow2_approx = frac_val >>> shift_amt;
        end
    endfunction

    // -----------------------------------------------------------------------
    // FSM state encoding
    // -----------------------------------------------------------------------
    typedef enum logic [2:0] {
        BUF_IDLE    = 3'd0,
        BUF_WRITING = 3'd1,
        BUF_READY   = 3'd2,
        BUF_DIV     = 3'd3,
        BUF_READING = 3'd4
    } buf_state_t;

    // -----------------------------------------------------------------------
    // Ping-Pong SRAM instances (dual-port block RAM, 2 entries of 64-bit each)
    // -----------------------------------------------------------------------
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

    // -----------------------------------------------------------------------
    // Buffer metadata registers
    // -----------------------------------------------------------------------
    logic signed [15:0] buf0_sum,  buf1_sum;   // accumulated sum Q8.8
    logic signed [15:0] buf0_m,    buf1_m;     // overall final max
    logic signed [15:0] buf0_m0,   buf1_m0;    // stored slice 0 max
    buf_state_t         buf0_state, buf1_state;
    logic signed [15:0] buf0_recip, buf1_recip;

    logic write_buf_sel;  // 0 = writing buf0, 1 = writing buf1
    logic write_slice;    // 0 = first slice, 1 = second slice

    // Forward declared to avoid compilation errors
    logic        read_buf_sel;
    logic        m_out_valid;
    logic        m_out_ready;
    logic        m_out_last;
    logic [63:0] m_out_data;

    // -----------------------------------------------------------------------
    // Input skid buffer  (s_axis -> int_)
    // -----------------------------------------------------------------------
    logic        int_tvalid, int_tready;
    logic [63:0] int_tdata;
    logic        int_tlast;

    skid_buffer #(.DATA_WIDTH(65)) u_in_skid (
        .clk     (clk), .rst_n   (rst_n),
        .s_valid (s_axis_tvalid),
        .s_ready (s_axis_tready),
        .s_data  ({s_axis_tlast, s_axis_tdata}),
        .s_last  (1'b0),
        .m_valid (int_tvalid),
        .m_ready (int_tready),
        .m_data  ({int_tlast, int_tdata}),
        .m_last  (/* unused */)
    );

    // int_tready: accept new data only when write-side buffer has room
    assign int_tready = (write_buf_sel == 0) ? (buf0_state == BUF_IDLE || buf0_state == BUF_WRITING) :
                                               (buf1_state == BUF_IDLE || buf1_state == BUF_WRITING);

    // -----------------------------------------------------------------------
    // Combinational: decode incoming slice and compute exponent values
    // -----------------------------------------------------------------------
    logic signed [15:0] in_x[0:3];
    logic signed [15:0] max_in_slice, max_in_slice_ceil;
    logic signed [15:0] m_old, m_new, diff_m;
    logic [3:0]         shift_diff;
    logic               buf0_req_active, buf1_req_active;

    always_comb begin
        for (int i = 0; i < 4; i++)
            in_x[i] = int_tdata[i*16 +: 16];

        max_in_slice = in_x[0];
        for (int i = 1; i < 4; i++)
            if ($signed(in_x[i]) > $signed(max_in_slice))
                max_in_slice = in_x[i];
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

    // SRAM write-side control
    always_comb begin
        buf0_wen   = 1'b0;
        buf0_waddr = write_slice;
        buf0_wdata = '0;
        buf1_wen   = 1'b0;
        buf1_waddr = write_slice;
        buf1_wdata = '0;
        
        for (int i = 0; i < 4; i++) begin
            buf0_wdata[i*16 +: 16] = pow2_vals[i];
            buf1_wdata[i*16 +: 16] = pow2_vals[i];
        end
        
        if (int_tvalid && int_tready) begin
            if (write_buf_sel == 0) begin
                buf0_wen = 1'b1;
            end else begin
                buf1_wen = 1'b1;
            end
        end
    end

    // --------------------------------------------------------------------------
    // Buffer Write / Update FSM
    // --------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            buf0_state    <= BUF_IDLE;
            buf1_state    <= BUF_IDLE;
            write_buf_sel <= 1'b0;
            write_slice   <= 1'b0;
            buf0_m        <= MIN_FIXED;
            buf1_m        <= MIN_FIXED;
            buf0_m0       <= MIN_FIXED;
            buf1_m0       <= MIN_FIXED;
            buf0_sum      <= '0;
            buf1_sum      <= '0;
        end else begin
            // Upstream Write handshake
            if (int_tvalid && int_tready) begin
                if (write_buf_sel == 0) begin
                    buf0_state <= BUF_WRITING;
                    buf0_m     <= m_new;

                    if (write_slice == 0) begin
                        buf0_m0     <= m_new; // Store slice 0 max
                        buf0_sum    <= slice_sum;
                        write_slice <= 1'b1;
                    end else begin
                        if (m_new > buf0_m0) begin
                            buf0_sum <= (buf0_sum >>> shift_diff) + slice_sum;
                        end else begin
                            buf0_sum <= buf0_sum + slice_sum;
                        end
                        buf0_state    <= BUF_READY;
                        write_slice   <= 1'b0;
                        write_buf_sel <= 1'b1;
                    end
                end else begin
                    buf1_state <= BUF_WRITING;
                    buf1_m     <= m_new;

                    if (write_slice == 0) begin
                        buf1_m0     <= m_new; // Store slice 0 max
                        buf1_sum    <= slice_sum;
                        write_slice <= 1'b1;
                    end else begin
                        if (m_new > buf1_m0) begin
                            buf1_sum <= (buf1_sum >>> shift_diff) + slice_sum;
                        end else begin
                            buf1_sum <= buf1_sum + slice_sum;
                        end
                        buf1_state    <= BUF_READY;
                        write_slice   <= 1'b0;
                        write_buf_sel <= 1'b0;
                    end
                end
            end

            // Post-read clear
            if (buf0_state == BUF_READING && m_out_valid && m_out_ready && m_out_last && (read_buf_sel == 0)) begin
                buf0_state <= BUF_IDLE;
                buf0_m     <= MIN_FIXED;
                buf0_m0    <= MIN_FIXED;
                buf0_sum   <= '0;
            end
            if (buf1_state == BUF_READING && m_out_valid && m_out_ready && m_out_last && (read_buf_sel == 1)) begin
                buf1_state <= BUF_IDLE;
                buf1_m     <= MIN_FIXED;
                buf1_m0    <= MIN_FIXED;
                buf1_sum   <= '0;
            end

            // Transition BUF_READY -> BUF_DIV when arbiter grants PLF4 request
            if (buf0_state == BUF_READY && plf4_grant) begin
                buf0_state <= BUF_DIV;
            end
            if (buf1_state == BUF_READY && plf4_grant && (buf0_state != BUF_READY)) begin
                buf1_state <= BUF_DIV;
            end

            // Handle reciprocal response from PLF Unit 4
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

    // --------------------------------------------------------------------------
    // Shared PLF4 Request logic
    // plf4_req_valid stays asserted until plf4_grant is received
    // --------------------------------------------------------------------------
    always_comb begin
        plf4_req_valid  = 1'b0;
        plf4_req_x      = '0;
        buf0_req_active = 1'b0;
        buf1_req_active = 1'b0;
        if (buf0_state == BUF_READY) begin
            plf4_req_valid  = 1'b1;
            plf4_req_x      = buf0_sum;
            buf0_req_active = 1'b1;
        end else if (buf1_state == BUF_READY) begin
            plf4_req_valid  = 1'b1;
            plf4_req_x      = buf1_sum;
            buf1_req_active = 1'b1;
        end
    end

    // --------------------------------------------------------------------------
    logic        rd_slice;   // 0 or 1
    logic        sram_rdata_valid;
    logic        sram_rdata_last;

    // SRAM Read controls
    assign buf0_ren   = (read_buf_sel == 0) && (buf0_state == BUF_READING) && (!sram_rdata_valid || m_out_ready);
    assign buf0_raddr = rd_slice;

    assign buf1_ren   = (read_buf_sel == 1) && (buf1_state == BUF_READING) && (!sram_rdata_valid || m_out_ready);
    assign buf1_raddr = rd_slice;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_slice         <= 1'b0;
            sram_rdata_valid <= 1'b0;
            sram_rdata_last  <= 1'b0;
            read_buf_sel     <= 1'b0;
        end else begin
            logic active_reading;
            active_reading = (read_buf_sel == 0) ? (buf0_state == BUF_READING) : (buf1_state == BUF_READING);

            if (active_reading) begin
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

    // Read scaling calculations
    logic [3:0]         active_shift_diff;
    logic signed [15:0] active_m, active_m0;
    assign active_m  = (read_buf_sel == 0) ? buf0_m  : buf1_m;
    assign active_m0 = (read_buf_sel == 0) ? buf0_m0 : buf1_m0;

    logic signed [15:0] diff_m_rd;
    assign diff_m_rd = active_m - active_m0;
    assign active_shift_diff = (diff_m_rd >>> 8 > 15) ? 4'd15 : (diff_m_rd[11:8]);


    logic signed [15:0] active_data[0:3];
    logic [63:0]        active_sram_rdata;
    logic signed [15:0] active_recip;

    assign active_sram_rdata = (read_buf_sel == 0) ? buf0_rdata : buf1_rdata;
    assign active_recip      = (read_buf_sel == 0) ? buf0_recip : buf1_recip;

    always_comb begin
        for (int i = 0; i < 4; i++) begin
            logic signed [15:0] raw_val;
            raw_val = active_sram_rdata[i*16 +: 16];
            if (m_out_last) begin // slice 1
                active_data[i] = raw_val;
            end else begin // slice 0
                active_data[i] = raw_val >>> active_shift_diff;
            end
        end
    end

    assign m_out_valid = sram_rdata_valid;
    assign m_out_last  = sram_rdata_last;

    // Output calculation: multiply scale-adjusted values by reciprocal
    always_comb begin
        m_out_data = '0;
        for (int i = 0; i < 4; i++) begin
            m_out_data[i*16 +: 16] = fp_mul(active_data[i], active_recip);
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
