// Copyright 2026 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE_HW for details.
// SPDX-License-Identifier: SHL-0.51
//
// Job FIFOs for O-POPE job chaining: each job is pushed into one FIFO per consumer (X, W, Y, Z,
// engine, unload) with the fields that consumer reads; a consumer pops it when done with it, so a
// job boundary is a tile boundary. Every job held has the operation of the last one pushed (a job
// of another operation waits for the FIFOs to empty), so a chain ends on the last tile of the
// engine's job when no other job is held or coming; each stream then finishes only the jobs it
// holds. Each job raises one event, for core 0, in job order. With WaitStoreResp the event of
// a job flagged wait_stores waits until the streamer has answered as many stores as the Z sink had
// handed over at the end of the job.
//
// When each consumer starts a job and ends it (pops its entry):
// - X, W, Y: start at their source's `req_start`; end when its last address is generated (the
//   source is ready again). In matmul, Y ends a job without starting it (skip).
// - Z: starts at the sink's `req_start`; ends at the sink's `done` (last store issued).
// - Engine, unload: work on the job at the head of their FIFO, without a start; the engine ends it
//   when its last tile is computed, the unload ends it when that tile has left the array.

`include "common_cells/assertions.svh"

module opope_job_fifos
  import opope_pkg::*;
#(
  parameter int unsigned N_CORES = 1               ,
  parameter int unsigned Height  = 4               ,
  parameter int unsigned Width   = 4               ,
  parameter int unsigned Depth   = OpopeChainDepth
)(
  input  logic                    clk_i            ,
  input  logic                    rst_ni           ,
  input  logic                    clear_i          ,
  input  logic                    push_i           ,
  input  opope_job_t              push_job_i       ,
  output logic                    push_ready_o     ,
  output logic                    empty_o          ,
  input  logic                    coming_i         ,
  input  logic                    idle_i           ,
  input  logic                    load_w_i         ,
  input  logic                    load_xy_i        ,
  input  logic                    computing_i      ,
  input  logic                    last_iteration_i ,
  output logic                    start_o          ,
  output logic                    last_o           ,
  output logic                    matmul_o         ,
  output logic                    same_fmt_o       ,
  input  flgs_streamer_t          flgs_streamer_i  ,
  output logic [3:0]              req_start_o      ,
  output opope_job_x_t            x_job_o          ,
  output opope_job_w_t            w_job_o          ,
  output opope_job_y_t            y_job_o          ,
  output opope_job_z_t            z_job_o          ,
  input  logic                    tile_landed_i    ,
  input  logic                    acc_branch_i     ,
  input  logic                    tile_stored_i    ,
  output opope_job_eng_t          eng_job_o        ,
  output opope_job_unl_t          unl_job_o        ,
  output logic                    unl_last_o       ,
  output logic [N_CORES-1:0][1:0] evt_o
);

  localparam int unsigned AddrW = (Depth > 1) ? $clog2(Depth) : 1;
  localparam int unsigned CntW  = $clog2(Depth + 1);

  // Consumers: 4 addrgen (X, W, Y, Z), Engine, Unload
  typedef enum int unsigned {CX, CW, CY, CZ, CEng, CUnl} cons_e;
  localparam int unsigned NumCons = 6;

  if (N_CORES != 1) begin : gen_cores_check
    $error("[opope_job_fifos] events are raised for core 0 only (N_CORES = %0d)", N_CORES);
  end

  logic [NumCons-1:0]            full, empty, pop;
  logic [NumCons-1:0][AddrW-1:0] usage;
  logic [NumCons-1:0][CntW-1:0]  num_held;
  logic [3:0][CntW-1:0]          num_left_d, num_left_q;
  logic [3:0]                    act_d, act_q, has_job, allow, closed, release_s, skip;
  logic [3:0]                    str_ready, str_done;
  logic [1:0]                    push_op, last_op_d, last_op_q, chain_op_d, chain_op_q;
  logic [31:0]                   eng_landed_d, eng_landed_q, unl_stored_d, unl_stored_q;
  logic [31:0]                   eng_tiles, unl_tiles;
  logic                          eng_last_tile, next_ok, coming_ok, end_now;
  logic                          evt_d, evt_q, evt_hold;

  /*---------------------------------------------------------------------------------------------*/
  /*                                         Job FIFOs                                           */
  /*---------------------------------------------------------------------------------------------*/

  opope_job_x_t   x_push;
  opope_job_w_t   w_push;
  opope_job_y_t   y_push;
  opope_job_z_t   z_push;
  opope_job_eng_t eng_push;
  opope_job_unl_t unl_push;

  assign x_push   = '{x_addr: push_job_i.x_addr, n_k_m: push_job_i.n_k_m, m_size: push_job_i.m_size,
                      n_size: push_job_i.n_size, k_part: push_job_i.k_part,
                      parallel_tiles: push_job_i.parallel_tiles};
  assign w_push   = '{w_addr: push_job_i.w_addr, n_k_m: push_job_i.n_k_m, m_size: push_job_i.m_size,
                      n_size: push_job_i.n_size, k_size: push_job_i.k_size,
                      k_part: push_job_i.k_part};
  assign y_push   = '{z_addr: push_job_i.z_addr, k_m: push_job_i.k_m, m_size: push_job_i.m_size,
                      k_size: push_job_i.k_size, k_part: push_job_i.k_part};
  assign z_push   = '{z_addr: push_job_i.z_addr, k_m: push_job_i.k_m, m_size: push_job_i.m_size,
                      k_size: push_job_i.k_size, k_part: push_job_i.k_part,
                      evt_mask: push_job_i.evt_mask, wait_stores: push_job_i.wait_stores};
  assign eng_push = '{k_m: push_job_i.k_m, n_size: push_job_i.n_size};
  assign unl_push = '{k_m: push_job_i.k_m, k_part: push_job_i.k_part};

  fifo_v3 #(
    .DEPTH ( Depth         ),
    .dtype ( opope_job_x_t )
  ) i_x_fifo (
    .clk_i      ( clk_i       ),
    .rst_ni     ( rst_ni      ),
    .flush_i    ( clear_i     ),
    .testmode_i ( 1'b0        ),
    .full_o     ( full[CX]    ),
    .empty_o    ( empty[CX]   ),
    .usage_o    ( usage[CX]   ),
    .data_i     ( x_push      ),
    .push_i     ( push_i      ),
    .data_o     ( x_job_o     ),
    .pop_i      ( pop[CX]     )
  );

  fifo_v3 #(
    .FALL_THROUGH ( JobWFallThrough ),
    .DEPTH        ( Depth           ),
    .dtype        ( opope_job_w_t   )
  ) i_w_fifo (
    .clk_i      ( clk_i       ),
    .rst_ni     ( rst_ni      ),
    .flush_i    ( clear_i     ),
    .testmode_i ( 1'b0        ),
    .full_o     ( full[CW]    ),
    .empty_o    ( empty[CW]   ),
    .usage_o    ( usage[CW]   ),
    .data_i     ( w_push      ),
    .push_i     ( push_i      ),
    .data_o     ( w_job_o     ),
    .pop_i      ( pop[CW]     )
  );

  fifo_v3 #(
    .DEPTH ( Depth         ),
    .dtype ( opope_job_y_t )
  ) i_y_fifo (
    .clk_i      ( clk_i       ),
    .rst_ni     ( rst_ni      ),
    .flush_i    ( clear_i     ),
    .testmode_i ( 1'b0        ),
    .full_o     ( full[CY]    ),
    .empty_o    ( empty[CY]   ),
    .usage_o    ( usage[CY]   ),
    .data_i     ( y_push      ),
    .push_i     ( push_i      ),
    .data_o     ( y_job_o     ),
    .pop_i      ( pop[CY]     )
  );

  fifo_v3 #(
    .DEPTH ( Depth         ),
    .dtype ( opope_job_z_t )
  ) i_z_fifo (
    .clk_i      ( clk_i       ),
    .rst_ni     ( rst_ni      ),
    .flush_i    ( clear_i     ),
    .testmode_i ( 1'b0        ),
    .full_o     ( full[CZ]    ),
    .empty_o    ( empty[CZ]   ),
    .usage_o    ( usage[CZ]   ),
    .data_i     ( z_push      ),
    .push_i     ( push_i      ),
    .data_o     ( z_job_o     ),
    .pop_i      ( pop[CZ]     )
  );

  fifo_v3 #(
    .DEPTH ( Depth           ),
    .dtype ( opope_job_eng_t )
  ) i_eng_fifo (
    .clk_i      ( clk_i       ),
    .rst_ni     ( rst_ni      ),
    .flush_i    ( clear_i     ),
    .testmode_i ( 1'b0        ),
    .full_o     ( full[CEng]  ),
    .empty_o    ( empty[CEng] ),
    .usage_o    ( usage[CEng] ),
    .data_i     ( eng_push    ),
    .push_i     ( push_i      ),
    .data_o     ( eng_job_o   ),
    .pop_i      ( pop[CEng]   )
  );

  fifo_v3 #(
    .DEPTH ( Depth           ),
    .dtype ( opope_job_unl_t )
  ) i_unl_fifo (
    .clk_i      ( clk_i       ),
    .rst_ni     ( rst_ni      ),
    .flush_i    ( clear_i     ),
    .testmode_i ( 1'b0        ),
    .full_o     ( full[CUnl]  ),
    .empty_o    ( empty[CUnl] ),
    .usage_o    ( usage[CUnl] ),
    .data_i     ( unl_push    ),
    .push_i     ( push_i      ),
    .data_o     ( unl_job_o   ),
    .pop_i      ( pop[CUnl]   )
  );

  for (genvar c = 0; c < NumCons; c++) begin : gen_held
    assign num_held[c] = full[c] ? CntW'(Depth) : CntW'(usage[c]);
  end

  assign push_op      = {push_job_i.matmul, push_job_i.same_fmt};
  assign empty_o      = (num_held == '0);
  // A job of another operation than the ones held waits for the FIFOs to empty
  assign push_ready_o = !(|full) && (empty_o || (push_op == last_op_q));
  assign last_op_d    = push_i ? push_op : last_op_q;

  // The chain opens once every stream left the closed chain
  assign start_o    = !empty[CW] && (num_left_q == '0);
  assign chain_op_d = (idle_i && start_o) ? last_op_d : chain_op_q;
  assign matmul_o   = chain_op_q[1];
  assign same_fmt_o = chain_op_q[0];

  /*---------------------------------------------------------------------------------------------*/
  /*                                           Streams                                           */
  /*---------------------------------------------------------------------------------------------*/

  assign str_ready = {flgs_streamer_i.z_stream_sink_flags.ready_start,
                      flgs_streamer_i.y_stream_source_flags.ready_start,
                      flgs_streamer_i.w_stream_source_flags.ready_start,
                      flgs_streamer_i.x_stream_source_flags.ready_start};
  assign str_done  = {flgs_streamer_i.z_stream_sink_flags.done,
                      flgs_streamer_i.y_stream_source_flags.done,
                      flgs_streamer_i.w_stream_source_flags.done,
                      flgs_streamer_i.x_stream_source_flags.done};
  
  assign has_job = {!empty[CZ], !empty[CY], !empty[CW], !empty[CX]};

  assign allow[CX] = (load_w_i || load_xy_i || computing_i) && !closed[CX];
  assign allow[CW] = ((idle_i && start_o) || load_w_i || load_xy_i || computing_i) && !closed[CW];
  assign allow[CY] = (load_xy_i || computing_i) && !closed[CY];
  assign allow[CZ] = (load_xy_i || computing_i) && !closed[CZ];

  for (genvar c = 0; c < 4; c++) begin : gen_stream
    localparam bit IsY      = (c == CY);
    localparam bit IsZ      = (c == CZ);
    localparam bit OverlapS = (c != CZ); // 1 = can accept next job before current one has finished

    // After the last-of-chain decision a stream finishes only the jobs it held then
    assign closed[c]      = last_iteration_i && (num_left_q[c] == '0);

    assign req_start_o[c] = allow[c] && has_job[c] && !act_q[c] && !skip[c] && str_ready[c] &&
                            !(IsZ && evt_hold);
    assign skip[c]        = IsY && allow[c] && has_job[c] && !act_q[c] && matmul_o;
    assign release_s[c]   = act_q[c] && (OverlapS ? str_ready[c] : str_done[c]);
    assign pop[c]         = release_s[c] || skip[c];
    assign act_d[c]       = clear_i        ? 1'b0 :
                            req_start_o[c] ? 1'b1 :
                            release_s[c]   ? 1'b0 : act_q[c];

    assign num_left_d[c] = clear_i ? '0 :
                         last_o  ? num_held[c] - CntW'(pop[c]) :
                                   num_left_q[c] - CntW'(pop[c] && (num_left_q[c] != '0));

    if (!OverlapS) begin : gen_done_check
      `ASSERT(chain_done_without_job, str_done[c] |-> act_q[c], clk_i, !rst_ni || clear_i)
    end
  end

  /*---------------------------------------------------------------------------------------------*/
  /*                                     Engine and unload                                       */
  /*---------------------------------------------------------------------------------------------*/

  assign eng_tiles     = eng_job_o.k_m >> (2*$clog2(Height*W_REGBUFFER_DEPTH));
  assign eng_last_tile = (eng_landed_q + 1 >= eng_tiles);
  assign pop[CEng]     = tile_landed_i && eng_last_tile;
  assign unl_tiles     = unl_job_o.k_m >> (2*$clog2(Height*W_REGBUFFER_DEPTH));
  assign unl_last_o    = (unl_stored_q + 1 >= unl_tiles);
  assign pop[CUnl]     = tile_stored_i && unl_last_o;

  assign next_ok   = (num_held[CEng] > 1);
  assign coming_ok = coming_i && !full[CEng] && (push_op == chain_op_q);
  assign end_now   = (acc_branch_i && eng_last_tile) ||
                     (!matmul_o && flgs_streamer_i.y_stream_source_flags.done);
  assign last_o    = end_now && !last_iteration_i && !next_ok && !coming_ok;

  assign eng_landed_d = clear_i        ? '0           :
                        !tile_landed_i ? eng_landed_q :
                        pop[CEng]      ? '0           : eng_landed_q + 1;
  assign unl_stored_d = clear_i        ? '0           :
                        !tile_stored_i ? unl_stored_q :
                        pop[CUnl]      ? '0           : unl_stored_q + 1;

  /*---------------------------------------------------------------------------------------------*/
  /*                                           Events                                            */
  /*---------------------------------------------------------------------------------------------*/

  if (WaitStoreResp) begin : gen_wait_stores
    localparam int unsigned EvtDepth = 2;
    logic [StoreCntWidth:0]   evt_in, evt_head;
    logic [StoreCntWidth-1:0] handed_d, handed_q, evt_slack;
    logic                     evt_push, evt_pop, evt_empty, evt_full;

    assign handed_d  = handed_q + StoreCntWidth'(flgs_streamer_i.z_granted);
    assign evt_push  = pop[CZ] && !z_job_o.evt_mask;
    assign evt_in    = {z_job_o.wait_stores, handed_q};
    assign evt_slack = flgs_streamer_i.z_answered - evt_head[StoreCntWidth-1:0];
    // XXX Totals span jobs: an early answer to a later job's store also counts here
    assign evt_pop   = !evt_empty && (!evt_head[StoreCntWidth] || !evt_slack[StoreCntWidth-1]);
    assign evt_d     = !clear_i && evt_pop;
    assign evt_hold  = evt_full;

    fifo_v3 #(
      .FALL_THROUGH ( 1'b1            ),
      .DATA_WIDTH   ( StoreCntWidth+1 ),
      .DEPTH        ( EvtDepth        )
    ) i_evt_fifo (
      .clk_i      ( clk_i     ),
      .rst_ni     ( rst_ni    ),
      .flush_i    ( clear_i   ),
      .testmode_i ( 1'b0      ),
      .full_o     ( evt_full  ),
      .empty_o    ( evt_empty ),
      .usage_o    (           ),
      .data_i     ( evt_in    ),
      .push_i     ( evt_push  ),
      .data_o     ( evt_head  ),
      .pop_i      ( evt_pop   )
    );

    always_ff @(posedge clk_i or negedge rst_ni) begin : count_regs
      if (!rst_ni) begin
        handed_q <= '0;
      end else begin
        handed_q <= handed_d;
      end
    end

    `ASSERT(evt_lost, evt_push |-> !evt_full, clk_i, !rst_ni || clear_i)

`ifndef SYNTHESIS
    logic [StoreCntWidth-1:0] planned_d, planned_q;
    assign planned_d = planned_q + (pop[CZ] ? StoreCntWidth'(z_job_o.k_m >> $clog2(Width*2)) : '0);
    always_ff @(posedge clk_i or negedge rst_ni) begin : planned_reg
      if (!rst_ni) planned_q <= '0;
      else         planned_q <= planned_d;
    end
    `ASSERT(evt_stores_handed, pop[CZ] |-> (handed_q == planned_d) && !flgs_streamer_i.z_granted,
            clk_i, !rst_ni || clear_i)
`endif
  end else begin : gen_no_wait_stores
    assign evt_d    = !clear_i && pop[CZ] && !z_job_o.evt_mask;
    assign evt_hold = 1'b0;
  end

  always_comb begin
    evt_o       = '0;
    evt_o[0][0] = evt_q;
  end

  `ASSERT(chain_mixed_op, (computing_i && !last_iteration_i) |-> (chain_op_q == last_op_q),
          clk_i, !rst_ni || clear_i)
  `ASSERT(chain_req_not_ready, (req_start_o & ~str_ready) == '0, clk_i, !rst_ni || clear_i)
  `ASSERT(chain_last_alone, last_o |-> ((num_held[CEng] == 1) && !push_i), clk_i, !rst_ni || clear_i)

  /*---------------------------------------------------------------------------------------------*/
  /*                                       Sequential Logic                                      */
  /*---------------------------------------------------------------------------------------------*/

  always_ff @(posedge clk_i or negedge rst_ni) begin : seq_block
    if (!rst_ni) begin
      act_q        <= '0;
      num_left_q   <= '0;
      last_op_q    <= '0;
      chain_op_q   <= '0;
      eng_landed_q <= '0;
      unl_stored_q <= '0;
      evt_q        <= '0;
    end else begin
      act_q        <= act_d;
      num_left_q   <= num_left_d;
      last_op_q    <= last_op_d;
      chain_op_q   <= chain_op_d;
      eng_landed_q <= eng_landed_d;
      unl_stored_q <= unl_stored_d;
      evt_q        <= evt_d;
    end
  end

endmodule : opope_job_fifos
