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
            if (m_ready || !r_valid) begin
                // We can accept new data into the main register
                if (s_valid_reg) begin
                    // Read from skid register
                    r_data      <= s_data_reg;
                    r_last      <= s_last_reg;
                    r_valid     <= 1'b1;
                    s_valid_reg <= 1'b0;
                end else if (s_valid) begin
                    // Read from input
                    r_data  <= s_data;
                    r_last  <= s_last;
                    r_valid <= 1'b1;
                end else begin
                    r_valid <= 1'b0;
                end
            end else begin
                // m_ready is 0 and r_valid is 1: main register is full
                if (s_valid && !s_valid_reg) begin
                    // Capture input in skid register
                    s_data_reg  <= s_data;
                    s_last_reg  <= s_last;
                    s_valid_reg <= 1'b1;
                end
            end
        end
    end

    // Master outputs
    assign m_data  = r_data;
    assign m_last  = r_last;
    assign m_valid = r_valid;

endmodule
