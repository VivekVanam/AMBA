`timescale 1ns / 1ps
module axil_csr_bank #(
    parameter int ADDR_WIDTH = 12,
    parameter int DATA_WIDTH = 32
)(
    input  logic                    clk,
    input  logic                    rst_n,

    // AXI4-Lite Slave Interface
    input  logic [ADDR_WIDTH-1:0]   s_axil_awaddr,
    input  logic                    s_axil_awvalid,
    output logic                    s_axil_awready,

    input  logic [DATA_WIDTH-1:0]   s_axil_wdata,
    input  logic [DATA_WIDTH/8-1:0] s_axil_wstrb,
    input  logic                    s_axil_wvalid,
    output logic                    s_axil_wready,

    output logic [1:0]              s_axil_bresp,
    output logic                    s_axil_bvalid,
    input  logic                    s_axil_bready,

    input  logic [ADDR_WIDTH-1:0]   s_axil_araddr,
    input  logic                    s_axil_arvalid,
    output logic                    s_axil_arready,

    output logic [DATA_WIDTH-1:0]   s_axil_rdata,
    output logic [1:0]              s_axil_rresp,
    output logic                    s_axil_rvalid,
    input  logic                    s_axil_rready,

    // Hardware Status & Control Sideband
    output logic                    fub_enable,
    output logic                    atomic_enable,
    output logic                    soft_reset,
    input  logic [7:0]              live_tx_credits,
    input  logic                    fub_busy,
    input  logic                    poison_event_pulse,
    input  logic                    atomic_event_pulse
);

    // Internal Registers
    logic [31:0] reg_ctrl;       // 0x00: [0]=fub_en, [1]=atomic_en, [31]=soft_rst
    logic [31:0] reg_poison_cnt; // 0x08: Read-only poison drop counter
    logic [31:0] reg_atomic_cnt; // 0x0C: Read-only atomic op counter

    // Write Address & Data Latching
    logic                  aw_en;
    logic [ADDR_WIDTH-1:0] awaddr_reg;

    assign fub_enable    = reg_ctrl[0];
    assign atomic_enable = reg_ctrl[1];
    assign soft_reset    = reg_ctrl[31];

    // AXI4-Lite Write Handshake
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s_axil_awready <= 1'b0;
            s_axil_wready  <= 1'b0;
            aw_en          <= 1'b1;
            awaddr_reg     <= '0;
        end else begin
            if (~s_axil_awready && s_axil_awvalid && s_axil_wvalid && aw_en) begin
                s_axil_awready <= 1'b1;
                s_axil_wready  <= 1'b1;
                awaddr_reg     <= s_axil_awaddr;
                aw_en          <= 1'b0;
            end else if (s_axil_bready && s_axil_bvalid) begin
                aw_en          <= 1'b1;
                s_axil_awready <= 1'b0;
                s_axil_wready  <= 1'b0;
            end else begin
                s_axil_awready <= 1'b0;
                s_axil_wready  <= 1'b0;
            end
        end
    end

    // Register Write Execution & Event Counters
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            reg_ctrl       <= 32'h0000_0003; // Enable FUB & Atomics by default
            reg_poison_cnt <= 32'd0;
            reg_atomic_cnt <= 32'd0;
        end else begin
            // Auto-clear soft reset bit after 1 cycle
            if (reg_ctrl[31]) reg_ctrl[31] <= 1'b0;

            // Write to CTRL (0x00)
            if (s_axil_awready && s_axil_awvalid && s_axil_wready && s_axil_wvalid) begin
                if (awaddr_reg[3:0] == 4'h0) begin
                    for (int i = 0; i < 4; i++) begin
                        if (s_axil_wstrb[i]) reg_ctrl[(i*8) +: 8] <= s_axil_wdata[(i*8) +: 8];
                    end
                end
            end

            // Increment Hardware Event Counters
            if (reg_ctrl[31]) begin
                reg_poison_cnt <= 32'd0;
                reg_atomic_cnt <= 32'd0;
            end else begin
                if (poison_event_pulse) reg_poison_cnt <= reg_poison_cnt + 1'b1;
                if (atomic_event_pulse) reg_atomic_cnt <= reg_atomic_cnt + 1'b1;
            end
        end
    end

    // AXI4-Lite Write Response
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s_axil_bvalid <= 1'b0;
            s_axil_bresp  <= 2'b00;
        end else begin
            if (s_axil_awready && s_axil_awvalid && ~s_axil_bvalid && s_axil_wready && s_axil_wvalid) begin
                s_axil_bvalid <= 1'b1;
                s_axil_bresp  <= (awaddr_reg[3:0] == 4'h0) ? 2'b00 : 2'b10; // SLVERR if writing RO reg
            end else if (s_axil_bvalid && s_axil_bready) begin
                s_axil_bvalid <= 1'b0;
            end
        end
    end

    // AXI4-Lite Read Handshake & Mux
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s_axil_arready <= 1'b0;
            s_axil_rvalid  <= 1'b0;
            s_axil_rresp   <= 2'b00;
            s_axil_rdata   <= 32'd0;
        end else begin
            if (~s_axil_arready && s_axil_arvalid) begin
                s_axil_arready <= 1'b1;
                s_axil_rvalid  <= 1'b1;
                s_axil_rresp   <= 2'b00;
                case (s_axil_araddr[3:0])
                    4'h0:    s_axil_rdata <= reg_ctrl;
                    4'h4:    s_axil_rdata <= {23'd0, fub_busy, live_tx_credits};
                    4'h8:    s_axil_rdata <= reg_poison_cnt;
                    4'hC:    s_axil_rdata <= reg_atomic_cnt;
                    default: begin
                        s_axil_rdata <= 32'hDEAD_BEEF;
                        s_axil_rresp <= 2'b10; // SLVERR
                    end
                endcase
            end else begin
                s_axil_arready <= 1'b0;
                if (s_axil_rvalid && s_axil_rready) begin
                    s_axil_rvalid <= 1'b0;
                end
            end
        end
    end

endmodule

