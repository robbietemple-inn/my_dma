// Copyright (c) 2024 RobbieTemple-Inn contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// inn_gp_dma – General-purpose DMA engine with ring-buffer write support.
//
// Reads data words from a FIFO input interface (valid/ready handshake) and
// writes them into a configurable ring buffer in memory via an OBI v1.6
// initiator interface.
//
// ## Ring-buffer operation
//
// The write pointer is initialised to cfg_base_addr_i whenever the DMA leaves
// StIdle.  After each successful write the pointer advances by (DataWidth/8)
// bytes.  When the pointer reaches
//
//   cfg_base_addr_i + cfg_buf_size_i * (DataWidth / 8)
//
// it wraps back to cfg_base_addr_i, creating a circular write pattern.
//
// Note: cfg_base_addr_i must be word-aligned and cfg_buf_size_i must be > 0
// whenever cfg_en_i is asserted.  These values must remain stable while the
// DMA is not in StIdle.
//
// ## Level interrupt
//
// An internal write counter (irq_cnt_q) increments after every successful
// OBI write.  While irq_cnt_q >= cfg_irq_level_i (and cfg_irq_level_i != 0)
// irq_o is held high (level interrupt).  Asserting irq_clear_i resets the
// counter to zero; if a write also completes in the same cycle, the counter
// is reset to zero and the completed write is not counted.
//
// ## Error handling
//
// An OBI error response aborts the current transfer and moves the DMA to
// StError.  status_err_o is latched.  To recover, deassert cfg_en_i (which
// returns the DMA to StIdle, clearing status_err_o) then reassert it.
//
// ## OBI v1.6 protocol
//
// This is a non-pipelined implementation (one outstanding transaction at a
// time).  Both the common case (rvalid arrives one or more cycles after gnt)
// and the zero-latency case (rvalid in the same cycle as gnt) are handled.
// The A-channel signals addr/we/be/wdata are held stable from req assertion
// until gnt is sampled high, as required by the specification.

