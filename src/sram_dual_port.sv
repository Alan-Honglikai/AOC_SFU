// =============================================================================
// sram_dual_port.sv
// Synthesizable synchronous dual-port RAM with independent clocks on each port.
// Port A: write only.  Port B: read only (registered output for BRAM inference).
//
// (* ram_style = "block" *) attribute hints Vivado/Quartus to infer block RAM.
// =============================================================================
`timescale 1ns/1ps

(* ram_style = "block" *)
module sram_dual_port #(
    parameter int DATA_WIDTH = 16,
    parameter int DEPTH      = 8,
    parameter int ADDR_WIDTH = 3          // must satisfy 2^ADDR_WIDTH == DEPTH
) (
    // ---- Port A – Write port -----------------------------------------------
    input  logic                    clk_a,
    input  logic                    rst_a_n,  // active-low reset (port-A control)
    input  logic                    wen_a,
    input  logic [ADDR_WIDTH-1:0]   addr_a,
    input  logic [DATA_WIDTH-1:0]   wdata_a,

    // ---- Port B – Read port ------------------------------------------------
    input  logic                    clk_b,
    input  logic                    ren_b,
    input  logic [ADDR_WIDTH-1:0]   addr_b,
    output logic [DATA_WIDTH-1:0]   rdata_b
);

    // =========================================================================
    // Memory array
    // No reset on contents – standard BRAM behaviour.
    // =========================================================================
    (* ram_style = "block" *)
    logic [DATA_WIDTH-1:0] mem [0:DEPTH-1];

    // =========================================================================
    // Port A – synchronous write
    // =========================================================================
    always_ff @(posedge clk_a) begin
        if (wen_a) begin
            mem[addr_a] <= wdata_a;
        end
    end

    // =========================================================================
    // Port B – synchronous registered read (required for block RAM inference)
    // =========================================================================
    always_ff @(posedge clk_b) begin
        if (ren_b) begin
            rdata_b <= mem[addr_b];
        end
    end

endmodule
