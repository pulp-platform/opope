// Copyright 2025 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE_HW for details.
// SPDX-License-Identifier: SHL-0.51
//
// Danilo Cammarata <dcammarata@iis.ee.ethz.ch>
//


module opope_ctrl
  import opope_pkg::*;
  import hwpe_ctrl_package::*;
#(
  parameter  int unsigned N_CORES       = 8            ,
  parameter  int unsigned IO_REGS       = OPOPE_REGS ,
  parameter  int unsigned ID_WIDTH      = 8            ,
  parameter  int unsigned N_CONTEXT     = 2            ,
  parameter  int unsigned Height        = 4            ,
  parameter  int unsigned Width         = 8            
)(
  input  logic                    clk_i             ,
  input  logic                    rst_ni            ,
  output logic                    busy_o            ,
  output logic                    clear_o           ,
  output logic [N_CORES-1:0][1:0] evt_o             ,
  input  logic                    start_cfg_i       ,
  output logic                    cfg_complete_o    ,
  // Control signals for the state machine
  output cntrl_engine_t           cntrl_engine_o    ,
  
  // Priority enforcer
  output logic                 mask_y_o,
  output logic                 mask_z_o,
  output logic                 mask_y_source_o, // mask to stop Y requests 
  
  // Memory Scheduler
  input  flgs_streamer_t        flgs_streamer_i  ,
  output cntrl_streamer_t       cntrl_streamer_o,
  
  // Buffers
  input  logic       in_valid_i         ,
  input  logic       y_in_valid_i       ,
  output logic [DATAW/8-1:0]  z_be_o    ,
  input  logic       out_ready_i        ,
  output logic       y_ready_o          ,  
  output logic       out_valid_o        ,
  output logic       in_ready_o         , 
  output logic       ce_clk_en_o        ,
  
  // Peripheral slave port
  hwpe_ctrl_intf_periph.slave     periph
);
  
  // Main controller signals
  typedef enum logic [3:0] {
    OPOPE_LATCH_RST,
    OPOPE_IDLE,
    OPOPE_LOAD_X,
    OPOPE_LOAD_W,
    OPOPE_LOAD_Y,
    OPOPE_COMPUTING, 
    OPOPE_FINISHED
  } opope_ctrl_state_e;
  opope_ctrl_state_e current, next;
  
  logic clear, latch_clear;
  logic tiler_setback, tiler_valid;
  logic loopback;
  logic change_state;
  logic last_iteration_d,last_iteration_q;
  logic computing_d, computing_q;
  logic        matmul;
  logic        landing_d, landing_q;
  
  hwpe_ctrl_package::ctrl_regfile_t reg_file_d, reg_file_q;
  hwpe_ctrl_package::ctrl_slave_t   cntrl_slave;
  hwpe_ctrl_package::flags_slave_t  flgs_slave;

  // The tiler's job as pushed, and the job each consumer works on
  opope_job_t     job_tiler, job_push;
  opope_job_x_t   job_x;
  opope_job_w_t   job_w;
  opope_job_y_t   job_y;
  opope_job_z_t   job_z;
  opope_job_eng_t job_eng;
  opope_job_unl_t job_unl;
  logic           tiler_start, tiler_loop_clr, chain_done, chain_start, chain_last_set;
  logic           chain_unl_last, chain_same_fmt, acc_change_last, acc_running;
  logic           job_push_valid, job_push_ready, jobs_empty, job_coming;
  logic [3:0]     chain_req_start;

  // Stremear controller signals
  localparam int unsigned LoadCycles = ARRAY_HEIGHT*ARRAY_WIDTH*REG_PER_CE*BITW/DATAW;
  
  typedef enum logic [2:0] {
    STREAMER_Y,
    STREAMER_XWY,
    STREAMER_XWM,
    STREAMER_XWZ,
    STREAMER_Z
  } opope_priority_state_e;

  opope_priority_state_e streamer_current,streamer_next;

  cntrl_scheduler_t cntrl_scheduler;

  logic streamer_change_state;
  logic grant;
  logic done_d,done_q;
  logic start_computing,finished;
  logic x_granted;
  logic w_granted;
  logic y_granted;
  logic z_granted;
  logic yz_granted;

  logic[$clog2(LoadCycles)-1:0] y_counter_d,y_counter_q;
  logic[$clog2(LoadCycles)-1:0] extra_d,extra_q;
  logic[1:0] priority_counter_d,priority_counter_q;
  
  // Memory scheduler
  logic [31:0] total_len_x, total_len_w, total_len_y, total_len_z;

  // Engine
  typedef enum logic [2:0] {
    ACC_IDLE,
    ACC_Y_READ,
    ACC_LOAD_ENGINE,
    ACC_Y_READ_ENGINE_RUNNING,
    ACC_ENGINE_RUNNING,
    ACC_Z_RELOAD_Y_ENGINE,
    ACC_Z_RELOAD,
    ACC_Z_STORE
  } acc_state_e;

  acc_state_e acc_state_current, acc_state_next;
  logic prefetched_d, prefetched_q;
  logic [31:0] inner_loop_counter_q, inner_loop_counter_d;

  logic [$clog2(REG_PER_CE)-1:0] y_write_reg_index_q, y_write_reg_index_d;
  logic [$clog2(Height)-1:0] y_write_row_index_q, y_write_row_index_d;

  logic [$clog2(REG_PER_CE)-1:0] z_read_reg_index_q, z_read_reg_index_d;
  logic [$clog2(Height)-1:0] z_read_row_index_q, z_read_row_index_d;

  logic [$clog2(REG_PER_CE)-1:0] reg_write_to_engine_q, reg_write_to_engine_d;  
  logic acc_change_state; 
  logic y_bias_selector; 
  logic acc_input_selector;
  logic external_loading;
  logic acc_done_d,acc_done_q;
  logic ce_enable;
  logic shift_acc;

  logic [14-$clog2(Height):0] intm_loop_cnt_d,intm_loop_cnt_q;
  logic [14-$clog2(Height):0] max_loop_cnt;
  logic [14-$clog2(Height):0] max_loop_tc ;
  logic [DATAW/8-1:0]         z_be_mask;
  logic compute_d, compute_q;

  /*---------------------------------------------------------------------------------------------*/
  /*                                   Control slave interface                                   */
  /*---------------------------------------------------------------------------------------------*/

  hwpe_ctrl_slave  #(
    .REGFILE_SCM    ( 0            ),
    .N_CORES        ( N_CORES      ),
    .N_CONTEXT      ( N_CONTEXT    ),
    .N_IO_REGS      ( OPOPE_REGS   ),
    .N_GENERIC_REGS ( 6            ),
    .ID_WIDTH       ( ID_WIDTH     )
  ) i_slave         (
    .clk_i          ( clk_i        ),
    .rst_ni         ( rst_ni       ),
    .clear_o        ( clear        ),
    .cfg            ( periph       ),
    .ctrl_i         ( cntrl_slave  ),
    .flags_o        ( flgs_slave   ),
    .reg_file       ( reg_file_d   )
  );

  opope_tiler  i_cfg_tiler (
    .clk_i          ( clk_i          ),
    .rst_ni         ( rst_ni         ),
    .clear_i        ( clear          ),
    .setback_i      ( tiler_setback  ),
    .loopback_i     ( loopback       ),
    .loopback_clr_i ( tiler_loop_clr ),
    .start_cfg_i    ( tiler_start    ),
    .reg_file_i     ( reg_file_d     ),
    .valid_o        ( tiler_valid    ),
    .reg_file_o     ( reg_file_q     )
  );

  /*---------------------------------------------------------------------------------------------*/
  /*                                        Controller FSM                                       */
  /*---------------------------------------------------------------------------------------------*/

  always_comb begin : controller_fsm
    next = current;

    case (current)
      OPOPE_LATCH_RST: next = OPOPE_IDLE;
      OPOPE_IDLE     : next = change_state  ? OPOPE_LOAD_W    : current;
      OPOPE_LOAD_W   : next = OPOPE_LOAD_X;
      OPOPE_LOAD_X   : next = OPOPE_LOAD_Y;
      OPOPE_LOAD_Y   : next = change_state  ? OPOPE_COMPUTING : current;
      OPOPE_COMPUTING: next = change_state  ? OPOPE_FINISHED  : current;
      // OPOPE_COMPUTING: next = change_state  ?  OPOPE_FINISHED : current;
      OPOPE_FINISHED : next = OPOPE_IDLE;
    endcase
    
    if (clear)       next = OPOPE_IDLE;
  end

  always_comb begin : controller_values
    change_state                  = 1'b0;
    latch_clear                   = 1'b0;
    cntrl_slave.done              = chain_done;
    busy_o                        = 1'b1;
    ce_clk_en_o                   = 1'b0;
    cntrl_scheduler.rst           = 1'b0;
    cntrl_scheduler.finished      = 1'b0;
    cntrl_scheduler.start_load_w  = 1'b0;
    cntrl_scheduler.start_load_x  = 1'b0;
    cntrl_scheduler.start_store_z = 1'b0;
    cntrl_scheduler.start_load_y  = 1'b0;
    case (current)
      OPOPE_LATCH_RST: begin
        latch_clear = 1'b1;
        busy_o      = 1'b0;
      end
      OPOPE_IDLE     : begin
        change_state                   = chain_start;
        cntrl_scheduler.start_load_w = change_state;
        busy_o      = 1'b0;
      end
      OPOPE_LOAD_W   : begin
        cntrl_scheduler.start_load_x  = 1'b1;
      end
      OPOPE_LOAD_X   : begin
        cntrl_scheduler.start_store_z = 1'b1;
        cntrl_scheduler.start_load_y  = ~matmul;
      end
      OPOPE_LOAD_Y   : begin
        change_state = start_computing;
      end
      OPOPE_COMPUTING: begin
        change_state = finished;
        ce_clk_en_o  = 1'b1;
      end
      OPOPE_FINISHED : begin
        cntrl_scheduler.rst      = 1'b1;
        cntrl_scheduler.finished = 1'b1;
        busy_o                     = 1'b0;
      end
    endcase
  end

  assign clear_o        = clear || latch_clear;
  assign cfg_complete_o = tiler_valid;

  /*---------------------------------------------------------------------------------------------*/
  /*                                         Streamer FSM                                        */
  /*---------------------------------------------------------------------------------------------*/
  
  assign x_granted = flgs_streamer_i.x_granted;
  assign w_granted = flgs_streamer_i.w_granted;
  assign y_granted = flgs_streamer_i.y_granted;
  assign z_granted = flgs_streamer_i.z_granted;
  assign yz_granted = y_granted | z_granted;
  assign grant = x_granted | w_granted | yz_granted;

  always_comb begin : streamer_fsm
    case (streamer_current)
    // -----------------------------------------------------------------------------------------------------------
      STREAMER_Y  : streamer_next = streamer_change_state                     ? STREAMER_XWY : streamer_current;
    // -----------------------------------------------------------------------------------------------------------
      STREAMER_XWY: streamer_next = streamer_change_state | last_iteration_q  ? STREAMER_XWM : streamer_current;
    // -----------------------------------------------------------------------------------------------------------
      STREAMER_XWZ: streamer_next = streamer_change_state && last_iteration_q ? STREAMER_XWM :
                                    streamer_change_state                     ? STREAMER_XWY : streamer_current;
    // -----------------------------------------------------------------------------------------------------------
      STREAMER_Z  : streamer_next = streamer_change_state                     ? STREAMER_Y   : streamer_current;
    // -----------------------------------------------------------------------------------------------------------
      STREAMER_XWM: streamer_next = streamer_change_state && done_q           ? STREAMER_Z   : 
                                    streamer_change_state                     ? STREAMER_XWZ : streamer_current;
    // -----------------------------------------------------------------------------------------------------------
      default     : streamer_next = STREAMER_Y;
    // -----------------------------------------------------------------------------------------------------------
    endcase
  end
  
  always_comb begin : streamer_values
    y_counter_d        = y_counter_q       ;
    priority_counter_d = priority_counter_q;
    mask_y_o           = 1'b0;
    mask_z_o           = 1'b1;
    extra_d            = extra_q;
    done_d             = done_q ;
    finished           = 1'b0;
    start_computing    = 1'b0;
    streamer_change_state =  1'b0;
    mask_y_source_o    = 1'b0;
    
    case (streamer_current)
      STREAMER_Y  : begin
       y_counter_d           = y_counter_q + yz_granted;
       streamer_change_state = ((y_counter_q == LoadCycles-1) & (y_counter_d =='0)) |
                               (matmul & (current == OPOPE_LOAD_Y));
       priority_counter_d    = 2'b11 + streamer_change_state;
       start_computing       = streamer_change_state;
      end
      STREAMER_XWY: begin
        extra_d               = 1'b0;
        y_counter_d           = y_counter_q + yz_granted;
        streamer_change_state = (y_counter_q == LoadCycles-1) & (y_counter_d =='0);
        priority_counter_d    = priority_counter_q + grant;
        done_d                = last_iteration_q;
        if (matmul) begin
          streamer_change_state = computing_q && acc_running;
          y_counter_d           = '0;
        end
      end
      STREAMER_XWM: begin
        extra_d               = extra_q + yz_granted;
        priority_counter_d    = priority_counter_q + grant;
        mask_y_o              = priority_counter_q[1] &~ compute_q;
        streamer_change_state = out_valid_o;
        mask_y_source_o       = 1'b1;
      end
      STREAMER_XWZ: begin
        // Stores counted in y_counter; the bias loads of the next tile, issued meanwhile, in extra
        streamer_change_state = (y_counter_q == LoadCycles-1) & z_granted;
        extra_d               = extra_q + y_granted;
        y_counter_d           = streamer_change_state ? extra_d : y_counter_q + z_granted;
        mask_y_source_o       = (extra_q == LoadCycles-1);
        priority_counter_d    = priority_counter_q + grant;
        mask_y_o              = 1'b1;
        mask_z_o              = 1'b0;
        done_d                = last_iteration_q;
      end 
      STREAMER_Z  : begin
        y_counter_d           = y_counter_q + yz_granted;
        streamer_change_state = (y_counter_q == LoadCycles-1) & (y_counter_d =='0);
        priority_counter_d    = 2'b11;
        mask_z_o              = 1'b0;
        done_d                = 1'b0;
        finished              = streamer_change_state;
      end 
    endcase    
  end

  always_comb begin : priority_values

    cntrl_streamer_o.custom_priority_force = 1'b1;

    // Y first while its loads are not masked; X and W alternate per grant
    if (!mask_y_source_o) begin
      cntrl_streamer_o.custom_priority[0] = YsourceStreamId;
      cntrl_streamer_o.custom_priority[1] = priority_counter_q[0] ? WsourceStreamId : XsourceStreamId;
      cntrl_streamer_o.custom_priority[2] = priority_counter_q[0] ? XsourceStreamId : WsourceStreamId;
    end else begin
      cntrl_streamer_o.custom_priority[0] = priority_counter_q[0] ? WsourceStreamId : XsourceStreamId;
      cntrl_streamer_o.custom_priority[1] = priority_counter_q[0] ? XsourceStreamId : WsourceStreamId;
      cntrl_streamer_o.custom_priority[2] = YsourceStreamId;
    end
  end

  assign total_len_x = job_x.n_k_m * W_REGBUFFER_DEPTH / 2;
  assign total_len_w = job_w.n_k_m * W_REGBUFFER_DEPTH / 2;
  assign total_len_y = job_y.k_m / (Width* 2);
  assign total_len_z = job_z.k_m / (Width* 2);

  assign job_tiler.x_addr         = reg_file_q.hwpe_params[X_ADDR];
  assign job_tiler.w_addr         = reg_file_q.hwpe_params[W_ADDR];
  assign job_tiler.z_addr         = reg_file_q.hwpe_params[Z_ADDR];
  assign job_tiler.n_k_m          = reg_file_q.hwpe_params[N_K_M];
  assign job_tiler.k_m            = reg_file_q.hwpe_params[K_M];
  assign job_tiler.m_size         = reg_file_q.hwpe_params[M_SIZE][15:0];
  assign job_tiler.n_size         = reg_file_q.hwpe_params[N_SIZE][15:0];
  assign job_tiler.k_size         = reg_file_q.hwpe_params[K_SIZE][15:0];
  assign job_tiler.k_part         = reg_file_q.hwpe_params[K_SIZE][31:16];
  assign job_tiler.parallel_tiles = reg_file_q.hwpe_params[OP_SELECTION][7:1];
  assign job_tiler.matmul         = reg_file_q.hwpe_params[OP_SELECTION][8];
  assign job_tiler.same_fmt       = reg_file_q.hwpe_params[OP_SELECTION][0];
  assign job_tiler.wait_stores    = reg_file_q.hwpe_params[OP_SELECTION][9];
  assign job_tiler.evt_mask       = 1'b0;

  // Output tiles of a job along K and along M
  function automatic logic [31:0] k_blocks(input logic [15:0] k_size);
    return (k_size +  (Width*W_REGBUFFER_DEPTH) - 1) >> $clog2(Width*W_REGBUFFER_DEPTH);
  endfunction
  function automatic logic [31:0] m_blocks(input logic [15:0] m_size);
    return (m_size +  (Height*X_REGBUFFER_DEPTH) - 1) >> $clog2(Width*W_REGBUFFER_DEPTH);
  endfunction

  always_comb begin : cntrl_streamer_signals
    // Here we initialize the streamer source signals
    // for the X stream source
    // X: M*N | W: N*K | Y: M*K | Z: M*K -> X is transposed
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.base_addr     = job_x.x_addr;
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.tot_len       = total_len_x;
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.d0_len        = job_x.n_size;
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.d0_stride     = job_x.m_size * (BITW/8) * job_x.parallel_tiles;
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.d1_len        = k_blocks(job_x.k_part);
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.d1_stride     = 'b0;
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.d2_len        = m_blocks(job_x.m_size);
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.d2_stride     = Height * X_REGBUFFER_DEPTH * (BITW/8);
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.d3_stride     = 'b0;
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.d3_len        = 'b0;
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.d4_stride     = 'b0;
    cntrl_streamer_o.x_stream_source_ctrl.addressgen_ctrl.dim_enable_1h = 4'b0111;

    // Here we initialize the streamer source signals
    // for the W stream source
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.base_addr     = job_w.w_addr;
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.tot_len       = total_len_w;
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.d0_len        = job_w.n_size;
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.d0_stride     = job_w.k_size * (BITW/8);
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.d1_len        = k_blocks(job_w.k_part);
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.d1_stride     = Width * W_REGBUFFER_DEPTH * (BITW/8);
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.d2_len        = m_blocks(job_w.m_size);
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.d2_stride     = 'b0;
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.d3_stride     = 'b0;
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.d3_len        = 'b0;
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.d4_stride     = 'b0;
    cntrl_streamer_o.w_stream_source_ctrl.addressgen_ctrl.dim_enable_1h = 4'b0111;

    // Here we initialize the streamer source signals
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.base_addr     = job_y.z_addr;
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.tot_len       = total_len_y;
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.d0_len        = 2 * Height;
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.d0_stride     = job_y.k_size * (BITW/8);
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.d1_len        = k_blocks(job_y.k_part);
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.d1_stride     = (BITW/8) * Height * W_REGBUFFER_DEPTH;
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.d2_len        = m_blocks(job_y.m_size);
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.d2_stride     = job_y.k_size * Height*X_REGBUFFER_DEPTH * (BITW/8);
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.d3_stride     = 'b0;
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.d3_len        = 'b0;
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.d4_stride     = 'b0;
    cntrl_streamer_o.y_stream_source_ctrl.addressgen_ctrl.dim_enable_1h = 4'b0111;

    // Here we initialize the streamer sink signals for
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.base_addr       = job_z.z_addr;
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.tot_len         = total_len_z;
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.d0_len          = 2 * Height;
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.d0_stride       = job_z.k_size * (BITW/8);
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.d1_len          = k_blocks(job_z.k_part);
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.d1_stride       = (BITW/8) * Height * W_REGBUFFER_DEPTH;
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.d2_len          = m_blocks(job_z.m_size);
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.d2_stride       = job_z.k_size * Height*X_REGBUFFER_DEPTH * (BITW/8);
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.d3_stride       = 'b0;
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.d3_len          = 'b0;
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.d4_stride       = 'b0;
    cntrl_streamer_o.z_stream_sink_ctrl.addressgen_ctrl.dim_enable_1h   = 4'b0111;

    // Req start assignements
    cntrl_streamer_o.x_stream_source_ctrl.req_start    = chain_req_start[0];
    cntrl_streamer_o.w_stream_source_ctrl.req_start    = chain_req_start[1];
    cntrl_streamer_o.y_stream_source_ctrl.req_start    = chain_req_start[2];
    cntrl_streamer_o.z_stream_sink_ctrl.req_start      = chain_req_start[3];
  end

  /*---------------------------------------------------------------------------------------------*/
  /*                                          Engine FSM                                         */
  /*---------------------------------------------------------------------------------------------*/

  assign computing_d = (current == OPOPE_COMPUTING);
  assign landing_d   = (acc_state_current == ACC_Z_RELOAD_Y_ENGINE) |
                       (acc_state_current == ACC_Z_RELOAD);
  assign last_iteration_d = cntrl_scheduler.finished ? '0 : chain_last_set | last_iteration_q;

  assign acc_change_last = acc_change_state && (last_iteration_q || chain_last_set);
  assign acc_running     = acc_state_current inside {ACC_Y_READ_ENGINE_RUNNING, ACC_ENGINE_RUNNING};

  always_comb begin : acc_fsm
    acc_state_next = acc_state_current;

    case (acc_state_current)
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_IDLE                  : acc_state_next = acc_change_state                     ? ACC_Y_READ                : ACC_IDLE                 ;
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_Y_READ                : acc_state_next = acc_change_state                     ? ACC_LOAD_ENGINE           : ACC_Y_READ               ;
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_LOAD_ENGINE           : acc_state_next = acc_change_last                      ? ACC_ENGINE_RUNNING        :
                                                   acc_change_state                     ? ACC_Y_READ_ENGINE_RUNNING : ACC_LOAD_ENGINE          ;
    // -------------------------------------------------------------------------------------------------------------------------------------       
      ACC_Y_READ_ENGINE_RUNNING : acc_state_next = acc_change_state                     ? ACC_Z_RELOAD_Y_ENGINE     : ACC_Y_READ_ENGINE_RUNNING;
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_ENGINE_RUNNING        : acc_state_next = acc_change_state                     ? ACC_Z_RELOAD              : ACC_ENGINE_RUNNING       ; 
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_Z_RELOAD_Y_ENGINE     : acc_state_next = acc_change_state                     ? ACC_Z_STORE               : ACC_Z_RELOAD_Y_ENGINE    ; 
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_Z_RELOAD              : acc_state_next = acc_change_state                     ? ACC_Z_STORE               : ACC_Z_RELOAD             ;
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_Z_STORE               : acc_state_next = acc_change_state && acc_done_q       ? ACC_IDLE                  :
                                                   acc_change_last                      ? ACC_ENGINE_RUNNING        : 
                                                   acc_change_state                     ? ACC_Y_READ_ENGINE_RUNNING : ACC_Z_STORE              ; 
    // -------------------------------------------------------------------------------------------------------------------------------------
      default                   : acc_state_next = ACC_IDLE;
    // -------------------------------------------------------------------------------------------------------------------------------------
    endcase
  end

  assign max_loop_cnt = k_blocks(job_unl.k_part) -1;
  assign z_be_mask    = (job_unl.k_part[$clog2(2*ARRAY_WIDTH)-1:0]*BITW/8 == '0) ? '1:
                        (1 << (job_unl.k_part[$clog2(2*ARRAY_WIDTH)-1:0]*BITW/8)) - 1;
  assign max_loop_tc  = (intm_loop_cnt_q == max_loop_cnt);

  always_comb begin : acc_values
    y_write_reg_index_d   = y_write_reg_index_q  ;
    y_write_row_index_d   = y_write_row_index_q  ;
    inner_loop_counter_d  = inner_loop_counter_q ;
    reg_write_to_engine_d = reg_write_to_engine_q;
    z_read_reg_index_d    = z_read_reg_index_q   ;
    z_read_row_index_d    = z_read_row_index_q   ;
    prefetched_d          = prefetched_q         ;
    acc_done_d            = acc_done_q           ;
    intm_loop_cnt_d       = intm_loop_cnt_q      ;
    compute_d             = compute_q            ;
    acc_change_state      = 1'b0;
    y_bias_selector       = 1'b0;
    acc_input_selector    = 1'b0;
    external_loading      = 1'b0;
    in_ready_o            = 1'b0;
    out_valid_o           = 1'b0;
    y_ready_o             = 1'b0;
    shift_acc             = 1'b0;
    ce_enable             = 1'b0;    
    z_be_o                = '1  ;

    case (acc_state_current)
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_IDLE: begin
        acc_change_state           = cntrl_scheduler.start_load_x;
        y_ready_o                  = acc_change_state;
        acc_done_d                 = '0;
        y_write_reg_index_d        = '0;
        y_write_row_index_d        = '0;
        z_read_reg_index_d         = '0;
        inner_loop_counter_d       = '0;
        reg_write_to_engine_d      = '0;
        prefetched_d               = '0;
        compute_d                  = '0;
      end
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_Y_READ: begin
        if (y_in_valid_i) begin
          y_write_reg_index_d = (y_write_reg_index_q == REG_PER_CE - 2) ? 'b0 : y_write_reg_index_q + 2;
          y_write_row_index_d = (y_write_reg_index_q == REG_PER_CE - 2) ? (y_write_row_index_q == Height-1) ? 'b0: y_write_row_index_q + 1 : y_write_row_index_q;
          acc_change_state    = (y_write_row_index_q == Height - 1 && y_write_reg_index_q == REG_PER_CE - 2);
          shift_acc           = 1'b1;
        end
        if (matmul) acc_change_state = 1'b1;
        external_loading      = 1'b1;
        y_ready_o             = ~acc_change_state;
      end
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_LOAD_ENGINE: begin
        if (in_valid_i) begin
          inner_loop_counter_d = (inner_loop_counter_q == (cntrl_engine_o.inner_loop_count - 1)) ? 'b0 : inner_loop_counter_q + 1;
          z_read_reg_index_d = (z_read_reg_index_q == REG_PER_CE - 1) ? 'b0: z_read_reg_index_q + 1; // This can be used both ways
          acc_change_state = (z_read_reg_index_q == REG_PER_CE - 1);
        end
        if (y_in_valid_i && prefetched_q == 1'b0 && acc_change_state) begin // Prefetch the y values
          y_write_reg_index_d = (y_write_reg_index_q == REG_PER_CE - 2) ? 'b0 : y_write_reg_index_q + 2;
          y_write_row_index_d = (y_write_reg_index_q == REG_PER_CE - 2) ? (y_write_row_index_q == Height-1) ? 'b0: y_write_row_index_q + 1 : y_write_row_index_q;
          prefetched_d        = (y_write_row_index_q == Height - 1 && y_write_reg_index_q == REG_PER_CE - 2) ?  1'b1 : prefetched_q;
          shift_acc           = |y_write_row_index_q;
        end
        if (matmul) prefetched_d = 1'b1;
        compute_d        = inner_loop_counter_q == (cntrl_engine_o.inner_loop_count - 1 );
        y_ready_o        = acc_change_state;
        external_loading = acc_change_state;
        y_bias_selector  = 1'b1;
        in_ready_o       = 1'b1;
        ce_enable        = in_valid_i;
      end
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_Y_READ_ENGINE_RUNNING: begin
        if (y_in_valid_i && prefetched_q == 1'b0) begin // Prefetch the y values
          y_write_reg_index_d = (y_write_reg_index_q == REG_PER_CE - 2) ? 'b0 : y_write_reg_index_q + 2;
          y_write_row_index_d = (y_write_reg_index_q == REG_PER_CE - 2) ? (y_write_row_index_q == Height-1) ? 'b0: y_write_row_index_q + 1 : y_write_row_index_q;
          prefetched_d        = (y_write_row_index_q == Height - 1 && y_write_reg_index_q == REG_PER_CE - 2) ?  1'b1 : prefetched_q;
          shift_acc           = |y_write_row_index_q;
        end
        if (matmul) prefetched_d = 1'b1;
        if (prefetched_q == 1'b1 && acc_state_current == ACC_Y_READ_ENGINE_RUNNING && acc_state_next == ACC_Z_RELOAD_Y_ENGINE) prefetched_d = 1'b0; // Reloaded value completed
        y_ready_o        = ~(prefetched_d ) &~ prefetched_q; //~acc_change_state;
        in_ready_o       = ~ compute_q;
        external_loading = ~(prefetched_q );
        ce_enable        = in_valid_i &~ compute_q;
        if (ce_enable) begin // This has to happen after the prefetched y is loaded
          inner_loop_counter_d = (inner_loop_counter_q == (cntrl_engine_o.inner_loop_count - 1)) ? 'b0 : inner_loop_counter_q + 1;
          compute_d = inner_loop_counter_q == (cntrl_engine_o.inner_loop_count - 1 );
        end
        acc_change_state = (prefetched_d | prefetched_q) & (compute_d | compute_q);
      end
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_ENGINE_RUNNING: begin
        in_ready_o       = ~ compute_q;
        ce_enable        = in_valid_i &~ compute_q;
        if (ce_enable) begin
          inner_loop_counter_d = (inner_loop_counter_q == (cntrl_engine_o.inner_loop_count - 1)) ? 'b0 : inner_loop_counter_q + 1;
          compute_d = inner_loop_counter_q == (cntrl_engine_o.inner_loop_count - 1 );
        end
        acc_change_state = compute_d | compute_q;
      end
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_Z_RELOAD_Y_ENGINE: begin // Storing the z values to acc, reload the y values to the engine
        if (in_valid_i) begin
          inner_loop_counter_d      = (inner_loop_counter_q == (cntrl_engine_o.inner_loop_count - 1)) ? 'b0 : inner_loop_counter_q + 1; // NOTE: should never 0 here
          z_read_reg_index_d        = (z_read_reg_index_q == REG_PER_CE - 1) ? 'b0: z_read_reg_index_q + 1;
          reg_write_to_engine_d     = (reg_write_to_engine_q == REG_PER_CE - 1) ? 'b0: reg_write_to_engine_q + 1;
          acc_change_state          = (z_read_reg_index_q == REG_PER_CE - 1);
          acc_input_selector        = 1'b1;
        end
        y_bias_selector            = 1'b1;
        in_ready_o                 = 1'b1;
        ce_enable                  = in_valid_i;
        prefetched_d               = 1'b0;
        compute_d                  = inner_loop_counter_q == (cntrl_engine_o.inner_loop_count - 1 );
      end
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_Z_RELOAD: begin // Storing the z values to acc
        z_read_reg_index_d    = (z_read_reg_index_q == REG_PER_CE - 1) ? 'b0: z_read_reg_index_q + 1;
        reg_write_to_engine_d = (reg_write_to_engine_q == REG_PER_CE - 1) ? 'b0: reg_write_to_engine_q + 1; 
        acc_change_state      = (z_read_reg_index_q == REG_PER_CE - 1);
        acc_input_selector    = 1'b1;
        acc_done_d            = 1'b1;
        ce_enable             = 1'b1;
        in_ready_o            = ~acc_change_state;
      end
    // -------------------------------------------------------------------------------------------------------------------------------------
      ACC_Z_STORE: begin // Stream out the z values to the memory
        out_valid_o = 1'b1;
        z_be_o      = max_loop_tc ? z_be_mask : {{DATAW/8{1'b1}}};
        in_ready_o  = ~acc_done_q &~ compute_q;
        ce_enable   = in_valid_i &~ acc_done_q &~ compute_q;
        if (ce_enable) begin
          inner_loop_counter_d = (inner_loop_counter_q == (cntrl_engine_o.inner_loop_count - 1)) ? 'b0 : inner_loop_counter_q + 1;
          compute_d            = inner_loop_counter_q == (cntrl_engine_o.inner_loop_count - 1 );
        end
        if (out_ready_i) begin
          z_read_reg_index_d = (z_read_reg_index_q == REG_PER_CE - 2) ? 'b0: z_read_reg_index_q + 2;
          z_read_row_index_d = (z_read_reg_index_q == REG_PER_CE - 2) ? (z_read_row_index_q == Height - 1) ? 'b0: z_read_row_index_q + 1: z_read_row_index_q;
          acc_change_state   = (z_read_row_index_q == Height - 1 && z_read_reg_index_q == REG_PER_CE - 2);
          shift_acc = 1'b1;
        end
        external_loading = 1'b1;
        intm_loop_cnt_d  = acc_change_state & max_loop_tc ? '0 : intm_loop_cnt_q + acc_change_state;
        if (acc_change_state && chain_unl_last) intm_loop_cnt_d = '0;
      end
    // -------------------------------------------------------------------------------------------------------------------------------------
    endcase
  end

  always_comb begin : cntrl_engine_signals
    cntrl_engine_o.same_fmt            = chain_same_fmt;
    cntrl_engine_o.inner_loop_count    = job_eng.n_size * W_REGBUFFER_DEPTH * X_REGBUFFER_DEPTH;
    cntrl_engine_o.y_write_reg_index   = y_write_reg_index_q;
    cntrl_engine_o.y_write_row_index   = y_write_row_index_q;
    cntrl_engine_o.z_read_reg_index    = z_read_reg_index_q ;
    cntrl_engine_o.z_read_row_index    = z_read_row_index_q ;
    cntrl_engine_o.reg_write_to_engine = reg_write_to_engine_q;
    cntrl_engine_o.y_bias_selector     = y_bias_selector    ;
    cntrl_engine_o.acc_input_selector  = acc_input_selector ;
    cntrl_engine_o.external_loading    = external_loading   ;
    cntrl_engine_o.in_valid            = in_valid_i  ;
    cntrl_engine_o.y_in_valid          = y_in_valid_i;
    cntrl_engine_o.in_ready            = in_ready_o;
    cntrl_engine_o.reg_enable          = ce_enable;
    cntrl_engine_o.shift_acc           = shift_acc;
    cntrl_engine_o.matmul              = matmul;
  end

  /*---------------------------------------------------------------------------------------------*/
  /*                                        Job chaining                                         */
  /*---------------------------------------------------------------------------------------------*/

  opope_job_adapter i_job_adapter (
    .clk_i            ( clk_i                                  ),
    .rst_ni           ( rst_ni                                 ),
    .clear_i          ( clear                                  ),
    .start_cfg_i      ( start_cfg_i                            ),
    .slave_start_i    ( flgs_slave.start                       ),
    .slave_working_i  ( flgs_slave.is_working                  ),
    .shift_i          ( |reg_file_d.hwpe_params[MCFIG1][31:16] ),
    .slave_done_o     ( chain_done                             ),
    .tiler_valid_i    ( tiler_valid                            ),
    .tiler_job_i      ( job_tiler                              ),
    .tiler_start_o    ( tiler_start                            ),
    .tiler_setback_o  ( tiler_setback                          ),
    .tiler_loopback_o ( loopback                               ),
    .tiler_loop_clr_o ( tiler_loop_clr                         ),
    .push_ready_i     ( job_push_ready                         ),
    .empty_i          ( jobs_empty                             ),
    .push_o           ( job_push_valid                         ),
    .push_job_o       ( job_push                               ),
    .coming_o         ( job_coming                             )
  );

  opope_job_fifos #(
    .N_CORES          ( N_CORES                                      ),
    .Height           ( Height                                       ),
    .Width            ( Width                                        )
  ) i_job_fifos       (
    .clk_i            ( clk_i                                        ),
    .rst_ni           ( rst_ni                                       ),
    .clear_i          ( clear                                        ),
    .push_i           ( job_push_valid                               ),
    .push_job_i       ( job_push                                     ),
    .push_ready_o     ( job_push_ready                               ),
    .empty_o          ( jobs_empty                                   ),
    .coming_i         ( job_coming                                   ),
    .idle_i           ( current == OPOPE_IDLE                        ),
    .load_w_i         ( current == OPOPE_LOAD_W                      ),
    .load_xy_i        ( current inside {OPOPE_LOAD_X, OPOPE_LOAD_Y}  ),
    .computing_i      ( current == OPOPE_COMPUTING                   ),
    .last_iteration_i ( last_iteration_q                             ),
    .start_o          ( chain_start                                  ),
    .last_o           ( chain_last_set                               ),
    .matmul_o         ( matmul                                       ),
    .same_fmt_o       ( chain_same_fmt                               ),
    .flgs_streamer_i  ( flgs_streamer_i                              ),
    .req_start_o      ( chain_req_start                              ),
    .x_job_o          ( job_x                                        ),
    .w_job_o          ( job_w                                        ),
    .y_job_o          ( job_y                                        ),
    .z_job_o          ( job_z                                        ),
    .tile_landed_i    ( landing_d && !landing_q                      ),
    .acc_branch_i     ( acc_change_state &&
                        ((acc_state_current == ACC_LOAD_ENGINE) ||
                         ((acc_state_current == ACC_Z_STORE) && !acc_done_q)) ),
    .tile_stored_i    ( (acc_state_current == ACC_Z_STORE) && acc_change_state ),
    .eng_job_o        ( job_eng                                      ),
    .unl_job_o        ( job_unl                                      ),
    .unl_last_o       ( chain_unl_last                               ),
    .evt_o            ( evt_o                                        )
  );

  /*---------------------------------------------------------------------------------------------*/
  /*                                       Sequential Logic                                      */
  /*---------------------------------------------------------------------------------------------*/
  always_ff @(posedge clk_i or negedge rst_ni) begin : seq_block
    if (~rst_ni) begin
      acc_state_current     <= ACC_IDLE;
      current               <= OPOPE_LATCH_RST;
      streamer_current      <= STREAMER_Y;
      y_counter_q           <= '0;
      priority_counter_q    <= '0;
      extra_q               <= '0;
      done_q                <= '0;
      y_write_reg_index_q   <= '0;
      y_write_row_index_q   <= '0;
      inner_loop_counter_q  <= '0;
      reg_write_to_engine_q <= '0;
      z_read_reg_index_q    <= '0;
      z_read_row_index_q    <= '0;
      prefetched_q          <= '0;
      acc_done_q            <= '0;
      last_iteration_q      <= '0;
      intm_loop_cnt_q       <= '0;
      compute_q             <= '0;
      computing_q           <= '0;
      landing_q             <= '0;
    end else begin
      acc_state_current     <= acc_state_next       ;
      current               <= next                 ;
      streamer_current      <= streamer_next        ;
      y_counter_q           <= y_counter_d          ;
      priority_counter_q    <= priority_counter_d   ;
      extra_q               <= extra_d              ;
      done_q                <= done_d               ;
      y_write_reg_index_q   <= y_write_reg_index_d  ;
      y_write_row_index_q   <= y_write_row_index_d  ;
      inner_loop_counter_q  <= inner_loop_counter_d ;
      reg_write_to_engine_q <= reg_write_to_engine_d;
      z_read_reg_index_q    <= z_read_reg_index_d   ;
      z_read_row_index_q    <= z_read_row_index_d   ;
      prefetched_q          <= prefetched_d         ;
      acc_done_q            <= acc_done_d           ;
      last_iteration_q      <= last_iteration_d     ;
      intm_loop_cnt_q       <= intm_loop_cnt_d      ;
      compute_q             <= compute_d            ;
      computing_q           <= computing_d          ;
      landing_q             <= landing_d            ;
    end
  end

endmodule : opope_ctrl
