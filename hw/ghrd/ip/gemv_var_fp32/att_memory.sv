// No outstanding transaction survives done. A malformed read burst is drained
// through RLAST before delivering an error to the compute engine.
// Performance counters added in LIA-37.
module att_memory #(
    parameter integer AW=64, IW=1
) (
    input logic clk,reset,start,
    input logic rms_owner, rms_valid, rms_div,
    input logic [2:0] rms_opcode,
    input logic [31:0] rms_a, rms_b,
    output logic rms_ready, rms_result_valid,
    input logic rms_result_ready,
    output logic [31:0] rms_result,
    output logic rms_error,
    input logic swg_exp_owner, swg_exp_valid, swg_exp_abort,
    input logic [31:0] swg_exp_input,
    output logic swg_exp_ready, swg_exp_result_valid,
    input logic swg_exp_result_ready,
    output logic [31:0] swg_exp_result,
    output logic swg_exp_error,
    input logic [2:0] layer,
    input logic [7:0] position,
    input logic [AW-1:0] output_base,
    input logic query_write,
    input logic [8:0] query_index,
    input logic [63:0] query_bits,
    output logic done,error,
    output logic [AW-1:0] araddr,awaddr,
    output wire [7:0] arlen,
    output logic arvalid,awvalid,wvalid,
    input logic arready,awready,wready,
    input logic rvalid,rlast,bvalid,
    input logic [127:0] rdata,
    input logic [1:0] rresp,bresp,
    input logic [IW-1:0] rid,bid,
    output logic rready,bready,
    output logic [127:0] wdata,
    output logic [15:0] wstrb,
    // Performance counters (LIA-37)
    output logic [31:0] att1_cycle_count,
    input wire att1_profile_read,
    input wire [4:0] att1_profile_index,
    output wire [31:0] att1_profile_data,
    output logic [31:0] att1_event_counts [0:7],
    output wire [31:0] exp_profile [0:11]
);
    typedef enum logic [2:0] {M_IDLE,M_AR,M_R,M_REPLY,M_WRITE,M_B} mem_t;
    mem_t ms;
    logic cv,cr,respv,respr,resp_error,ov,oready,cdone,cerror,cbusy;
    logic [31:0] ca,rb,ob;
    logic [8:0] oi;
    logic [1:0] lane;
    logic [1:0] requested_beat;
    logic [2:0] received_beats;
    logic bad,ap,wp;
    logic [AW-1:0] base;
    logic core_done_seen, last_write_pending, last_b_done;
    logic write_inflight, finish_pending;
    logic line_valid;
    logic [25:0] line_tag;
    logic [127:0] line_data [0:3];
    wire line_fill = ms==M_R && rvalid && rlast && received_beats==3 && !bad &&
                     rresp==0 && rid==0;
    // Payload has no reset/command enable dependency. Uninitialized payload
    // is never observable because all hit decisions require line_valid.
    always_ff @(posedge clk) begin
        if (!reset && ms==M_R && rvalid && received_beats<4 && !bad) begin
            line_data[received_beats[1:0]] <= rdata;
        end
        if (!reset && line_fill) line_tag <= araddr[31:6];
    end
    att_compute core(.clk(clk),.reset(reset),.query_write(query_write),
        .swg_exp_owner(swg_exp_owner),.swg_exp_valid(swg_exp_valid),.swg_exp_abort(swg_exp_abort),
        .swg_exp_input(swg_exp_input),.swg_exp_ready(swg_exp_ready),
        .swg_exp_result_valid(swg_exp_result_valid),.swg_exp_result_ready(swg_exp_result_ready),
        .swg_exp_result(swg_exp_result),.swg_exp_error(swg_exp_error),
        .rms_owner(rms_owner),.rms_valid(rms_valid),.rms_div(rms_div),
        .rms_opcode(rms_opcode),.rms_a(rms_a),.rms_b(rms_b),
        .rms_ready(rms_ready),.rms_result_valid(rms_result_valid),
        .rms_result_ready(rms_result_ready),.rms_result(rms_result),.rms_error(rms_error),
        .query_index(query_index),.query_bits(query_bits),.start(start),
        .layer(layer),.position(position),.busy(cbusy),.done(cdone),.error(cerror),
        .read_valid(cv),.read_ready(cr),.read_address(ca),
        .response_valid(respv),.response_ready(respr),.response_bits(rb),
        .response_error(resp_error),.output_valid(ov),.output_ready(oready),
        .output_index(oi),.output_bits(ob),
        .cycle_count(att1_cycle_count),.profile_read(att1_profile_read),
        .profile_index(att1_profile_index),.profile_data(att1_profile_data),
        .event_counts(att1_event_counts),.exp_profile(exp_profile));
    assign cr=!reset && ms==M_IDLE;
    // Core advances only after the write response, not after capturing data.
    // Capture one output only while the memory adapter is idle. The core then
    // waits for the independent B response before presenting the next word.
    assign oready=!reset && ms==M_IDLE;
    assign respv=!reset && ms==M_REPLY;
    assign resp_error=bad;
    assign arvalid=!reset && ms==M_AR;
    assign arlen=8'd3;
    assign rready=!reset && ms==M_R;
    assign awvalid=!reset && ms==M_WRITE && ap;
    assign wvalid=!reset && ms==M_WRITE && wp;
    assign bready=!reset && ms==M_B;
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            ms<=M_IDLE;done<=0;error<=0;araddr<=0;awaddr<=0;wdata<=0;
            wstrb<=0;lane<=0;requested_beat<=0;received_beats<=0;
            rb<=0;bad<=0;ap<=0;wp<=0;base<=0;
            core_done_seen<=0;last_write_pending<=0;last_b_done<=0;
            write_inflight<=0;finish_pending<=0;
            line_valid<=0;
        end else begin
            done<=0;
            if(!cbusy || start) base<=output_base;
            if(start) begin
                error<=0;
                core_done_seen<=0;
                last_write_pending<=0;
                last_b_done<=0;
                write_inflight<=0;
                finish_pending<=0;
            end
            if(cdone) begin
                core_done_seen<=1;
                error<=error || cerror;
                finish_pending<=1;
                // cdone may precede, follow, or coincide with the final B.
                // Keep the core completion until the independent write
                // response has also been observed.
                if (last_write_pending &&
                    (last_b_done || (ms==M_B && bvalid))) begin
                    done<=1;
                    core_done_seen<=0;
                    last_write_pending<=0;
                    last_b_done<=0;
                    finish_pending<=0;
                end else if (!write_inflight && !last_write_pending && ms==M_IDLE) begin
                    // The core may fail before producing its first output.
                    // There is then no B response to wait for.
                    done<=1;
                    core_done_seen<=0;
                    finish_pending<=0;
                end
            end
            case(ms)
            M_IDLE:begin
                if (finish_pending && core_done_seen && !write_inflight &&
                    !last_write_pending) begin
                    // cdone and a non-final B may have arrived in the same
                    // cycle; complete on the following idle observation.
                    done<=1;
                    core_done_seen<=0;
                    finish_pending<=0;
                end else if(cv) begin
                    araddr<={ca[31:6],6'b0};lane<=ca[3:2];bad<=0;
                    requested_beat<=ca[5:4];received_beats<=0;
                    if(line_valid && line_tag==ca[31:6]) begin
                        rb<=line_data[ca[5:4]][ca[3:2]*32+:32];
                        ms<=M_REPLY;
                    end else begin
                        line_valid<=0;
                        ms<=M_AR;
                    end
                end else if(ov) begin
                    line_valid<=0;
                    awaddr<=base+({23'b0,oi[8:2],4'b0});
                    wdata<={96'b0,ob}<<(oi[1:0]*32);
                    wstrb<=16'h000f<<(oi[1:0]*4);ap<=1;wp<=1;
                    last_write_pending<=oi==9'd287;
                    write_inflight<=1;
                    ms<=M_WRITE;
                end
            end
            M_AR:if(arready) ms<=M_R;
            M_R:if(rvalid) begin
                if(received_beats=={1'b0,requested_beat})
                    rb<=rdata[lane*32+:32];
                if(received_beats<4) received_beats<=received_beats+1'b1;
                bad<=bad || rresp!=0 || rid!=0 || (rlast!=(received_beats==3));
                if(line_fill) line_valid<=1;
                if(rlast) ms<=M_REPLY;
            end
            M_REPLY:if(respr) ms<=M_IDLE;
            M_WRITE:begin
                if(awready) ap<=0;
                if(wready) wp<=0;
                if((!ap || awready) && (!wp || wready)) ms<=M_B;
            end
            M_B:if(bvalid) begin
                if(bresp!=0 || bid!=0) error<=1;
                write_inflight<=0;
                if (last_write_pending) last_b_done<=1;
                if (last_write_pending && (core_done_seen || cdone)) begin
                    done<=1;
                    core_done_seen<=0;
                    last_write_pending<=0;
                    last_b_done<=0;
                    finish_pending<=0;
                end else if (finish_pending && core_done_seen) begin
                    // An error or completion may have arrived while this
                    // non-final write was in flight; B has now been drained.
                    done<=1;
                    core_done_seen<=0;
                    finish_pending<=0;
                end
                ms<=M_IDLE;
            end
            default:ms<=M_IDLE;
            endcase
            // Invalidation wins over a coincident fill. Malformed bursts can
            // only drain, since bad persists until a later core request.
            if(start || cdone) line_valid<=0;
        end
    end
endmodule
