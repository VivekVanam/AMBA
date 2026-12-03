`timescale 1ns / 1ps


module axi5_atomic_alu #(
    parameter int DATA_WIDTH = 64
)(
    input  logic [5:0]            awatop,      // AXI5 Atomic Opcode
    input  logic [DATA_WIDTH-1:0] mem_data,    // Existing value read from SRAM
    input  logic [DATA_WIDTH-1:0] operand_data,// Incoming WDATA from AXI5 Master
    output logic [DATA_WIDTH-1:0] result_data  // Computed value to write back to SRAM
);

    logic signed [DATA_WIDTH-1:0] s_mem, s_op;
    assign s_mem = signed'(mem_data);
    assign s_op  = signed'(operand_data);

    always_comb begin
        result_data = operand_data; // Default pass-through

        if (awatop == 6'b110000) begin
            // AtomicSwap: Overwrite memory with incoming operand
            result_data = operand_data;
        end else if (awatop[5:3] == 3'b010 || awatop[5:3] == 3'b100) begin
            // AtomicStore (010xxx) & AtomicLoad (100xxx) share lower 3-bit opcodes
            case (awatop[2:0])
                3'b000: result_data = mem_data + operand_data;               // ADD
                3'b001: result_data = mem_data & ~operand_data;              // CLR (Bit Clear)
                3'b010: result_data = mem_data ^ operand_data;               // EOR (XOR)
                3'b011: result_data = mem_data | operand_data;               // SET (Bit Set)
                3'b100: result_data = (s_mem > s_op) ? mem_data : operand_data; // SMAX (Signed Max)
                3'b101: result_data = (s_mem < s_op) ? mem_data : operand_data; // SMIN (Signed Min)
                3'b110: result_data = (mem_data > operand_data) ? mem_data : operand_data; // UMAX
                3'b111: result_data = (mem_data < operand_data) ? mem_data : operand_data; // UMIN
                default: result_data = operand_data;
            endcase
        end
    end

endmodule

