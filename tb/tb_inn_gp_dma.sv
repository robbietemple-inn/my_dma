// Copyright (c) 2024 RobbieTemple-Inn contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// tb_inn_gp_dma – Testbench for inn_gp_dma.
//
// Tests:
//   1. Basic 4-word transfer; check addresses and data.
//   2. Ring-buffer wrap-around (write more than buf_size words).
//   3. Interrupt generation and clear.
//   4. OBI error injection; check StError recovery.
//   5. Disable DMA mid-stream (clean stop after current transaction).

`timescale 1ns / 1ps

module tb_inn_gp_dma;

  // -------------------------------------------------------------------------
  // Parameters
  // -------------------------------------------------------------------------
  localparam int unsigned DataWidth  = 32;
  localparam int unsigned AddrWidth  = 32;
  localparam int unsigned BeWidth    = DataWidth / 8;
  localparam int unsigned AddrStep   = BeWidth;
  localparam int unsigned ClkPeriodNs = 10;  // 100 MHz

  // -------------------------------------------------------------------------
  // DUT I/O signals
  // -------------------------------------------------------------------------
  logic                   clk_i;
  logic                   rst_ni;

  logic [DataWidth-1:0]   fifo_data_i;
  logic                   fifo_valid_i;
  logic                   fifo_ready_o;

  logic                   obi_req_o;
  logic                   obi_gnt_i;
  logic [AddrWidth-1:0]   obi_addr_o;
  logic                   obi_we_o;
  logic [BeWidth-1:0]     obi_be_o;
  logic [DataWidth-1:0]   obi_wdata_o;
  logic                   obi_rvalid_i;
  logic                   obi_rready_o;
  logic [DataWidth-1:0]   obi_rdata_i;
  logic                   obi_err_i;

  logic                   cfg_en_i;
  logic [AddrWidth-1:0]   cfg_base_addr_i;
  logic [31:0]            cfg_buf_size_i;
  logic [31:0]            cfg_irq_level_i;

  logic                   irq_o;
  logic                   irq_clear_i;

  logic                   status_busy_o;
  logic                   status_err_o;

  // -------------------------------------------------------------------------
  // DUT instantiation
  // -------------------------------------------------------------------------
  inn_gp_dma #(
    .DataWidth(DataWidth),
    .AddrWidth(AddrWidth)
  ) u_dut (
    .clk_i          (clk_i),
    .rst_ni         (rst_ni),
    .fifo_data_i    (fifo_data_i),
    .fifo_valid_i   (fifo_valid_i),
    .fifo_ready_o   (fifo_ready_o),
    .obi_req_o      (obi_req_o),
    .obi_gnt_i      (obi_gnt_i),
    .obi_addr_o     (obi_addr_o),
    .obi_we_o       (obi_we_o),
    .obi_be_o       (obi_be_o),
    .obi_wdata_o    (obi_wdata_o),
    .obi_rvalid_i   (obi_rvalid_i),
    .obi_rready_o   (obi_rready_o),
    .obi_rdata_i    (obi_rdata_i),
    .obi_err_i      (obi_err_i),
    .cfg_en_i       (cfg_en_i),
    .cfg_base_addr_i(cfg_base_addr_i),
    .cfg_buf_size_i (cfg_buf_size_i),
    .cfg_irq_level_i(cfg_irq_level_i),
    .irq_o          (irq_o),
    .irq_clear_i    (irq_clear_i),
    .status_busy_o  (status_busy_o),
    .status_err_o   (status_err_o)
  );

  // -------------------------------------------------------------------------
  // Clock generation
  // -------------------------------------------------------------------------
  initial clk_i = 1'b0;
  always #(ClkPeriodNs / 2) clk_i = ~clk_i;

  // -------------------------------------------------------------------------
  // OBI slave model
  //   - Immediate (combinatorial) grant.
  //   - rvalid arrives one cycle after req.
  //   - err_inject causes one error response when asserted.
  // -------------------------------------------------------------------------
  logic obi_err_inject;  // Set by stimulus to inject an error on next write.

  assign obi_gnt_i = 1'b1;  // Always grant.

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      obi_rvalid_i <= 1'b0;
      obi_rdata_i  <= '0;
      obi_err_i    <= 1'b0;
    end else begin
      // rvalid fires one cycle after a request is granted.
      obi_rvalid_i <= obi_req_o;
      obi_rdata_i  <= '0;
      // Assert err when injecting an error on the response cycle.
      obi_err_i    <= obi_req_o & obi_err_inject;
    end
  end

  // -------------------------------------------------------------------------
  // OBI transaction logger
  // -------------------------------------------------------------------------
  localparam int unsigned LogSize = 64;

  logic [AddrWidth-1:0]  log_addr[0:LogSize-1];
  logic [DataWidth-1:0]  log_data[0:LogSize-1];
  int unsigned           log_count;

  // Reset log on negedge rst_ni deassertion.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      log_count <= 0;
    end else if (obi_req_o && obi_gnt_i && obi_we_o &&
                 (log_count < LogSize)) begin
      log_addr[log_count] <= obi_addr_o;
      log_data[log_count] <= obi_wdata_o;
      log_count           <= log_count + 1;
    end
  end

  // -------------------------------------------------------------------------
  // Helper tasks
  // -------------------------------------------------------------------------

  // Reset all inputs and release reset.
  task automatic do_reset();
    cfg_en_i        = 1'b0;
    cfg_base_addr_i = '0;
    cfg_buf_size_i  = '0;
    cfg_irq_level_i = '0;
    fifo_data_i     = '0;
    fifo_valid_i    = 1'b0;
    irq_clear_i     = 1'b0;
    obi_err_inject  = 1'b0;
    rst_ni          = 1'b0;
    repeat (5) @(posedge clk_i);
    @(negedge clk_i);
    rst_ni = 1'b1;
    repeat (2) @(posedge clk_i);
  endtask

  // Present one data word on the FIFO interface and wait for acceptance.
  task automatic fifo_send(input logic [DataWidth-1:0] data);
    @(negedge clk_i);
    fifo_data_i  = data;
    fifo_valid_i = 1'b1;
    // Wait for rising edge where the DMA accepts the word.
    do @(posedge clk_i); while (!fifo_ready_o);
    @(negedge clk_i);
    fifo_valid_i = 1'b0;
  endtask

  // Wait until irq_o is asserted or a timeout occurs.
  task automatic wait_irq(output bit timed_out);
    int cnt;
    timed_out = 1'b0;
    cnt = 0;
    while (!irq_o && cnt < 500) begin
      @(posedge clk_i);
      cnt++;
    end
    timed_out = (cnt >= 500);
  endtask

  // Wait until status_err_o is asserted or a timeout occurs.
  task automatic wait_err(output bit timed_out);
    int cnt;
    timed_out = 1'b0;
    cnt = 0;
    while (!status_err_o && cnt < 500) begin
      @(posedge clk_i);
      cnt++;
    end
    timed_out = (cnt >= 500);
  endtask

  // -------------------------------------------------------------------------
  // Test counters
  // -------------------------------------------------------------------------
  int unsigned pass_cnt;
  int unsigned fail_cnt;

  task automatic check(
    input bit         cond,
    input string      msg
  );
    if (cond) begin
      $display("  PASS: %s", msg);
      pass_cnt++;
    end else begin
      $display("  FAIL: %s", msg);
      fail_cnt++;
    end
  endtask

  // -------------------------------------------------------------------------
  // Main stimulus
  // -------------------------------------------------------------------------
  initial begin
    pass_cnt = 0;
    fail_cnt = 0;

`ifdef WAVES
    $dumpfile("sim_out/tb_inn_gp_dma.vcd");
    $dumpvars(0, tb_inn_gp_dma);
