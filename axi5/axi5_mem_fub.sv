`timescale 1ns / 1ps

module axi5_mem_fub #(
    parameter int AXI_ID_WIDTH   = 8,
    parameter int AXI_ADDR_WIDTH = 16,
    parameter int AXI_DATA_WIDTH = 64,
    parameter int AXIL_ADDR_WIDTH= 12,
    parameter int AXIL_DATA_WIDTH= 32,
    parameter int MAX_CREDITS    = 8
)(
    input  logic                        clk,
    input  logic                        rst_n,

    // =========================================================================
    // FUB AXI5 Write Interface (From axi5_slave_wr)
    // =========================================================================
    input  logic [AXI_ID_WIDTH-1:0]     fub_axi_awid,
    input  logic [AXI_ADDR_WIDTH-1:0]   fub_axi_awaddr,
    input  logic [7:0]                  fub_axi_awlen,
    input  logic [2:0]                  fub_axi_awsize,
    input  logic [1:0]                  fub_axi_awburst,
    input  logic [5:0]                  fub_axi_awatop,
    input  logic                        fub_axi_awvalid,
    output logic                        fub_axi_awready,

    input  logic [AXI_DATA_WIDTH-1:0]   fub_axi_wdata,
    input  logic [AXI_DATA_WIDTH/8-1:0] fub_axi_wstrb,
    input  logic                        fub_axi_wlast,
    input  logic                        fub_axi_wpoison,
    input  logic                        fub_axi_wvalid,
    output logic                        fub_axi_wready,

    output logic [AXI_ID_WIDTH-1:0]     fub_axi_bid,
    output logic [1:0]                  fub_axi_bresp,
    output logic                        fub_axi_bvalid,
    input  logic                        fub_axi_bready,

    // =========================================================================
    // FUB AXI5 Read Interface (From axi5_slave_rd)
    // =========================================================================
    input  logic [AXI_ID_WIDTH-1:0]     fub_axi_arid,
    input  logic [AXI_ADDR_WIDTH-1:0]   fub_axi_araddr,
    input  logic [7:0]                  fub_axi_arlen,
    input  logic [2:0]                  fub_axi_arsize,
    input  logic [1:0]                  fub_axi_arburst,
    input  logic                        fub_axi_arvalid,
    output logic                        fub_axi_arready,

    output logic [AXI_ID_WIDTH-1:0]     fub_axi_rid,
    output logic [AXI_DATA_WIDTH-1:0]   fub_axi_rdata,
    output logic [1:0]                  fub_axi_rresp,
    output logic                        fub_axi_rlast,
    output logic                        fub_axi_rvalid,
    input  logic                        fub_axi_rready,

    // =========================================================================
    // AXI4-Lite Control & Status Register (CSR) Interface
    // =========================================================================
    input  logic [AXIL_ADDR_WIDTH-1:0]  s_axil_awaddr,
    input  logic                        s_axil_awvalid,
    output logic                        s_axil_awready,
    input  logic [AXIL_DATA_WIDTH-1:0]  s_axil_wdata,
    input  logic [AXIL_DATA_WIDTH/8-1:0]s_axil_wstrb,
    input  logic                        s_axil_wvalid,
    output logic                        s_axil_wready,
    output logic [1:0]                  s_axil_bresp,
    output logic                        s_axil_bvalid,
    input  logic                        s_axil_bready,
    input  logic [AXIL_ADDR_WIDTH-1:0]  s_axil_araddr,
    input  logic                        s_axil_arvalid,
    output logic                        s_axil_arready,
    output logic [AXIL_DATA_WIDTH-1:0]  s_axil_rdata,
    output logic [1:0]                  s_axil_rresp,
    output logic                        s_axil_rvalid,
    input  logic                        s_axil_rready
);

    localparam int SRAM_DEPTH      = 1024;
    localparam int SRAM_ADDR_WIDTH = $clog2(SRAM_DEPTH); // 10 bits for 8KB (64-bit words)
    localparam int BYTE_OFFSET_BITS= $clog2(AXI_DATA_WIDTH / 8); // 3 bits

    // =========================================================================
    // CSR Sideband Signals & Effective Reset
    // =========================================================================
    logic       fub_enable;
    logic       atomic_enable;
    logic       soft_reset;
    logic [7:0] live_tx_credits;
    logic       fub_busy;
    logic       poison_event_pulse;
    logic       atomic_event_pulse;

    logic       eff_rst_n;
    assign eff_rst_n = rst_n & ~soft_reset;

    // =========================================================================
    // Credit-Based Flow Control Engine
    // =========================================================================
    logic can_accept;
    logic credit_consume;
    logic credit_return;

    assign can_accept = fub_enable && (live_tx_credits > 8'd0);

    always_ff @(posedge clk or negedge eff_rst_n) begin
        if (!eff_rst_n) begin
            live_tx_credits <= MAX_CREDITS[7:0]; // Resets to 8 (STATUS = 0x0000_0008)
        end else begin
            case ({credit_consume, credit_return})
                2'b10:   live_tx_credits <= live_tx_credits - 8'd1;
                2'b01:   live_tx_credits <= live_tx_credits + 8'd1;
                default: live_tx_credits <= live_tx_credits; // Simultaneous or neither
            endcase
        end
    end

    // =========================================================================
    // Write & Far-Atomic 4-State RMW FSM
    // =========================================================================
    typedef enum logic [2:0] {
        WR_IDLE       = 3'd0,
        WR_DATA       = 3'd1,
        WR_ATOM_READ  = 3'd2,
        WR_ATOM_ALU   = 3'd3,
        WR_ATOM_WRITE = 3'd4,
        WR_RESP       = 3'd5
    } wr_state_t;

    wr_state_t wr_state, wr_next;

    // Latched Write Transaction Context
    logic [AXI_ID_WIDTH-1:0]     awid_reg;
    logic [5:0]                  awatop_reg;
    logic                        is_atomic_tx;
    logic                        is_atomic_load;
    logic                        poison_detected;
    logic [AXI_DATA_WIDTH-1:0]   atom_wdata_reg;
    logic [AXI_DATA_WIDTH/8-1:0] atom_wstrb_reg;
    logic [AXI_DATA_WIDTH-1:0]   atom_orig_rdata;

    // Write Burst Address Generator Signals
    logic                        wr_addr_load;
    logic                        wr_addr_next;
    logic [AXI_ADDR_WIDTH-1:0]   wr_curr_addr;

    // Atomic ALU Signals
    logic [AXI_DATA_WIDTH-1:0]   alu_result;

    // Read FSM State & Signals
    typedef enum logic [1:0] {
        RD_IDLE      = 2'd0,
        RD_SRAM_WAIT = 2'd1,
        RD_DATA      = 2'd2
    } rd_state_t;

    rd_state_t rd_state, rd_next;

    logic [AXI_ID_WIDTH-1:0]     arid_reg;
    logic [7:0]                  rd_beats_rem;
    logic                        rd_addr_load;
    logic                        rd_addr_next;
    logic [AXI_ADDR_WIDTH-1:0]   rd_curr_addr;

    // SRAM Interface Signals
    logic                        sram_wr_en;
    logic [SRAM_ADDR_WIDTH-1:0]  sram_wr_addr;
    logic [AXI_DATA_WIDTH-1:0]   sram_wr_data;
    logic [AXI_DATA_WIDTH/8-1:0] sram_wr_strb;

    logic                        sram_rd_en;
    logic [SRAM_ADDR_WIDTH-1:0]  sram_rd_addr;
    logic [AXI_DATA_WIDTH-1:0]   sram_rd_data;

    assign fub_busy = (wr_state != WR_IDLE) || (rd_state != RD_IDLE);

    // -------------------------------------------------------------------------
    // Write Control FSM
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or negedge eff_rst_n) begin
        if (!eff_rst_n) begin
            wr_state        <= WR_IDLE;
            awid_reg        <= '0;
            awatop_reg      <= '0;
            is_atomic_tx    <= 1'b0;
            is_atomic_load  <= 1'b0;
            poison_detected <= 1'b0;
            atom_wdata_reg  <= '0;
            atom_wstrb_reg  <= '0;
            atom_orig_rdata <= '0;
        end else begin
            wr_state <= wr_next;

            if (wr_state == WR_IDLE && fub_axi_awvalid && fub_axi_awready) begin
                awid_reg        <= fub_axi_awid;
                awatop_reg      <= fub_axi_awatop;
                // AXI5 AWATOP: [5:4] != 2'b00 indicates Atomic transaction
                is_atomic_tx    <= (fub_axi_awatop[5:4] != 2'b00) && atomic_enable;
                // AtomicLoad (10xxxx) or AtomicSwap (110000) returns original data on R-channel
                is_atomic_load  <= (fub_axi_awatop[5:4] == 2'b10) || (fub_axi_awatop == 6'b110000);
                poison_detected <= 1'b0;
            end

            if (wr_state == WR_DATA && fub_axi_wvalid && fub_axi_wready) begin
                if (fub_axi_wpoison) begin
                    poison_detected <= 1'b1;
                end
                if (is_atomic_tx) begin
                    atom_wdata_reg <= fub_axi_wdata;
                    atom_wstrb_reg <= fub_axi_wstrb;
                end
            end

            // Capture original memory value after 1-cycle synchronous SRAM read latency
            if (wr_state == WR_ATOM_ALU) begin
                atom_orig_rdata <= sram_rd_data;
            end
        end
    end

    always_comb begin
        wr_next            = wr_state;
        fub_axi_awready    = 1'b0;
        fub_axi_wready     = 1'b0;
        fub_axi_bvalid     = 1'b0;
        fub_axi_bid        = awid_reg;
        fub_axi_bresp      = poison_detected ? 2'b10 : 2'b00; // SLVERR on WPOISON, else OKAY

        wr_addr_load       = 1'b0;
        wr_addr_next       = 1'b0;
        sram_wr_en         = 1'b0;
        sram_wr_addr       = wr_curr_addr[BYTE_OFFSET_BITS +: SRAM_ADDR_WIDTH];
        sram_wr_data       = fub_axi_wdata;
        sram_wr_strb       = fub_axi_wstrb;

        poison_event_pulse = 1'b0;
        atomic_event_pulse = 1'b0;
        credit_consume     = 1'b0;
        credit_return      = 1'b0;

        case (wr_state)
            WR_IDLE: begin
                // Gate ingress with credit availability
                if (can_accept && fub_axi_awvalid) begin
                    fub_axi_awready = 1'b1;
                    wr_addr_load    = 1'b1;
                    credit_consume  = 1'b1;
                    wr_next         = WR_DATA;
                end
            end

            WR_DATA: begin
                fub_axi_wready = 1'b1;
                if (fub_axi_wvalid) begin
                    // RAS & Poison Firewall check
                    if (fub_axi_wpoison) begin
                        sram_wr_en         = 1'b0; // Mask corrupted beat
                        poison_event_pulse = 1'b1;
                    end else if (!is_atomic_tx) begin
                        sram_wr_en         = 1'b1; // Normal write commit
                    end

                    if (fub_axi_wlast) begin
                        if (is_atomic_tx && !fub_axi_wpoison && !poison_detected) begin
                            wr_next = WR_ATOM_READ;
                        end else begin
                            wr_next = WR_RESP;
                        end
                    end else begin
                        wr_addr_next = 1'b1;
                    end
                end
            end

            // State 1 of RMW: Issue SRAM Read
            WR_ATOM_READ: begin
                wr_next = WR_ATOM_ALU;
            end

            // State 2 of RMW: SRAM Read data arrives, combinational ALU computes result
            WR_ATOM_ALU: begin
                wr_next = WR_ATOM_WRITE;
            end

            // State 3 of RMW: Commit ALU result back to SRAM
            WR_ATOM_WRITE: begin
                sram_wr_en         = 1'b1;
                sram_wr_data       = alu_result;
                sram_wr_strb       = atom_wstrb_reg;
                atomic_event_pulse = 1'b1;
                wr_next            = WR_RESP;
            end

            // State 4: Send Write Response & return credit (wait for R-channel if AtomicLoad)
            WR_RESP: begin
                if (!is_atomic_load || (rd_state == RD_IDLE)) begin
                    fub_axi_bvalid = 1'b1;
                    if (fub_axi_bready) begin
                        credit_return = 1'b1;
                        wr_next       = WR_IDLE;
                    end
                end
            end

            default: wr_next = WR_IDLE;
        endcase
    end

    // -------------------------------------------------------------------------
    // Read Control FSM (Handles Normal AR Bursts + AtomicLoad R-Channel Return)
    // -------------------------------------------------------------------------
    logic atomic_rd_trigger;
    assign atomic_rd_trigger = (wr_state == WR_ATOM_WRITE) && is_atomic_load;

    always_ff @(posedge clk or negedge eff_rst_n) begin
        if (!eff_rst_n) begin
            rd_state     <= RD_IDLE;
            arid_reg     <= '0;
            rd_beats_rem <= 8'd0;
        end else begin
            rd_state <= rd_next;

            if (rd_state == RD_IDLE) begin
                if (atomic_rd_trigger) begin
                    arid_reg     <= awid_reg;
                    rd_beats_rem <= 8'd0;
                end else if (fub_axi_arvalid && fub_axi_arready) begin
                    arid_reg     <= fub_axi_arid;
                    rd_beats_rem <= fub_axi_arlen;
                end
            end else if (rd_state == RD_DATA && fub_axi_rvalid && fub_axi_rready) begin
                if (rd_beats_rem > 8'd0) begin
                    rd_beats_rem <= rd_beats_rem - 8'd1;
                end
            end
        end
    end

    always_comb begin
        rd_next         = rd_state;
        fub_axi_arready = 1'b0;
        fub_axi_rvalid  = 1'b0;
        fub_axi_rid     = arid_reg;
        fub_axi_rdata   = is_atomic_load ? atom_orig_rdata : sram_rd_data;
        fub_axi_rresp   = 2'b00; // OKAY
        fub_axi_rlast   = (rd_beats_rem == 8'd0);

        rd_addr_load    = 1'b0;
        rd_addr_next    = 1'b0;

        // Arbitrate SRAM Port B (Read Port) between Atomic RMW and Read Channel
        sram_rd_en      = 1'b0;
        sram_rd_addr    = rd_curr_addr[BYTE_OFFSET_BITS +: SRAM_ADDR_WIDTH];

        if (wr_state == WR_ATOM_READ) begin
            sram_rd_en   = 1'b1;
            sram_rd_addr = wr_curr_addr[BYTE_OFFSET_BITS +: SRAM_ADDR_WIDTH];
        end

        case (rd_state)
            RD_IDLE: begin
                if (atomic_rd_trigger) begin
                    rd_next = RD_DATA; // Data already captured in atom_orig_rdata
                end else if (fub_enable && fub_axi_arvalid && (wr_state != WR_ATOM_READ)) begin
                    fub_axi_arready = 1'b1;
                    rd_addr_load    = 1'b1;
                    rd_next         = RD_SRAM_WAIT;
                end
            end

            RD_SRAM_WAIT: begin
                if (wr_state != WR_ATOM_READ) begin
                    sram_rd_en = 1'b1;
                    rd_next    = RD_DATA;
                end
            end

            RD_DATA: begin
                fub_axi_rvalid = 1'b1;
                if (fub_axi_rready) begin
                    if (rd_beats_rem == 8'd0) begin
                        rd_next = RD_IDLE;
                    end else begin
                        rd_addr_next = 1'b1;
                        rd_next      = RD_SRAM_WAIT;
                    end
                end
            end

            default: rd_next = RD_IDLE;
        endcase
    end

    // =========================================================================
    // Sub-Module Instantiations
    // =========================================================================

    // 1. Write Burst Address Generator
    axi5_burst_addr_gen #(
        .ADDR_WIDTH (AXI_ADDR_WIDTH)
    ) u_wr_addr_gen (
        .clk          (clk),
        .rst_n        (eff_rst_n),
        .load_en      (wr_addr_load),
        .start_addr   (fub_axi_awaddr),
        .burst_len    (fub_axi_awlen),
        .burst_size   (fub_axi_awsize),
        .burst_type   (fub_axi_awburst),
        .next_beat    (wr_addr_next),
        .current_addr (wr_curr_addr)
    );

    // 2. Read Burst Address Generator
    axi5_burst_addr_gen #(
        .ADDR_WIDTH (AXI_ADDR_WIDTH)
    ) u_rd_addr_gen (
        .clk          (clk),
        .rst_n        (eff_rst_n),
        .load_en      (rd_addr_load),
        .start_addr   (fub_axi_araddr),
        .burst_len    (fub_axi_arlen),
        .burst_size   (fub_axi_arsize),
        .burst_type   (fub_axi_arburst),
        .next_beat    (rd_addr_next),
        .current_addr (rd_curr_addr)
    );

    // 3. Hardware Far-Atomic ALU
    axi5_atomic_alu #(
        .DATA_WIDTH (AXI_DATA_WIDTH)
    ) u_atomic_alu (
        .awatop       (awatop_reg),
        .mem_data     (sram_rd_data),
        .operand_data (atom_wdata_reg),
        .result_data  (alu_result)
    );

    // 4. 64-bit Dual-Port SRAM (8 KB)
    dual_port_sram #(
        .DATA_WIDTH (AXI_DATA_WIDTH),
        .DEPTH      (SRAM_DEPTH)
    ) u_sram (
        .clk     (clk),
        .wr_en   (sram_wr_en),
        .wr_addr (sram_wr_addr),
        .wr_data (sram_wr_data),
        .wr_strb (sram_wr_strb),
        .rd_en   (sram_rd_en),
        .rd_addr (sram_rd_addr),
        .rd_data (sram_rd_data)
    );

    // 5. AXI4-Lite Control & Status Register Bank
    axil_csr_bank #(
        .ADDR_WIDTH (AXIL_ADDR_WIDTH),
        .DATA_WIDTH (AXIL_DATA_WIDTH)
    ) u_csr_bank (
        .clk                (clk),
        .rst_n              (rst_n), // Hard reset only so soft_reset bit can auto-clear
        .s_axil_awaddr      (s_axil_awaddr),
        .s_axil_awvalid     (s_axil_awvalid),
        .s_axil_awready     (s_axil_awready),
        .s_axil_wdata       (s_axil_wdata),
        .s_axil_wstrb       (s_axil_wstrb),
        .s_axil_wvalid      (s_axil_wvalid),
        .s_axil_wready      (s_axil_wready),
        .s_axil_bresp       (s_axil_bresp),
        .s_axil_bvalid      (s_axil_bvalid),
        .s_axil_bready      (s_axil_bready),
        .s_axil_araddr      (s_axil_araddr),
        .s_axil_arvalid     (s_axil_arvalid),
        .s_axil_arready     (s_axil_arready),
        .s_axil_rdata       (s_axil_rdata),
        .s_axil_rresp       (s_axil_rresp),
        .s_axil_rvalid      (s_axil_rvalid),
        .s_axil_rready      (s_axil_rready),
        .fub_enable         (fub_enable),
        .atomic_enable      (atomic_enable),
        .soft_reset         (soft_reset),
        .live_tx_credits    (live_tx_credits),
        .fub_busy           (fub_busy),
        .poison_event_pulse (poison_event_pulse),
        .atomic_event_pulse (atomic_event_pulse)
    );

endmodule


