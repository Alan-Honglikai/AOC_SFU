// =============================================================================
// fifo_async.sv
// Parameterized dual-clock asynchronous FIFO with gray-code pointer
// synchronization (two-stage double-flop synchronizer).
//
// Full  detection: MSBs differ, lower bits match (gray comparison with
//                  inverted top two bits on the synced write pointer).
// Empty detection: synced write gray pointer equals read gray pointer.
// =============================================================================
`timescale 1ns/1ps

module fifo_async #(
    parameter int DATA_WIDTH = 16,
    parameter int DEPTH      = 8,
    parameter int ADDR_WIDTH = $clog2(DEPTH)   // 3 for default DEPTH=8
) (
    // ---- Write clock domain ------------------------------------------------
    input  logic                    wclk,
    input  logic                    wrst_n,
    input  logic                    winc,
    input  logic [DATA_WIDTH-1:0]   wdata,
    output logic                    wfull,

    // ---- Read clock domain -------------------------------------------------
    input  logic                    rclk,
    input  logic                    rrst_n,
    input  logic                    rinc,
    output logic [DATA_WIDTH-1:0]   rdata,
    output logic                    rempty
);

    // =========================================================================
    // Memory (inferred distributed or block RAM)
    // =========================================================================
    (* ram_style = "distributed" *)
    reg [DATA_WIDTH-1:0] mem [0:DEPTH-1];

    // =========================================================================
    // Pointer declarations  (ADDR_WIDTH+1 bits: extra MSB for full/empty)
    // =========================================================================
    // Write domain
    logic [ADDR_WIDTH:0] wbin,  wbin_next;
    logic [ADDR_WIDTH:0] wgray, wgray_next;

    // Read domain
    logic [ADDR_WIDTH:0] rbin,  rbin_next;
    logic [ADDR_WIDTH:0] rgray, rgray_next;

    // =========================================================================
    // Two-stage synchronizers
    // =========================================================================
    logic [ADDR_WIDTH:0] wgray_sync1_r, wgray_sync2_r;   // wgray -> rclk
    logic [ADDR_WIDTH:0] rgray_sync1_w, rgray_sync2_w;   // rgray -> wclk

    // =========================================================================
    // Binary-to-Gray:  gray = bin ^ (bin >> 1)
    // =========================================================================
    assign wgray_next = wbin_next ^ (wbin_next >> 1);
    assign rgray_next = rbin_next ^ (rbin_next >> 1);

    // =========================================================================
    // WRITE DOMAIN
    // =========================================================================

    // Next write pointer – advance only when valid write occurs
    assign wbin_next = wbin + {{ADDR_WIDTH{1'b0}}, (winc & ~wfull)};

    // Write pointer registers
    always_ff @(posedge wclk or negedge wrst_n) begin
        if (!wrst_n) begin
            wbin  <= '0;
            wgray <= '0;
        end else begin
            wbin  <= wbin_next;
            wgray <= wgray_next;
        end
    end

    // Memory write
    always_ff @(posedge wclk) begin
        if (winc && !wfull) begin
            mem[wbin[ADDR_WIDTH-1:0]] <= wdata;
        end
    end

    // Synchronizer: read gray pointer into write clock domain
    always_ff @(posedge wclk or negedge wrst_n) begin
        if (!wrst_n) begin
            rgray_sync1_w <= '0;
            rgray_sync2_w <= '0;
        end else begin
            rgray_sync1_w <= rgray;
            rgray_sync2_w <= rgray_sync1_w;
        end
    end

    // Full detection (registered):
    // Full when the next write gray pointer equals the synced read gray pointer
    // with the two MSBs inverted.
    always_ff @(posedge wclk or negedge wrst_n) begin
        if (!wrst_n) begin
            wfull <= 1'b0;
        end else begin
            wfull <= (wgray_next == {~rgray_sync2_w[ADDR_WIDTH:ADDR_WIDTH-1],
                                      rgray_sync2_w[ADDR_WIDTH-2:0]});
        end
    end

    // =========================================================================
    // READ DOMAIN
    // =========================================================================

    // Next read pointer – advance only when valid read occurs
    assign rbin_next = rbin + {{ADDR_WIDTH{1'b0}}, (rinc & ~rempty)};

    // Read pointer registers
    always_ff @(posedge rclk or negedge rrst_n) begin
        if (!rrst_n) begin
            rbin  <= '0;
            rgray <= '0;
        end else begin
            rbin  <= rbin_next;
            rgray <= rgray_next;
        end
    end

    // Combinational read for First-Word Fall-Through (FWFT) AXI-Stream compatibility
    assign rdata = mem[rbin[ADDR_WIDTH-1:0]];

    // Synchronizer: write gray pointer into read clock domain
    always_ff @(posedge rclk or negedge rrst_n) begin
        if (!rrst_n) begin
            wgray_sync1_r <= '0;
            wgray_sync2_r <= '0;
        end else begin
            wgray_sync1_r <= wgray;
            wgray_sync2_r <= wgray_sync1_r;
        end
    end

    logic rempty_n;
    assign rempty = !rempty_n;

    // Empty detection (registered):
    // Empty when the next read gray pointer equals the synced write gray pointer.
    always_ff @(posedge rclk or negedge rrst_n) begin
        if (!rrst_n) begin
            rempty_n <= 1'b0;
        end else begin
            rempty_n <= !(rgray_next == wgray_sync2_r);
        end
    end

endmodule