`endif

    do_reset();

    // -----------------------------------------------------------------------
    // Test 1: Basic 4-word transfer
    //   buf_size = 4, base = 0x1000, irq_level = 0 (disabled)
    //   Expected OBI writes:
    //     [0] addr=0x1000 data=0xDEADBEEF
    //     [1] addr=0x1004 data=0xCAFEBABE
    //     [2] addr=0x1008 data=0x12345678
    //     [3] addr=0x100C data=0xABCDEF01
    // -----------------------------------------------------------------------
    $display("\n=== Test 1: Basic 4-word transfer ===");
    log_count       = 0;
    cfg_base_addr_i = 32'h0000_1000;
    cfg_buf_size_i  = 32'd4;
    cfg_irq_level_i = 32'd0;

    @(negedge clk_i);
    cfg_en_i = 1'b1;

    fifo_send(32'hDEAD_BEEF);
    fifo_send(32'hCAFE_BABE);
    fifo_send(32'h1234_5678);
    fifo_send(32'hABCD_EF01);

    // Allow the final OBI response to be processed.
    repeat (5) @(posedge clk_i);

    @(negedge clk_i);
    cfg_en_i = 1'b0;

    repeat (3) @(posedge clk_i);

    check(log_count == 4, "4 OBI writes occurred");
    check(log_addr[0] == 32'h0000_1000, "Word 0 address");
    check(log_data[0] == 32'hDEAD_BEEF, "Word 0 data");
    check(log_addr[1] == 32'h0000_1004, "Word 1 address");
    check(log_data[1] == 32'hCAFE_BABE, "Word 1 data");
    check(log_addr[2] == 32'h0000_1008, "Word 2 address");
    check(log_data[2] == 32'h1234_5678, "Word 2 data");
    check(log_addr[3] == 32'h0000_100C, "Word 3 address");
    check(log_data[3] == 32'hABCD_EF01, "Word 3 data");
    check(!status_err_o, "No error");

    // -----------------------------------------------------------------------
    // Test 2: Ring-buffer wrap-around
    //   buf_size = 3, base = 0x2000
    //   Writing 6 words; last 3 should overwrite first 3.
    //   Expected write address sequence:
    //     0x2000, 0x2004, 0x2008, 0x2000, 0x2004, 0x2008
    // -----------------------------------------------------------------------
    $display("\n=== Test 2: Ring-buffer wrap-around (buf_size=3, 6 words) ===");
    do_reset();
    log_count       = 0;
    cfg_base_addr_i = 32'h0000_2000;
    cfg_buf_size_i  = 32'd3;
    cfg_irq_level_i = 32'd0;

    @(negedge clk_i);
    cfg_en_i = 1'b1;

    for (int i = 0; i < 6; i++) begin
      fifo_send(32'(i + 1));
    end

    repeat (5) @(posedge clk_i);
    @(negedge clk_i);
    cfg_en_i = 1'b0;
    repeat (3) @(posedge clk_i);

    check(log_count == 6, "6 OBI writes occurred");
    check(log_addr[0] == 32'h0000_2000, "Wrap word 0 addr");
    check(log_addr[1] == 32'h0000_2004, "Wrap word 1 addr");
    check(log_addr[2] == 32'h0000_2008, "Wrap word 2 addr");
    check(log_addr[3] == 32'h0000_2000, "Wrap word 3 wraps to base");
    check(log_addr[4] == 32'h0000_2004, "Wrap word 4 addr");
    check(log_addr[5] == 32'h0000_2008, "Wrap word 5 addr");

    // -----------------------------------------------------------------------
    // Test 3: Interrupt generation and clear
    //   buf_size = 8, irq_level = 3
    //   irq_o must assert after 3rd write, deassert after irq_clear_i,
    //   and assert again after 3 more writes.
    // -----------------------------------------------------------------------
    $display("\n=== Test 3: Interrupt generation and clear ===");
    do_reset();
    log_count       = 0;
    cfg_base_addr_i = 32'h0000_3000;
    cfg_buf_size_i  = 32'd8;
    cfg_irq_level_i = 32'd3;

    @(negedge clk_i);
    cfg_en_i = 1'b1;

    // Send 3 words; irq_o should assert.
    fifo_send(32'hAAAA_0001);
    fifo_send(32'hAAAA_0002);
    fifo_send(32'hAAAA_0003);
    repeat (5) @(posedge clk_i);

    check(irq_o, "IRQ asserted after 3 writes");

    // Clear the interrupt.
    @(negedge clk_i);
    irq_clear_i = 1'b1;
    @(posedge clk_i);
    @(negedge clk_i);
    irq_clear_i = 1'b0;
    @(posedge clk_i);

    check(!irq_o, "IRQ deasserted after clear");

    // Send 3 more words; irq_o should assert again.
    fifo_send(32'hAAAA_0004);
    fifo_send(32'hAAAA_0005);
    fifo_send(32'hAAAA_0006);
    repeat (5) @(posedge clk_i);

    check(irq_o, "IRQ re-asserted after 3 more writes");

    @(negedge clk_i);
    cfg_en_i = 1'b0;

    // -----------------------------------------------------------------------
    // Test 4: OBI error injection; check StError recovery
    // -----------------------------------------------------------------------
    $display("\n=== Test 4: OBI error injection and recovery ===");
    do_reset();
    log_count       = 0;
    cfg_base_addr_i = 32'h0000_4000;
    cfg_buf_size_i  = 32'd4;
    cfg_irq_level_i = 32'd0;

    @(negedge clk_i);
    cfg_en_i = 1'b1;

    // Send first word (no error).
    fifo_send(32'h1111_1111);
    repeat (4) @(posedge clk_i);
    check(!status_err_o, "No error after first word");

    // Arm error injection; second write will receive an error response.
    @(negedge clk_i);
    obi_err_inject = 1'b1;

    // Send second word.
    fifo_send(32'h2222_2222);

    // Wait for error to be latched.
    begin
      bit timed_out;
      wait_err(timed_out);
      check(!timed_out, "Error detected within timeout");
    end

    check(status_err_o, "status_err_o latched");

    // Disable error injection.
    @(negedge clk_i);
    obi_err_inject = 1'b0;

    // Recover: deassert cfg_en_i to go to StIdle.
    @(negedge clk_i);
    cfg_en_i = 1'b0;
    repeat (3) @(posedge clk_i);
    check(!status_err_o, "Error cleared in StIdle");

    // Re-enable and verify normal operation.
    log_count = 0;
    @(negedge clk_i);
    cfg_en_i = 1'b1;
    fifo_send(32'h3333_3333);
    repeat (5) @(posedge clk_i);
    @(negedge clk_i);
    cfg_en_i = 1'b0;
    repeat (3) @(posedge clk_i);

    check(log_count >= 1,     "At least one write after recovery");
    check(!status_err_o,      "No error after recovery");

    // -----------------------------------------------------------------------
    // Test 5: Disable DMA mid-stream (clean stop after current transaction)
    // -----------------------------------------------------------------------
    $display("\n=== Test 5: Disable DMA mid-stream ===");
    do_reset();
    log_count       = 0;
    cfg_base_addr_i = 32'h0000_5000;
    cfg_buf_size_i  = 32'd8;
    cfg_irq_level_i = 32'd0;

    @(negedge clk_i);
    cfg_en_i = 1'b1;

    // Send two words, then disable.
    fifo_send(32'hFACE_CAFE);
    fifo_send(32'hBEEF_DEAD);
    @(negedge clk_i);
    cfg_en_i = 1'b0;

    // Allow any in-flight OBI transaction to complete.
    repeat (10) @(posedge clk_i);

    check(!status_busy_o, "DMA not busy after disable");
    check(!status_err_o,  "No error on clean disable");

    // -----------------------------------------------------------------------
    // Summary
    // -----------------------------------------------------------------------
    repeat (5) @(posedge clk_i);
    $display("\n=========================================");
    $display("Results: %0d passed, %0d failed", pass_cnt, fail_cnt);
    if (fail_cnt == 0) begin
      $display("ALL TESTS PASSED");
    end else begin
      $display("SOME TESTS FAILED");
    end
    $finish;
  end

  // Global simulation timeout.
  initial begin
    #500_000;
    $display("FATAL: global simulation timeout");
    $finish;
  end

endmodule : tb_inn_gp_dma