`timescale 1ns / 1ps

module inn_gp_dma #(
  // Data bus width in bits.  Must be a power of two (e.g. 32 or 64).
  parameter int unsigned DataWidth = 32,
  // Address bus width in bits.
  parameter int unsigned AddrWidth = 32
) (
  input  logic clk_i,
  input  logic rst_ni,

  // -------------------------------------------------------------------------
  // FIFO input interface – valid/ready handshake.
  // A word is consumed when both fifo_valid_i and fifo_ready_o are high at a
  // rising clock edge.
  // -------------------------------------------------------------------------
  input  logic [DataWidth-1:0] fifo_data_i,
  input  logic                 fifo_valid_i,
  output logic                 fifo_ready_o,

  // -------------------------------------------------------------------------
  // OBI v1.6 initiator interface – write only.
  // -------------------------------------------------------------------------
  // A channel
  output logic                   obi_req_o,
  input  logic                   obi_gnt_i,
  output logic [AddrWidth-1:0]   obi_addr_o,
  output logic                   obi_we_o,
  output logic [DataWidth/8-1:0] obi_be_o,
  output logic [DataWidth-1:0]   obi_wdata_o,
  // R channel
  input  logic                   obi_rvalid_i,
  output logic                   obi_rready_o,
  input  logic [DataWidth-1:0]   obi_rdata_i,  // unused (write-only DMA)
  input  logic                   obi_err_i,

  // -------------------------------------------------------------------------
  // Ring-buffer configuration.
  // Must remain stable while the DMA is not in StIdle.
  // -------------------------------------------------------------------------
  // Enable the DMA.  Deassert to stop cleanly after the current transaction.
  input  logic                 cfg_en_i,
  // Byte address of the first location in the ring buffer.
  input  logic [AddrWidth-1:0] cfg_base_addr_i,
  // Ring-buffer size in data words (must be > 0 when cfg_en_i is asserted).
  input  logic [31:0]          cfg_buf_size_i,
  // Number of successful writes that trigger one interrupt period.
  // Set to 0 to disable the interrupt.
  input  logic [31:0]          cfg_irq_level_i,

  // -------------------------------------------------------------------------
  // Interrupt interface.
  // -------------------------------------------------------------------------
  // Level interrupt: held high while write count >= cfg_irq_level_i.
  output logic irq_o,
  // Clear the write counter (acknowledge interrupt).
  input  logic irq_clear_i,

  // -------------------------------------------------------------------------
  // Status.
  // -------------------------------------------------------------------------
  // High while a transaction is actively in progress.
  output logic status_busy_o,
  // Latched error flag.  Cleared when the DMA (re-)enters StIdle.
  output logic status_err_o
);

  // -------------------------------------------------------------------------
  // Local parameters
  // -------------------------------------------------------------------------
  // Byte-enable width.
  localparam int unsigned BeWidth = DataWidth / 8;
  // Address stride between consecutive words (bytes).
  localparam int unsigned AddrStep = BeWidth;

  // -------------------------------------------------------------------------
  // State encoding
  // -------------------------------------------------------------------------
  typedef enum logic [2:0] {
    StIdle    = 3'b000,  // Idle; waiting for cfg_en_i.
    StFetch   = 3'b001,  // Accepting one word from the FIFO.
    StObiAddr = 3'b010,  // OBI address phase: req asserted, waiting for gnt.
    StObiResp = 3'b011,  // OBI response phase: waiting for rvalid.
    StError   = 3'b100   // Halted on OBI error.
  } state_e;

  // -------------------------------------------------------------------------
  // State and datapath registers
  // -------------------------------------------------------------------------
  state_e state_q, state_d;

  logic [AddrWidth-1:0] wr_ptr_q,  wr_ptr_d;   // Current ring-buffer write address
  logic [DataWidth-1:0] data_q,    data_d;      // Latched FIFO word
  logic                 err_q,     err_d;       // Sticky error bit
  logic [31:0]          irq_cnt_q, irq_cnt_d;  // Write counter for interrupt

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q   <= StIdle;
      wr_ptr_q  <= '0;
      data_q    <= '0;
      err_q     <= 1'b0;
      irq_cnt_q <= '0;
    end else begin
      state_q   <= state_d;
      wr_ptr_q  <= wr_ptr_d;
      data_q    <= data_d;
      err_q     <= err_d;
      irq_cnt_q <= irq_cnt_d;
    end
  end

  // -------------------------------------------------------------------------
  // Derived combinatorial signals
  // -------------------------------------------------------------------------

  // Buffer end address (exclusive upper bound).
  // AddrStep is a power-of-two constant so this synthesises to a left shift.
  logic [AddrWidth-1:0] buf_end_addr;
  assign buf_end_addr = cfg_base_addr_i +
                        AddrWidth'(cfg_buf_size_i) * AddrWidth'(AddrStep);

  // Next write pointer with wrap-around.
  // Uses == rather than >= so that natural unsigned overflow is handled
  // correctly when the buffer extends to the top of the address space.
  logic [AddrWidth-1:0] wr_ptr_next;
  assign wr_ptr_next = ((wr_ptr_q + AddrWidth'(AddrStep)) == buf_end_addr) ?
                       cfg_base_addr_i : (wr_ptr_q + AddrWidth'(AddrStep));

  // A write successfully completes (rvalid sampled, no error) from either
  // StObiResp (normal case) or StObiAddr when gnt and rvalid arrive together
  // (zero-latency target).
  logic write_done;
  assign write_done = (((state_q == StObiResp) ||
                        (state_q == StObiAddr && obi_gnt_i)) &&
                       obi_rvalid_i && !obi_err_i);

  // -------------------------------------------------------------------------
  // Combinational next-state and output logic
  // -------------------------------------------------------------------------
  always_comb begin
    // Default: hold all registers.
    state_d  = state_q;
    wr_ptr_d = wr_ptr_q;
    data_d   = data_q;
    err_d    = err_q;

    // IRQ counter: irq_clear_i has priority over write_done increment.
    if (irq_clear_i) begin
      irq_cnt_d = '0;
    end else if (write_done) begin
      irq_cnt_d = irq_cnt_q + 32'd1;
    end else begin
      irq_cnt_d = irq_cnt_q;
    end

    // OBI A-channel defaults.
    obi_req_o    = 1'b0;
    obi_we_o     = 1'b1;                // DMA always writes.
    obi_be_o     = {BeWidth{1'b1}};     // Full-word byte enables.
    obi_addr_o   = wr_ptr_q;
    obi_wdata_o  = data_q;
    // OBI R-channel: always accept the response.
    obi_rready_o = 1'b1;

    fifo_ready_o  = 1'b0;
    status_busy_o = 1'b0;

    unique case (state_q)

      // StIdle: load write pointer from configuration; wait for enable.
      StIdle: begin
        wr_ptr_d = cfg_base_addr_i;
        err_d    = 1'b0;
        if (cfg_en_i && (cfg_buf_size_i != '0)) begin
          state_d = StFetch;
        end
      end

      // StFetch: present fifo_ready_o; latch the next data word.
      StFetch: begin
        status_busy_o = 1'b1;
        fifo_ready_o  = 1'b1;
        if (!cfg_en_i) begin
          state_d = StIdle;
        end else if (fifo_valid_i) begin
          data_d  = fifo_data_i;
          state_d = StObiAddr;
        end
      end

      // StObiAddr: assert req; hold A-channel stable until gnt.
      // Also handles zero-latency targets where rvalid arrives with gnt.
      StObiAddr: begin
        status_busy_o = 1'b1;
        obi_req_o     = 1'b1;
        if (obi_gnt_i) begin
          if (obi_rvalid_i) begin
            // Zero-latency response in same cycle as grant.
            if (obi_err_i) begin
              err_d   = 1'b1;
              state_d = StError;
            end else begin
              wr_ptr_d = wr_ptr_next;
              if (cfg_en_i) begin
                state_d = StFetch;
              end else begin
                state_d = StIdle;
              end
            end
          end else begin
            state_d = StObiResp;
          end
        end
      end

      // StObiResp: wait for rvalid; advance pointer or signal error.
      StObiResp: begin
        status_busy_o = 1'b1;
        if (obi_rvalid_i) begin
          if (obi_err_i) begin
            err_d   = 1'b1;
            state_d = StError;
          end else begin
            wr_ptr_d = wr_ptr_next;
            if (cfg_en_i) begin
              state_d = StFetch;
            end else begin
              state_d = StIdle;
            end
          end
        end
      end

      // StError: halted on error.  Deassert cfg_en_i to clear and restart.
      StError: begin
        if (!cfg_en_i) begin
          state_d = StIdle;
        end
      end

      default: state_d = StIdle;
    endcase
  end

  // -------------------------------------------------------------------------
  // Output assignments
  // -------------------------------------------------------------------------

  // Level interrupt: held high while write count meets or exceeds threshold.
  assign irq_o        = (cfg_irq_level_i != '0) &&
                        (irq_cnt_q >= cfg_irq_level_i);
  assign status_err_o = err_q;

  // -------------------------------------------------------------------------
  // Parameter assertions (elaboration-time checks)
  // -------------------------------------------------------------------------
`ifndef SYNTHESIS
  initial begin : gen_param_check
    assert ((DataWidth & (DataWidth - 1)) == 0)
      else $fatal(1, "%m: DataWidth (%0d) must be a power of two.", DataWidth);
    assert (AddrWidth >= $clog2(DataWidth))
      else $fatal(1, "%m: AddrWidth (%0d) must be >= $clog2(DataWidth).",
                  AddrWidth);
  end : gen_param_check
`endif

endmodule : inn_gp_dma
