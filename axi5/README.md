# AXI5 Credit-Controlled Smart Memory Endpoint

A synthesizable **AMBA AXI5 subordinate** with a 64-bit byte-masked SRAM, **credit-based ingress flow control**, a **hardware far-atomic ALU** (`AWATOP`), a **RAS poison firewall** (`WPOISON`), and an **AXI4-Lite CSR bank**.

The front-end AXI5 transport is third-party IP used unmodified. Everything behind the `fub_axi_*` boundary is original RTL.

> Protocol background (credited transport, atomics, exclusives, MPAM, MTE): [`docs/AXI5_THEORY_NOTES.md`](docs/AXI5_THEORY_NOTES.md)

---

## Highlights

| Feature | Description |
|---|---|
| **Credit flow control** | Up-down credit counter (`MAX_CREDITS = 8`) gates new AW/AR acceptance. At zero credits, backpressure reaches the front-end skid buffers without dropping beats |
| **Far-atomic ALU** | Decodes `AWATOP` and runs read-modify-write inside the endpoint (SRAM read, ALU, write-back). The external interconnect is never locked |
| **RAS poison firewall** | Samples `WPOISON` on every write beat. Poisoned data is not committed, the event is counted, and the write response is `SLVERR` |
| **Burst address generator** | `FIXED`, `INCR`, `WRAP`; up to 256 beats (`AxLEN[7:0]`); one instance each for the write and read paths |
| **Memory** | 1024 x 64-bit (8 KB) dual-port SRAM, per-byte `WSTRB` masking, 1-cycle registered read |
| **CSR bank** | AXI4-Lite slave: enable bits, soft reset, live credit count, poison and atomic counters |

---

## Architecture

```text
     AXI5 Manager (external)                         Host firmware
              |                                            |
              v  AXI5                                      v  AXI4-Lite
+--------------------------------------------+             |
| FRONT-END TRANSPORT (RTLDesignSherpa)      |             |
| axi5_slave_wr / axi5_slave_rd              |             |
| - skid buffers, AWAKEUP clock gating       |             |
| - external handshake -> clean fub_axi_*    |             |
+---------------------+----------------------+             |
                      | fub_axi_*                          |
                      v                                    |
+-----------------------------------------------------+    |
| axi5_mem_fub  (custom back-end, original RTL)       |    |
|                                                     |    |
|  +---------------+  can_accept  +----------------+  |    |
|  | Credit Flow   |------------->| Ingress gate   |  |    |
|  | Control       |              | (AW / AR)      |  |    |
|  | tx_credits    |<--+          +-------+--------+  |    |
|  +---------------+   |                  |           |    |
|        consume/return|                  v           |    |
|                      |      +-----------------+     |    |
|                      +------| Write FSM       |     |    |
|                             | Read FSM        |     |    |
|  +---------------+          +--+-----+-----+--+     |    |
|  | Burst Addr    |<------------+     |     |        |    |
|  | Gen (WR / RD) |                   |     |        |    |
|  | FIXED/INCR/   |      WPOISON      |     | AWATOP |    |
|  | WRAP          |      +------------+     |        |    |
|  +-------+-------+      v                  v        |    |
|          |       +--------------+   +-------------+  |    |
|          |       | Poison       |   | Atomic ALU  |  |    |
|          |       | Firewall     |   | READ->ALU-> |  |    |
|          |       | drop+SLVERR  |   | WRITE       |  |    |
|          |       +------+-------+   +------+------+  |    |
|          v              |                  |         |    |
|  +--------------------------------------------+      |    |
|  | 64-bit Dual-Port SRAM (byte-masked WSTRB)  |      |    |
|  +--------------------------------------------+      |    |
|                         | poison_cnt / atomic_cnt    |    |
|                         v                            |    |
|  +--------------------------------------------+      |    |
|  | AXI4-Lite CSR Bank                         |<-----+----+
|  | CTRL | STATUS | POISON_CNT | ATOMIC_CNT    |      |
|  +--------------------------------------------+      |
+-----------------------------------------------------+
```

---

## Atomic Support

Decoded from `AWATOP[5:0]` in `axi5_atomic_alu.sv`:

