`timescale 1ns/1ps

module sfu_top (
    input  logic                    clk,
    input  logic                    rst_n,
    
    // GELU AXI-Stream Interface
    input  logic                    gelu_tvalid,
    output logic                    gelu_tready,
    input  logic [63:0]             gelu_tdata,
    input  logic                    gelu_tlast,
    
    output logic                    gelu_m_tvalid,
    input  logic                    gelu_m_tready,
    output logic [63:0]             gelu_m_tdata,
    output logic                    gelu_m_tlast,
    
    // Softmax AXI-Stream Interface
    input  logic                    softmax_tvalid,
    output logic                    softmax_tready,
    input  logic [63:0]             softmax_tdata,
    input  logic                    softmax_tlast,
    
    output logic                    softmax_m_tvalid,
    input  logic                    softmax_m_tready,
    output logic [63:0]             softmax_m_tdata,
    output logic                    softmax_m_tlast,
    
    // LayerNorm AXI-Stream Interface
    input  logic                    layernorm_tvalid,
    output logic                    layernorm_tready,
    input  logic [63:0]             layernorm_tdata,
    input  logic                    layernorm_tlast,
    
    output logic                    layernorm_m_tvalid,
    input  logic                    layernorm_m_tready,
    output logic [63:0]             layernorm_m_tdata,
    output logic                    layernorm_m_tlast,
    
    // LayerNorm Affine inputs (aligned with layernorm stream)
    input  logic [63:0]             ln_gamma,
    input  logic [63:0]             ln_beta
);

    import sfu_pkg::*;

    // Instantiate GELU SFU
    gelu_sfu u_gelu_sfu (
        .clk            (clk),
        .rst_n          (rst_n),
        .s_axis_tvalid  (gelu_tvalid),
        .s_axis_tready  (gelu_tready),
        .s_axis_tdata   (gelu_tdata),
        .s_axis_tlast   (gelu_tlast),
        .m_axis_tvalid  (gelu_m_tvalid),
        .m_axis_tready  (gelu_m_tready),
        .m_axis_tdata   (gelu_m_tdata),
        .m_axis_tlast   (gelu_m_tlast)
    );

    // Shared PLF Unit 4 Interface Signals
    logic        plf4_in_valid;
    logic        plf4_mode; // 0 for Softmax (1/x), 1 for LayerNorm (1/sqrt(x))
    logic signed [15:0] plf4_in_x;
    logic        plf4_out_valid;
    logic signed [15:0] plf4_out_y;

    // Softmax connection to PLF Unit 4
    logic        sm_plf4_req_valid;
    logic signed [15:0] sm_plf4_req_x;
    logic        sm_plf4_resp_valid;
    logic signed [15:0] sm_plf4_resp_y;

    softmax_sfu u_softmax_sfu (
        .clk            (clk),
        .rst_n          (rst_n),
        .s_axis_tvalid  (softmax_tvalid),
        .s_axis_tready  (softmax_tready),
        .s_axis_tdata   (softmax_tdata),
        .s_axis_tlast   (softmax_tlast),
        .m_axis_tvalid  (softmax_m_tvalid),
        .m_axis_tready  (softmax_m_tready),
        .m_axis_tdata   (softmax_m_tdata),
        .m_axis_tlast   (softmax_m_tlast),
        
        .plf4_req_valid (sm_plf4_req_valid),
        .plf4_req_x     (sm_plf4_req_x),
        .plf4_resp_valid(sm_plf4_resp_valid),
        .plf4_resp_y    (sm_plf4_resp_y)
    );

    // LayerNorm connection to PLF Unit 4
    logic        ln_plf4_req_valid;
    logic signed [15:0] ln_plf4_req_x;
    logic        ln_plf4_resp_valid;
    logic signed [15:0] ln_plf4_resp_y;

    layernorm_sfu u_layernorm_sfu (
        .clk            (clk),
        .rst_n          (rst_n),
        .s_axis_tvalid  (layernorm_tvalid),
        .s_axis_tready  (layernorm_tready),
        .s_axis_tdata   (layernorm_tdata),
        .s_axis_tlast   (layernorm_tlast),
        .m_axis_tvalid  (layernorm_m_tvalid),
        .m_axis_tready  (layernorm_m_tready),
        .m_axis_tdata   (layernorm_m_tdata),
        .m_axis_tlast   (layernorm_m_tlast),
        .in_gamma       (ln_gamma),
        .in_beta        (ln_beta),
        
        .plf4_req_valid (ln_plf4_req_valid),
        .plf4_req_x     (ln_plf4_req_x),
        .plf4_resp_valid(ln_plf4_resp_valid),
        .plf4_resp_y    (ln_plf4_resp_y)
    );

    // PLF Unit 4 Arbiter
    // LayerNorm has higher priority for PLF Unit 4 access
    always_comb begin
        if (ln_plf4_req_valid) begin
            plf4_in_valid = 1'b1;
            plf4_mode     = 1'b1; // LayerNorm mode (1/sqrt(x))
            plf4_in_x     = ln_plf4_req_x;
        end else if (sm_plf4_req_valid) begin
            plf4_in_valid = 1'b1;
            plf4_mode     = 1'b0; // Softmax mode (1/x)
            plf4_in_x     = sm_plf4_req_x;
        end else begin
            plf4_in_valid = 1'b0;
            plf4_mode     = 1'b0;
            plf4_in_x     = '0;
        end
    end

    // Instantiate Shared PLF Unit 4
    plf_unit_shared u_plf_unit_shared (
        .clk      (clk),
        .rst_n    (rst_n),
        .in_valid (plf4_in_valid),
        .mode     (plf4_mode),
        .in_x     (plf4_in_x),
        .out_valid(plf4_out_valid),
        .out_y    (plf4_out_y)
    );

    // Pipeline the mode signal by 2 cycles to match the latency of plf_unit_shared
    logic mode_q1, mode_q2;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mode_q1 <= 1'b0;
            mode_q2 <= 1'b0;
        end else begin
            mode_q1 <= plf4_mode;
            mode_q2 <= mode_q1;
        end
    end

    // Demultiplex the response from PLF Unit 4 based on the pipelined mode signal
    always_comb begin
        ln_plf4_resp_valid = 1'b0;
        ln_plf4_resp_y     = '0;
        sm_plf4_resp_valid = 1'b0;
        sm_plf4_resp_y     = '0;
        
        if (plf4_out_valid) begin
            if (mode_q2 == 1'b1) begin
                ln_plf4_resp_valid = 1'b1;
                ln_plf4_resp_y     = plf4_out_y;
            end else begin
                sm_plf4_resp_valid = 1'b1;
                sm_plf4_resp_y     = plf4_out_y;
            end
        end
    end

endmodule
