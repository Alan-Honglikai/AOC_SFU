module skid_buffer #(
    parameter int DATA_WIDTH = 16
)(
    input  logic                    clk,
    input  logic                    rst_n,
    
    // Slave side (upstream)
    input  logic                    s_valid,
    output logic                    s_ready,
    input  logic [DATA_WIDTH-1:0]   s_data,
    input  logic                    s_last,
    
    // Master side (downstream)
    output logic                    m_valid,
    input  logic                    m_ready,
    output logic [DATA_WIDTH-1:0]   m_data,
    output logic                    m_last
);

    // Internal registers
    logic [DATA_WIDTH-1:0] r_data;
    logic                  r_last;
    logic                  r_valid;
    
    logic [DATA_WIDTH-1:0] s_data_reg;
    logic                  s_last_reg;
    logic                  s_valid_reg; // Skid buffer state

    // Logic for ready output to upstream
    assign s_ready = !s_valid_reg;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            r_data      <= '0;
            r_last      <= 1'b0;
            r_valid     <= 1'b0;
            s_data_reg  <= '0;
            s_last_reg  <= 1'b0;
            s_valid_reg <= 1'b0;
        end else begin
            // If skid buffer is empty
            if (!s_valid_reg) begin
                if (m_ready) begin
                    // Normal path: data passes directly or is captured in main reg
                    if (s_valid) begin
                        r_data  <= s_data;
                        r_last  <= s_last;
                        r_valid <= 1'b1;
                    end else begin
                        r_valid <= 1'b0;
                    end
                end else begin
                    // Stalled downstream, but input is valid: skid it!
                    if (s_valid && r_valid) begin
                        s_data_reg  <= s_data;
                        s_last_reg  <= s_last;
                        s_valid_reg <= 1'b1;
                    end
                end
            end else begin
                // Skid buffer is full. We are waiting for m_ready to clear main reg
                if (m_ready) begin
                    // Shift skid register to main register
                    r_data      <= s_data_reg;
                    r_last      <= s_last_reg;
                    r_valid     <= 1'b1;
                    s_valid_reg <= 1'b0;
                end
            end
        end
    end

    // Master outputs
    assign m_data  = r_data;
    assign m_last  = r_last;
    assign m_valid = r_valid;

endmodule
