module dual_port_sram #(
    parameter int DATA_WIDTH = 64,                      // 64-bit data bus (matches AXI5)
    parameter int DEPTH      = 1024,                    // 1024 words = 8 KB total memory
    parameter int ADDR_WIDTH = $clog2(DEPTH),           // 10-bit word address
    parameter int STRB_WIDTH = DATA_WIDTH / 8           // 8-bit write strobe (1 bit per byte)
)(
    input  logic                    clk,

    // PORT A: Dedicated Write Port 
    input  logic                    wr_en,              // Write enable
    input  logic [ADDR_WIDTH-1:0]   wr_addr,            // Word-aligned write address
    input  logic [DATA_WIDTH-1:0]   wr_data,            // Incoming write data
    input  logic [STRB_WIDTH-1:0]   wr_strb,            // Byte-lane write strobes

    // PORT B: Dedicated Read Port 
    input  logic                    rd_en,              // Read enable
    input  logic [ADDR_WIDTH-1:0]   rd_addr,            // Word-aligned read address
    output logic [DATA_WIDTH-1:0]   rd_data             // Registered read data output (1-cycle latency)
);

    // Core Memory Array
    logic [DATA_WIDTH-1:0] mem [0:DEPTH-1];

    // Port A: Synchronous Write
    always_ff @(posedge clk) begin
        if (wr_en) begin
            for (int i = 0; i < STRB_WIDTH; i++) begin
                if (wr_strb[i]) begin
                    mem[wr_addr][(i*8) +: 8] <= wr_data[(i*8) +: 8];
                end
            end
        end
    end

    // Port B: Synchronous Read 
    always_ff @(posedge clk) begin
        if (rd_en) begin
            rd_data <= mem[rd_addr];
        end
    end

endmodule
