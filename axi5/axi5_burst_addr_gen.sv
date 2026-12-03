`timescale 1ns / 1ps



module axi5_burst_addr_gen #(
    parameter int ADDR_WIDTH = 16
)(
    input  logic                  clk,
    input  logic                  rst_n,

    // Load new burst parameters (on AW or AR handshake)
    input  logic                  load_en,
    input  logic [ADDR_WIDTH-1:0] start_addr,
    input  logic [7:0]            burst_len,   // AWLEN / ARLEN (Beats - 1)
    input  logic [2:0]            burst_size,  // AWSIZE / ARSIZE (Bytes = 2^size)
    input  logic [1:0]            burst_type,  // 00=FIXED, 01=INCR, 10=WRAP

    // Advance to next beat (on W or R handshake)
    input  logic                  next_beat,
    output logic [ADDR_WIDTH-1:0] current_addr
);

    logic [ADDR_WIDTH-1:0] addr_reg;
    logic [7:0]            len_reg;
    logic [2:0]            size_reg;
    logic [1:0]            type_reg;

    logic [ADDR_WIDTH-1:0] num_bytes;
    logic [ADDR_WIDTH-1:0] wrap_boundary;
    logic [ADDR_WIDTH-1:0] aligned_addr;
    logic [ADDR_WIDTH-1:0] next_addr_comb;

    assign num_bytes     = (1 << size_reg);
    assign aligned_addr  = (addr_reg >> size_reg) << size_reg;
    // Wrap boundary = total bytes in burst = (len + 1) * (2^size)
    assign wrap_boundary = (len_reg + 1) << size_reg;

    always_comb begin
        next_addr_comb = addr_reg;
        case (type_reg)
            2'b00: begin // FIXED
                next_addr_comb = addr_reg;
            end
            2'b01: begin // INCR
                next_addr_comb = aligned_addr + num_bytes;
            end
            2'b10: begin // WRAP (Cache-line wrap around)
                if ((aligned_addr + num_bytes) >= ((aligned_addr & ~(wrap_boundary - 1)) + wrap_boundary))
                    next_addr_comb = aligned_addr & ~(wrap_boundary - 1);
                else
                    next_addr_comb = aligned_addr + num_bytes;
            end
            default: next_addr_comb = addr_reg;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            addr_reg <= '0;
            len_reg  <= '0;
            size_reg <= '0;
            type_reg <= '0;
        end else if (load_en) begin
            addr_reg <= start_addr;
            len_reg  <= burst_len;
            size_reg <= burst_size;
            type_reg <= burst_type;
        end else if (next_beat) begin
            addr_reg <= next_addr_comb;
        end
    end

    assign current_addr = addr_reg;

endmodule

