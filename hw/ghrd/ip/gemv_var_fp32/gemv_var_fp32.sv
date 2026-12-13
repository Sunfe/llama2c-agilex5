module gemv_var_fp32 #(
    parameter int unsigned AXI_ADDR_WIDTH     = 64,
    parameter int unsigned AXI_DATA_WIDTH     = 128,

    // This manager uses only ID 0 and one outstanding transaction.
    parameter int unsigned AXI_ID_WIDTH       = 1,
    parameter int unsigned AXI_PROT_VALUE     = 2,

    parameter int unsigned FP32_SETTLE_CYCLES = 8,

    // Eight fixed row slots are required to keep the accumulator
    // feedback interval above the calibrated adder latency.
    // A four-row tail uses four invalid slots.
    parameter int unsigned PIPE_ROWS = 32,

    // Retained for CSR/Qsys compatibility with the previous revision.
    // The GEMV arithmetic path is now the continuous stream pipeline.
    parameter bit OVERLAP_MUL_ADD = 1'b1,

    // Implementation limits, not runtime matrix dimensions.
    parameter int unsigned MAX_ROWS           = 32768,
    parameter int unsigned MAX_COLS           = 8192
) (
    input  logic clk,
    input  logic reset,

    // ============================================================
    // AXI4-Lite CSR subordinate
    // 12-bit BYTE address, 32-bit data, 4 KiB aperture
    // ============================================================

    input  logic [11:0] csr_awaddr,
    input  logic [2:0]  csr_awprot,
    input  logic        csr_awvalid,
    output wire ctrl_block_fixed, output wire ctrl_block_fp,
    input wire ctrl_idle_fixed, input wire ctrl_idle_fp,
    output wire [31:0] ctrl_awaddr, output wire [2:0] ctrl_awprot,
    output wire ctrl_awvalid, input wire ctrl_awready,
    output wire [31:0] ctrl_wdata, output wire [3:0] ctrl_wstrb,
    output wire ctrl_wvalid, input wire ctrl_wready,
    input wire [1:0] ctrl_bresp, input wire ctrl_bvalid, output wire ctrl_bready,
    output wire [31:0] ctrl_araddr, output wire [2:0] ctrl_arprot,
    output wire ctrl_arvalid, input wire ctrl_arready,
    input wire [31:0] ctrl_rdata, input wire [1:0] ctrl_rresp,
    input wire ctrl_rvalid, output wire ctrl_rready,
    output logic        csr_awready,

    input  logic [31:0] csr_wdata,
    input  logic [3:0]  csr_wstrb,
    input  logic        csr_wvalid,
    output logic        csr_wready,

    output logic [1:0]  csr_bresp,
    output logic        csr_bvalid,
    input  logic        csr_bready,

    input  logic [11:0] csr_araddr,
    input  logic [2:0]  csr_arprot,
    input  logic        csr_arvalid,
    output logic        csr_arready,

    output logic [31:0] csr_rdata,
    output logic [1:0]  csr_rresp,
    output logic        csr_rvalid,
    input  logic        csr_rready,

    // ============================================================
    // AXI4 DDR manager
    // Fixed 128-bit; W uses bounded bursts, one outstanding transaction
    // ============================================================

    output logic [AXI_ID_WIDTH-1:0]      axi_awid,
    output logic [AXI_ADDR_WIDTH-1:0]    axi_awaddr,
    output logic [7:0]                   axi_awlen,
    output logic [2:0]                   axi_awsize,
    output logic [1:0]                   axi_awburst,
    output logic                        axi_awlock,
    output logic [3:0]                   axi_awcache,
    output logic [2:0]                   axi_awprot,
    output logic [3:0]                   axi_awqos,
    output logic                        axi_awvalid,
    input  logic                        axi_awready,

    output logic [AXI_DATA_WIDTH-1:0]    axi_wdata,
    output logic [AXI_DATA_WIDTH/8-1:0]  axi_wstrb,
    output logic                        axi_wlast,
    output logic                        axi_wvalid,
    input  logic                        axi_wready,

    input  logic [AXI_ID_WIDTH-1:0]      axi_bid,
    input  logic [1:0]                   axi_bresp,
    input  logic                        axi_bvalid,
    output logic                        axi_bready,

    output logic [AXI_ID_WIDTH-1:0]      axi_arid,
    output logic [AXI_ADDR_WIDTH-1:0]    axi_araddr,
    output logic [7:0]                   axi_arlen,
    output logic [2:0]                   axi_arsize,
    output logic [1:0]                   axi_arburst,
    output logic                        axi_arlock,
    output logic [3:0]                   axi_arcache,
    output logic [2:0]                   axi_arprot,
    output logic [3:0]                   axi_arqos,
    output logic                        axi_arvalid,
    input  logic                        axi_arready,

    input  logic [AXI_ID_WIDTH-1:0]      axi_rid,
    input  logic [AXI_DATA_WIDTH-1:0]    axi_rdata,
    input  logic [1:0]                   axi_rresp,
    input  logic                        axi_rlast,
    input  logic                        axi_rvalid,
    output logic                        axi_rready
);

    // ============================================================
    // Constants
    // ============================================================

    localparam logic [31:0] VERSION = 32'h4756_4D32; // "GVM2": BUILD_ID registers present

    // BEGIN GENERATED BUILD_ID
    // BUILD_ID: SHA-256 prefix of selected hardware sources/config.
    localparam logic [127:0] BUILD_ID =
        128'h72c577666f002939e2907cbffc62d588;
    // END GENERATED BUILD_ID

    localparam logic [31:0] SCHED_INFO =
        32'h000C_0001; // R12 diagnostic baseline: W AXI wait breakdown

    localparam logic [31:0] PROFILE_INFO = 32'h4756_5031; // "GVP1"
    localparam logic [31:0] WPF_INFO = 32'h5750_4631; // "WPF1"

    localparam logic [1:0] RESP_OKAY   = 2'b00;
    localparam logic [1:0] RESP_SLVERR = 2'b10;

    localparam logic [AXI_ADDR_WIDTH-1:0] ADDR_STEP = 16;

    // R9-A uses up to 128 beats per W request.
    localparam logic [31:0] W_MAX_BURST_BEATS = 32'd128;

    // One RAM entry contains four FP32 values.
    localparam int unsigned XBUF_DEPTH =
        (MAX_COLS < 4) ? 1 : (MAX_COLS / 4);

    localparam int unsigned XBUF_AW =
        (XBUF_DEPTH < 2) ? 1 : $clog2(XBUF_DEPTH);

    localparam int unsigned PIPE_ROW_INDEX_W =
        (PIPE_ROWS < 2) ? 1 : $clog2(PIPE_ROWS);

    localparam int unsigned PIPE_ROW_COUNT_W =
        (PIPE_ROWS < 2) ? 1 : $clog2(PIPE_ROWS + 1);

    // Four physical lanes partition the 32-row tile. Each lane receives
    // only slot tags 0..7; make that bound structural rather than relying
    // on synthesis to prune unreachable entries from a 32-row lane.
    localparam int unsigned LANE_ROWS = PIPE_ROWS / 4;
    localparam int unsigned LANE_ROW_INDEX_W = $clog2(LANE_ROWS);
    localparam int unsigned LANE_ROW_COUNT_W = $clog2(LANE_ROWS + 1);

    localparam int unsigned WBUF_ROW_BEATS = 256;
    localparam int unsigned WBUF_DEPTH =
        PIPE_ROWS * WBUF_ROW_BEATS;

    localparam int unsigned WBUF_AW =
        (WBUF_DEPTH < 2) ? 1 : $clog2(WBUF_DEPTH);

    localparam int unsigned WBUF_LANE_DEPTH = WBUF_DEPTH / 4;
    localparam int unsigned WBUF_LANE_AW =
        (WBUF_LANE_DEPTH < 2) ? 1 : $clog2(WBUF_LANE_DEPTH);

    // Each row keeps its original XBUF_DEPTH stride.
    // Two half-row regions are used only when a complete row fits.
    localparam int unsigned WBUF_BANK_BEATS = WBUF_ROW_BEATS / 2;

    // Overlap fills contain at most PIPE_ROWS complete bank-sized rows.
    localparam int unsigned WPF_TILE_COUNT_W =
        $clog2(PIPE_ROWS * WBUF_BANK_BEATS + 1);
    localparam int unsigned WPF_ROW_SPLIT = (PIPE_ROW_COUNT_W + 1) / 2;

    // Include the maximum count itself:
    // MAX_ROWS=32768 needs 16 bits, MAX_COLS=8192 needs 14 bits.
    localparam int unsigned ROW_COUNT_W =
        (MAX_ROWS < 2) ? 1 : $clog2(MAX_ROWS + 1);

    localparam int unsigned COL_COUNT_W =
        (MAX_COLS < 2) ? 1 : $clog2(MAX_COLS + 1);

    localparam int unsigned ELEMENT_COUNT_W =
        ROW_COUNT_W + COL_COUNT_W;

    // ============================================================
    // State encoding
    // DEBUG[3:0] exposes these values.
    // ============================================================

    typedef enum logic [3:0] {
        ST_IDLE       = 4'd0,
        ST_VALIDATE   = 4'd1,

        ST_X_AR       = 4'd2,
        ST_X_R        = 4'd3,

        ST_W_WAIT     = 4'd4,
        ST_W_JOIN     = 4'd5,

        ST_ROPE       = 4'd6,
        ST_ATT        = 4'd7,

        ST_PIPE_START = 4'd8,
        ST_RMS        = 4'd9,
        ST_PIPE_FEED  = 4'd10,
        ST_PIPE_WAIT  = 4'd11,

        ST_Y_SEND     = 4'd12,
        ST_Y_RESP     = 4'd13,
        ST_WO         = 4'd14,

        ST_FAULT      = 4'd15
    } state_t;

    state_t state;

    // STREAM_W_PREFETCH_R3
    //
    // Bank selection adds an offset within each existing row slot.
    // The arithmetic pipeline and its operand order are unchanged.

    typedef enum logic [2:0] {
        WF_IDLE  = 3'd0,
        WF_AR    = 3'd1,
        WF_R     = 3'd2,
        WF_FAULT = 3'd3,
        WF_COUNT = 3'd4,
        WF_COUNT_SUM = 3'd5,
        WF_AR_SIZE = 3'd6,
        WF_AR_PREP = 3'd7
    } wfill_state_t;

    wfill_state_t wfill_state;

    logic w_overlap_q;
    logic compute_bank_q;

    logic [1:0] w_bank_ready_q;

    logic wfill_start;
    logic wfill_bank_start;
    logic [31:0] wfill_base_start;
    logic [PIPE_ROW_COUNT_W-1:0] wfill_rows_start;

    logic wfill_bank_q;
    logic [31:0] wfill_base_row_q;
    logic [PIPE_ROW_COUNT_W-1:0] wfill_rows_q;

    logic wfill_busy;
    logic wfill_bad_seen_q;
    logic wfill_failed_q;

    logic tile_has_next;
    logic [31:0] next_tile_base;
    logic [PIPE_ROW_COUNT_W-1:0] next_tile_rows;

    // ============================================================
    // Software configuration registers
    // Writable only while idle.
    // ============================================================

    logic [63:0] w_addr_reg;
    logic [63:0] x_addr_reg;
    logic [63:0] y_addr_reg;

    logic [31:0] rows_reg;
    logic [31:0] cols_reg;

    // Dependencies of the ROP1 procedural blocks must be declared before use.
    logic [31:0] tile_base_row;
    logic [PIPE_ROWS*32-1:0] pipe_result_bus;
    logic [11:0] csr_aw_hold;
    logic [31:0] csr_wdata_hold;
    logic [3:0]  csr_wstrb_hold;
    logic        csr_wr_ok;

    // ROP1: fixed stories15M layout, 256 positions x 24 pairs/head.
    // Initialization only via CSR; no operand or coefficient CSR traffic per layer.
    logic [31:0] rope_enable_reg, rope_pos_reg, rope_index_reg;
    logic [31:0] rope_count_reg;
    // KVC1: fixed reserved DDR aperture, six layers, 256 positions.
    // Each layer is K[256][288] followed by V[256][288].
    logic [31:0] kvc_enable_reg, kvc_layer_reg;
    logic kvc_enable_q;
    logic [2:0] kvc_layer_q;
    logic [31:0] att_enable_reg, att_epoch_reg;
    logic cmd_start;
    logic b_fire;
    logic b_bad_now;
    logic att_enable_q, att_start, att_done, att_error;
    logic [8:0] att_next[0:5];
    logic [AXI_ADDR_WIDTH-1:0] att_araddr,att_awaddr;
    wire [7:0] att_arlen;
    logic att_arvalid,att_awvalid,att_wvalid,att_rready,att_bready;
    logic [127:0] att_wdata;
    logic [15:0] att_wstrb;
    // ATT1 performance counters (LIA-37)
    logic [31:0] att1_cycle_count;
    wire [31:0] att1_profile_data;
    logic [31:0] att1_event_counts [0:7];
    wire [31:0] exp_profile [0:11];
    logic [127:0] x_ram_rdata;
    logic [31:0] cols_q;
    logic busy;
    logic [31:0] rms_enable_reg, rms_layer_reg, rms_type_reg;
    logic [12:0] rms_valid_banks;
    logic [11:0] rms_weight_address;
    logic rms_enable_q, rms_final_q, rms_start, rms_busy, rms_done, rms_error;
    logic [3:0] rms_bank_q;
    logic [31:0] rms_status, rms_error_code, rms_cycles, rms_requests, rms_weight_data;
    logic rms_write_allowed, rms_read_decoded;
    logic [31:0] rms_read_data;
    logic rms_x_read, rms_x_write;
    logic [6:0] rms_x_address;
    logic [127:0] rms_x_write_data;
    logic [8:0] rms_debug_index;
    logic rms_op_valid, rms_op_ready, rms_op_div, rms_result_valid, rms_result_ready;
    logic [2:0] rms_op_code;
    logic [31:0] rms_op_a, rms_op_b, rms_result_bits;
    logic rms_result_error, rms_cfg_invalid;
    // WO1 owns the existing precise service exclusively for a complete
    // 288x288 command. Four rows share one W tile; no CPU partial rows.
    logic [2:0] wo_enable_reg;
    logic wo_enable_q, res_enable_q, swg_enable_q, emb_enable_q, smp_enable_q;
    logic smp_start, smp_done;
    wire ctrl_start, ctrl_leased, ctrl_running, ctrl_active, ctrl_nested;
    wire ctrl_sample_commit, ctrl_rejected, ctrl_numeric_wait;
    wire ctrl_ext_valid, ctrl_ext_ready, ctrl_ext_error;
    wire [7:0] ctrl_ext_opcode;
    wire [31:0] ctrl_ext_index,ctrl_ext_value,ctrl_ext_data;
    wire ctrl_host_allowed,ctrl_cfg_write,ctrl_child_start,ctrl_result_read;
    wire [11:0] ctrl_cfg_address,ctrl_child_read_address;
    wire [31:0] ctrl_cfg_data,ctrl_read_data;
    wire [8:0] ctrl_x_index;
    wire [2:0] ctrl_result_index;
    wire ctrl_info=ctrl_ext_valid && ctrl_ext_opcode==35;
    wire ctrl_info_read;
    assign ctrl_block_fixed=ctrl_leased;
    assign ctrl_block_fp=ctrl_leased;
    wire [11:0] read_address=ctrl_info ? ctrl_child_read_address : csr_araddr;
    wire write_internal=ctrl_cfg_write || ctrl_child_start;
    wire [11:0] write_address=ctrl_child_start ? 12'b0 : ctrl_cfg_write ? ctrl_cfg_address : csr_aw_hold;
    wire [31:0] write_data=ctrl_child_start ? 32'd1 : ctrl_cfg_write ? ctrl_cfg_data : csr_wdata_hold;
    wire [3:0] write_strobe=write_internal ? 4'hf : csr_wstrb_hold;
    wire fabric_idle=!wfill_busy && !pipe_busy && !rms_busy &&
        !axi_arvalid && !axi_awvalid && !axi_wvalid && !axi_rvalid && !axi_bvalid;
    logic csr_config_allowed;
    ctrl_control u_controller (
        .clk(clk),.reset(reset),.host_write(csr_wr_commit),.host_address(csr_aw_hold),
        .host_data(csr_wdata_hold),.host_strobe(csr_wstrb_hold),.host_allowed(ctrl_host_allowed),
        .read_address(read_address),.read_data(ctrl_read_data),
        .numerical_idle(!busy),.fabric_idle(fabric_idle),.peers_idle(ctrl_idle_fixed && ctrl_idle_fp),
        .state_ready(smp_state_ready && !smp_read_pending),
        .start(ctrl_start),.leased(ctrl_leased),.running(ctrl_running),
        .engine_done(smp_done),.engine_error(smp_error),.engine_pc(smp_pc),
        .engine_rejected(ctrl_rejected),.sample_commit(ctrl_sample_commit),
        .ext_valid(ctrl_ext_valid),.ext_opcode(ctrl_ext_opcode),.ext_index(ctrl_ext_index),
        .ext_value(ctrl_ext_value),.ext_ready(ctrl_ext_ready),.ext_error(ctrl_ext_error),.ext_data(ctrl_ext_data),
        .cfg_write(ctrl_cfg_write),.cfg_allowed(csr_config_allowed),.cfg_address(ctrl_cfg_address),.cfg_data(ctrl_cfg_data),
        .child_start(ctrl_child_start),.child_status(status_word),
        .child_read_address(ctrl_child_read_address),.info_read(ctrl_info_read),.child_read_data(csr_read_data),
        .x_index(ctrl_x_index),.x_limit(swg_enable_q ? 9'd256 : 9'd288),.x_data(x_ram_rdata[ctrl_x_index[1:0]*32+:32]),
        .result_read(ctrl_result_read),.result_index(ctrl_result_index),.result_data(smp_state_read_data),
        .master_awaddr(ctrl_awaddr),.master_awprot(ctrl_awprot),.master_awvalid(ctrl_awvalid),.master_awready(ctrl_awready),
        .master_wdata(ctrl_wdata),.master_wstrb(ctrl_wstrb),.master_wvalid(ctrl_wvalid),.master_wready(ctrl_wready),
        .master_bresp(ctrl_bresp),.master_bvalid(ctrl_bvalid),.master_bready(ctrl_bready),
        .master_araddr(ctrl_araddr),.master_arprot(ctrl_arprot),.master_arvalid(ctrl_arvalid),.master_arready(ctrl_arready),
        .master_rdata(ctrl_rdata),.master_rresp(ctrl_rresp),.master_rvalid(ctrl_rvalid),.master_rready(ctrl_rready));
    wire smp_owner=(state==ST_WO && smp_enable_q) || (ctrl_active && !ctrl_numeric_wait);
    wire [31:0] smp_error,smp_pc,smp_state_data,smp_state_read_data;
    wire smp_cfg_read,smp_state_write,smp_state_ready;
    wire [1:0] smp_cfg_index;
    wire [2:0] smp_state_index;
    logic smp_active_bank;
    logic smp_ram_selected,smp_ram_result,smp_ram_token;
    logic [4:0] smp_ram_address;
    logic smp_read_pending,smp_read_invalid,smp_read_token;
    logic profile_read_pending;
    logic att_profile_read_pending;
    logic smp_profile_read_pending;
    wire smp_profile_selected=csr_araddr[11:8]==4'ha && csr_araddr[1:0]==0;
    wire smp_profile_clear,smp_profile_event,smp_profile_finish;
    wire [5:0] smp_profile_index;
    wire [31:0] smp_profile_data;
    logic [31:0] smp_profile_cycles;
    logic smp_profile_overflow,smp_profile_complete;
    profile_state_store #(.INDEX_W(6)) sampler_profile (
        .clk(clk),.reset(reset),.clear(smp_profile_clear),
        .increment(smp_profile_event && smp_profile_cycles!=32'hffffffff),
        .event_index(smp_profile_index),
        .csr_read(csr_arvalid && csr_arready && smp_profile_selected),
        .csr_index(csr_araddr[7:2]),.csr_data(smp_profile_data));
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            smp_profile_cycles<=0;smp_profile_overflow<=0;smp_profile_complete<=0;
        end else if(smp_profile_clear) begin
            smp_profile_cycles<=0;smp_profile_overflow<=0;smp_profile_complete<=0;
        end else begin
            if(smp_profile_event) begin
                if(smp_profile_cycles==32'hffffffff) smp_profile_overflow<=1;
                else smp_profile_cycles<=smp_profile_cycles+1'b1;
            end
            if(smp_profile_finish)
                smp_profile_complete<=1;
        end
    end
    wire att_profile_ram_selected=csr_araddr>=12'h704 && csr_araddr<=12'h76c && csr_araddr[1:0]==0;
    wire att_profile_csr_read=(csr_arvalid && csr_arready && att_profile_ram_selected) ||
        (ctrl_info_read && ctrl_child_read_address>=12'h704 && ctrl_child_read_address<=12'h76c);
    wire [4:0] att_profile_index=read_address[6:2]-5'd1;
    wire profile_ram_selected=csr_araddr>=12'h100 && csr_araddr<=12'h13c && csr_araddr[1:0]==0;
    wire profile_csr_read=(csr_arvalid && csr_arready && profile_ram_selected) ||
        (ctrl_info_read && ctrl_child_read_address>=12'h100 && ctrl_child_read_address<=12'h13c);
    wire [31:0] profile_csr_data;
    wire smp_host_selected=write_address==12'h884 || write_address==12'h888 ||
                           write_address==12'h88c || write_address==12'h890;
    wire [1:0] smp_host_index=write_address==12'h884 ? 2'd0 :
                             write_address==12'h888 ? 2'd1 :
                             write_address==12'h88c ? 2'd2 : 2'd3;
    wire smp_host_address_selected=csr_aw_hold==12'h884 || csr_aw_hold==12'h888 ||
        csr_aw_hold==12'h88c || csr_aw_hold==12'h890;
    wire smp_internal_address_selected=ctrl_cfg_address==12'h884 || ctrl_cfg_address==12'h888 ||
        ctrl_cfg_address==12'h88c || ctrl_cfg_address==12'h890;
    wire smp_host_write=!busy && !ctrl_child_start &&
        (ctrl_cfg_write ? smp_internal_address_selected :
         !ctrl_leased && csr_wr_commit && csr_wstrb_hold==4'hf && smp_host_address_selected);
    wire smp_csr_read=csr_arvalid && csr_arready && smp_ram_selected;
    smp_state_store sampler_state (
        .clk(clk),.reset(reset),.active_bank(smp_active_bank),.ready(smp_state_ready),
        .host_write(smp_host_write),.host_index(smp_host_index),.host_data(write_data),
        .result_write(smp_state_write),.result_index(smp_state_index),.result_data(smp_state_data),
        .cfg_read(smp_cfg_read),.cfg_index(smp_cfg_index),
        .csr_read(smp_csr_read || ctrl_result_read),.csr_address(ctrl_result_read ? {1'b1,smp_active_bank,ctrl_result_index} : smp_ram_address),.read_data(smp_state_read_data)
    );
    logic smp_valid_result;
    logic [31:0] smp_failures;
    wire smp_op_valid,smp_op_div,smp_result_ready,smp_exp_owner,smp_exp_valid,smp_exp_result_ready,smp_exp_abort;
    wire [2:0] smp_op_code;
    wire [31:0] smp_op_a,smp_op_b,smp_exp_input,smp_araddr,smp_awaddr;
    wire smp_arvalid,smp_awvalid,smp_wvalid,smp_rready,smp_bready;
    wire [127:0] smp_wdata;
    wire [15:0] smp_wstrb;
    wire [7:0] smp_arlen,smp_awlen;
    wire smp_wlast;
    smp_engine u_sampler (
        .clk(clk),.reset(reset),.start(smp_start),.ctrl_start(ctrl_start),.done(smp_done),
        .ctrl_active(ctrl_active),.nested_sample(ctrl_nested),.sample_commit(ctrl_sample_commit),
        .rejected(ctrl_rejected),.numeric_wait(ctrl_numeric_wait),
        .extension_valid(ctrl_ext_valid),.extension_opcode(ctrl_ext_opcode),.extension_index(ctrl_ext_index),
        .extension_value(ctrl_ext_value),.extension_ready(ctrl_ext_ready),.extension_error(ctrl_ext_error),.extension_data(ctrl_ext_data),
        .error(smp_error),.debug_pc(smp_pc),
        .profile_clear(smp_profile_clear),.profile_event(smp_profile_event),.profile_index(smp_profile_index),
        .profile_finish(smp_profile_finish),
        .cfg_read(smp_cfg_read),.cfg_index(smp_cfg_index),.state_read_data(smp_state_read_data),
        .state_write(smp_state_write),.state_index(smp_state_index),.state_data(smp_state_data),
        .op_valid(smp_op_valid),.op_div(smp_op_div),.op_code(smp_op_code),
        .op_a(smp_op_a),.op_b(smp_op_b),.op_ready(shared_op_ready && smp_owner),
        .result_valid(shared_result_valid && smp_owner),.result_ready(smp_result_ready),
        .result_bits(rms_result_bits),.result_error(rms_result_error),
        .exp_owner(smp_exp_owner),.exp_valid(smp_exp_valid),.exp_input(smp_exp_input),.exp_abort(smp_exp_abort),
        .exp_ready(swg_exp_ready && smp_owner),.exp_result_valid(swg_exp_result_valid && smp_owner),
        .exp_result_ready(smp_exp_result_ready),.exp_result(swg_exp_result),.exp_error(swg_exp_error),
        .araddr(smp_araddr),.awaddr(smp_awaddr),.arvalid(smp_arvalid),.awvalid(smp_awvalid),
        .arlen(smp_arlen),.awlen(smp_awlen),.wlast(smp_wlast),
        .wvalid(smp_wvalid),.rready(smp_rready),.bready(smp_bready),.wdata(smp_wdata),.wstrb(smp_wstrb),
        .arready(axi_arready && smp_owner),.awready(axi_awready && smp_owner),
        .wready(axi_wready && smp_owner),.rvalid(axi_rvalid && smp_owner),
        .bvalid(axi_bvalid && smp_owner),.rlast(axi_rlast),.rdata(axi_rdata),
        .rresp(axi_rresp),.bresp(axi_bresp),.rid_bad(axi_rid!='0),.bid_bad(axi_bid!='0));
    typedef enum logic [3:0] {WO_READ, WO_MUL, WO_MUL_WAIT,
                              WO_ADD, WO_ADD_WAIT, RES_READ_BRANCH,
                              RES_CAPTURE_BRANCH, RES_STORE,
                              SWG_EXP, SWG_EXP_WAIT, SWG_DEN, SWG_DEN_WAIT,
                              SWG_INV, SWG_INV_WAIT, SWG_SCALE, SWG_SCALE_WAIT} wo_state_t;
    wo_state_t wo_state;
    logic [4:0] wo_row;
    logic [31:0] replay_requests, replay_rows;
    wire wo_replay = wo_owner && !wo_enable_q && !vector_owner;
    wire replay_commit = wo_replay && wo_state==WO_ADD_WAIT && shared_result_valid &&
        !rms_result_error && rms_result_bits[30:23]!=8'hff &&
        w_beat_index==segment_beats-1'b1 && feed_lane==3;
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin replay_requests<=0; replay_rows<=0; end
        else if (cmd_start || cmd_clear) begin replay_requests<=0; replay_rows<=0; end
        else begin
            if (wo_replay && wo_fire) replay_requests<=replay_requests+1'b1;
            if (replay_commit) replay_rows<=replay_rows+1'b1;
        end
    end
    logic [31:0] wo_sum, wo_product, swg_temp;
    logic swg_exp_ready, swg_exp_result_valid, swg_exp_error;
    logic [31:0] swg_exp_result;
    logic [8:0] ctrl_swg_exp_count;
    always_ff @(posedge clk or posedge reset) begin
        if(reset) ctrl_swg_exp_count<=0;
        else if(cmd_start || cmd_clear) ctrl_swg_exp_count<=0;
        else if(swg_exp_owner && wo_state==SWG_EXP_WAIT && swg_exp_result_valid &&
                !swg_exp_error && ctrl_swg_exp_count!=9'h1ff)
            ctrl_swg_exp_count<=ctrl_swg_exp_count+1'b1;
    end
    wire vector_owner = res_enable_q || swg_enable_q;
    wire swg_exp_owner = wo_owner && swg_enable_q &&
        (wo_state==SWG_EXP || wo_state==SWG_EXP_WAIT);
    logic [2:0] wo_opcode;
    logic [31:0] wo_a, wo_b;
    always_comb begin
        wo_opcode = wo_state==WO_MUL ? 3'd7 : 3'd6;
        wo_a = wo_state==WO_MUL ? wo_product : wo_sum;
        wo_b = wo_state==WO_MUL ? swg_temp : wo_product;
        if (swg_enable_q) begin
            wo_opcode = wo_state==SWG_DEN ? 3'd6 : 3'd7;
            wo_a = (wo_state==SWG_DEN || wo_state==SWG_INV) ? 32'h3f800000 :
                   wo_state==SWG_SCALE ? wo_sum : swg_temp;
            wo_b = wo_state==WO_MUL ? wo_product : swg_temp;
        end
    end
    logic shared_op_ready, shared_result_valid;
    wire wo_owner = state == ST_WO && !smp_enable_q;
    wire [31:0] wo_weight, wo_x;
    wire wo_operand_bad = swg_temp[30:23]==8'hff || wo_product[30:23]==8'hff;
    wire res_operand_bad = wo_sum[30:23]==8'hff || wo_product[30:23]==8'hff;
    wire wo_valid = wo_owner && ((wo_state == WO_MUL && !wo_operand_bad) ||
        (wo_state == WO_ADD && (!res_enable_q || !res_operand_bad)) ||
        (swg_enable_q && (wo_state==SWG_SCALE ||
          ((wo_state==SWG_DEN || wo_state==SWG_INV) && swg_temp!=32'h7f800000))));
    wire wo_result_ready = wo_owner &&
        (wo_state == WO_MUL_WAIT || wo_state == WO_ADD_WAIT ||
         wo_state==SWG_DEN_WAIT || wo_state==SWG_INV_WAIT || wo_state==SWG_SCALE_WAIT);
    wire wo_read = wo_owner && (wo_state == WO_READ ||
                               (vector_owner && wo_state == RES_READ_BRANCH));
    wire res_store = wo_owner && vector_owner && wo_state == RES_STORE;
    wire wo_fire = wo_valid && shared_op_ready;
    assign rms_op_ready = state == ST_RMS && shared_op_ready;
    assign rms_result_valid = state == ST_RMS && shared_result_valid;
    assign rms_cfg_invalid = rms_enable_reg>1 ||
        (rms_enable_q && (rms_layer_reg>=6 || rms_type_reg>2 || cols_q!=288 ||
         rms_bank_q>=13 || !rms_valid_banks[rms_bank_q] ||
         (rms_type_reg==0 && rows_q!=864) || (rms_type_reg==1 && rows_q!=1536) ||
         (rms_final_q && (rms_layer_reg!=0 || rows_q!=4 ||
                         rope_enable_q || kvc_enable_q || att_enable_q)) ||
         (kvc_enable_q && rms_layer_reg!=kvc_layer_reg)));
    rms_registers u_rms_registers (
        .clk(clk),.reset(reset),.busy(busy),.write_commit(csr_wr_ok),
        .write_address(write_address),.read_address(read_address),
        .write_data(write_data),.write_strobe(write_strobe),
        .write_allowed(rms_write_allowed),.read_decoded(rms_read_decoded),.read_data(rms_read_data),
        .enable_reg(rms_enable_reg),.layer_reg(rms_layer_reg),.type_reg(rms_type_reg),
        .valid_banks(rms_valid_banks),.weight_address(rms_weight_address),.weight_data(rms_weight_data),
        .status(rms_status),.error_code(rms_error_code),.cycles(rms_cycles),.requests(rms_requests),
        .debug_index(rms_debug_index),.debug_data(x_ram_rdata[rms_debug_index[1:0]*32 +: 32]),
        .debug_valid((vector_owner || emb_enable_q) ? (done && !err_param && !err_resp && !err_protocol) :
                                   rms_status==2));
    rms_compute u_rms (
        .clk(clk),.reset(reset),.start(rms_start),.bank(rms_bank_q),
        .busy(rms_busy),.done(rms_done),.error(rms_error),.cycles(rms_cycles),.requests(rms_requests),
        .x_read(rms_x_read),.x_write(rms_x_write),.x_address(rms_x_address),
        .x_read_data(x_ram_rdata),.x_write_data(rms_x_write_data),
        .weight_address(rms_weight_address),.weight_data(rms_weight_data),
        .op_valid(rms_op_valid),.op_div(rms_op_div),.op_code(rms_op_code),
        .op_a(rms_op_a),.op_b(rms_op_b),.op_ready(rms_op_ready),
        .result_valid(rms_result_valid),.result_ready(rms_result_ready),
        .result_bits(rms_result_bits),.result_error(rms_result_error));
    logic [31:0] rope_cos_read, rope_sin_read;
    logic rope_enable_q;
    logic [7:0] rope_pos_q;
    logic [31:0] rope_cos [0:6143];
    logic [31:0] rope_sin [0:6143];
    logic [4:0] rope_issue;
    logic rope_valid_in, rope_valid_out;
    logic [3:0] rope_tag_in, rope_tag_out;
    logic [31:0] rope_a, rope_b, rope_c, rope_s, rope_y0, rope_y1;
    logic [1023:0] rope_result;
    always_ff @(posedge clk) begin
        rope_cos_read <= rope_cos[rope_index_reg < 6144 ? rope_index_reg : 0];
        rope_sin_read <= rope_sin[rope_index_reg < 6144 ? rope_index_reg : 0];
        if (csr_wr_ok && rope_index_reg < 6144) begin
            for (int b=0; b<4; b++) if (write_strobe[b]) begin
                if (write_address == 12'h610)
                    rope_cos[rope_index_reg][b*8 +: 8] <= write_data[b*8 +: 8];
                if (write_address == 12'h614)
                    rope_sin[rope_index_reg][b*8 +: 8] <= write_data[b*8 +: 8];
            end
        end
    end
    wire [5:0] rope_pair_sum = ((tile_base_row >> 1) % 24) + rope_issue;
    wire [4:0] rope_pair_index = rope_pair_sum >= 24 ? rope_pair_sum - 24 : rope_pair_sum;
    wire [12:0] rope_coeff_index = rope_pos_q * 24 + rope_pair_index;

    gemv_rope_pair_pipe u_rope_pair (
        .clk(clk), .reset(reset), .in_valid(rope_valid_in), .in_pair(rope_tag_in),
        .in_a(rope_a), .in_b(rope_b), .in_c(rope_c), .in_s(rope_s),
        .out_valid(rope_valid_out), .out_pair(rope_tag_out), .out0(rope_y0), .out1(rope_y1)
    );

    att_memory #(.AW(AXI_ADDR_WIDTH),.IW(AXI_ID_WIDTH)) u_attention (
        .clk(clk),.reset(reset),.start(att_start),.layer(kvc_layer_q),
        .rms_owner(state==ST_RMS || wo_owner || smp_owner),
        .rms_valid(smp_owner ? smp_op_valid : wo_owner ? wo_valid : rms_op_valid),
        .rms_div(smp_owner ? smp_op_div : wo_owner ? (swg_enable_q && wo_state==SWG_INV) : rms_op_div),
        .rms_opcode(smp_owner ? smp_op_code : wo_owner ? wo_opcode : rms_op_code),
        .rms_a(smp_owner ? smp_op_a : wo_owner ? wo_a : rms_op_a),
        .rms_b(smp_owner ? smp_op_b : wo_owner ? wo_b : rms_op_b),
        .rms_ready(shared_op_ready),.rms_result_valid(shared_result_valid),
        .rms_result_ready(smp_owner ? smp_result_ready : wo_owner ? wo_result_ready : rms_result_ready),
        .rms_result(rms_result_bits),.rms_error(rms_result_error),
        .swg_exp_owner(swg_exp_owner || (smp_owner && smp_exp_owner)),.swg_exp_valid(smp_owner ? smp_exp_valid : swg_exp_owner && wo_state==SWG_EXP && !res_operand_bad),
        .swg_exp_abort(smp_owner && smp_exp_abort),
        .swg_exp_input(smp_owner ? smp_exp_input : {~wo_sum[31],wo_sum[30:0]}),.swg_exp_ready(swg_exp_ready),
        .swg_exp_result_valid(swg_exp_result_valid),
        .swg_exp_result_ready(smp_owner ? smp_exp_result_ready : swg_exp_owner && wo_state==SWG_EXP_WAIT),
        .swg_exp_result(swg_exp_result),.swg_exp_error(swg_exp_error),
        .position(rope_pos_q),.output_base(y_addr_reg[AXI_ADDR_WIDTH-1:0]),
        .query_write(att_enable_q && state==ST_ROPE && rope_valid_out && tile_base_row<288),
        .query_index(9'(tile_base_row+rope_tag_out*2)),.query_bits({rope_y1,rope_y0}),
        .done(att_done),.error(att_error),.araddr(att_araddr),.arlen(att_arlen),.awaddr(att_awaddr),
        .arvalid(att_arvalid),.awvalid(att_awvalid),.wvalid(att_wvalid),
        .arready(axi_arready && state==ST_ATT),.awready(axi_awready && state==ST_ATT),
        .wready(axi_wready && state==ST_ATT),.rvalid(axi_rvalid && state==ST_ATT),
        .rlast(axi_rlast),.bvalid(axi_bvalid && state==ST_ATT),.rdata(axi_rdata),
        .rresp(axi_rresp),.bresp(axi_bresp),.rid(axi_rid),.bid(axi_bid),
        .rready(att_rready),.bready(att_bready),.wdata(att_wdata),.wstrb(att_wstrb),
        .att1_cycle_count(att1_cycle_count),.att1_profile_read(att_profile_csr_read),
        .att1_profile_index(att_profile_index),.att1_profile_data(att1_profile_data),
        .att1_event_counts(att1_event_counts),.exp_profile(exp_profile));

    // Epoch writes explicitly invalidate history. Non-ATT cache mutations
    // also invalidate ATT history; successful ATT commands alone commit it.
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            for(integer ai=0;ai<6;ai=ai+1) att_next[ai]<=0;
        end else if ((csr_wr_ok && write_address==12'h688 && |write_strobe) ||
                     (cmd_start && kvc_enable_reg!=0 && att_enable_reg!=1) ||
                     (state==ST_ATT && att_done && att_error) ||
                     (state==ST_Y_RESP && b_fire && b_bad_now && att_enable_q) ||
                     (att_enable_q && (wfill_state==WF_FAULT))) begin
            for(integer ai=0;ai<6;ai=ai+1) att_next[ai]<=0;
        end else if(state==ST_ATT && att_done && !att_error)
            att_next[kvc_layer_q]<={1'b0,rope_pos_q}+9'd1;
    end

    // Synchronous coefficient RAM read and operand stage. No RAM reset loop.
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            rope_valid_in <= 0;
            rope_tag_in <= 0;
            rope_a <= 0; rope_b <= 0; rope_c <= 0; rope_s <= 0;
        end else begin
            rope_valid_in <= state == ST_ROPE && rope_issue < 16;
            if (state == ST_ROPE && rope_issue < 16) begin
                rope_tag_in <= rope_issue[3:0];
                rope_a <= pipe_result_bus[rope_issue*64 +: 32];
                rope_b <= pipe_result_bus[rope_issue*64+32 +: 32];
                rope_c <= rope_cos[rope_coeff_index];
                rope_s <= rope_sin[rope_coeff_index];
            end
        end
    end

    // ============================================================
    // Active command snapshot
    // Latched at START.
    // ============================================================

    logic [63:0] w_base_q;
    logic [63:0] x_base_q;
    logic [63:0] y_base_q;

    logic [31:0] rows_q;
    logic [31:0] beats_per_row_q;
    logic [31:0] segment_base_q;
    logic [31:0] segment_beats;
    logic segment_has_next;

    logic [64:0] w_last_offset_q;
    logic [64:0] x_last_offset_q;
    logic [64:0] y_last_offset_q;

    logic [AXI_ADDR_WIDTH-1:0] x_read_addr_q;
    logic [AXI_ADDR_WIDTH-1:0] w_read_addr_q;
    logic [63:0] w_tile_offset_q, w_next_tile_offset_q;
    logic [AXI_ADDR_WIDTH-1:0] y_write_addr_q;

    logic [31:0] x_load_index;
    logic [31:0] w_beat_index;
    logic [31:0] w_fill_index;
    logic [31:0] row_index;

    logic [31:0] current_col_q;

    logic [PIPE_ROW_COUNT_W-1:0] tile_rows_q;
    logic [PIPE_ROW_COUNT_W-1:0] tile_fill_row;

    logic [PIPE_ROW_INDEX_W-1:0] feed_row_slot;
    logic [1:0] feed_lane;

    logic [2:0] y_group_index;
    logic [3:0] tile_y_group_count;
    logic [2:0] y_burst_index;

    logic [31:0] w_page_beats;
    logic [31:0] w_burst_beats;
    logic [31:0] w_wait_count [0:4];
    logic w_first_seen;

    logic [7:0]  w_burst_len_q;
    logic [7:0]  w_received_q;
    logic [7:0]  w_accepted_burst_beats;
    logic [WPF_TILE_COUNT_W-1:0] w_overlap_unissued_q;
    logic [WPF_TILE_COUNT_W-1:0] w_count_low_q, w_count_high_q;
    logic [WPF_TILE_COUNT_W-1:0] w_pending_beats_q;
    logic [7:0] w_request_beats_q;
    logic        w_expected_last;
    logic        w_bad_now;

    // R13B: timing-safe fixed-128 successor slot.  It is used only for the
    // contiguous overlap layout when both the current and successor bursts
    // are provably full-size.  All boundary and tail cases use the original
    // request calculation.
    logic        w_next_req_valid_q;
    logic [AXI_ADDR_WIDTH-1:0] w_next_req_addr_q;
    logic [7:0]  w_next_req_len_q;

    // Bounded integer product for legal matrix dimensions.
    // The complete 32-bit ROWS/COLS are independently validated.
    logic [ELEMENT_COUNT_W-1:0] cfg_element_count;
    logic [63:0] cfg_w_bytes;

    // ============================================================
    // Result/status registers
    // ============================================================

    logic        done;
    logic        err_param;
    logic        err_resp;
    logic        err_protocol;

    logic [31:0] cycle_count;
    logic [31:0] status_word;
    logic [31:0] debug_word;
    logic [31:0] current_col;

    logic pipe_start;
    logic pipe_in_valid;
    logic pipe_in_ready;
    logic pipe_in_last;
    logic [PIPE_ROW_INDEX_W-1:0] pipe_in_row;
    logic [31:0] pipe_in_w;
    logic [31:0] pipe_in_x;

    logic pipe_busy;
    logic pipe_done;
    logic pipe_mul_input_valid;
    logic pipe_add_input_valid;
    logic pipe_mul_fire;

    // ============================================================
    // AXI4-Lite write holding registers
    // ============================================================

    logic        csr_aw_have;
    logic        csr_w_have;

    logic        csr_wr_commit;
    logic        csr_wr_allowed;
    logic        cmd_clear;

    logic [31:0] csr_read_data;
    logic [1:0]  csr_read_resp;

    // ============================================================
    // Configuration validation
    // ============================================================

    logic [64:0] w_last_addr;
    logic [64:0] x_last_addr;
    logic [64:0] y_last_addr;

    logic        y_overlaps_w;
    logic        y_overlaps_x;
    logic        cfg_invalid;

    // ============================================================
    // x RAM and local data
    // ============================================================

    (* ramstyle = "M20K" *)
    logic [127:0] x_mem [0:XBUF_DEPTH-1];

    // A tile contains PIPE_ROWS complete W rows.
    // Each row uses the maximum-column stride XBUF_DEPTH.
    logic [127:0] w_ram_data [0:3];
    logic [3:0] lane_ready, lane_busy, lane_done;
    logic [3:0] lane_mul, lane_add;
    logic [LANE_ROWS*32-1:0] lane_result [0:3];
    logic         x_ram_we;
    logic         x_ram_re;
    logic         w_ram_we;
    logic         w_ram_re;

    logic [WBUF_AW-1:0] w_mem_write_index;
    logic [WBUF_AW-1:0] w_mem_read_index;
    logic [WBUF_LANE_AW-1:0] w_lane_write_index;
    logic [WBUF_LANE_AW-1:0] w_lane_read_index;

    logic [127:0] y_group_q;

    logic ram_feed_request;
    logic ram_feed_valid_q;
    logic [PIPE_ROW_INDEX_W-1:0] ram_feed_row_q;
    logic [31:0] ram_feed_col_q;
    logic ram_feed_last_q;

    // ============================================================
    // AXI transaction bookkeeping
    // ============================================================

    logic aw_pending;
    logic w_pending;
    logic read_bad_seen;

    logic aw_fire;
    logic w_fire;
    logic ar_fire;
    logic r_fire;

    logic r_bad_now;

    // ============================================================
    // Hardware profiling counters
    // ============================================================

    profile_state_store state_profile (
        .clk(clk),.reset(reset),.clear(cmd_start || cmd_clear),
        .increment(busy && cycle_count!=32'hffffffff),.event_index(state),
        .csr_read(profile_csr_read),.csr_index(read_address[5:2]),.csr_data(profile_csr_data)
    );
    logic [31:0] prof_event_count  [0:8];
    logic [8:0]  prof_event_fire;
    logic [31:0] prof_wpf_count [0:5];
    logic [5:0] prof_wpf_fire;

    // ============================================================
    // Helpers
    // ============================================================

    function automatic logic [31:0] merge32 (
        input logic [31:0] old_value,
        input logic [31:0] new_value,
        input logic [3:0]  byte_enable
    );
        merge32 = old_value;

        for (int i = 0; i < 4; i++) begin
            if (byte_enable[i])
                merge32[i*8 +: 8] = new_value[i*8 +: 8];
        end
    endfunction


    // BEGIN FP32_BOARD_CALIBRATION_V1
    logic [31:0] fpcal_status;
    logic [31:0] fpcal_mul_capture;
    logic [31:0] fpcal_add_capture;
    logic [15:0] fpcal_mul_mask;
    logic [15:0] fpcal_add_mask;
    logic [31:0] fpcal_samples;
    logic [31:0] fpcal_add_trace;
    logic [7:0]  fpcal_trace_addr;

    // CSR range 0x200..0x5FC maps to samples 0..255.
    assign fpcal_trace_addr = csr_araddr[9:2] - 8'd128;

    // Autonomous after reset. No DDR access and no GEMV commands.
    gemv_fp32_board_calibration u_fpcal (
        .clk              (clk),
        .reset            (reset),
        .status           (fpcal_status),
        .mul_capture      (fpcal_mul_capture),
        .add_capture      (fpcal_add_capture),
        .mul_mask         (fpcal_mul_mask),
        .add_mask         (fpcal_add_mask),
        .samples          (fpcal_samples),
        .trace_addr       (fpcal_trace_addr),
        .add_trace_data   (fpcal_add_trace)
    );
    // END FP32_BOARD_CALIBRATION_V1

    // ============================================================
    // Status and debug
    // ============================================================

    assign busy = (state != ST_IDLE);
    assign wo_weight = w_ram_data[wo_row[1:0]][feed_lane*32 +: 32];
    assign wo_x = x_ram_rdata[feed_lane*32 +: 32];

    // STATUS:
    // [0] BUSY
    // [1] DONE
    // [2] ERROR
    // [3] PARAM_ERROR
    // [4] RESP_ERROR
    // [5] PROTOCOL_ERROR

    assign status_word = {
        26'b0,
        err_protocol,
        err_resp,
        err_param,
        (err_param | err_resp | err_protocol),
        done,
        busy
    };

    assign current_col = current_col_q;

    // DEBUG is intentionally different from the fixed 4x4 component.
    // [3:0] state
    // [5:4] feed_lane
    // [6]   read_bad_seen
    // [7]   stream multiplier input valid
    // [8]   stream adder input valid
    // [9]   aw_pending
    // [10]  w_pending
    // [31:11] reserved

    always_comb begin
        debug_word = 32'b0;
        debug_word[3:0] = state;
        debug_word[5:4] = feed_lane;
        debug_word[6]   = read_bad_seen | wfill_bad_seen_q;
        debug_word[7]   = pipe_mul_input_valid;
        debug_word[8]   = pipe_add_input_valid;
        debug_word[9]   = aw_pending;
        debug_word[10]  = w_pending;
    end

    // ============================================================
    // AXI4-Lite write channel
    // AW and W can arrive independently, in either order.
    // ============================================================

    assign csr_awready =
        !reset && !csr_aw_have && !csr_bvalid;

    assign csr_wready =
        !reset && !csr_w_have && !csr_bvalid;

    assign csr_wr_commit =
        csr_aw_have && csr_w_have && !csr_bvalid &&
        (!smp_host_selected || smp_state_ready);

    always_comb begin
        csr_config_allowed = 1'b0;

        if (!busy) begin
            case (write_address)
                12'h000, // CTRL
                12'h008, // W_ADDR_LOW
                12'h00C, // W_ADDR_HIGH
                12'h010, // X_ADDR_LOW
                12'h014, // X_ADDR_HIGH
                12'h018, // Y_ADDR_LOW
                12'h01C, // Y_ADDR_HIGH
                12'h02C, // ROWS
                12'h030, // COLS
                12'h604, 12'h608, 12'h60C, 12'h618,
                12'h644, 12'h648, 12'h684, 12'h688:
                    csr_config_allowed = 1'b1;

                12'h610, 12'h614:
                    csr_config_allowed = rope_index_reg < 6144;

                12'h800,12'h804,12'h808,12'h818,12'h81c,12'h824,12'h830:
                    csr_config_allowed = rms_write_allowed;

                12'h840:
                    csr_config_allowed = write_strobe == 4'hf && write_data <= 5;
                12'h884,12'h888,12'h88c,12'h890:
                    csr_config_allowed = write_strobe == 4'hf;

                default:
                    csr_config_allowed = 1'b0;
            endcase
        end
    end

    assign csr_wr_ok =
        (csr_wr_commit && !ctrl_leased && csr_config_allowed && !write_internal) ||
        (write_internal && csr_config_allowed);
    assign csr_wr_allowed=ctrl_host_allowed || (!ctrl_leased && !write_internal && csr_config_allowed);

    logic host_conflict_completion;
    always_comb begin
        host_conflict_completion=0;
        if(csr_wstrb_hold==4'hf && csr_aw_hold[1:0]==0) begin
            case(csr_aw_hold)
                12'h908: host_conflict_completion=csr_wdata_hold==1 || csr_wdata_hold==4;
                12'h910,12'h918,12'h91c,12'h930,12'h93c,12'h940,
                12'h944,12'h948,12'h94c,12'h950,12'h95c:
                    host_conflict_completion=1;
                12'h000,12'h008,12'h00c,12'h010,12'h014,12'h018,12'h01c,
                12'h02c,12'h030,12'h604,12'h608,12'h60c,12'h610,12'h614,
                12'h618,12'h644,12'h648,12'h684,12'h688,12'h800,12'h804,
                12'h808,12'h818,12'h830,12'h884,12'h888,12'h88c,12'h890:
                    host_conflict_completion=ctrl_leased;
                12'h81c: host_conflict_completion=ctrl_leased && csr_wdata_hold[30:23]!=8'hff;
                12'h824: host_conflict_completion=ctrl_leased && csr_wdata_hold<13;
                12'h840: host_conflict_completion=ctrl_leased && csr_wdata_hold<=5;
                default: host_conflict_completion=0;
            endcase
        end
    end

    wire ctrl_write_accepted =
        !busy &&
        (write_internal || (csr_wr_commit && !ctrl_leased)) &&
        (write_address == 12'h000);

    assign cmd_start =
        ctrl_write_accepted &&
        write_strobe[0] &&
        write_data[0];

    // START takes priority over CLEAR.
    assign cmd_clear =
        ctrl_write_accepted &&
        write_strobe[0] &&
        write_data[2] &&
        !write_data[0];

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            csr_aw_have    <= 1'b0;
            csr_w_have     <= 1'b0;
            csr_aw_hold    <= '0;
            csr_wdata_hold <= '0;
            csr_wstrb_hold <= '0;

            csr_bvalid <= 1'b0;
            csr_bresp  <= RESP_OKAY;

            w_addr_reg <= '0;
            x_addr_reg <= '0;
            y_addr_reg <= '0;
            rows_reg   <= '0;
            cols_reg   <= '0;
            rope_enable_reg <= 0;
            rope_pos_reg <= 0;
            rope_index_reg <= 0;
            rope_count_reg <= 0;
            kvc_enable_reg <= 0;
            kvc_layer_reg <= 0;
            att_enable_reg <= 0;
            att_epoch_reg <= 0;
            wo_enable_reg <= 0;
            smp_active_bank<=0;
            smp_valid_result<=0; smp_failures<=0;
        end else begin
            if (cmd_start || cmd_clear) smp_valid_result<=0;
            if ((state==ST_WO && smp_enable_q && smp_done) || ctrl_sample_commit) begin
                smp_valid_result<=smp_error==0;
                if(smp_error==0) smp_active_bank<=!smp_active_bank;
                else smp_failures<=smp_failures+1'b1;
            end
            if (csr_bvalid && csr_bready)
                csr_bvalid <= 1'b0;

            if (csr_awvalid && csr_awready) begin
                csr_aw_hold <= csr_awaddr;
                csr_aw_have <= 1'b1;
            end

            if (csr_wvalid && csr_wready) begin
                csr_wdata_hold <= csr_wdata;
                csr_wstrb_hold <= csr_wstrb;
                csr_w_have     <= 1'b1;
            end

            if (csr_wr_commit) begin
                csr_aw_have <= 1'b0;
                csr_w_have  <= 1'b0;

                csr_bvalid <= 1'b1;
                csr_bresp  <= (csr_wr_allowed || host_conflict_completion) ?
                              RESP_OKAY : RESP_SLVERR;


            end
                if (csr_wr_ok) begin
                    case (write_address)
                        12'h840: wo_enable_reg <= write_data[2:0];
                        12'h884,12'h888,12'h88c,12'h890: smp_valid_result<=0;
                        12'h684: att_enable_reg <= merge32(att_enable_reg, write_data, write_strobe);
                        12'h688: att_epoch_reg <= merge32(att_epoch_reg, write_data, write_strobe);
                        12'h644: kvc_enable_reg <= merge32(kvc_enable_reg, write_data, write_strobe);
                        12'h648: kvc_layer_reg <= merge32(kvc_layer_reg, write_data, write_strobe);
                        12'h604: rope_enable_reg <= merge32(rope_enable_reg, write_data, write_strobe);
                        12'h608: rope_pos_reg <= merge32(rope_pos_reg, write_data, write_strobe);
                        12'h60C: rope_index_reg <= merge32(rope_index_reg, write_data, write_strobe);
                        12'h610, 12'h614: rope_count_reg <= 0;
                        12'h618: rope_count_reg <= merge32(rope_count_reg, write_data, write_strobe);
                        12'h008:
                            w_addr_reg[31:0] <= merge32(
                                w_addr_reg[31:0],
                                write_data,
                                write_strobe
                            );

                        12'h00C:
                            w_addr_reg[63:32] <= merge32(
                                w_addr_reg[63:32],
                                write_data,
                                write_strobe
                            );

                        12'h010:
                            x_addr_reg[31:0] <= merge32(
                                x_addr_reg[31:0],
                                write_data,
                                write_strobe
                            );

                        12'h014:
                            x_addr_reg[63:32] <= merge32(
                                x_addr_reg[63:32],
                                write_data,
                                write_strobe
                            );

                        12'h018:
                            y_addr_reg[31:0] <= merge32(
                                y_addr_reg[31:0],
                                write_data,
                                write_strobe
                            );

                        12'h01C:
                            y_addr_reg[63:32] <= merge32(
                                y_addr_reg[63:32],
                                write_data,
                                write_strobe
                            );

                        12'h02C:
                            rows_reg <= merge32(
                                rows_reg,
                                write_data,
                                write_strobe
                            );

                        12'h030:
                            cols_reg <= merge32(
                                cols_reg,
                                write_data,
                                write_strobe
                            );

                        default: begin
                            // CTRL is consumed by the engine.
                        end
                    endcase
                end
        end
    end

    // ============================================================
    // AXI4-Lite read channel
    // Capture at AR handshake; hold until R handshake.
    // ============================================================

    // Map the live AR address directly: RAM samples it at the AR handshake edge.
    // A pending response excludes all new ARs, including direct-register reads.
    always_comb begin
        smp_ram_selected=1;
        smp_ram_result=0;
        smp_ram_token=0;
        smp_ram_address=0;
        case(csr_araddr)
            12'h884: smp_ram_address=0;
            12'h888: smp_ram_address=1;
            12'h88c: smp_ram_address={1'b1,smp_active_bank,3'd6};
            12'h890: smp_ram_address={1'b1,smp_active_bank,3'd7};
            12'h894: begin smp_ram_address={1'b1,smp_active_bank,3'd0};smp_ram_result=1;smp_ram_token=1;end
            12'h89c: begin smp_ram_address={1'b1,smp_active_bank,3'd1};smp_ram_result=1;end
            12'h8a0: begin smp_ram_address={1'b1,smp_active_bank,3'd2};smp_ram_result=1;end
            12'h8a4: begin smp_ram_address={1'b1,smp_active_bank,3'd3};smp_ram_result=1;end
            12'h8a8: begin smp_ram_address={1'b1,smp_active_bank,3'd4};smp_ram_result=1;end
            12'h8ac: begin smp_ram_address={1'b1,smp_active_bank,3'd5};smp_ram_result=1;end
            default: smp_ram_selected=0;
        endcase
    end
    assign csr_arready = !reset && !csr_rvalid && !smp_read_pending &&
        !ctrl_info && (!smp_ram_selected || (smp_state_ready && !smp_cfg_read && !smp_host_write &&
          !ctrl_result_read && (!ctrl_active || (ctrl_ext_valid && ctrl_ext_opcode==34))));

    always_comb begin
        csr_read_data = 32'b0;
        csr_read_resp = RESP_OKAY;

        case (read_address)
            12'h600: csr_read_data = 32'h524F5031;
            12'h640: csr_read_data = 32'h4B564331;
            12'h680: csr_read_data = 32'h41545431;
            12'h684: csr_read_data = att_enable_reg;
            12'h688: csr_read_data = att_epoch_reg;
            12'h644: csr_read_data = kvc_enable_reg;
            12'h648: csr_read_data = kvc_layer_reg;
            12'h604: csr_read_data = rope_enable_reg;
            12'h608: csr_read_data = rope_pos_reg;
            12'h60C: csr_read_data = rope_index_reg;
            12'h618: csr_read_data = rope_count_reg;
            12'h610: begin
                if (rope_index_reg < 6144) csr_read_data = rope_cos_read;
                else csr_read_resp = RESP_SLVERR;
            end
            12'h614: begin
                if (rope_index_reg < 6144) csr_read_data = rope_sin_read;
                else csr_read_resp = RESP_SLVERR;
            end
            12'h000: csr_read_data = 32'b0;
            12'h840: csr_read_data = {29'b0,wo_enable_reg};
            12'h844: csr_read_data = 32'h574f3105;
            12'h880: csr_read_data = 32'h534d5001;
            12'h884,12'h888,12'h88c,12'h890,12'h894,
            12'h89c,12'h8a0,12'h8a4,12'h8a8,12'h8ac: csr_read_data = 0; // synchronous RAM response
            12'h898: csr_read_data = smp_error;
            12'h8b0: csr_read_data = smp_pc;
            12'h8b4: csr_read_data = {31'b0,smp_valid_result};
            12'h8b8: csr_read_data = smp_failures;
            12'h8bc: csr_read_data = {29'b0,smp_profile_overflow,smp_profile_complete,smp_profile_event};
            12'h8c0: csr_read_data = smp_profile_cycles;
            12'hb00: csr_read_data = exp_profile[0];
            12'hb04: csr_read_data = exp_profile[1];
            12'hb08: csr_read_data = exp_profile[2];
            12'hb0c: csr_read_data = exp_profile[3];
            12'hb10: csr_read_data = exp_profile[4];
            12'hb14: csr_read_data = exp_profile[5];
            12'hb18: csr_read_data = exp_profile[6];
            12'hb1c: csr_read_data = exp_profile[7];
            12'hb20: csr_read_data = exp_profile[8];
            12'hb24: csr_read_data = exp_profile[9];
            12'hb28: csr_read_data = exp_profile[10];
            12'hb2c: csr_read_data = exp_profile[11];
            12'h848: csr_read_data = prof_event_count[7] + prof_event_count[8];
            12'h84c: csr_read_data = {23'b0,ctrl_swg_exp_count};
            12'h850: csr_read_data = kvc_layer_q<6 ? {23'b0,att_next[kvc_layer_q]} : 32'hffffffff;
            12'h854: csr_read_data = replay_requests;
            12'h858: csr_read_data = replay_rows;
            12'h004: csr_read_data = status_word | ((!ctrl_info && ctrl_leased) ? 32'd1 : 32'd0);

            12'h008: csr_read_data = w_addr_reg[31:0];
            12'h00C: csr_read_data = w_addr_reg[63:32];
            12'h010: csr_read_data = x_addr_reg[31:0];
            12'h014: csr_read_data = x_addr_reg[63:32];
            12'h018: csr_read_data = y_addr_reg[31:0];
            12'h01C: csr_read_data = y_addr_reg[63:32];

            12'h020: csr_read_data = cycle_count;
            12'h024: csr_read_data = VERSION;
            12'h028: csr_read_data = debug_word;

            12'h02C: csr_read_data = rows_reg;
            12'h030: csr_read_data = cols_reg;

            12'h034: csr_read_data = MAX_ROWS;
            12'h038: csr_read_data = MAX_COLS;

            12'h03C: csr_read_data = row_index;
            12'h040: csr_read_data = current_col;

            // Additive read-only identification registers.
            // SCHED_INFO[31:16] = scheduling revision, currently 5.
            // SCHED_INFO[0]     = continuous FP32 stream enabled.
            // SCHED_INFO[15:1]  = reserved, zero.
            12'h044: csr_read_data = SCHED_INFO;
            12'h048: csr_read_data = FP32_SETTLE_CYCLES;

            // One immutable 128-bit build token, low word first.
            12'h04C: csr_read_data = BUILD_ID[31:0];
            12'h050: csr_read_data = BUILD_ID[63:32];
            12'h054: csr_read_data = BUILD_ID[95:64];
            12'h058: csr_read_data = BUILD_ID[127:96];

            12'h080: csr_read_data = PROFILE_INFO;

            12'h084: csr_read_data = {
                31'b0,
                (cycle_count == 32'hFFFF_FFFF)
            };

            // FPC1: board characterization of raw floating-point IPs.
            12'h088: csr_read_data = 32'h4650_4331;
            12'h08C: csr_read_data = fpcal_status;
            12'h090: csr_read_data = fpcal_mul_capture;
            12'h094: csr_read_data = fpcal_add_capture;
            12'h098: csr_read_data = {16'b0, fpcal_mul_mask};
            12'h09C: csr_read_data = {16'b0, fpcal_add_mask};
            12'h0A0: csr_read_data = fpcal_samples;

            // External B delay used by the calibration adder.
            12'h0A4: csr_read_data = 32'd2;

            // Additive WPF1 capability and activity registers.
            12'h0A8: csr_read_data = WPF_INFO;
            12'h0AC: csr_read_data = WBUF_BANK_BEATS * 4;
            12'h0B0: csr_read_data = {31'b0, w_overlap_q};

            12'h0B4: csr_read_data = prof_wpf_count[0];
            12'h0B8: csr_read_data = prof_wpf_count[1];
            12'h0BC: csr_read_data = prof_wpf_count[2];
            12'h0C0: csr_read_data = prof_wpf_count[3];
            12'h0C4: csr_read_data = prof_wpf_count[4];
            12'h0C8: csr_read_data = prof_wpf_count[5];
            12'h0CC: csr_read_data = w_wait_count[0];
            12'h0D0: csr_read_data = w_wait_count[1];
            12'h0D4: csr_read_data = w_wait_count[2];
            12'h0D8: csr_read_data = w_wait_count[3];
            12'h0DC: csr_read_data = w_wait_count[4];

            default: begin
                if (read_address>=12'h900 && read_address<=12'h95c && read_address[1:0]==0)
                    csr_read_data=ctrl_read_data;
                else if ((read_address >= 12'h200) &&
                    (read_address <= 12'h5FC) &&
                    (read_address[1:0] == 2'b00)) begin

                    csr_read_data = fpcal_add_trace;

                end else if ((read_address >= 12'h100) &&
                    (read_address <= 12'h13C) &&
                    (read_address[1:0] == 2'b00)) begin

                    csr_read_data = ctrl_info ? profile_csr_data : 0;

                end else if ((read_address >= 12'h140) &&
                             (read_address <= 12'h160) &&
                             (read_address[1:0] == 2'b00)) begin

                    csr_read_data =
                        prof_event_count[
                            (read_address - 12'h140) >> 2
                        ];

                // ATT1 performance counters (LIA-37)
                // 0x700: ATT1 cycle count
                // 0x704-0x76C: ATT1 state cycles [0:26] (27 states)
                // 0x770-0x78C: ATT1 event counts [0:7] (8 events)
                end else if (read_address == 12'h700) begin
                    csr_read_data = att1_cycle_count;

                end else if ((read_address >= 12'h704) &&
                             (read_address <= 12'h76C) &&
                             (read_address[1:0] == 2'b00)) begin

                    csr_read_data = ctrl_info ? att1_profile_data : 32'b0;

                end else if ((read_address >= 12'h770) &&
                             (read_address <= 12'h78C) &&
                             (read_address[1:0] == 2'b00)) begin

                    csr_read_data =
                        att1_event_counts[(read_address - 12'h770) >> 2];

                end else if (rms_read_decoded) begin
                    csr_read_data = rms_read_data;
                    if (read_address==12'h834 && ctrl_active) begin
                        csr_read_data=0;
                        csr_read_resp=RESP_SLVERR;
                    end
                end else begin
                    csr_read_data = 32'b0;
                    csr_read_resp = RESP_SLVERR;
                end
            end
        endcase
    end

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            csr_rvalid <= 1'b0;
            csr_rdata  <= '0;
            csr_rresp  <= RESP_OKAY;
            smp_read_pending<=0;
            smp_read_invalid<=0;
            smp_read_token<=0;
            profile_read_pending<=0;
            att_profile_read_pending<=0;
            smp_profile_read_pending<=0;
        end else begin
            if (csr_rvalid && csr_rready)
                csr_rvalid <= 1'b0;

            if(smp_read_pending) begin
                smp_read_pending<=0;
                csr_rvalid<=1;
                csr_rresp<=RESP_OKAY;
                csr_rdata<=profile_read_pending ? profile_csr_data :
                    att_profile_read_pending ? att1_profile_data :
                    smp_profile_read_pending ? smp_profile_data :
                    smp_read_invalid ? (smp_read_token ? 32'hffffffff : 32'b0) : smp_state_read_data;
            end
            if (csr_arvalid && csr_arready && (smp_ram_selected || profile_ram_selected || att_profile_ram_selected || smp_profile_selected)) begin
                smp_read_pending<=1;
                profile_read_pending<=profile_ram_selected;
                att_profile_read_pending<=att_profile_ram_selected;
                smp_profile_read_pending<=smp_profile_selected;
                smp_read_invalid<=smp_ram_result && !smp_valid_result;
                smp_read_token<=smp_ram_token;
            end else if (csr_arvalid && csr_arready) begin
                csr_rvalid <= 1'b1;
                csr_rdata  <= csr_read_data;
                csr_rresp  <= csr_read_resp;
            end
        end
    end

    // ============================================================
    // Matrix byte count
    //
    // Limit integer multiplier width to the supported dimensions.
    // Out-of-range 32-bit dimensions are rejected in ST_VALIDATE.
    // No DDR requests are issued before validation completes.
    // ============================================================

    assign cfg_element_count =
        {{COL_COUNT_W{1'b0}}, rows_reg[ROW_COUNT_W-1:0]} *
        {{ROW_COUNT_W{1'b0}}, cols_reg[COL_COUNT_W-1:0]};

    assign cfg_w_bytes =
        {{(64-ELEMENT_COUNT_W){1'b0}}, cfg_element_count} << 2;

    // ============================================================
    // Address and shape validation
    // ============================================================

    assign w_last_addr =
        {1'b0, w_base_q} + w_last_offset_q;

    assign x_last_addr =
        {1'b0, x_base_q} + x_last_offset_q;

    assign y_last_addr =
        {1'b0, y_base_q} + y_last_offset_q;

    // Output must not overwrite input data.
    // W and x may overlap because both are read-only.
    assign y_overlaps_w =
        ({1'b0, y_base_q} <= w_last_addr) &&
        ({1'b0, w_base_q} <= y_last_addr);

    assign y_overlaps_x =
        ({1'b0, y_base_q} <= x_last_addr) &&
        ({1'b0, x_base_q} <= y_last_addr);

    always_comb begin
        cfg_invalid =
            (rows_q == 32'b0) ||
            (cols_q == 32'b0) ||
            (rows_q > MAX_ROWS) ||
            (cols_q > MAX_COLS) ||
            (rows_q[1:0] != 2'b0) ||
            (cols_q[1:0] != 2'b0) ||

            (w_base_q[3:0] != 4'b0) ||
            (x_base_q[3:0] != 4'b0) ||
            (y_base_q[3:0] != 4'b0) ||

            w_last_addr[64] ||
            x_last_addr[64] ||
            y_last_addr[64] ||

            y_overlaps_w ||
            y_overlaps_x;

        if (AXI_ADDR_WIDTH == 32) begin
            cfg_invalid =
                cfg_invalid ||
                (w_base_q[63:32] != 32'b0) ||
                (x_base_q[63:32] != 32'b0) ||
                (y_base_q[63:32] != 32'b0) ||
                (w_last_addr[64:32] != 33'b0) ||
                (x_last_addr[64:32] != 33'b0) ||
                (y_last_addr[64:32] != 33'b0);
        end
    end

    // ============================================================
    // AXI manager outputs
    // ID=0. W uses bounded bursts; x/y use single beats.
    // ============================================================

    assign axi_awid    = '0;
    assign axi_awaddr  = smp_owner ? smp_awaddr : state==ST_ATT ? att_awaddr : y_write_addr_q;
    assign axi_awlen   = smp_owner ? smp_awlen : state==ST_ATT ? 8'd0 : (tile_y_group_count == 0) ? 8'd0 :
                         {5'b0, tile_y_group_count} - 8'd1;
    assign axi_awsize  = 3'd4;
    assign axi_awburst = 2'b01;
    assign axi_awlock  = 1'b0;
    assign axi_awcache = 4'b0010;
    assign axi_awprot  = AXI_PROT_VALUE[2:0];
    assign axi_awqos   = 4'b0000;

    assign axi_awvalid =
        !reset && (smp_owner ? smp_awvalid : (state == ST_ATT) ? att_awvalid : (state == ST_Y_SEND) && aw_pending);

    assign axi_wdata  = smp_owner ? smp_wdata : state==ST_ATT ? att_wdata : (wo_enable_q || (rope_enable_q && tile_base_row < 576)) ?
                       rope_result[(y_burst_index * 128) +: 128] :
                       pipe_result_bus[(y_burst_index * 128) +: 128];
    assign axi_wstrb  = smp_owner ? smp_wstrb : state==ST_ATT ? att_wstrb : '1;
    assign axi_wlast  = smp_owner ? smp_wlast : state==ST_ATT || (y_burst_index == tile_y_group_count - 1'b1);

    assign axi_wvalid =
        !reset && (smp_owner ? smp_wvalid : (state==ST_ATT) ? att_wvalid : (state == ST_Y_SEND) && w_pending);

    assign axi_bready =
        !reset && (smp_owner ? smp_bready : (state==ST_ATT) ? att_bready : (state == ST_Y_RESP));

    assign axi_arid = '0;

    assign axi_araddr =
        smp_owner ? smp_araddr : state==ST_ATT ? att_araddr :
        ((state == ST_X_AR) || (state == ST_X_R)) ?
        x_read_addr_q :
        (w_next_req_valid_q ? w_next_req_addr_q : w_read_addr_q);

    // Each W request ends at the row boundary, 4 KiB boundary,
    // or the configured 128-beat limit, whichever comes first.
    assign w_page_beats =
        (32'd4096 - {20'b0, w_read_addr_q[11:0]}) >> 4;

    always_comb begin
        // The overlap counter already describes the next unissued request.
        // Reuse it here instead of rebuilding the remaining size from rows:
        // that multiply/subtract path would feed ARLEN and then the counter
        // decrement in the same cycle. Count initialization stays at fill start.
        w_burst_beats = w_pending_beats_q;

        if (w_burst_beats > W_MAX_BURST_BEATS)
            w_burst_beats = W_MAX_BURST_BEATS;

        if (w_burst_beats > w_page_beats)
            w_burst_beats = w_page_beats;
    end

    assign axi_arlen =
        smp_owner ? smp_arlen : state==ST_ATT ? att_arlen :
        (wfill_state == WF_AR) ?
        (w_request_beats_q - 8'd1) : 8'd0;
    assign axi_arsize  = 3'd4;
    assign axi_arburst = 2'b01;
    assign axi_arlock  = 1'b0;
    assign axi_arcache = 4'b0010;
    assign axi_arprot  = AXI_PROT_VALUE[2:0];
    assign axi_arqos   = 4'b0000;

    assign axi_arvalid =
        !reset &&
        (smp_owner ? smp_arvalid : (state==ST_ATT) ? att_arvalid : ((state == ST_X_AR) || (wfill_state == WF_AR)));

    assign axi_rready =
        !reset &&
        (smp_owner ? smp_rready : (state==ST_ATT) ? att_rready : ((state == ST_X_R) || (wfill_state == WF_R)));

    assign aw_fire = axi_awvalid && axi_awready;
    assign w_fire  = axi_wvalid  && axi_wready;
    assign b_fire  = axi_bvalid  && axi_bready;
    assign ar_fire = axi_arvalid && axi_arready;
    assign r_fire  = axi_rvalid  && axi_rready;

    assign r_bad_now =
        (axi_rresp != RESP_OKAY) ||
        (axi_rid != '0) ||
        !axi_rlast;

    assign w_expected_last =
        (w_received_q == w_burst_len_q - 8'd1);

    // The receiver must use the length actually accepted on the AXI bus,
    // including a request supplied by the registered successor slot.
    assign w_accepted_burst_beats = w_request_beats_q;

    assign w_bad_now =
        (axi_rresp != RESP_OKAY) ||
        (axi_rid != '0) ||
        (axi_rlast != w_expected_last);

    assign b_bad_now =
        (axi_bresp != RESP_OKAY) ||
        (axi_bid != '0);

    // ============================================================
    // Hardware profiling
    //
    // Main-state cycles remain mutually exclusive.
    // W/pipe activity counters are independent and may overlap.
    // All counters stop when the main cycle counter saturates.
    // ============================================================

    assign prof_event_fire[0] = ar_fire && (state == ST_X_AR);
    assign prof_event_fire[1] = r_fire  && (state == ST_X_R);
    assign prof_event_fire[2] = ar_fire && (wfill_state == WF_AR);
    assign prof_event_fire[3] = r_fire  && (wfill_state == WF_R);

    assign prof_event_fire[4] = aw_fire;
    assign prof_event_fire[5] = w_fire;
    assign prof_event_fire[6] = b_fire;

    assign prof_event_fire[7] = !reset && (pipe_mul_fire || (wo_fire && wo_opcode==3'd7 && wo_state!=SWG_INV));
    assign prof_event_fire[8] = !reset && (pipe_add_input_valid || (wo_fire && wo_opcode==3'd6));

    // [0] All W-loader active cycles, including the initial fill.
    // [1] Arithmetic pipeline active cycles.
    // [2] Intersection of [0] and [1].
    // [3] Main-state cycles waiting for prefetch after arithmetic.
    // [4] Next-tile prefetch launches.
    // [5] Successful compute-bank changes.
    assign prof_wpf_fire[0] = wfill_busy;
    assign prof_wpf_fire[1] = pipe_busy || wo_owner;
    assign prof_wpf_fire[2] = wfill_busy && (pipe_busy || wo_owner);
    assign prof_wpf_fire[3] = (state == ST_W_JOIN);

    assign prof_wpf_fire[4] =
        wfill_start && (state == ST_PIPE_START);

    assign prof_wpf_fire[5] =
        (state == ST_Y_RESP) &&
        b_fire &&
        !b_bad_now &&
        (y_burst_index == tile_y_group_count - 1'b1) &&
        tile_has_next &&
        w_overlap_q &&
        w_bank_ready_q[~compute_bank_q];

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            for (int i = 0; i < 9; i++)
                prof_event_count[i] <= 32'b0;

            for (int i = 0; i < 6; i++)
                prof_wpf_count[i] <= 32'b0;

        end else if (cmd_start || cmd_clear) begin
            for (int i = 0; i < 9; i++)
                prof_event_count[i] <= 32'b0;

            for (int i = 0; i < 6; i++)
                prof_wpf_count[i] <= 32'b0;

        end else if (busy && cycle_count != 32'hFFFF_FFFF) begin
            for (int i = 0; i < 9; i++) begin
                if (prof_event_fire[i])
                    prof_event_count[i] <=
                        prof_event_count[i] + ((i >= 7 && !wo_owner) ? 32'd4 : 32'd1);
            end

            for (int i = 0; i < 6; i++) begin
                if (prof_wpf_fire[i])
                    prof_wpf_count[i] <=
                        prof_wpf_count[i] + 32'd1;
            end
        end
    end

    // ============================================================
    // STREAM_RAM_FEED_R3
    //
    // Background W writes and compute reads use disjoint regions.
    // During computation each valid slot requests one synchronous
    // read from each RAM. Data and tags reach the multiplier on
    // the following edge.
    //
    // RAM contents and RAM output registers are not reset.
    // ============================================================

    assign x_ram_we =
        !reset &&
        (state == ST_X_R) &&
        r_fire &&
        axi_rlast &&
        !read_bad_seen &&
        !r_bad_now;

    assign w_ram_we =
        !reset &&
        (wfill_state == WF_R) &&
        r_fire &&
        !wfill_bad_seen_q &&
        !w_bad_now;

    assign ram_feed_request =
        !reset &&
        (state == ST_PIPE_FEED) &&
        pipe_in_ready &&
        (feed_row_slot < (tile_rows_q >> 2));

    assign x_ram_re = ram_feed_request || wo_read || (state==ST_RMS && rms_x_read) || state==ST_IDLE;
    assign w_ram_re = ram_feed_request || wo_read;

    assign w_mem_write_index =
        (tile_fill_row >> 2) * WBUF_ROW_BEATS +
        (wfill_bank_q ? WBUF_BANK_BEATS : 0) +
        w_fill_index;

    assign w_mem_read_index =
        (wo_replay ? {27'b0,wo_row} >> 2 : feed_row_slot) * WBUF_ROW_BEATS +
        (compute_bank_q ? WBUF_BANK_BEATS : 0) +
        w_beat_index;

    assign w_lane_write_index = w_mem_write_index[WBUF_LANE_AW-1:0];
    assign w_lane_read_index = w_mem_read_index[WBUF_LANE_AW-1:0];

    always_ff @(posedge clk) begin
        if (x_ram_we)
            x_mem[x_load_index[XBUF_AW-1:0]] <= axi_rdata;
        else if (res_store)
            x_mem[XBUF_AW'(w_beat_index)] <= rope_result[127:0];
        else if (!reset && state==ST_RMS && rms_x_write)
            x_mem[XBUF_AW'(rms_x_address)] <= rms_x_write_data;

        if (x_ram_re)
            x_ram_rdata <= x_mem[state==ST_RMS ? XBUF_AW'(rms_x_address) :
                state==ST_IDLE ? XBUF_AW'((ctrl_active ? ctrl_x_index : rms_debug_index)>>2) :
                XBUF_AW'((vector_owner && wo_owner && wo_state==RES_READ_BRANCH ?
                          (swg_enable_q ? 32'd64 : 32'd72) : segment_base_q) + w_beat_index)];

    end

    for (genvar bank = 0; bank < 4; bank++) begin : g_wbank
        (* ramstyle = "M20K" *)
        logic [127:0] mem [0:WBUF_LANE_DEPTH-1];
        always_ff @(posedge clk) begin
            if (w_ram_we && (tile_fill_row[1:0] == bank[1:0]))
                mem[w_lane_write_index] <= axi_rdata;
            if (w_ram_re)
                w_ram_data[bank] <= mem[w_lane_read_index];
        end
    end

    // Advance validity every clock, including tail bubbles.
    // The multiplier consumes these tags together with RAM outputs
    // on the edge following the corresponding read request.
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            ram_feed_valid_q <= 1'b0;
            ram_feed_row_q   <= '0;
            ram_feed_col_q   <= '0;
            ram_feed_last_q  <= 1'b0;
        end else begin
            ram_feed_valid_q <= ram_feed_request;

            if (ram_feed_request) begin
                ram_feed_row_q <= feed_row_slot;
                ram_feed_col_q <=
                    ((segment_base_q + w_beat_index) << 2) | {30'b0, feed_lane};
                ram_feed_last_q <=
                    (w_beat_index == segment_beats - 32'd1) &&
                    (feed_lane == 2'd3);
            end
        end
    end

    // ============================================================
    // Independent W tile loader
    //
    // Starts:
    // - after the final successful x response;
    // - at PIPE_START for the next tile when overlap is enabled;
    // - after the final y response for a serial fallback tile.
    //
    // A complete prefetch is joined before any y write starts.
    // Therefore x reads, W reads and y writes remain mutually
    // exclusive AXI transaction classes.
    // ============================================================

    assign wfill_busy = (wfill_state != WF_IDLE);

    // Disjoint W-loader wait categories; successful beats are counted in W_R.
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            w_first_seen <= 1'b0;
            for (int i = 0; i < 5; i++) w_wait_count[i] <= '0;
        end else if (cmd_start || cmd_clear) begin
            w_first_seen <= 1'b0;
            for (int i = 0; i < 5; i++) w_wait_count[i] <= '0;
        end else begin
            if (wfill_state == WF_COUNT || wfill_state == WF_COUNT_SUM ||
                wfill_state == WF_AR_SIZE || wfill_state == WF_AR_PREP)
                w_wait_count[4] <= w_wait_count[4] + 1'b1;
            if (wfill_state == WF_AR) begin
                w_first_seen <= 1'b0;
                if (axi_arready) w_wait_count[3] <= w_wait_count[3] + 1'b1;
                else w_wait_count[0] <= w_wait_count[0] + 1'b1;
            end
            if (wfill_state == WF_R) begin
                if (r_fire) w_first_seen <= 1'b1;
                else if (!w_first_seen) w_wait_count[1] <= w_wait_count[1] + 1'b1;
                else w_wait_count[2] <= w_wait_count[2] + 1'b1;
            end
        end
    end
    assign segment_beats = ((beats_per_row_q - segment_base_q) > WBUF_BANK_BEATS) ?
        WBUF_BANK_BEATS : (beats_per_row_q - segment_base_q);
    assign segment_has_next = ((beats_per_row_q - segment_base_q) > WBUF_BANK_BEATS) &&
        (segment_base_q + WBUF_BANK_BEATS < beats_per_row_q);

    assign next_tile_base = tile_base_row + tile_rows_q;
    assign tile_has_next = (next_tile_base < rows_q);

    // Tile/column state settles before any non-overlap W-loader start.
    // Register both products so the final-B next-tile decision does not
    // precede a multiplier in the address launch path. Keep the original
    // 64-bit address-expression context and 32-bit next_tile_base wrap.
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            w_tile_offset_q <= '0;
            w_next_tile_offset_q <= '0;
        end else begin
            w_tile_offset_q <= ({32'b0, tile_base_row} * {32'b0, cols_q}) << 2;
            w_next_tile_offset_q <= ({32'b0, next_tile_base} * {32'b0, cols_q}) << 2;
        end
    end

    assign next_tile_rows =
        wo_enable_q ? 32'd4 : ((rows_q - next_tile_base) > PIPE_ROWS) ?
        PIPE_ROWS : (rows_q - next_tile_base);

    always_comb begin
        wfill_start = 1'b0;
        wfill_bank_start = 1'b0;
        wfill_base_start = tile_base_row;
        wfill_rows_start = tile_rows_q;

        if (!reset) begin
            case (state)
                ST_X_R: begin
                    if (r_fire &&
                        !rms_enable_q && !vector_owner && !emb_enable_q &&
                        axi_rlast &&
                        !read_bad_seen &&
                        !r_bad_now &&
                        (x_load_index == beats_per_row_q - 32'd1)) begin
                        wfill_start = 1'b1;
                    end
                end

                ST_PIPE_START: begin
                    if (w_overlap_q && tile_has_next) begin
                        wfill_start = 1'b1;
                        wfill_bank_start = ~compute_bank_q;
                        wfill_base_start = next_tile_base;
                        wfill_rows_start = next_tile_rows;
                    end
                end

                ST_RMS: begin
                    if (rms_done && !rms_error && !rms_final_q) wfill_start = 1'b1;
                end

                ST_PIPE_WAIT, ST_W_JOIN: begin
                    if (((state == ST_W_JOIN) || pipe_done) &&
                        (wo_enable_q || !(|pipe_risk)) &&
                        !wfill_busy && !wfill_failed_q && segment_has_next)
                        wfill_start = 1'b1;
                end

                ST_Y_RESP: begin
                    if (!w_overlap_q &&
                        b_fire &&
                        !b_bad_now &&
                        (y_burst_index ==
                         tile_y_group_count - 1'b1) &&
                        tile_has_next) begin
                        wfill_start = 1'b1;
                        wfill_base_start = next_tile_base;
                        wfill_rows_start = next_tile_rows;
                    end
                end

                default: begin
                end
            endcase
        end
    end

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            wfill_state <= WF_IDLE;
            w_read_addr_q <= '0;

            w_fill_index <= '0;
            tile_fill_row <= '0;
            w_burst_len_q <= '0;
            w_received_q <= '0;
            w_overlap_unissued_q <= '0;
            w_count_low_q <= '0;
            w_count_high_q <= '0;
            w_pending_beats_q <= '0;
            w_request_beats_q <= '0;
            w_next_req_valid_q <= 1'b0;
            w_next_req_addr_q <= '0;
            w_next_req_len_q <= '0;

            wfill_bank_q <= 1'b0;
            wfill_base_row_q <= '0;
            wfill_rows_q <= '0;

            wfill_bad_seen_q <= 1'b0;
            wfill_failed_q <= 1'b0;
            w_bank_ready_q <= 2'b00;

        end else if (cmd_start || cmd_clear) begin
            wfill_state <= WF_IDLE;

            w_read_addr_q <= cmd_start ?
                w_addr_reg[AXI_ADDR_WIDTH-1:0] : '0;

            w_fill_index <= '0;
            tile_fill_row <= '0;
            w_burst_len_q <= '0;
            w_received_q <= '0;
            w_overlap_unissued_q <= '0;
            w_count_low_q <= '0;
            w_count_high_q <= '0;
            w_pending_beats_q <= '0;
            w_request_beats_q <= '0;
            w_next_req_valid_q <= 1'b0;
            w_next_req_addr_q <= '0;
            w_next_req_len_q <= '0;

            wfill_bank_q <= 1'b0;
            wfill_base_row_q <= '0;
            wfill_rows_q <= '0;

            wfill_bad_seen_q <= 1'b0;
            wfill_failed_q <= 1'b0;
            w_bank_ready_q <= 2'b00;

        end else begin
            // Starting computation consumes the ready indication.
            // The RAM data remains owned by this compute tile.
            if (pipe_start)
                w_bank_ready_q[compute_bank_q] <= 1'b0;

            case (wfill_state)
                WF_IDLE: begin
                    if (wfill_start) begin
                        if (!w_overlap_q) begin
                            if (state == ST_PIPE_WAIT || state == ST_W_JOIN)
                                w_read_addr_q <= w_base_q + w_tile_offset_q +
                                    ((segment_base_q + segment_beats) << 4);
                            else
                                w_read_addr_q <= w_base_q +
                                    (state == ST_Y_RESP ? w_next_tile_offset_q : w_tile_offset_q);
                        end
                        wfill_bank_q <= wfill_bank_start;
                        wfill_base_row_q <= wfill_base_start;
                        wfill_rows_q <= wfill_rows_start;

                        w_bank_ready_q[wfill_bank_start] <= 1'b0;

                        w_fill_index <= '0;
                        tile_fill_row <= '0;
                        w_burst_len_q <= '0;
                        w_received_q <= '0;
                        w_overlap_unissued_q <= '0;
                        w_next_req_valid_q <= 1'b0;
                        w_next_req_addr_q <= '0;
                        w_next_req_len_q <= '0;
                        wfill_bad_seen_q <= 1'b0;

                        wfill_state <= w_overlap_q ? WF_COUNT : WF_AR_SIZE;
                    end
                end

                WF_COUNT: begin
                    w_count_low_q <= WPF_TILE_COUNT_W'(
                        wfill_rows_q[WPF_ROW_SPLIT-1:0] *
                        beats_per_row_q[WPF_TILE_COUNT_W-1:0]);
                    w_count_high_q <= WPF_TILE_COUNT_W'(
                        (wfill_rows_q >> WPF_ROW_SPLIT) *
                        beats_per_row_q[WPF_TILE_COUNT_W-1:0]);
                    wfill_state <= WF_COUNT_SUM;
                end

                WF_COUNT_SUM: begin
                    w_overlap_unissued_q <= w_count_low_q +
                        (w_count_high_q << WPF_ROW_SPLIT);
                    wfill_state <= WF_AR_SIZE;
                end

                WF_AR_SIZE: begin
                    w_pending_beats_q <= w_overlap_q ? w_overlap_unissued_q :
                        WPF_TILE_COUNT_W'(segment_beats - w_fill_index);
                    wfill_state <= WF_AR_PREP;
                end

                WF_AR_PREP: begin
                    w_request_beats_q <= w_next_req_valid_q ?
                        w_next_req_len_q + 8'd1 : w_burst_beats[7:0];
                    wfill_state <= WF_AR;
                end

                WF_AR: begin
                    // Address and length remain stable until ARREADY.
                    if (ar_fire) begin
                        // Prove both bursts fit using unissued BEATS.
                        // Two remaining rows are insufficient: at cols=288
                        // they contain only 144 beats and can leave a
                        // four-beat tile tail behind a 128-beat request.
                        // Keep the successor path to a bounded counter,
                        // constant length and one address add.
                        if (w_overlap_q &&
                            (w_accepted_burst_beats == W_MAX_BURST_BEATS) &&
                            (w_overlap_unissued_q >= 2 * W_MAX_BURST_BEATS) &&
                            (w_read_addr_q[11:0] == 12'b0)) begin
                            w_next_req_valid_q <= 1'b1;
                            w_next_req_addr_q <=
                                w_read_addr_q + (W_MAX_BURST_BEATS << 4);
                            w_next_req_len_q <= 8'd127;
                        end else begin
                            w_next_req_valid_q <= 1'b0;
                        end
                        if (w_overlap_q)
                            w_overlap_unissued_q <=
                                w_overlap_unissued_q - w_accepted_burst_beats;
                        w_burst_len_q <= w_accepted_burst_beats;
                        w_received_q <= 8'd0;
                        wfill_bad_seen_q <= 1'b0;
                        wfill_state <= WF_R;
                    end
                end

                WF_R: begin
                    if (r_fire) begin
                        if (wfill_bad_seen_q || w_bad_now) begin
                            wfill_bad_seen_q <= 1'b1;
                            wfill_failed_q <= 1'b1;

                            // Drain the issued read through RLAST.
                            // A missing RLAST leaves BUSY asserted.
                            if (axi_rlast) begin
                                wfill_bad_seen_q <= 1'b0;
                                wfill_state <= WF_IDLE;
                            end

                        end else begin
                            if (!(
                                ((wfill_base_row_q + tile_fill_row) ==
                                 (rows_q - 32'd1)) &&
                                (w_fill_index ==
                                 segment_beats - 32'd1)
                            ))
                                w_read_addr_q <=
                                    w_read_addr_q + ADDR_STEP;

                            if (w_fill_index ==
                                segment_beats - 32'd1) begin

                            if ((tile_fill_row + 1) <
                                wfill_rows_q) begin
                                    tile_fill_row <=
                                        tile_fill_row + 1'b1;
                                    w_fill_index <= '0;
                                    if (!w_overlap_q)
                                        w_read_addr_q <= w_read_addr_q + ADDR_STEP +
                                            ((beats_per_row_q - segment_beats) << 4);
                                    if (axi_rlast)
                                        wfill_state <= WF_AR_SIZE;
                                    else
                                        w_received_q <= w_received_q + 8'd1;

                                end else begin
                                    w_bank_ready_q[wfill_bank_q]
                                        <= 1'b1;
                                    w_next_req_valid_q <= 1'b0;
                                    wfill_state <= WF_IDLE;
                                end

                            end else begin
                                w_fill_index <=
                                    w_fill_index + 32'd1;

                                if (axi_rlast) begin
                                    wfill_state <= WF_AR_SIZE;
                                end else begin
                                    w_received_q <=
                                        w_received_q + 8'd1;
                                end
                            end
                        end
                    end
                end

                default: begin
                    // Do not declare a potentially unfinished
                    // transaction complete after an illegal state.
                    wfill_failed_q <= 1'b1;
                    wfill_state <= WF_FAULT;
                end
            endcase
        end
    end

    // ============================================================
    // FP32 streaming arithmetic
    //
    // The top-level scheduler supplies one scalar W/x pair per
    // operation slot. The stream module carries valid, row and
    // final-column information through the calibrated pipelines.
    // ============================================================

    assign pipe_start =
        !reset &&
        (state == ST_PIPE_START);

    // Do not gate this with ST_PIPE_FEED: the final RAM response
    // reaches the multiplier after the engine enters ST_PIPE_WAIT.
    assign pipe_in_valid =
        !reset && ram_feed_valid_q;

    assign pipe_in_row = ram_feed_row_q;

    assign pipe_in_last =
        pipe_in_valid && ram_feed_last_q;

    always_comb begin
        pipe_in_w = 32'b0;
        pipe_in_x = 32'b0;

        if (pipe_in_valid) begin
            pipe_in_w =
                w_ram_data[0][ram_feed_col_q[1:0]*32 +: 32];
            pipe_in_x =
                x_ram_rdata[ram_feed_col_q[1:0]*32 +: 32];
        end
    end

    assign pipe_mul_fire =
        pipe_in_valid && pipe_in_ready;

    assign pipe_in_ready = &lane_ready;
    assign pipe_busy = |lane_busy;
    assign pipe_done = &lane_done;
    assign pipe_mul_input_valid = lane_mul[0];
    assign pipe_add_input_valid = lane_add[0];
    wire [PIPE_ROWS-1:0] pipe_risk;
    wire [LANE_ROWS-1:0] lane_risk [0:3];
    for (genvar lane = 0; lane < 4; lane++) begin : g_lane
        for (genvar row = 0; row < PIPE_ROWS/4; row++) begin : g_output
            assign pipe_result_bus[(row*4+lane)*32 +: 32] = lane_result[lane][row*32 +: 32];
            assign pipe_risk[row*4+lane] = lane_risk[lane][row];
        end
        gemv_fp32_stream_pipe #(
            .ROWS(LANE_ROWS), .MUL_CAPTURE_EDGES(4),
            .ADD_CAPTURE_EDGES(5), .ADD_B_DELAY(2)
        ) pipe_inst (
            .clk(clk), .reset(reset), .start(pipe_start),
            .resume_segment(segment_base_q != 0),
            .in_valid(pipe_in_valid), .in_ready(lane_ready[lane]),
            .in_row(pipe_in_row[LANE_ROW_INDEX_W-1:0]), .in_last(pipe_in_last),
            .in_w(pipe_in_valid ? w_ram_data[lane][ram_feed_col_q[1:0]*32 +: 32] : 32'b0),
            .in_x(pipe_in_x), .active_rows(LANE_ROW_COUNT_W'(tile_rows_q >> 2)),
            .busy(lane_busy[lane]), .done(lane_done[lane]),
            .mul_input_valid(lane_mul[lane]), .add_input_valid(lane_add[lane]),
            .result_bus(lane_result[lane]), .risk_rows(lane_risk[lane]),
            .repair_valid(replay_commit && wo_row[1:0]==lane),
            .repair_row(wo_row[4:2]), .repair_bits(rms_result_bits)
        );
    end

    // ============================================================
    // GEMV engine
    //
    // The engine computes one tile while the independent loader
    // optionally fills the next tile. Both activities are joined
    // before y writes. x remains resident for the complete GEMV.
    // ============================================================

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            state <= ST_IDLE;

            w_base_q <= '0;
            x_base_q <= '0;
            y_base_q <= '0;

            rows_q          <= '0;
            rope_enable_q <= 0;
            kvc_enable_q <= 0;
            att_enable_q <= 0;
            att_start <= 0;
            kvc_layer_q <= 0;
            rms_enable_q<=0; rms_final_q<=0; rms_start<=0; rms_bank_q<=0;
            rms_status<=0; rms_error_code<=0;
            rope_pos_q <= 0;
            rope_issue <= 0;
            rope_result <= 0;
            wo_enable_q <= 0;
            res_enable_q <= 0; swg_enable_q <= 0; emb_enable_q <= 0; smp_enable_q<=0; smp_start<=0; swg_temp <= 0;
            wo_state <= WO_READ;
            wo_row <= 0; wo_sum <= 0; wo_product <= 0;
            cols_q          <= '0;
            beats_per_row_q <= '0;
            segment_base_q <= '0;

            w_last_offset_q <= '1;
            x_last_offset_q <= '1;
            y_last_offset_q <= '1;

            x_read_addr_q <= '0;
            y_write_addr_q <= '0;

            x_load_index <= '0;
            w_beat_index <= '0;

            row_index    <= '0;
            current_col_q <= '0;

            tile_base_row <= '0;
            tile_rows_q   <= '0;
            compute_bank_q <= 1'b0;
            w_overlap_q <= 1'b0;

            feed_row_slot <= '0;
            feed_lane     <= '0;

            y_group_index     <= '0;
            tile_y_group_count <= '0;
            y_burst_index     <= '0;

            y_group_q <= '0;

            aw_pending    <= 1'b0;
            w_pending     <= 1'b0;
            read_bad_seen <= 1'b0;

            done         <= 1'b0;
            err_param    <= 1'b0;
            err_resp     <= 1'b0;
            err_protocol <= 1'b0;
            cycle_count  <= '0;

        end else begin
            if (busy && cycle_count != 32'hFFFF_FFFF)
                cycle_count <= cycle_count + 32'd1;

            if (pipe_mul_fire) begin
                row_index <= tile_base_row + (pipe_in_row << 2);
                current_col_q <= ram_feed_col_q;
            end

            // W errors can arrive during computation.
            // Latch them here without stopping the arithmetic feed.
            if ((wfill_state == WF_R) && r_fire) begin
                if (axi_rresp != RESP_OKAY)
                    err_resp <= 1'b1;

                if ((axi_rid != '0) ||
                    (axi_rlast != w_expected_last))
                    err_protocol <= 1'b1;
            end

            if (wfill_state == WF_FAULT)
                err_protocol <= 1'b1;

            att_start <= 0;
            rms_start <= 0;
            smp_start <= 0;
            case (state)

                ST_WO: begin
                    if(smp_enable_q) begin
                        if(smp_done) begin done<=1;err_protocol<=smp_error!=0;state<=ST_IDLE;end
                    end else case (wo_state)
                        // Synchronous X/W RAM outputs are stable throughout
                        // the following MUL request and response.
                        WO_READ: begin
                            if (wo_replay && !pipe_risk[wo_row]) begin
                                if ({27'b0,wo_row}+1'b1 >= tile_rows_q) state<=ST_PIPE_WAIT;
                                else wo_row<=wo_row+1'b1;
                            end else begin
                                if (w_beat_index==0 && feed_lane==0)
                                    wo_sum <= wo_replay ? pipe_result_bus[wo_row*32 +: 32] :
                                        segment_base_q==0 ? 32'b0 :
                                        rope_result[wo_row[1:0]*32 +: 32];
                                wo_state <= RES_READ_BRANCH;
                            end
                        end
                        RES_READ_BRANCH: begin
                            if(vector_owner) begin
                                wo_sum <= wo_x;
                                wo_state <= RES_CAPTURE_BRANCH;
                            end else begin
                                wo_product <= wo_weight;
                                swg_temp <= wo_x;
                                wo_state <= WO_MUL;
                            end
                        end
                        RES_CAPTURE_BRANCH: begin
                            wo_product <= wo_x;
                            wo_state <= swg_enable_q ? SWG_EXP : WO_ADD;
                        end
                        RES_STORE: begin
                            if (w_beat_index==(swg_enable_q ? 32'd63 : 32'd71)) begin
                                done<=1; state<=ST_IDLE;
                            end else begin
                                w_beat_index<=w_beat_index+1'b1;
                                feed_lane<=0; wo_state<=WO_READ;
                            end
                        end
                        SWG_EXP: begin
                            if (res_operand_bad) begin
                                done<=1; err_protocol<=1; state<=ST_IDLE;
                            end else if (swg_exp_ready) wo_state<=SWG_EXP_WAIT;
                        end
                        SWG_EXP_WAIT: if (swg_exp_result_valid) begin
                            if (swg_exp_error) begin
                                done<=1; err_protocol<=1; state<=ST_IDLE;
                            end else begin swg_temp<=swg_exp_result; wo_state<=SWG_DEN; end
                        end
                        // expf overflow for finite negative gates is +inf.
                        // IEEE RNE 1+inf=inf and 1/inf=+0 are exact cases.
                        SWG_DEN: if (swg_temp==32'h7f800000) wo_state<=SWG_INV;
                            else if (wo_fire) wo_state<=SWG_DEN_WAIT;
                        SWG_INV: if (swg_temp==32'h7f800000) begin
                                swg_temp<=0; wo_state<=SWG_SCALE;
                            end else if (wo_fire) wo_state<=SWG_INV_WAIT;
                        SWG_SCALE: if (wo_fire) wo_state<=SWG_SCALE_WAIT;
                        SWG_DEN_WAIT,SWG_INV_WAIT,SWG_SCALE_WAIT: if (shared_result_valid) begin
                            if (rms_result_error || rms_result_bits[30:23]==8'hff) begin
                                done<=1; err_protocol<=1; state<=ST_IDLE;
                            end else begin
                                swg_temp<=rms_result_bits;
                                wo_state<=wo_state==SWG_DEN_WAIT ? SWG_INV :
                                          wo_state==SWG_INV_WAIT ? SWG_SCALE : WO_MUL;
                            end
                        end
                        WO_MUL: begin
                            if (wo_operand_bad) begin
                                done<=1; err_protocol<=1; state<=ST_IDLE;
                            end else if (wo_fire) wo_state <= WO_MUL_WAIT;
                        end
                        WO_ADD: begin
                            if (res_enable_q && res_operand_bad) begin
                                done<=1; err_protocol<=1; state<=ST_IDLE;
                            end else if (wo_fire) wo_state <= WO_ADD_WAIT;
                        end
                        WO_MUL_WAIT, WO_ADD_WAIT: if (shared_result_valid) begin
                            if (rms_result_error || rms_result_bits[30:23]==8'hff) begin
                                // No outstanding AXI at this point. Partial
                                // Y tiles are invalid and never consumed.
                                done <= 1; err_protocol <= 1; state <= ST_IDLE;
                            end else if (vector_owner) begin
                                rope_result[feed_lane*32 +: 32] <= rms_result_bits;
                                row_index <= 0;
                                current_col_q <= (w_beat_index << 2) + {30'b0,feed_lane};
                                if (feed_lane==3) wo_state<=RES_STORE;
                                else begin
                                    feed_lane<=feed_lane+1'b1; wo_state<=WO_READ;
                                end
                            end else if (wo_state==WO_MUL_WAIT) begin
                                wo_product <= rms_result_bits;
                                wo_state <= WO_ADD;
                            end else begin
                                wo_sum <= rms_result_bits;
                                row_index <= wo_replay ? tile_base_row+tile_rows_q-4 : tile_base_row;
                                current_col_q <= ((segment_base_q + w_beat_index) << 2) + {30'b0,feed_lane};
                                if (w_beat_index==segment_beats-1'b1 && feed_lane==3) begin
                                    if (!wo_replay) rope_result[wo_row[1:0]*32 +: 32] <= rms_result_bits;
                                    wo_sum <= 0; feed_lane <= 0; w_beat_index <= 0;
                                    if (wo_replay ? ({27'b0,wo_row}+1'b1 >= tile_rows_q) : wo_row==3)
                                        state <= wo_replay ? ST_PIPE_WAIT : ST_W_JOIN;
                                    else wo_row <= wo_row + 1'b1;
                                end else if (feed_lane==3) begin
                                    feed_lane <= 0; w_beat_index <= w_beat_index + 1'b1;
                                end else feed_lane <= feed_lane + 1'b1;
                                wo_state <= WO_READ;
                            end
                        end
                        default: begin done<=1; err_protocol<=1; state<=ST_IDLE; end
                    endcase
                end

                ST_RMS: if (rms_done) begin
                    rms_status<=rms_error ? 32'd6 : 32'd2;
                    rms_error_code<=rms_error ? 32'd4 : 32'd0;
                    if (rms_error) begin done<=1; err_protocol<=1; state<=ST_IDLE; end
                    else if (rms_final_q) begin done<=1; state<=ST_IDLE; end
                    else state<=ST_W_WAIT;
                end

                ST_ATT: if(att_done) begin
                    done<=1;
                    if(att_error) err_protocol<=1;
                    state<=ST_IDLE;
                end

                // ------------------------------------------------
                // Accept one command while idle.
                // ------------------------------------------------

                ST_IDLE: begin
                    if (cmd_start) begin
                        wo_enable_q <= wo_enable_reg==1;
                        res_enable_q <= wo_enable_reg==2;
                        swg_enable_q <= wo_enable_reg==3;
                        emb_enable_q <= wo_enable_reg==4;
                        smp_enable_q <= wo_enable_reg==5;
                        rms_enable_q<=rms_enable_reg==1;
                        rms_final_q<=rms_type_reg==2;
                        rms_bank_q<=rms_type_reg==2 ? 4'd12 : {rms_layer_reg[2:0],rms_type_reg[0]};
                        rms_status<=0; rms_error_code<=0;
                        rope_enable_q <= rope_enable_reg == 1;
                        kvc_enable_q <= kvc_enable_reg == 1;
                        att_enable_q <= att_enable_reg == 1;
                        kvc_layer_q <= kvc_layer_reg[2:0];
                        rope_pos_q <= rope_pos_reg[7:0];
                        w_base_q <= w_addr_reg;
                        x_base_q <= x_addr_reg;
                        y_base_q <= y_addr_reg;

                        rows_q <= rows_reg;
                        cols_q <= cols_reg;

                        beats_per_row_q <= cols_reg >> 2;
                        segment_base_q <= '0;

                        w_last_offset_q <= {1'b0, cfg_w_bytes} - 65'd1;
                        x_last_offset_q <= {31'b0, cols_reg, 2'b00} - 65'd1;
                        y_last_offset_q <= {31'b0, rows_reg, 2'b00} - 65'd1;

                        x_read_addr_q <=
                            x_addr_reg[AXI_ADDR_WIDTH-1:0];


                        y_write_addr_q <=
                            y_addr_reg[AXI_ADDR_WIDTH-1:0];

                        x_load_index <= '0;
                        w_beat_index <= '0;

                        row_index     <= '0;
                        current_col_q <= '0;

                        compute_bank_q <= 1'b0;
                        w_overlap_q <=
                            !wo_enable_reg && (WBUF_BANK_BEATS != 0) &&
                            ((cols_reg >> 2) <= WBUF_BANK_BEATS);

                        tile_base_row <= '0;
                        tile_rows_q <=
                            wo_enable_reg ? 32'd4 : (rows_reg < PIPE_ROWS) ?
                            rows_reg : PIPE_ROWS;

                        feed_row_slot <= '0;
                        feed_lane     <= '0;

                        y_group_index <= '0;
                        tile_y_group_count <=
                            ((rows_reg < PIPE_ROWS) ?
                             rows_reg : PIPE_ROWS) >> 2;

                        y_group_q <= '0;

                        aw_pending    <= 1'b0;
                        w_pending     <= 1'b0;
                        read_bad_seen <= 1'b0;

                        done         <= 1'b0;
                        err_param    <= 1'b0;
                        err_resp     <= 1'b0;
                        err_protocol <= 1'b0;
                        cycle_count  <= '0;

                        state <= ST_VALIDATE;

                    end else if (cmd_clear) begin
                        done         <= 1'b0;
                        err_param    <= 1'b0;
                        err_resp     <= 1'b0;
                        err_protocol <= 1'b0;
                        cycle_count  <= '0;

                        x_load_index <= '0;
                        w_beat_index <= '0;

                        row_index     <= '0;
                        current_col_q <= '0;

                        tile_base_row <= '0;
                        tile_rows_q   <= '0;
                        compute_bank_q <= 1'b0;
                        w_overlap_q <= 1'b0;

                        feed_row_slot <= '0;
                        feed_lane     <= '0;

                        y_group_index      <= '0;
                        tile_y_group_count <= '0;

                        aw_pending    <= 1'b0;
                        w_pending     <= 1'b0;
                        read_bad_seen <= 1'b0;
                    end
                end

                // ------------------------------------------------
                // Validate the latched command before AXI access.
                // ------------------------------------------------

                ST_VALIDATE: begin
                    if(smp_enable_q) begin
                        if(!smp_state_ready) begin end // reset initialization must finish before CFG
                        else if(w_base_q!=64'hbf040040 || x_base_q!=64'hbf000040 ||
                           y_base_q!=64'hbf020040 || rows_q!=32000 || cols_q!=1 ||
                           rms_enable_reg!=0 || rope_enable_reg!=0 || kvc_enable_reg!=0 ||
                           att_enable_reg!=0) begin done<=1;err_param<=1;state<=ST_IDLE;end
                        else begin smp_start<=1;state<=ST_WO;end
                    end else if ((emb_enable_q ?
                        (w_base_q != 64'hBC000040 || y_base_q != 64'hBFF10000 ||
                         x_base_q >= 64'd32000 || rows_q != 4 || cols_q != 288 ||
                         rms_enable_reg != 0 || rope_enable_reg != 0 ||
                         kvc_enable_reg != 0 || att_enable_reg != 0) : cfg_invalid) || rms_cfg_invalid ||
                        (vector_owner && (rows_q!=4 || cols_q!=(swg_enable_q ? 512 : 576) || rms_enable_q ||
                                         rope_enable_q || kvc_enable_q || att_enable_q)) ||
                        (wo_enable_q && (rows_q!=288 || (cols_q!=288 && cols_q!=768) || rms_enable_q ||
                                         rope_enable_q || kvc_enable_q || att_enable_q)) ||
                        rope_enable_reg > 1 || kvc_enable_reg > 1 ||
                        att_enable_reg>1 ||
                        (att_enable_q && (!kvc_enable_q || kvc_layer_reg>=6 ||
                         (kvc_layer_q<6 && rope_pos_reg!=att_next[kvc_layer_q]))) ||
                        (kvc_enable_q && (!rope_enable_q || kvc_layer_reg >= 6 ||
                         // The reserved aperture must not alias any command buffer.
                         ((w_base_q < 64'hBFE00000) && (w_last_addr >= 65'hBFA00000)) ||
                         ((x_base_q < 64'hBFE00000) && (x_last_addr >= 65'hBFA00000)) ||
                         ((y_base_q < 64'hBFE00000) && (y_last_addr >= 65'hBFA00000)))) ||
                        (rope_enable_q && (rows_q != 864 || cols_q != 288 ||
                         rope_pos_reg >= 256 || rope_pos_reg >= rope_count_reg ||
                         rope_count_reg > 256 || PIPE_ROWS != 32))) begin
                        done      <= 1'b1;
                        err_param <= 1'b1;
                        state     <= ST_IDLE;
                        if (rms_enable_reg!=0) begin
                            rms_status<=32'd10;
                            rms_error_code<=rms_bank_q<13 && !rms_valid_banks[rms_bank_q] ? 32'd2 : 32'd1;
                        end
                    end else begin
                        // Validated full 64-bit token; no CPU-computed row address.
                        if (emb_enable_q)
                            x_read_addr_q <= 32'hBC000040 +
                                ({17'b0,x_base_q[14:0]} << 10) +
                                ({17'b0,x_base_q[14:0]} << 7);
                        state <= ST_X_AR;
                    end
                end

                // ------------------------------------------------
                // Load x, one 128-bit beat per request.
                // ------------------------------------------------

                ST_X_AR: begin
                    if (ar_fire) begin
                        read_bad_seen <= 1'b0;
                        state <= ST_X_R;
                    end
                end

                ST_X_R: begin
                    if (r_fire) begin
                        if (axi_rresp != RESP_OKAY)
                            err_resp <= 1'b1;

                        if ((axi_rid != '0) || !axi_rlast)
                            err_protocol <= 1'b1;

                        if (!axi_rlast) begin
                            read_bad_seen <= 1'b1;
                        end else begin
                            read_bad_seen <= 1'b0;

                            if (read_bad_seen || r_bad_now) begin
                                done  <= 1'b1;
                                state <= ST_IDLE;

                            end else if (x_load_index ==
                                         beats_per_row_q - 32'd1) begin
                                if (emb_enable_q) begin
                                    row_index <= {17'b0,x_base_q[14:0]};
                                    current_col_q <= 32'd287;
                                    done <= 1'b1;
                                    state <= ST_IDLE;
                                end else if (vector_owner) begin
                                    wo_state<=WO_READ; wo_row<=0; wo_sum<=0;
                                    feed_lane<=0; w_beat_index<=0; state<=ST_WO;
                                end else if (rms_enable_q) begin
                                    rms_start<=1; rms_status<=1; state<=ST_RMS;
                                end else state <= ST_W_WAIT;

                            end else begin
                                x_load_index <= x_load_index + 32'd1;
                                x_read_addr_q <=
                                    x_read_addr_q + ADDR_STEP;
                                state <= ST_X_AR;
                            end
                        end
                    end
                end

                // ------------------------------------------------
                // Wait for the initial tile or a serial fallback fill.
                // ------------------------------------------------

                ST_W_WAIT: begin
                    if (!wfill_busy) begin
                        if (wfill_failed_q) begin
                            done <= 1'b1;
                            state <= ST_IDLE;

                        end else if (
                            w_bank_ready_q[compute_bank_q]
                        ) begin
                            w_beat_index <= '0;
                            if (wo_enable_q) begin
                                wo_state<=WO_READ; wo_row<=0; wo_sum<=0;
                                feed_lane<=0; feed_row_slot<=0;
                                state<=ST_WO;
                            end else state <= ST_PIPE_START;

                        end else begin
                            err_protocol <= 1'b1;
                            done <= 1'b0;
                            state <= ST_FAULT;
                        end
                    end
                end

                // ------------------------------------------------
                // Initialize the arithmetic context once per tile.
                // ------------------------------------------------

                ST_PIPE_START: begin
                    state <= ST_PIPE_FEED;
                end

                // ------------------------------------------------
                // Fixed eight-slot operation schedule:
                //
                //     lane 0: row0..row7
                //     lane 1: row0..row7
                //     lane 2: row0..row7
                //     lane 3: row0..row7
                //
                // Rows beyond tile_rows_q are bubbles.
                // ------------------------------------------------

                ST_PIPE_FEED: begin
                    if (pipe_in_ready) begin
                        // Keep eight slots even for a four-row tail.
                        // Invalid slots do not read either RAM.
                        // Four row pairs plus two feedback-latency bubbles.
                        // A row is revisited after six cycles; adder writeback
                        // is visible after five edges (no same-edge bypass).
                         if (feed_row_slot == 7) begin
                            feed_row_slot <= '0;

                            if (feed_lane == 2'd3) begin
                                feed_lane <= '0;

                                if (w_beat_index ==
                                    segment_beats - 32'd1) begin
                                    state <= ST_PIPE_WAIT;
                                end else begin
                                    // Continue reading without a
                                    // cache-prefetch state transition.
                                    w_beat_index <=
                                        w_beat_index + 32'd1;
                                end
                            end else begin
                                feed_lane <= feed_lane + 2'd1;
                            end
                        end else begin
                            feed_row_slot <= feed_row_slot + 1'b1;
                        end
                    end
                end

                // ------------------------------------------------
                // Wait until the final-column additions of all
                // valid rows have written back.
                // ------------------------------------------------

                ST_PIPE_WAIT, ST_W_JOIN: begin
                    if ((state == ST_W_JOIN) || pipe_done) begin
                        if (wfill_busy) begin
                            state <= ST_W_JOIN;

                        end else if (wfill_failed_q) begin
                            // Arithmetic has completed and the
                            // outstanding read has been drained.
                            done <= 1'b1;
                            state <= ST_IDLE;

                        end else if (!wo_enable_q && |pipe_risk) begin
                            wo_row<=0; wo_state<=WO_READ; wo_sum<=0;
                            feed_lane<=0; w_beat_index<=0; state<=ST_WO;
                        end else if (segment_has_next) begin
                            segment_base_q <= segment_base_q + segment_beats;
                            w_beat_index <= '0;
                            feed_row_slot <= '0;
                            feed_lane <= '0;
                            state <= ST_W_WAIT;
                        end else begin
                            tile_y_group_count <= tile_rows_q >> 2;
                            y_group_index <= 2'd0;
                            y_burst_index <= 3'd0;

                            aw_pending <= 1'b1;
                            w_pending <= 1'b1;
                            if (rope_enable_q && tile_base_row < 576) begin
                                rope_issue <= 0;
                                state <= ST_ROPE;
                            end else state <= ST_Y_SEND;
                        end
                    end
                end

                // ------------------------------------------------
                // Send one complete result tile as an AXI burst.
                // ------------------------------------------------

                ST_ROPE: begin
                    if (rope_issue < 16) rope_issue <= rope_issue + 1'b1;
                    if (rope_valid_out) begin
                        rope_result[rope_tag_out*64 +: 32] <= rope_y0;
                        rope_result[rope_tag_out*64+32 +: 32] <= rope_y1;
                        if (rope_tag_out == 15) state <= ST_Y_SEND;
                    end
                end

                ST_Y_SEND: begin
                    if (aw_fire)
                        aw_pending <= 1'b0;

                    if (w_fire) begin
                        if (y_burst_index == tile_y_group_count - 1'b1)
                            w_pending <= 1'b0;
                        else
                            y_burst_index <= y_burst_index + 1'b1;
                    end

                    if ((!aw_pending || aw_fire) &&
                        (!w_pending ||
                         (w_fire &&
                          (y_burst_index == tile_y_group_count - 1'b1)))) begin
                        state <= ST_Y_RESP;
                    end
                end

                // ------------------------------------------------
                // After the first group of an eight-row tile, send
                // the second group. After the final group, either
                // start the next tile or complete the GEMV.
                // ------------------------------------------------

                ST_Y_RESP: begin
                    if (b_fire) begin
                        if (axi_bresp != RESP_OKAY)
                            err_resp <= 1'b1;

                        if (axi_bid != '0)
                            err_protocol <= 1'b1;

                        if (b_bad_now) begin
                            done <= 1'b1;
                            state <= ST_IDLE;

                        end else if (!tile_has_next) begin
                            if(att_enable_q) begin
                                att_start<=1;
                                state<=ST_ATT;
                            end else begin
                                done <= 1'b1;
                                state <= ST_IDLE;
                            end

                        end else begin
                            tile_base_row <= next_tile_base;
                            segment_base_q <= '0;
                            tile_rows_q <= next_tile_rows;

                            compute_bank_q <= w_overlap_q ?
                                ~compute_bank_q : 1'b0;

                            w_beat_index <= '0;
                            feed_row_slot <= '0;
                            feed_lane <= '0;

                            y_group_index <= '0;
                            tile_y_group_count <= '0;
                            y_burst_index <= '0;

                            if (kvc_enable_q && next_tile_base >= 288) begin
                                // 288 rows is nine complete 32-row tiles; no burst
                                // straddles Q/K/V. Every destination is 128B aligned.
                                y_write_addr_q <= 32'hBFA00000 +
                                    kvc_layer_q * 32'd589824 + rope_pos_q * 32'd1152 +
                                    (next_tile_base < 576 ?
                                     (next_tile_base - 288) * 4 :
                                     32'd294912 + (next_tile_base - 576) * 4);
                            end else
                                y_write_addr_q <= y_write_addr_q +
                                    ({28'b0, tile_y_group_count} << 4);

                            if (w_overlap_q) begin
                                if (w_bank_ready_q[~compute_bank_q]) begin
                                    state <= ST_PIPE_START;
                                end else begin
                                    err_protocol <= 1'b1;
                                    done <= 1'b0;
                                    state <= ST_FAULT;
                                end
                            end else begin
                                // The loader starts the next tile
                                // on this final successful B edge.
                                state <= ST_W_WAIT;
                            end
                        end
                    end
                end

                // ------------------------------------------------
                // Illegal-state trap.
                // ------------------------------------------------

                ST_FAULT: begin
                    // Hold until coordinated system reset.
                end

                default: begin
                    err_protocol <= 1'b1;
                    done         <= 1'b0;
                    state        <= ST_FAULT;
                end

            endcase
        end
    end

    // ============================================================
    // Simulation-time parameter checks
    // ============================================================

    // synthesis translate_off
    initial begin
        if (AXI_ADDR_WIDTH != 32 && AXI_ADDR_WIDTH != 64)
            $fatal(1, "AXI_ADDR_WIDTH must be 32 or 64");

        if (AXI_DATA_WIDTH != 128)
            $fatal(1, "gemv_var_fp32 requires AXI_DATA_WIDTH=128");

        if (AXI_ID_WIDTH < 1 || AXI_ID_WIDTH > 16)
            $fatal(1, "AXI_ID_WIDTH must be 1..16");

        if (AXI_PROT_VALUE > 7)
            $fatal(1, "AXI_PROT_VALUE must be 0..7");

       if (FP32_SETTLE_CYCLES < 1)
            $fatal(1, "FP32_SETTLE_CYCLES must be >=1");

        if (MAX_ROWS < 4 ||
            MAX_ROWS > 32768 ||
            (MAX_ROWS % 4) != 0)
            $fatal(1, "MAX_ROWS must be a multiple of 4 in 4..32768");

        if (MAX_COLS < 4 ||
            MAX_COLS > 8192 ||
            (MAX_COLS % 4) != 0)
            $fatal(1, "MAX_COLS must be a multiple of 4 in 4..8192");

        if (PIPE_ROWS != 32)
            $fatal(1,
                "R11 requires PIPE_ROWS=32");
    end
    // synthesis translate_on

endmodule


// BEGIN FP32_STREAM_PIPELINE_V1
//
// One multiply IP and one add IP are driven continuously.
//
// Board-calibrated timing for the current Agilex 5 IP configuration:
//
//     multiplier result can be received at E+4
//     adder A path can be received at E+5
//     adder B path can be received at E+3
//
// Therefore B is delayed externally by two cycles before entering
// the adder IP. The accumulator row tag follows the A path.
//
// A new operation can be accepted every cycle. The caller must keep
// the same row away from itself for at least eight operation slots.
// The top-level GEMV scheduler uses eight fixed row slots.
//
// This module intentionally does not use FMA or a reduction tree.
// Each accumulator update is still:
//
//     accumulator[row] = FP32_add(
//         accumulator[row],
//         FP32_mul(W[row][col], x[col])
//     )
//
// BEGIN/END markers are useful for source inspection only.
// END FP32_STREAM_PIPELINE_V1

// ROP1 pair pipeline. Same calibrated E+4 multiply / E+5 add timing as
// the GEMV datapath. Adder B is externally delayed two cycles.
// Every input is independent; output tags preserve bubbles and reset flush.
module gemv_rope_pair_pipe (
    input logic clk, reset, in_valid,
    input logic [3:0] in_pair,
    input logic [31:0] in_a, in_b, in_c, in_s,
    output logic out_valid,
    output logic [3:0] out_pair,
    output logic [31:0] out0, out1
);
    logic [31:0] product [0:3];
    wire [31:0] ma [0:3];
    wire [31:0] mb [0:3];
    assign ma[0] = in_a;
    assign ma[1] = in_b;
    assign ma[2] = in_a;
    assign ma[3] = in_b;
    assign mb[0] = in_c;
    assign mb[1] = in_s;
    assign mb[2] = in_s;
    assign mb[3] = in_c;
    logic [31:0] b0 [0:1], b1 [0:1];
    logic [31:0] sum [0:1];
    logic [8:0] valid_pipe;
    logic [3:0] tag_pipe [0:8];
    for (genvar n=0; n<4; n++) begin : rmul
        gemv_fp32_mul_ip u_mul (.clk(clk), .clr0(reset), .clr1(reset),
            .ena(3'b111), .fp32_mult_a(ma[n]), .fp32_mult_b(mb[n]),
            .fp32_result(product[n]));
    end
    gemv_fp32_add_ip u_sub (.clk(clk), .clr0(reset), .clr1(reset), .ena(3'b111),
        .fp32_adder_a(product[0]), .fp32_adder_b(b1[0]), .fp32_result(sum[0]));
    gemv_fp32_add_ip u_add (.clk(clk), .clr0(reset), .clr1(reset), .ena(3'b111),
        .fp32_adder_a(product[2]), .fp32_adder_b(b1[1]), .fp32_result(sum[1]));
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            valid_pipe <= 0; out_valid <= 0; out_pair <= 0; out0 <= 0; out1 <= 0;
            for (int i=0; i<9; i++) tag_pipe[i] <= 0;
            for (int i=0; i<2; i++) begin b0[i]<=0; b1[i]<=0; end
        end else begin
            valid_pipe <= {valid_pipe[7:0], in_valid};
            tag_pipe[0] <= in_pair;
            for (int i=1; i<9; i++) tag_pipe[i] <= tag_pipe[i-1];
            b0[0] <= {~product[1][31], product[1][30:0]};
            b0[1] <= product[3];
            b1[0] <= b0[0]; b1[1] <= b0[1];
            out_valid <= valid_pipe[8];
            out_pair <= tag_pipe[8];
            out0 <= sum[0]; out1 <= sum[1];
        end
    end
endmodule

module gemv_fp32_stream_pipe #(
    parameter int unsigned ROWS = 8,
    parameter int unsigned MUL_CAPTURE_EDGES = 4,
    parameter int unsigned ADD_CAPTURE_EDGES = 5,
    parameter int unsigned ADD_B_DELAY = 2,

    parameter int unsigned ROW_INDEX_WIDTH =
        (ROWS < 2) ? 1 : $clog2(ROWS),

    parameter int unsigned ROW_COUNT_WIDTH =
        (ROWS < 2) ? 1 : $clog2(ROWS + 1)
) (
    input  logic clk,
    input  logic reset,

    // A one-cycle pulse starts a new tile and clears all accumulators.
    input  logic start,
    input  logic resume_segment,

    input  logic in_valid,
    output logic in_ready,

    input  logic [ROW_INDEX_WIDTH-1:0] in_row,
    input  logic                       in_last,
    input  logic [31:0]                in_w,
    input  logic [31:0]                in_x,

    // Number of valid rows in the current tile: 4 or 8.
    input logic [ROW_COUNT_WIDTH-1:0] active_rows,

    output logic busy,
    output logic done,

    // Profiling signals.
    output logic mul_input_valid,
    output logic add_input_valid,

    // Row zero occupies the low 32 bits.
    output logic [ROWS*32-1:0] result_bus,
    output logic [ROWS-1:0] risk_rows,
    input logic repair_valid,
    input logic [ROW_INDEX_WIDTH-1:0] repair_row,
    input logic [31:0] repair_bits
);

    logic active_q;
    logic done_q;

    logic [ROW_COUNT_WIDTH-1:0] active_rows_q;
    logic [ROW_COUNT_WIDTH-1:0] result_count;

    logic [31:0] accumulator [0:ROWS-1];

    logic [ROW_INDEX_WIDTH-1:0]
        mul_row_pipe [0:MUL_CAPTURE_EDGES-1];

    logic [MUL_CAPTURE_EDGES-1:0] mul_valid_pipe;
    logic [MUL_CAPTURE_EDGES-1:0] mul_last_pipe;

    logic [ROW_INDEX_WIDTH-1:0]
        add_row_pipe [0:ADD_CAPTURE_EDGES-1];

    logic [ADD_CAPTURE_EDGES-1:0] add_valid_pipe;
    logic [ADD_CAPTURE_EDGES-1:0] add_last_pipe;

    logic [31:0] mul_core_result;
    logic [31:0] add_core_result;

    logic [31:0] product_b_delay0;
    logic [31:0] product_b_delay1;

    logic b_valid_delay0;
    logic b_valid_delay1;

    logic [ROW_INDEX_WIDTH-1:0] add_row_for_core;
    logic [31:0] add_a_for_core;
    logic [31:0] add_b_for_core;
    wire [8:0] product_exponent = {1'b0,in_w[30:23]}+{1'b0,in_x[30:23]};
    wire input_risk = in_w[30:23]==8'hff || in_x[30:23]==8'hff ||
        (in_w[30:23]==0 && in_w[22:0]!=0) ||
        (in_x[30:23]==0 && in_x[22:0]!=0) ||
        (in_w[30:0]!=0 && in_x[30:0]!=0 && product_exponent<=9'd128);
    wire add_risk = mul_core_result[30:23]==8'hff || add_a_for_core[30:23]==8'hff ||
        (mul_core_result[30:23]==0 && mul_core_result[22:0]!=0) ||
        (add_a_for_core[30:23]==0 && add_a_for_core[22:0]!=0) ||
        (mul_core_result[31]!=add_a_for_core[31] &&
         mul_core_result[30:23]!=0 && add_a_for_core[30:23]!=0 &&
         mul_core_result[30:23]<=8'd24 && add_a_for_core[30:23]<=8'd24);
    wire result_risk = add_core_result[30:23]==8'hff ||
        (add_core_result[30:23]==0 && add_core_result[22:0]!=0);

    assign busy = active_q;
    assign done = done_q;

    assign in_ready =
        active_q &&
        !done_q;

    assign mul_input_valid =
        in_valid &&
        in_ready;

    // This is the valid event for the adder A input.
    // The external B delay makes the corresponding B value arrive
    // two cycles later at the adder input.
    assign add_input_valid =
        !reset && mul_valid_pipe[MUL_CAPTURE_EDGES-1];

    assign add_row_for_core =
        mul_row_pipe[MUL_CAPTURE_EDGES-1];

    always_comb begin
        add_a_for_core = 32'b0;
        add_b_for_core = 32'b0;

        if (mul_valid_pipe[MUL_CAPTURE_EDGES-1])
            add_a_for_core =
                accumulator[add_row_for_core];

        if (b_valid_delay1)
            add_b_for_core = product_b_delay1;
    end

    gemv_fp32_mul_ip u_stream_mul (
        .fp32_mult_a (in_w),
        .fp32_mult_b (in_x),
        .clr0        (reset),
        .clr1        (reset),
        .clk         (clk),
        .ena         (3'b111),
        .fp32_result (mul_core_result)
    );

    gemv_fp32_add_ip u_stream_add (
        .fp32_adder_a (add_a_for_core),
        .fp32_adder_b (add_b_for_core),
        .clr0         (reset),
        .clr1         (reset),
        .clk          (clk),
        .ena          (3'b111),
        .fp32_result  (add_core_result)
    );

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            active_q      <= 1'b0;
            done_q        <= 1'b0;
            active_rows_q <= '0;
            result_count  <= '0;
            result_bus    <= '0;
            risk_rows     <= '0;

            product_b_delay0 <= 32'b0;
            product_b_delay1 <= 32'b0;
            b_valid_delay0   <= 1'b0;
            b_valid_delay1   <= 1'b0;

            mul_valid_pipe <= '0;
            mul_last_pipe  <= '0;
            add_valid_pipe <= '0;
            add_last_pipe  <= '0;

            for (int i = 0; i < ROWS; i++) begin
                accumulator[i] <= 32'b0;
                result_bus[i*32 +: 32] <= 32'b0;
            end

            for (int i = 0; i < MUL_CAPTURE_EDGES; i++)
                mul_row_pipe[i] <= '0;

            for (int i = 0; i < ADD_CAPTURE_EDGES; i++)
                add_row_pipe[i] <= '0;

        end else if (start && !active_q) begin
            active_q      <= 1'b1;
            done_q        <= 1'b0;
            active_rows_q <= active_rows;
            result_count  <= '0;
            risk_rows     <= '0;

            product_b_delay0 <= 32'b0;
            product_b_delay1 <= 32'b0;
            b_valid_delay0   <= 1'b0;
            b_valid_delay1   <= 1'b0;

            mul_valid_pipe <= '0;
            mul_last_pipe  <= '0;
            add_valid_pipe <= '0;
            add_last_pipe  <= '0;

            for (int i = 0; i < ROWS; i++) begin
                if (!resume_segment) begin
                    accumulator[i] <= 32'b0;
                    result_bus[i*32 +: 32] <= 32'b0;
                end
            end

            for (int i = 0; i < MUL_CAPTURE_EDGES; i++)
                mul_row_pipe[i] <= '0;

            for (int i = 0; i < ADD_CAPTURE_EDGES; i++)
                add_row_pipe[i] <= '0;

        end else begin
            for (int row = 0; row < ROWS; row++) begin
                if ((mul_input_valid && in_row==row && input_risk) ||
                    (add_input_valid && add_row_for_core==row && add_risk) ||
                    (add_valid_pipe[ADD_CAPTURE_EDGES-1] &&
                     add_row_pipe[ADD_CAPTURE_EDGES-1]==row && result_risk))
                    risk_rows[row]<=1'b1;
            end
            if (repair_valid && !active_q) begin
                accumulator[repair_row]<=repair_bits;
                result_bus[repair_row*32 +: 32]<=repair_bits;
                risk_rows[repair_row]<=1'b0;
            end
            /*
             * Multiplier valid/tag pipeline.
             *
             * An input accepted at edge E is visible to the
             * downstream adder logic at edge E+4.
             */
            mul_valid_pipe[0] <= mul_input_valid;
            mul_last_pipe[0]  <= mul_input_valid && in_last;
            mul_row_pipe[0]   <= in_row;

            for (int i = 1; i < MUL_CAPTURE_EDGES; i++) begin
                mul_valid_pipe[i] <= mul_valid_pipe[i-1];
                mul_last_pipe[i]  <= mul_last_pipe[i-1];
                mul_row_pipe[i]   <= mul_row_pipe[i-1];
            end

            /*
             * Product B delay.
             *
             * At edge E+4 the multiplier result is captured into
             * delay0. At edge E+5 it is captured into delay1.
             * It is therefore presented to the adder B input for
             * sampling at edge E+6, two cycles after the adder A
             * input for the same operation was sampled at E+4.
             */
            product_b_delay0 <= mul_core_result;
            product_b_delay1 <= product_b_delay0;

            b_valid_delay0 <= mul_valid_pipe[MUL_CAPTURE_EDGES-1];
            b_valid_delay1 <= b_valid_delay0;

            /*
             * Adder A tag/valid pipeline.
             *
             * An adder operation sampled at E+4 produces a result
             * visible to this sequential logic at E+9.
             */
            add_valid_pipe[0] <=
                mul_valid_pipe[MUL_CAPTURE_EDGES-1];

            add_last_pipe[0] <=
                mul_valid_pipe[MUL_CAPTURE_EDGES-1] &&
                mul_last_pipe[MUL_CAPTURE_EDGES-1];

            add_row_pipe[0] <=
                mul_row_pipe[MUL_CAPTURE_EDGES-1];

            for (int i = 1; i < ADD_CAPTURE_EDGES; i++) begin
                add_valid_pipe[i] <= add_valid_pipe[i-1];
                add_last_pipe[i]  <= add_last_pipe[i-1];
                add_row_pipe[i]   <= add_row_pipe[i-1];
            end

            /*
             * Write back the rounded adder result in row order
             * selected by the delayed tag.
             */
            if (add_valid_pipe[ADD_CAPTURE_EDGES-1]) begin
                accumulator[add_row_pipe[ADD_CAPTURE_EDGES-1]]
                    <= add_core_result;

                if (add_last_pipe[ADD_CAPTURE_EDGES-1]) begin
                    if (!risk_rows[add_row_pipe[ADD_CAPTURE_EDGES-1]] && !result_risk)
                        result_bus[
                            add_row_pipe[ADD_CAPTURE_EDGES-1]*32 +: 32
                        ] <= add_core_result;

                    if ((result_count + 1'b1) >= active_rows_q) begin
                        result_count <= result_count + 1'b1;
                        done_q       <= 1'b1;
                        active_q     <= 1'b0;
                    end else begin
                        result_count <= result_count + 1'b1;
                    end
                end
            end
        end
    end

    // synthesis translate_off
    initial begin
        if (ROWS != 8 && ROWS != 32)
            $fatal(1, "gemv_fp32_stream_pipe requires ROWS=32");

        if (MUL_CAPTURE_EDGES != 4)
            $fatal(1,
                "Current board calibration requires MUL_CAPTURE_EDGES=4");

        if (ADD_CAPTURE_EDGES != 5)
            $fatal(1,
                "Current board calibration requires ADD_CAPTURE_EDGES=5");

        if (ADD_B_DELAY != 2)
            $fatal(1,
                "Current board calibration requires ADD_B_DELAY=2");
    end
    // synthesis translate_on

endmodule
// END FP32_STREAM_PIPELINE_V1

// BEGIN FP32_BOARD_CALIBRATION_MODULE_V1
module gemv_fp32_board_calibration (
    input  logic        clk,
    input  logic        reset,
    output logic [31:0] status,
    output logic [31:0] mul_capture,
    output logic [31:0] add_capture,
    output logic [15:0] mul_mask,
    output logic [15:0] add_mask,
    output logic [31:0] samples,
    input  logic [7:0]  trace_addr,
    output logic [31:0] add_trace_data
);

    localparam integer TEST_COUNT = 256;
    localparam integer MAX_CAPTURE = 16;

    typedef enum logic [1:0] {
        CAL_RUN    = 2'd0,
        CAL_FINISH = 2'd1,
        CAL_DONE   = 2'd2
    } cal_state_t;

    cal_state_t cal_state;
    logic [8:0] issue_count;
    logic [6:0] stimulus_index;

    // Diagnostic capture registers. Contents need not be reset:
    // all 256 entries are written before DONE.
    logic [31:0] add_trace [0:255];

    logic [127:0] current_stimulus;
    logic [31:0] core_a;
    logic [31:0] core_b;
    logic [31:0] mul_result;
    logic [31:0] add_result;

    // Board measurement:
    // result[n] = A[n-5] + B[n-3].
    // Delay B by two cycles to align each external operand pair.
    logic [31:0] cal_add_b_delay0;
    logic [31:0] cal_add_b_delay1;

    always_ff @(posedge clk) begin
        if (reset) begin
            cal_add_b_delay0 <= 32'b0;
            cal_add_b_delay1 <= 32'b0;
        end else begin
            cal_add_b_delay0 <= core_b;
            cal_add_b_delay1 <= cal_add_b_delay0;
        end
    end

    logic [31:0] mul_history [0:MAX_CAPTURE-1];
    logic [31:0] add_history [0:MAX_CAPTURE-1];
    logic [MAX_CAPTURE-1:0] history_valid;

    // Packed order: {input_a, input_b, expected_mul, expected_add}.
    function automatic logic [127:0] stimulus(
        input logic [6:0] index
    );
        begin
            case (index)
                7'd0: stimulus = 128'h42a8000041400000447c000042c00000;
                7'd1: stimulus = 128'hc31d000042240000c5c92800c2e80000;
                7'd2: stimulus = 128'h42ce0000c1100000c467c00042bc0000;
                7'd3: stimulus = 128'hc3300000c218000045d10000c3560000;
                7'd4: stimulus = 128'h42f4000040c000004437000043000000;
                7'd5: stimulus = 128'hc2880000420c0000c514c000c2040000;
                7'd6: stimulus = 128'h430d0000c0400000c3d38000430a0000;
                7'd7: stimulus = 128'hc2ae0000c2000000452e0000c2ee0000;
                7'd8: stimulus = 128'h432000004274000046188000435d0000;
                7'd9: stimulus = 128'hc2d4000041e80000c5402000c29a0000;
                7'd10: stimulus = 128'h43330000c2680000c622380042f20000;
                7'd11: stimulus = 128'hc2fa0000c1d00000454b2000c3170000;
                7'd12: stimulus = 128'h428e0000425c00004574100042fc0000;
                7'd13: stimulus = 128'hc310000041b80000c54f0000c2f20000;
                7'd14: stimulus = 128'h42b40000c2500000c592400042180000;
                7'd15: stimulus = 128'hc3230000c1a00000454bc000c3370000;
                7'd16: stimulus = 128'h42da00004244000045a6e800431e0000;
                7'd17: stimulus = 128'hc336000041880000c5416000c3250000;
                7'd18: stimulus = 128'h43000000c2380000c5b8000042a40000;
                7'd19: stimulus = 128'hc2940000c160000044818000c2b00000;
                7'd20: stimulus = 128'h43130000422c000045c58800433e0000;
                7'd21: stimulus = 128'hc2ba000041300000c47fc000c2a40000;
                7'd22: stimulus = 128'h43260000c2200000c5cf800042fc0000;
                7'd23: stimulus = 128'hc2e00000c100000044600000c2f00000;
                7'd24: stimulus = 128'h433900004214000045d5e800435e0000;
                7'd25: stimulus = 128'hc303000040a00000c423c000c2fc0000;
                7'd26: stimulus = 128'h429a0000c2080000c523a000422c0000;
                7'd27: stimulus = 128'hc3160000c000000043960000c3180000;
                7'd28: stimulus = 128'h42c0000041f80000453a000042fe0000;
                7'd29: stimulus = 128'hc329000042700000c61e7000c2da0000;
                7'd30: stimulus = 128'h42e60000c1e00000c549400042ae0000;
                7'd31: stimulus = 128'hc33c0000c264000046277000c3750000;
                7'd32: stimulus = 128'h4306000041c8000045516000431f0000;
                7'd33: stimulus = 128'hc2a0000042580000c5870000c1d00000;
                7'd34: stimulus = 128'h43190000c1b00000c552600043030000;
                7'd35: stimulus = 128'hc2c60000c24c0000459dc800c3160000;
                7'd36: stimulus = 128'h432c000041980000454c4000433f0000;
                7'd37: stimulus = 128'hc2ec000042400000c5b10000c28c0000;
                7'd38: stimulus = 128'h433f0000c1800000c53f0000432f0000;
                7'd39: stimulus = 128'hc3090000c234000045c0a800c3360000;
                7'd40: stimulus = 128'h42a60000415000004486e00042c00000;
                7'd41: stimulus = 128'hc31c000042280000c5ccc000c2e40000;
                7'd42: stimulus = 128'h42cc0000c1200000c47f000042b80000;
                7'd43: stimulus = 128'hc32f0000c21c000045d54800c3560000;
                7'd44: stimulus = 128'h42f2000040e000004453c00043000000;
                7'd45: stimulus = 128'hc286000042100000c516c000c1f80000;
                7'd46: stimulus = 128'h430c0000c0800000c40c000043080000;
                7'd47: stimulus = 128'hc2ac0000c204000045316000c2ee0000;
                7'd48: stimulus = 128'h431f00003f800000431f000043200000;
                7'd49: stimulus = 128'hc2d2000041f00000c544e000c2960000;
                7'd50: stimulus = 128'h43320000c26c0000c624180042ee0000;
                7'd51: stimulus = 128'hc2f80000c1d8000045514000c3170000;
                7'd52: stimulus = 128'h428c0000426000004575000042fc0000;
                7'd53: stimulus = 128'hc30f000041c00000c5568000c2ee0000;
                7'd54: stimulus = 128'h42b20000c2540000c593680042100000;
                7'd55: stimulus = 128'hc3220000c1a800004554a000c3370000;
                7'd56: stimulus = 128'h42d800004248000045a8c000431e0000;
                7'd57: stimulus = 128'hc335000041900000c54ba000c3230000;
                7'd58: stimulus = 128'h42fe0000c23c0000c5ba880042a00000;
                7'd59: stimulus = 128'hc2920000c17000004488e000c2b00000;
                7'd60: stimulus = 128'h431200004230000045c8c000433e0000;
                7'd61: stimulus = 128'hc2b8000041400000c48a0000c2a00000;
                7'd62: stimulus = 128'h43250000c2240000c5d3680042f80000;
                7'd63: stimulus = 128'hc2de0000c11000004479c000c2f00000;
                7'd64: stimulus = 128'h433800004218000045da8000435e0000;
                7'd65: stimulus = 128'hc302000040c00000c4430000c2f80000;
                7'd66: stimulus = 128'h42980000c20c0000c526400042240000;
                7'd67: stimulus = 128'hc3150000c040000043df8000c3180000;
                7'd68: stimulus = 128'h42be000042000000453e000042fe0000;
                7'd69: stimulus = 128'hc328000042740000c6202000c2d60000;
                7'd70: stimulus = 128'h42e40000c1e80000c54ea00042aa0000;
                7'd71: stimulus = 128'hc33b0000c268000046297800c3750000;
                7'd72: stimulus = 128'h4305000041d0000045582000431f0000;
                7'd73: stimulus = 128'hc29e0000425c0000c587c800c1c00000;
                7'd74: stimulus = 128'h43180000c1b80000c55a800043010000;
                7'd75: stimulus = 128'hc2c40000c2500000459f4000c3160000;
                7'd76: stimulus = 128'h432b000041a000004555c000433f0000;
                7'd77: stimulus = 128'hc2ea000042440000c5b32800c2880000;
                7'd78: stimulus = 128'h433e0000c1880000c549e000432d0000;
                7'd79: stimulus = 128'hc3080000c238000045c38000c3360000;
                7'd80: stimulus = 128'h42a4000041600000448f800042c00000;
                7'd81: stimulus = 128'hc31b0000422c0000c5d04800c2e00000;
                7'd82: stimulus = 128'h42ca0000c1300000c48ae00042b40000;
                7'd83: stimulus = 128'hc32e0000c220000045d98000c3560000;
                7'd84: stimulus = 128'h42f00000410000004470000043000000;
                7'd85: stimulus = 128'hc284000042140000c518a000c1e80000;
                7'd86: stimulus = 128'h430b0000c0a00000c42dc00043060000;
                7'd87: stimulus = 128'hc2aa0000c20800004534a000c2ee0000;
                7'd88: stimulus = 128'h431e000040000000439e000043200000;
                7'd89: stimulus = 128'hc2d0000041f80000c5498000c2920000;
                7'd90: stimulus = 128'h43310000c2700000c625f00042ea0000;
                7'd91: stimulus = 128'hc2f60000c1e0000045574000c3170000;
                7'd92: stimulus = 128'h428a0000426400004575d00042fc0000;
                7'd93: stimulus = 128'hc30e000041c80000c55de000c2ea0000;
                7'd94: stimulus = 128'h42b00000c2580000c594800042080000;
                7'd95: stimulus = 128'hc3210000c1b00000455d6000c3370000;
                7'd96: stimulus = 128'h42d60000424c000045aa8800431e0000;
                7'd97: stimulus = 128'hc334000041980000c555c000c3210000;
                7'd98: stimulus = 128'h42fc0000c2400000c5bd0000429c0000;
                7'd99: stimulus = 128'hc2900000c180000044900000c2b00000;
                7'd100: stimulus = 128'h431100004234000045cbe800433e0000;
                7'd101: stimulus = 128'hc2b6000041500000c493e000c29c0000;
                7'd102: stimulus = 128'h43240000c2280000c5d7400042f40000;
                7'd103: stimulus = 128'hc2dc0000c120000044898000c2f00000;
                7'd104: stimulus = 128'h43370000421c000045df0800435e0000;
                7'd105: stimulus = 128'hc301000040e00000c461c000c2f40000;
                7'd106: stimulus = 128'h42960000c2100000c528c000421c0000;
                7'd107: stimulus = 128'hc3140000c080000044140000c3180000;
                7'd108: stimulus = 128'h42bc0000420400004541e00042fe0000;
                7'd109: stimulus = 128'hc32700003f800000c3270000c3260000;
                7'd110: stimulus = 128'h42e20000c1f00000c553e00042a60000;
                7'd111: stimulus = 128'hc33a0000c26c0000462b7800c3750000;
                7'd112: stimulus = 128'h4304000041d80000455ec000431f0000;
                7'd113: stimulus = 128'hc29c000042600000c5888000c1b00000;
                7'd114: stimulus = 128'h43170000c1c00000c562800042fe0000;
                7'd115: stimulus = 128'hc2c20000c254000045a0a800c3160000;
                7'd116: stimulus = 128'h432a000041a80000455f2000433f0000;
                7'd117: stimulus = 128'hc2e8000042480000c5b54000c2840000;
                7'd118: stimulus = 128'h433d0000c1900000c554a000432b0000;
                7'd119: stimulus = 128'hc3070000c23c000045c64800c3360000;
                7'd120: stimulus = 128'h42a20000417000004497e00042c00000;
                7'd121: stimulus = 128'hc31a000042300000c5d3c000c2dc0000;
                7'd122: stimulus = 128'h42c80000c1400000c496000042b00000;
                7'd123: stimulus = 128'hc32d0000c224000045dda800c3560000;
                7'd124: stimulus = 128'h42ee0000411000004485e00043000000;
                7'd125: stimulus = 128'hc282000042180000c51a6000c1d80000;
                7'd126: stimulus = 128'h430a0000c0c00000c44f000043040000;
                7'd127: stimulus = 128'hc2a80000c20c00004537c000c2ee0000;
                default: stimulus = 128'b0;
            endcase
        end
    endfunction

    function automatic logic unique_mask(
        input logic [15:0] mask
    );
        unique_mask =
            (mask != 16'b0) &&
            ((mask & (mask - 16'd1)) == 16'b0);
    endfunction

    function automatic logic [31:0] capture_distance(
        input logic [15:0] mask
    );
        begin
            capture_distance = 32'b0;
            for (integer d = 0; d < MAX_CAPTURE; d = d + 1) begin
                if (mask[d])
                    capture_distance = d + 1;
            end
        end
    endfunction

    // First 128 cycles: one distinct input per cycle.
    // Next 128 cycles: stimuli 0..7, held for 16 cycles each.
    assign stimulus_index =
        (issue_count < 9'd128) ?
        issue_count[6:0] : {4'b0, issue_count[6:4]};

    assign current_stimulus = stimulus(stimulus_index);

    assign add_trace_data = add_trace[trace_addr];

    // Sample the value visible to downstream sequential logic
    // at the same edge as the original calibration checker.
    always_ff @(posedge clk) begin
        if (!reset &&
            (cal_state == CAL_RUN) &&
            (issue_count < TEST_COUNT))
            add_trace[issue_count[7:0]] <= add_result;
    end

    assign core_a =
        ((cal_state == CAL_RUN) && (issue_count < TEST_COUNT)) ?
        current_stimulus[127:96] : 32'b0;

    assign core_b =
        ((cal_state == CAL_RUN) && (issue_count < TEST_COUNT)) ?
        current_stimulus[95:64] : 32'b0;

    gemv_fp32_mul_ip u_mul (
        .fp32_mult_a (core_a),
        .fp32_mult_b (core_b),
        .clr0        (reset),
        .clr1        (reset),
        .clk         (clk),
        .ena         (3'b111),
        .fp32_result (mul_result)
    );

    gemv_fp32_add_ip u_add (
        .fp32_adder_a (core_a),
        .fp32_adder_b (cal_add_b_delay1),
        .clr0         (reset),
        .clr1         (reset),
        .clk          (clk),
        .ena          (3'b111),
        .fp32_result  (add_result)
    );

    // Compare the output value visible BEFORE this edge's register
    // updates. This is the value a downstream always_ff can capture.
    //
    // mask[d-1] tests the input accepted d rising edges earlier.
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            cal_state <= CAL_RUN;
            issue_count <= 9'b0;

            history_valid <= '0;
            mul_mask <= 16'hFFFF;
            add_mask <= 16'hFFFF;

            mul_capture <= 32'b0;
            add_capture <= 32'b0;
            samples <= 32'b0;
            status <= 32'h0000_0001;

            for (integer d = 0; d < MAX_CAPTURE; d = d + 1) begin
                mul_history[d] <= 32'b0;
                add_history[d] <= 32'b0;
            end
        end else begin
            case (cal_state)
                CAL_RUN: begin
                    if (issue_count < TEST_COUNT) begin
                        mul_history[0] <= current_stimulus[63:32];
                        add_history[0] <= current_stimulus[31:0];
                        history_valid[0] <= 1'b1;

                        for (integer d = 1;
                             d < MAX_CAPTURE; d = d + 1) begin
                            mul_history[d] <= mul_history[d-1];
                            add_history[d] <= add_history[d-1];
                            history_valid[d] <= history_valid[d-1];
                        end

                        // Use only the steady stream after warm-up.
                        // This provides 112 comparisons per candidate.
                        if ((issue_count < 9'd128) &&
                            (&history_valid)) begin
                            samples <= samples + 32'd1;

                            for (integer d = 0;
                                 d < MAX_CAPTURE; d = d + 1) begin
                                if (mul_result !== mul_history[d])
                                    mul_mask[d] <= 1'b0;

                                if (add_result !== add_history[d])
                                    add_mask[d] <= 1'b0;
                            end
                        end

                        issue_count <= issue_count + 9'd1;
                    end else begin
                        cal_state <= CAL_FINISH;
                    end
                end

                CAL_FINISH: begin
                    mul_capture <= unique_mask(mul_mask) ?
                        capture_distance(mul_mask) : 32'b0;

                    add_capture <= unique_mask(add_mask) ?
                        capture_distance(add_mask) : 32'b0;

                    // STATUS:
                    // [0] BUSY
                    // [1] DONE
                    // [2] MUL unique delay found
                    // [3] ADD unique delay found
                    // [4] MUL no unique delay
                    // [5] ADD no unique delay
                    status <= {
                        26'b0,
                        !unique_mask(add_mask),
                        !unique_mask(mul_mask),
                        unique_mask(add_mask),
                        unique_mask(mul_mask),
                        1'b1,
                        1'b0
                    };

                    cal_state <= CAL_DONE;
                end

                CAL_DONE: begin
                    // Preserve characterization until hardware reset.
                end

                default: begin
                    status <= 32'h0000_0032;
                    mul_capture <= 32'b0;
                    add_capture <= 32'b0;
                    cal_state <= CAL_DONE;
                end
            endcase
        end
    end

endmodule
// END FP32_BOARD_CALIBRATION_MODULE_V1