| Transaction | `AWATOP` | Status |
|---|---|:---:|
| AtomicStore: ADD, CLR, EOR, SET, SMAX, SMIN, UMAX, UMIN | `010xxx` (op in `[2:0]`) | Supported |
| AtomicLoad: same 8 ops, returns original value | `100xxx` | Supported |
| AtomicSwap | `110000` | Supported |
| AtomicCompare | `110001` | Not implemented |
| Big-endian variants (`AWATOP[3] = 1`) | `011xxx`, `101xxx` | Not implemented |

---

## CSR Register Map

AXI4-Lite, 32-bit, 12-bit address bus (decoded on `addr[3:0]`).

| Offset | Name | Access | Reset | Fields |
|:---:|---|:---:|:---:|---|
| `0x00` | `CTRL` | RW | `0x0000_0003` | `[0]` FUB enable, `[1]` atomic enable, `[31]` soft reset (self-clearing) |
| `0x04` | `STATUS` | RO | `0x0000_0008` | `[7:0]` live `tx_credits`, `[8]` FUB busy |
| `0x08` | `POISON_CNT` | RO | `0x0000_0000` | Poisoned write beats blocked |
| `0x0C` | `ATOMIC_CNT` | RO | `0x0000_0000` | Atomic transactions executed |

Writing a read-only register returns `SLVERR`. Soft reset also clears both counters.

---

## Parameters (`axi5_mem_fub`)

| Parameter | Default | Meaning |
|---|:---:|---|
| `AXI_ID_WIDTH` | 8 | AXI ID width |
| `AXI_ADDR_WIDTH` | 16 | AXI address width |
| `AXI_DATA_WIDTH` | 64 | AXI data width (must match SRAM) |
| `AXIL_ADDR_WIDTH` / `AXIL_DATA_WIDTH` | 12 / 32 | CSR bus widths |
| `MAX_CREDITS` | 8 | Credit counter reset value |

---

## Repository Structure

```text
axi5_credit_endpoint/
├── rtl/
│   ├── dual_port_sram.sv         # 64-bit byte-masked dual-port SRAM
│   ├── axi5_burst_addr_gen.sv    # FIXED / INCR / WRAP address calculator
│   ├── axi5_atomic_alu.sv        # Far-atomic combinational ALU
│   ├── axil_csr_bank.sv          # AXI4-Lite CSR slave
│   ├── axi5_mem_fub.sv           # Back-end FUB: credit, RAS, RMW FSM, SRAM glue
│   └── axi5_mem_ctrl_top.sv      # Top: RTLDesignSherpa front-end + FUB
├── tb/
│   └── test_axi5_endpoint.py     # CocoTB tests
└── docs/
    ├── AXI5_THEORY_NOTES.md      # AXI5 protocol reference
    └── architecture_deck.pdf     # Architecture slides
```

---

## Verification

Stack: **CocoTB (Python)**, **Verilator**, **SystemVerilog Assertions**.

- [x] **SRAM and burst math:** `WSTRB` byte-lane masking, simultaneous read/write, `WRAP` boundary rollover
- [ ] **Credit starvation:** hold `credit_return = 0`, verify clean stall at `tx_credits == 0` with no packet loss
- [ ] **Poison injection:** assert `WPOISON` mid-burst, verify SRAM untouched, `SLVERR` returned, `POISON_CNT` incremented
- [ ] **Atomic hazards:** back-to-back `AtomicADD` to the same address, verify RMW integrity

---

## Quick Start

```bash
# Prerequisites
sudo apt install verilator
pip install cocotb pytest

# Lint the RTL
verilator --lint-only -Wall --top-module axi5_mem_fub rtl/*.sv

# Run CocoTB regression (from tb/, with a cocotb Makefile targeting Verilator)
cd tb && make SIM=verilator
```

The RTLDesignSherpa `axi5_slave_wr` / `axi5_slave_rd` sources must be added to the file list when building the full top level.

---

## Scope Notes

- Address space is 8 KB with no address decode: accesses above 8 KB alias into the SRAM.
- CSR decode uses `addr[3:0]` only, so registers alias across the 12-bit space.

## Third-Party IP

Front-end transport: **RTLDesignSherpa** `axi5_slave_wr` / `axi5_slave_rd`, unmodified, under its original license.

## License

MIT for original RTL. Third-party IP retains its own license.
