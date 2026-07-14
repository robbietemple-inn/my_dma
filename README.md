# my_dma

## `inn_gp_dma` – General-purpose DMA Engine

A general-purpose DMA block written in SystemVerilog following the
[lowRISC coding style guide](https://github.com/lowRISC/style-guides/blob/master/VerilogCodingStyle.md).

It accepts a continuous stream of data words from a **generic FIFO input
interface** (valid/ready handshake) and writes them into a configurable
**ring buffer** in memory via an **OBI v1.6 initiator interface**.

---

## Block diagram

```
  ┌─────────────────────────────────────────────────────────┐
  │                       inn_gp_dma                        │
  │                                                         │
  │  fifo_data_i  ──►                                       │
  │  fifo_valid_i ──►  FIFO        OBI v1.6      ──►  obi_req_o   │
  │  fifo_ready_o ◄──  interface   initiator     ──►  obi_addr_o  │
  │                               (write only)   ──►  obi_wdata_o │
  │                                              ──►  obi_we_o    │
  │                                              ──►  obi_be_o    │
  │                                              ──►  obi_rready_o│
  │                                              ◄──  obi_gnt_i   │
  │                                              ◄──  obi_rvalid_i│
  │                                              ◄──  obi_err_i   │
  │                                                         │
  │  cfg_en_i        ──►  Ring-buffer                       │
  │  cfg_base_addr_i ──►  configuration   irq_o      ──►   │
  │  cfg_buf_size_i  ──►                  irq_clear_i ◄──  │
  │  cfg_irq_level_i ──►                                    │
  │                       status_busy_o ──►                 │
  │                       status_err_o  ──►                 │
  └─────────────────────────────────────────────────────────┘
```

---

## Interfaces

### FIFO input interface (valid/ready)

| Signal         | Direction | Width       | Description                                  |
|----------------|-----------|-------------|----------------------------------------------|
| `fifo_data_i`  | input     | `DataWidth` | Data word presented by the FIFO              |
| `fifo_valid_i` | input     | 1           | FIFO output is valid                         |
| `fifo_ready_o` | output    | 1           | DMA is ready to consume; pop occurs on posedge when both signals are high |

### OBI v1.6 initiator interface (write-only)

**A channel**

| Signal        | Direction | Width          | Description                             |
|---------------|-----------|----------------|-----------------------------------------|
| `obi_req_o`   | output    | 1              | Request valid                           |
| `obi_gnt_i`   | input     | 1              | Request granted by target               |
| `obi_addr_o`  | output    | `AddrWidth`    | Write address (auto-incremented)        |
| `obi_we_o`    | output    | 1              | Write enable (always 1)                 |
| `obi_be_o`    | output    | `DataWidth/8`  | Byte enables (always all-1)             |
| `obi_wdata_o` | output    | `DataWidth`    | Write data                              |

**R channel**

| Signal          | Direction | Width       | Description                            |
|-----------------|-----------|-------------|----------------------------------------|
| `obi_rvalid_i`  | input     | 1           | Response valid                         |
| `obi_rready_o`  | output    | 1           | Response ready (always 1)              |
| `obi_rdata_i`   | input     | `DataWidth` | Read data (unused; write-only DMA)     |
| `obi_err_i`     | input     | 1           | Error flag from target                 |

### Ring-buffer configuration

All configuration inputs must remain **stable** while the DMA is not idle.

| Signal             | Direction | Width       | Description                                           |
|--------------------|-----------|-------------|-------------------------------------------------------|
| `cfg_en_i`         | input     | 1           | Enable DMA. Deassert for a clean stop after current transaction. |
| `cfg_base_addr_i`  | input     | `AddrWidth` | Byte address of the first word of the ring buffer.    |
| `cfg_buf_size_i`   | input     | 32          | Ring-buffer size in **data words** (must be > 0).     |
| `cfg_irq_level_i`  | input     | 32          | Number of successful writes per interrupt period. Set to 0 to disable. |

### Interrupt interface

| Signal        | Direction | Width | Description                                              |
|---------------|-----------|-------|----------------------------------------------------------|
| `irq_o`       | output    | 1     | **Level interrupt**: held high while write count ≥ `cfg_irq_level_i`. |
| `irq_clear_i` | input     | 1     | Clear the write counter (acknowledge interrupt).         |

### Status

| Signal          | Direction | Width | Description                                        |
|-----------------|-----------|-------|----------------------------------------------------|
| `status_busy_o` | output    | 1     | High while a transaction is actively in progress.  |
| `status_err_o`  | output    | 1     | Latched error flag. Cleared when DMA re-enters idle. |

---

## Parameters

| Parameter   | Default | Description                             |
|-------------|---------|-----------------------------------------|
| `DataWidth` | 32      | Data bus width in bits (must be a power of two). |
| `AddrWidth` | 32      | Address bus width in bits.              |

---

## Operation

### Normal operation

1. Set `cfg_base_addr_i`, `cfg_buf_size_i`, and `cfg_irq_level_i`.
2. Assert `cfg_en_i`. The DMA loads the write pointer from `cfg_base_addr_i`
   and enters the FIFO-fetch loop.
3. The DMA asserts `fifo_ready_o` to request a word.  When `fifo_valid_i`
   is also high, the word is latched and an OBI write is issued.
4. The write address auto-increments by `DataWidth/8` bytes after each
   successful OBI response.  When the address reaches the end of the buffer
   it wraps back to `cfg_base_addr_i`.
5. Deassert `cfg_en_i` to stop.  The DMA completes any in-flight OBI
   transaction first, then returns to idle.

### Ring-buffer wrap-around

The buffer spans addresses `[cfg_base_addr_i, cfg_base_addr_i + cfg_buf_size_i × (DataWidth/8))`.
The write pointer wraps to `cfg_base_addr_i` after writing the last word,
creating an infinite circular write pattern.

### Level interrupt

An internal counter increments on every successful write.
`irq_o` is held high while `irq_cnt >= cfg_irq_level_i` (and
`cfg_irq_level_i != 0`).  Assert `irq_clear_i` for one cycle to reset
the counter and deassert the interrupt.  If a write completes in the same
cycle as `irq_clear_i`, the counter resets to zero (the write is not
counted in the new period).

### Error recovery

An OBI error response (`obi_err_i = 1`) aborts the transfer.  The DMA
enters the error state and `status_err_o` is latched.
To recover:

1. Deassert `cfg_en_i`.  The DMA returns to idle and `status_err_o` clears.
2. Reassert `cfg_en_i` to start a new transfer.

---

## State machine

```
         ┌───────────────────────────────────────────────────┐
         │                  !cfg_en_i                        │
         ▼                                                   │
      ┌──────┐  cfg_en_i &&    ┌─────────┐  fifo_valid_i  ┌──────────┐
      │StIdle├────buf_size>0──►│ StFetch ├───────────────►│StObiAddr │
      └──────┘                 └─────────┘                └────┬─────┘
         ▲                         ▲                           │ gnt
         │  !cfg_en_i              │                           ▼
         │                         │              ┌──────────────────────┐
         │                    err? │              │  gnt & rvalid & !err │
         │                    No ──┘              │  → advance pointer   │
         │                                        │  → StFetch / StIdle  │
         │                    ┌──────────┐        └──────────────────────┘
         │                    │ StObiResp│◄── gnt & !rvalid
         │                    └────┬─────┘
         │                         │ rvalid & !err → advance pointer
         │                         │ → StFetch / StIdle
         │                         │ rvalid & err
         │                         ▼
         │                    ┌─────────┐
         └────!cfg_en_i───────│ StError │
                              └─────────┘
```

---

## Directory structure

```
.
├── rtl/
│   └── inn_gp_dma.sv     # DMA engine (RTL)
├── tb/
│   └── tb_inn_gp_dma.sv  # SystemVerilog testbench (5 test scenarios)
├── Makefile               # Icarus Verilog simulation rules
├── .gitignore
└── README.md
```

---

## Simulation

Requires [Icarus Verilog](http://iverilog.icarus.com/) (`iverilog` / `vvp`).

```bash
# Run all tests
make sim

# Run with VCD waveform dump to sim_out/tb_inn_gp_dma.vcd
make waves

# Clean build artefacts
make clean
```
