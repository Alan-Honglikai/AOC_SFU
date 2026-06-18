`timescale 1ns/1ps

module plf_unit_gelu (
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic                    en, // clock enable / pipeline control
    input  logic                    in_valid,
    input  logic signed [15:0]      in_x,
    
    output logic                    out_valid,
    output logic signed [15:0]      out_y
);

    import sfu_pkg::*;

    // Stage 1 registers
    logic               s1_valid;
    logic signed [15:0] s1_x;
    logic signed [15:0] s1_b;
    logic signed [15:0] s1_k;
    logic signed [15:0] s1_r;

    // Stage 1: Interval Search & LUT Fetch
    logic [12:0] cmp;
    logic [12:0] one_hot;
    logic [3:0]  idx; // 14 intervals, so index ranges from 0 to 13
    
    logic signed [15:0] b_selected;
    logic signed [15:0] k_selected;
    logic signed [15:0] r_selected;

    // Parallel comparison with boundaries (BOUNDS[1] to BOUNDS[13])
    generate
        for (genvar i = 0; i < 13; i++) begin : cmp_gen
            assign cmp[i] = (in_x >= GELU_UNIFIED_BOUNDS[i+1]);
        end
    endgenerate

    // Thermometer to one-hot transition encoder
    always_comb begin
        one_hot[0] = cmp[0] && !cmp[1];
        for (int i = 1; i < 12; i++) begin
            one_hot[i] = cmp[i] && !cmp[i+1];
        end
        one_hot[12] = cmp[12];
    end

    // One-hot to binary index lookup
    always_comb begin
        unique case (1'b1)
            one_hot[12]: idx = 4'd13;
            one_hot[11]: idx = 4'd12;
            one_hot[10]: idx = 4'd11;
            one_hot[9] : idx = 4'd10;
            one_hot[8] : idx = 4'd9;
            one_hot[7] : idx = 4'd8;
            one_hot[6] : idx = 4'd7;
            one_hot[5] : idx = 4'd6;
            one_hot[4] : idx = 4'd5;
            one_hot[3] : idx = 4'd4;
            one_hot[2] : idx = 4'd3;
            one_hot[1] : idx = 4'd2;
            one_hot[0] : idx = 4'd1;
            default    : idx = 4'd0;
        endcase
    end

    // LUT Fetching using indexed array access
    always_comb begin
        b_selected = GELU_UNIFIED_BOUNDS[idx];
        k_selected = GELU_UNIFIED_K[idx];
        r_selected = GELU_UNIFIED_R[idx];
    end

    // Stage 1 Registers
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s1_valid <= 1'b0;
            s1_x     <= '0;
            s1_b     <= '0;
            s1_k     <= '0;
            s1_r     <= '0;
        end else if (en) begin
            s1_valid <= in_valid;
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

    // Stage 2 Registers (no multiplexing in output path)
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            out_y     <= '0;
        end else if (en) begin
            out_valid <= s1_valid;
            out_y     <= s1_valid ? y_calc : '0;
        end
    end

endmodule
