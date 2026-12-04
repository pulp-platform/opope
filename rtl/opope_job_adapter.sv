// Copyright 2026 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE_HW for details.
// SPDX-License-Identifier: SHL-0.51
//
// Job adapter for O-POPE job chaining, between the slave (the job the software programmed), the
// tiler and the job FIFOs. For each job the slave starts:
//   1. the tiler tiles it (a job with a W shift in two parts, the second through the tiler's
//      loopback);
//   2. each part is pushed into the job FIFOs when tiled and when they have room;
//   3. the slave is told the job is done, so it can take the next job while the pushed ones run.
// Early start: a job configured while no job is held or pending is tiled from its MACFG write, so
// a job alone runs cycle for cycle as without chaining.

`include "common_cells/assertions.svh"

module opope_job_adapter
  import opope_pkg::*;
(
  input  logic       clk_i            ,
  input  logic       rst_ni           ,
  input  logic       clear_i          ,
  // Slave
  input  logic       start_cfg_i      , // MACFG written
  input  logic       slave_start_i    , // the slave starts its job
  input  logic       slave_working_i  , // the slave holds a job
  input  logic       shift_i          , // the job has a W shift
  output logic       slave_done_o     , // job handed over to the FIFOs
  // Tiler
  input  logic       tiler_valid_i    ,
  input  opope_job_t tiler_job_i      ,
  output logic       tiler_start_o    ,
  output logic       tiler_setback_o  , // tiled part taken
  output logic       tiler_loopback_o , // tile the second part of a W shift
  output logic       tiler_loop_clr_o , // W shift done
  // Job FIFOs
  input  logic       push_ready_i     ,
  input  logic       empty_i          , // no job held
  output logic       push_o           ,
  output opope_job_t push_job_o       ,
  output logic       coming_o           // a job is on its way to the FIFOs
);

  typedef enum logic [2:0] {AD_IDLE, AD_TILE, AD_LOOP, AD_TILE2, AD_DONE} ad_state_e;

  ad_state_e state_d, state_q;
  logic      shift_d, shift_q;  // the job has a W shift (sampled until it starts)
  logic      early_d, early_q;  // the tiler was started early for the job the slave will start
  logic      early_start;

  // AD_TILE: the job, or the first part of a W shift; AD_TILE2: its second part
  always_comb begin : fsm
    state_d          = state_q;
    push_o           = 1'b0;
    tiler_setback_o  = 1'b0;
    tiler_loopback_o = 1'b0;
    slave_done_o     = 1'b0;
    unique case (state_q)
      AD_IDLE: begin
        if (slave_start_i) state_d = AD_TILE;
      end
      AD_TILE, AD_TILE2: begin
        if (tiler_valid_i && push_ready_i) begin
          push_o          = 1'b1;
          tiler_setback_o = 1'b1;
          state_d         = (state_q == AD_TILE && shift_q) ? AD_LOOP : AD_DONE;
        end
      end
      AD_LOOP: begin
        tiler_loopback_o = 1'b1;
        state_d          = AD_TILE2;
      end
      AD_DONE: begin
        slave_done_o = 1'b1;
        state_d      = AD_IDLE;
      end
      default: state_d = AD_IDLE;
    endcase
    if (clear_i) state_d = AD_IDLE;
  end

  assign shift_d = clear_i ? 1'b0 : (state_q == AD_IDLE) ? shift_i : shift_q;

  // Nothing held or pending: the registers just written are the ones the tiler reads
  assign early_start = start_cfg_i && empty_i && !slave_working_i;

  always_comb begin : early
    early_d = early_q;
    if (clear_i)            early_d = 1'b0;
    else if (early_start)   early_d = 1'b1;
    else if (slave_start_i) early_d = 1'b0;
  end

  // A job started early is not started again by the slave
  assign tiler_start_o    = early_start || (slave_start_i && !early_q);
  assign tiler_loop_clr_o = slave_done_o && shift_q;
  assign coming_o         = (state_q inside {AD_TILE, AD_LOOP, AD_TILE2}) ||
                            (state_q == AD_IDLE && slave_working_i);

  // Only the last part of a job raises its event
  always_comb begin : push_job
    push_job_o          = tiler_job_i;
    push_job_o.evt_mask = (state_q == AD_TILE) && shift_q;
  end

  `ASSERT(chain_early_busy, early_start |-> (state_q == AD_IDLE), clk_i, !rst_ni || clear_i)

  always_ff @(posedge clk_i or negedge rst_ni) begin : regs
    if (!rst_ni) begin
      state_q <= AD_IDLE;
      shift_q <= 1'b0;
      early_q <= 1'b0;
    end else begin
      state_q <= state_d;
      shift_q <= shift_d;
      early_q <= early_d;
    end
  end

endmodule : opope_job_adapter
