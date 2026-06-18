`timescale 1ns/1ps

module plf_unit_shared (
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic                    in_valid,
    input  logic                    mode, // 0 for Softmax (1/x), 1 for LayerNorm (1/sqrt(x))
    input  logic signed [15:0]      in_x,

    // Handshake: HIGH when this unit can accept a new input.
    // LOW when the 2-cycle pipeline is fully occupied (both stages busy).
    output logic                    in_ready,

    output logic                    out_valid,
    output logic signed [15:0]      out_y
);

    import sfu_pkg::*;

    // Stage 1 registers
    logic        s1_valid;
    logic        s1_mode;
    logic signed [15:0] s1_x;
    logic signed [15:0] s1_b;
    logic signed [15:0] s1_k;
    logic signed [15:0] s1_r;

    // Stage 1: Interval Search & LUT Fetch
    logic [PLF4_NUM_INTERVALS-1:0] cmp;
    logic [3:0] idx; // Needs 4 bits to prevent sum overflow (max 8)
    logic signed [15:0] b_selected;
    logic signed [15:0] k_selected;
    logic signed [15:0] r_selected;

    // Parallel comparison with boundaries (excluding PLF4_BOUNDS[0], which is handled by clamping)
    // Intervals are:
    // 0: [PLF4_BOUNDS[0], PLF4_BOUNDS[1])
    // 1: [PLF4_BOUNDS[1], PLF4_BOUNDS[2])
    // ...
    // 7: [PLF4_BOUNDS[7], PLF4_BOUNDS[8])
    generate
        for (genvar i = 0; i < PLF4_NUM_INTERVALS; i++) begin : cmp_gen
            assign cmp[i] = (in_x >= PLF4_BOUNDS[i+1]);
        end
    endgenerate

    // Find interval index by summing comparison bits
    always_comb begin
        idx = 4'd0;
        for (int i = 0; i < PLF4_NUM_INTERVALS; i++) begin
            idx = idx + cmp[i];
        end
        // Clamp to valid range [0, 7]
        if (idx >= PLF4_NUM_INTERVALS) begin
            idx = PLF4_NUM_INTERVALS - 1;
        end
    end

    // LUT Fetching based on mode
    always_comb begin
        // The boundaries are identical for both modes
        b_selected = PLF4_BOUNDS[idx];
        
        if (mode == 1'b0) begin
            // Softmax 1/x mode
            k_selected = PLF4_DIV_K[idx];
            r_selected = PLF4_DIV_R[idx];
        end else begin
            // LayerNorm 1/sqrt(x) mode
            k_selected = PLF4_RSQRT_K[idx];
            r_selected = PLF4_RSQRT_R[idx];
        end
    end

    // Stage 1 Registers
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s1_valid <= 1'b0;
            s1_mode  <= 1'b0;
            s1_x     <= '0;
            s1_b     <= '0;
            s1_k     <= '0;
            s1_r     <= '0;
        end else begin
            s1_valid <= in_valid;
            s1_mode  <= mode;
            s1_x     <= in_x;
            s1_b     <= b_selected;
            s1_k     <= k_selected;
            s1_r     <= r_selected;
        end
    end

    // Stage 2: MAC Pipeline
    logic signed [15:0] x_minus_b;
    logic signed [15:0] prod;
    logic signed [15:0] y_calc;

    assign x_minus_b = s1_x - s1_b;

    // Use our Q8.8 fixed-point multiplication helper from sfu_pkg
    assign prod   = fp_mul(x_minus_b, s1_k);
    assign y_calc = prod + s1_r;

    // Stage 2 Registers
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            out_y     <= '0;
        end else begin
            out_valid <= s1_valid;
            if (s1_valid) begin
                out_y <= y_calc;
            end else begin
                out_y <= '0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // in_ready: HIGH when the pipeline can accept a new input.
    //   - Stage 1 is empty (!s1_valid):           always ready.
    //   - Stage 1 is occupied but stage 2 is free: the s1 entry will drain into
    //     s2 on the next cycle, so we can still accept a new entry into s1.
    //   - Both stages occupied:                   NOT ready (would overwrite s1).
    // -------------------------------------------------------------------------
    assign in_ready = !s1_valid | !out_valid;

endmodule
