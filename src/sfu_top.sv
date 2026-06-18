`timescale 1ns/1ps

module sfu_top (
    input  logic                    clk,
    input  logic                    clk_ext, // External fast clock for async FIFO write domain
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

    // -------------------------------------------------------------------------
    // GELU input async FIFO
    // -------------------------------------------------------------------------
    logic        gelu_wfull, gelu_rempty;
    logic [64:0] gelu_fifo_rdata;
    logic        gelu_int_tvalid;
    logic        gelu_int_tready;

    fifo_async #(.DATA_WIDTH(65), .DEPTH(8)) u_gelu_fifo (
        .wclk    (clk_ext),
        .wrst_n  (rst_n),
        .winc    (gelu_tvalid && !gelu_wfull),
        .wdata   ({gelu_tlast, gelu_tdata}),
        .wfull   (gelu_wfull),
        .rclk    (clk),
        .rrst_n  (rst_n),
        .rinc    (gelu_int_tready && !gelu_rempty),
        .rdata   (gelu_fifo_rdata),
        .rempty  (gelu_rempty)
    );

    assign gelu_tready      = !gelu_wfull;
    assign gelu_int_tvalid  = !gelu_rempty;

    // Instantiate GELU SFU
    gelu_sfu u_gelu_sfu (
        .clk            (clk),
        .rst_n          (rst_n),
        .s_axis_tvalid  (gelu_int_tvalid),
        .s_axis_tready  (gelu_int_tready),
        .s_axis_tdata   (gelu_fifo_rdata[63:0]),
        .s_axis_tlast   (gelu_fifo_rdata[64]),
        .m_axis_tvalid  (gelu_m_tvalid),
        .m_axis_tready  (gelu_m_tready),
        .m_axis_tdata   (gelu_m_tdata),
        .m_axis_tlast   (gelu_m_tlast)
    );

    // -------------------------------------------------------------------------
    // Softmax input async FIFO
    // -------------------------------------------------------------------------
    logic        softmax_wfull, softmax_rempty;
    logic [64:0] softmax_fifo_rdata;
    logic        softmax_int_tvalid;
    logic        softmax_int_tready;

    fifo_async #(.DATA_WIDTH(65), .DEPTH(8)) u_softmax_fifo (
        .wclk    (clk_ext),
        .wrst_n  (rst_n),
        .winc    (softmax_tvalid && !softmax_wfull),
        .wdata   ({softmax_tlast, softmax_tdata}),
        .wfull   (softmax_wfull),
        .rclk    (clk),
        .rrst_n  (rst_n),
        .rinc    (softmax_int_tready && !softmax_rempty),
        .rdata   (softmax_fifo_rdata),
        .rempty  (softmax_rempty)
    );

    assign softmax_tready      = !softmax_wfull;
    assign softmax_int_tvalid  = !softmax_rempty;

    // Softmax connection to PLF Unit 4
    logic        sm_plf4_req_valid;
    logic signed [15:0] sm_plf4_req_x;
    logic        sm_plf4_grant;
    logic        sm_plf4_resp_valid;
    logic signed [15:0] sm_plf4_resp_y;

    softmax_sfu u_softmax_sfu (
        .clk            (clk),
        .rst_n          (rst_n),
        .s_axis_tvalid  (softmax_int_tvalid),
        .s_axis_tready  (softmax_int_tready),
        .s_axis_tdata   (softmax_fifo_rdata[63:0]),
        .s_axis_tlast   (softmax_fifo_rdata[64]),
        .m_axis_tvalid  (softmax_m_tvalid),
        .m_axis_tready  (softmax_m_tready),
        .m_axis_tdata   (softmax_m_tdata),
        .m_axis_tlast   (softmax_m_tlast),
        
        .plf4_req_valid (sm_plf4_req_valid),
        .plf4_req_x     (sm_plf4_req_x),
        .plf4_grant     (sm_plf4_grant),
        .plf4_resp_valid(sm_plf4_resp_valid),
        .plf4_resp_y    (sm_plf4_resp_y)
    );

    // -------------------------------------------------------------------------
    // LayerNorm input async FIFO
    // -------------------------------------------------------------------------
    logic        layernorm_wfull, layernorm_rempty;
    logic [64:0] layernorm_fifo_rdata;
    logic        layernorm_int_tvalid;
    logic        layernorm_int_tready;

    fifo_async #(.DATA_WIDTH(65), .DEPTH(8)) u_layernorm_fifo (
        .wclk    (clk_ext),
        .wrst_n  (rst_n),
        .winc    (layernorm_tvalid && !layernorm_wfull),
        .wdata   ({layernorm_tlast, layernorm_tdata}),
        .wfull   (layernorm_wfull),
        .rclk    (clk),
        .rrst_n  (rst_n),
        .rinc    (layernorm_int_tready && !layernorm_rempty),
        .rdata   (layernorm_fifo_rdata),
        .rempty  (layernorm_rempty)
    );

    assign layernorm_tready      = !layernorm_wfull;
    assign layernorm_int_tvalid  = !layernorm_rempty;

    // LayerNorm connection to PLF Unit 4
    logic        ln_plf4_req_valid;
    logic signed [15:0] ln_plf4_req_x;
    logic        ln_plf4_grant;
    logic        ln_plf4_resp_valid;
    logic signed [15:0] ln_plf4_resp_y;

    layernorm_sfu u_layernorm_sfu (
        .clk            (clk),
        .rst_n          (rst_n),
        .s_axis_tvalid  (layernorm_int_tvalid),
        .s_axis_tready  (layernorm_int_tready),
        .s_axis_tdata   (layernorm_fifo_rdata[63:0]),
        .s_axis_tlast   (layernorm_fifo_rdata[64]),
        .m_axis_tvalid  (layernorm_m_tvalid),
        .m_axis_tready  (layernorm_m_tready),
        .m_axis_tdata   (layernorm_m_tdata),
        .m_axis_tlast   (layernorm_m_tlast),
        .in_gamma       (ln_gamma),
        .in_beta        (ln_beta),
        
        .plf4_req_valid (ln_plf4_req_valid),
        .plf4_req_x     (ln_plf4_req_x),
        .plf4_grant     (ln_plf4_grant),
        .plf4_resp_valid(ln_plf4_resp_valid),
        .plf4_resp_y    (ln_plf4_resp_y)
    );

    // Shared PLF Unit 4 Interface Signals
    logic        plf4_in_valid;
    logic        plf4_mode; // 0 for Softmax (1/x), 1 for LayerNorm (1/sqrt(x))
    logic signed [15:0] plf4_in_x;
    logic        plf4_out_valid;
    logic signed [15:0] plf4_out_y;
    logic        plf_in_ready;

    // -------------------------------------------------------------------------
    // PLF Unit 4 Arbiter FSM
    // -------------------------------------------------------------------------
    typedef enum logic [1:0] {
        ARB_IDLE   = 2'd0,
        ARB_LN     = 2'd1,
        ARB_SM     = 2'd2
    } arb_state_t;

    arb_state_t arb_state;

    // State transitions
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            arb_state <= ARB_IDLE;
        end else begin
            unique case (arb_state)
                ARB_IDLE: begin
                    if (ln_plf4_req_valid && plf_in_ready) begin
                        arb_state <= ARB_LN;
                    end else if (sm_plf4_req_valid && plf_in_ready) begin
                        arb_state <= ARB_SM;
                    end
                end
                ARB_LN: begin
                    if (plf4_out_valid) begin
                        arb_state <= ARB_IDLE;
                    end
                end
                ARB_SM: begin
                    if (plf4_out_valid) begin
                        arb_state <= ARB_IDLE;
                    end
                end
                default: arb_state <= ARB_IDLE;
            endcase
        end
    end

    // Request grants (asserted for 1 cycle at transition)
    assign ln_plf4_grant = (arb_state == ARB_IDLE) && ln_plf4_req_valid && plf_in_ready;
    assign sm_plf4_grant = (arb_state == ARB_IDLE) && !ln_plf4_req_valid && sm_plf4_req_valid && plf_in_ready;

    // Drive shared PLF inputs
    always_comb begin
        plf4_in_valid = ln_plf4_grant || sm_plf4_grant;
        plf4_mode     = ln_plf4_grant; // 1 for LayerNorm, 0 for Softmax
        plf4_in_x     = ln_plf4_grant ? ln_plf4_req_x : sm_plf4_req_x;
    end

    // Instantiate Shared PLF Unit 4
    plf_unit_shared u_plf_unit_shared (
        .clk      (clk),
        .rst_n    (rst_n),
        .in_valid (plf4_in_valid),
        .in_ready (plf_in_ready),
        .mode     (plf4_mode),
        .in_x     (plf4_in_x),
        .out_valid(plf4_out_valid),
        .out_y    (plf4_out_y)
    );

    // Demultiplex response based on arbiter state
    always_comb begin
        ln_plf4_resp_valid = 1'b0;
        ln_plf4_resp_y     = '0;
        sm_plf4_resp_valid = 1'b0;
        sm_plf4_resp_y     = '0;
        
        if (plf4_out_valid) begin
            if (arb_state == ARB_LN) begin
                ln_plf4_resp_valid = 1'b1;
                ln_plf4_resp_y     = plf4_out_y;
            end else if (arb_state == ARB_SM) begin
                sm_plf4_resp_valid = 1'b1;
                sm_plf4_resp_y     = plf4_out_y;
            end
        end
    end

endmodule
