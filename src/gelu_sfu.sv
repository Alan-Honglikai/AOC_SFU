`timescale 1ns/1ps

module gelu_sfu (
    input  logic                    clk,
    input  logic                    rst_n,
    
    // Upstream AXI-Stream Interface
    input  logic                    s_axis_tvalid,
    output logic                    s_axis_tready,
    input  logic [63:0]             s_axis_tdata, // 4 lanes of Q8.8 (16-bit)
    input  logic                    s_axis_tlast,
    
    // Downstream AXI-Stream Interface
    output logic                    m_axis_tvalid,
    input  logic                    m_axis_tready,
    output logic [63:0]             m_axis_tdata,
    output logic                    m_axis_tlast
);

    import sfu_pkg::*;

    // Input Skid Buffer
    logic        skid_valid;
    logic        skid_ready;
    logic [63:0] skid_data;
    logic        skid_last;

    skid_buffer #(
        .DATA_WIDTH(65) // 64-bit data + 1-bit last
    ) input_skid (
        .clk    (clk),
        .rst_n  (rst_n),
        .s_valid(s_axis_tvalid),
        .s_ready(s_axis_tready),
        .s_data ({s_axis_tlast, s_axis_tdata}),
        .s_last (1'b0), // not used here
        
        .m_valid(skid_valid),
        .m_ready(skid_ready),
        .m_data ({skid_last, skid_data}),
        .m_last ()      // not used
    );

    // We can only process data when downstream is ready or when we have buffer space.
    // The PLF units are fully pipelined, but we must stall the pipeline if downstream stalls.
    // Since we have an output skid buffer, we can stall the pipeline when `plf_enable` is low.
    logic plf_enable;
    assign skid_ready = plf_enable;

    // Parallel PLF Units
    logic [3:0] plf_valid_out;
    logic [63:0] plf_data_out;
    
    generate
        for (genvar lane = 0; lane < 4; lane++) begin : plf_lanes
            plf_unit_gelu u_plf (
                .clk      (clk),
                .rst_n    (rst_n),
                .en       (plf_enable),
                .in_valid (skid_valid && plf_enable),
                .in_x     (skid_data[lane*16 +: 16]),
                .out_valid(plf_valid_out[lane]),
                .out_y    (plf_data_out[lane*16 +: 16])
            );
        end
    endgenerate

    // Pipeline control signals (last) by 2 cycles to align with PLF data path
    logic last_pipe_q1, last_pipe_q2;
    logic valid_pipe_q1, valid_pipe_q2;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            last_pipe_q1  <= 1'b0;
            last_pipe_q2  <= 1'b0;
            valid_pipe_q1 <= 1'b0;
            valid_pipe_q2 <= 1'b0;
        end else if (plf_enable) begin
            last_pipe_q1  <= skid_valid && skid_last;
            last_pipe_q2  <= last_pipe_q1;
            valid_pipe_q1 <= skid_valid;
            valid_pipe_q2 <= valid_pipe_q1;
        end
    end

    // Output Skid Buffer
    logic        out_skid_valid;
    logic        out_skid_ready;
    logic [63:0] out_skid_data;
    logic        out_skid_last;

    assign plf_enable = out_skid_ready;

    skid_buffer #(
        .DATA_WIDTH(65)
    ) output_skid (
        .clk    (clk),
        .rst_n  (rst_n),
        .s_valid(valid_pipe_q2),
        .s_ready(out_skid_ready),
        .s_data ({last_pipe_q2, plf_data_out}),
        .s_last (1'b0),
        
        .m_valid(m_axis_tvalid),
        .m_ready(m_axis_tready),
        .m_data ({m_axis_tlast, m_axis_tdata}),
        .m_last ()
    );

endmodule
