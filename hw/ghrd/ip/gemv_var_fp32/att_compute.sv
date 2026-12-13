// Fixed-shape attention consumer. Memory service reads one FP32 word from
// the persistent KVC1 aperture. Query is loaded by the RoPE producer before
// start. Output stream contains 288 words in head/dimension order.
// No CPU softmax callback and no approximate arithmetic.
//
// Performance counters (LIA-37): Added state cycles and event counters for
// profiling. Counters are cleared on start and stop when cycle_count saturates.
// LIA-37 optimization: Fast FP32 path enabled in att_arithmetic for MUL/ADD.
module att_compute (
    input logic clk, reset,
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
    input logic query_write,
    input logic [8:0] query_index,
    input logic [63:0] query_bits,
    input logic start,
    input logic [2:0] layer,
    input logic [7:0] position,
    output logic busy, done, error,
    output logic read_valid,
    input logic read_ready,
    output logic [31:0] read_address,
    input logic response_valid,
    output logic response_ready,
    input logic [31:0] response_bits,
    input logic response_error,
    output logic output_valid,
    input logic output_ready,
    output logic [8:0] output_index,
    output logic [31:0] output_bits,
    // Performance counters (LIA-37)
    output logic [31:0] cycle_count,
    input wire profile_read,
    input wire [4:0] profile_index,
    output wire [31:0] profile_data,
    output logic [31:0] event_counts [0:7],
    output wire [31:0] exp_profile [0:11]
);
    typedef enum logic [4:0] {IDLE,KREAD,KWAIT,MUL_REQ,MUL_WAIT,ADD_REQ,
        ADD_WAIT,SCALE_REQ,SCALE_WAIT,EXP_SUB_REQ,EXP_SUB_WAIT,EXP_REQ,
        EXP_WAIT,SUM_REQ,SUM_WAIT,NORM_REQ,NORM_WAIT,VREAD,VWAIT,
        VMUL_REQ,VMUL_WAIT,VADD_REQ,VADD_WAIT,EMIT,FINISH,
        EXP_LOAD,NORM_LOAD} state_t;
    state_t state;
    // Same architectural state counters; RAM forwarding preserves the value
    // at the CSR acceptance edge, including the final busy event.
    profile_state_store #(.INDEX_W(5)) state_profile (
        .clk(clk),.reset(reset),.clear(start),
        .increment(busy && cycle_count!=32'hffffffff),.event_index(state),
        .csr_read(profile_read),.csr_index(profile_index),.csr_data(profile_data)
    );
    // Consecutive query words occupy opposite banks, so both words from
    // RoPE write in one clock even for an odd or cross-head starting index.
    (* ramstyle="M20K" *) logic [31:0] query_even[0:143], query_odd[0:143];
    logic [31:0] scores[0:255], accum[0:47];
    logic [2:0] head, layer_q;
    logic [7:0] pos_q,t;
    logic [5:0] dim;
    logic [31:0] score,maximum,sum,operand,product,difference;
    // Separate array selection from the ALU's FP32 widening/normalization.
    // These registers hold exact words; no rounding or truncation is added.
    logic [31:0] query_even_q,query_odd_q,score_read,accum_read;
    logic query_read_odd,query_read_valid;
    wire [31:0] query_read=!query_read_valid ? 32'b0 :
        query_read_odd ? query_odd_q : query_even_q;
    logic av,ar,rv,rr,ae;
    logic [2:0] ac;
    logic [63:0] aa,ab,az;
    logic ev,er,eo,eor,ee;
    logic [31:0] ez;
    logic exv,exr,exrv,exrr,exerr;
    logic [2:0] exc;
    logic [63:0] exa,exb,excarg,exz;
    logic dv,dr,do_valid,do_ready,de;
    logic [31:0] da,db,dz;
    integer k;
    logic [31:0] score_scale;
    assign score_scale = 32'h40ddb3d7; // sqrtf(48.0f), captured target bits
    wire [8:0] qi=head*9'd48+dim;
    function automatic logic greater(input logic [31:0] a,b);
        if(a[30:0]==0 && b[30:0]==0) greater=0;
        else if(a[31]!=b[31]) greater=!a[31];
        else greater=a[31] ? a[30:0]<b[30:0] : a[30:0]>b[30:0];
    endfunction
    logic shared_in_valid, shared_in_ready, shared_out_valid, shared_out_ready;
    logic [2:0] shared_opcode;
    logic [63:0] shared_a, shared_b, shared_c, shared_result;
    logic shared_error;
    wire [2:0] arithmetic_profile_class;
    logic [1:0] service_owner;
    wire service_conflict = (av && exv) || (av && dv) || (exv && dv);
    wire arithmetic_fault=service_conflict || (rv && rr && ae) || (eo && eor && ee) ||
        (do_valid && do_ready && (de || dz[30:23]==255)) ||
        (rv && rr && az[30:23]==255);
    wire query_capture=state==KWAIT && response_valid && !response_error &&
        response_bits[30:23]!=255 && !arithmetic_fault;
    wire [7:0] query_even_write_address=query_index[8:1]+{7'b0,query_index[0]};
    // RAM outputs are the original KWAIT read register boundary. MUL_REQ
    // consumes these directly; a second query_read register would be stale.
    always_ff @(posedge clk) begin
        if(!reset && query_write && !busy && query_index<287) begin
            query_even[query_even_write_address]<=query_index[0] ? query_bits[63:32] : query_bits[31:0];
            query_odd[query_index[8:1]]<=query_index[0] ? query_bits[31:0] : query_bits[63:32];
        end
        if(!reset && query_capture) begin
            query_even_q<=query_even[qi[8:1]];
            query_odd_q<=query_odd[qi[8:1]];
        end
    end
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin query_read_valid<=0;query_read_odd<=0;end
        else if(query_capture) begin query_read_valid<=1;query_read_odd<=dim[0];end
    end
    assign shared_in_valid = (av || exv || dv) && !service_conflict;
    assign shared_opcode = exv ? exc : ac;
    assign shared_a = dv ? {32'b0,da} : exv ? exa : aa;
    assign shared_b = dv ? {32'b0,db} : exv ? exb : ab;
    assign shared_c = exv ? excarg : 64'b0;
    assign shared_out_ready = service_owner==2 ? do_ready : service_owner==1 ? exrr : rr;
    assign ar = shared_in_ready && !exv && !dv && !service_conflict;
    assign exr = shared_in_ready && !av && !dv && !service_conflict;
    assign dr = shared_in_ready && !av && !exv && !service_conflict;
    assign rv = shared_out_valid && service_owner==0;
    assign exrv = shared_out_valid && service_owner==1;
    assign do_valid = shared_out_valid && service_owner==2;
    assign dz = shared_result[31:0];
    assign de = shared_error;
    assign az = shared_result;
    assign exz = shared_result;
    assign ae = shared_error;
    assign exerr = shared_error;
    always_ff @(posedge clk or posedge reset) begin
        if (reset) service_owner<=0;
        else if (shared_in_valid && shared_in_ready)
            service_owner<=dv ? 2'd2 : exv ? 2'd1 : 2'd0;
    end
    rms_arithmetic_service arithmetic_service (
        .clk(clk),.reset(reset),.rms_owner(rms_owner === 1'b1),
        .att_valid(shared_in_valid),.att_div(dv),.att_opcode(shared_opcode),
        .att_a(shared_a),.att_b(shared_b),.att_c(shared_c),
        .att_ready(shared_in_ready),.att_result_valid(shared_out_valid),
        .att_result_ready(shared_out_ready),.att_result(shared_result),.att_error(shared_error),
        .rms_valid(rms_valid),.rms_div(rms_div),.rms_opcode(rms_opcode),
        .rms_a(rms_a),.rms_b(rms_b),.rms_ready(rms_ready),
        .rms_result_valid(rms_result_valid),.rms_result_ready(rms_result_ready),
        .rms_result(rms_result),.rms_error(rms_error),
        .profile_class(arithmetic_profile_class));
    assign swg_exp_ready = swg_exp_owner && er;
    assign swg_exp_result_valid = swg_exp_owner && eo;
    assign swg_exp_result = ez;
    assign swg_exp_error = ee;
    att_expf_seq expseq(.clk(clk),.reset(reset),
        .abort_request(swg_exp_abort),
        .in_valid(swg_exp_owner ? swg_exp_valid : ev),.in_ready(er),
        .in_bits(swg_exp_owner ? swg_exp_input : difference),
        .out_valid(eo),.out_ready(swg_exp_owner ? swg_exp_result_ready : eor),.out_bits(ez),
        .out_error(ee),.op_valid(exv),.op_ready(exr),.op_code(exc),
        .op_a(exa),.op_b(exb),.op_c(excarg),.result_valid(exrv),
        .result_ready(exrr),.result_bits(exz),.result_error(exerr),
        .profile_class(arithmetic_profile_class),.profile_words(exp_profile));
    assign busy=state!=IDLE;
    assign read_valid=!reset && (state==KREAD || state==VREAD);
    assign response_ready=!reset && (state==KWAIT || state==VWAIT);
    assign read_address=32'hbfa00000+layer_q*32'd589824+t*32'd1152+qi*4+
        ((state==VREAD || state==VWAIT) ? 32'd294912 : 0);
    assign output_valid=!reset && state==EMIT;
    assign output_index=qi;
    assign output_bits=accum[dim];
    
    // Performance counter events (LIA-37)
    logic [7:0] event_fire;
    assign event_fire[0] = read_valid && read_ready;          // K/V read requests
    assign event_fire[1] = response_valid && response_ready;  // K/V read responses
    assign event_fire[2] = av && ar && ac == 7;               // MUL requests
    assign event_fire[3] = av && ar && ac != 7;               // ADD requests
    assign event_fire[4] = ev && er;                          // expf requests
    assign event_fire[5] = dv && dr;                          // div requests
    assign event_fire[6] = av && !ar;                         // ALU stall cycles
    assign event_fire[7] = read_valid && !read_ready;         // Memory stall cycles
    always_comb begin
        av=0;ac=6;aa=0;ab=0;rr=0;
        ev=state==EXP_REQ;eor=state==EXP_WAIT;
        dv=state==SCALE_REQ || state==NORM_REQ;
        do_ready=state==SCALE_WAIT || state==NORM_WAIT;
        da=state==SCALE_REQ ? score : score_read;
        db=state==SCALE_REQ ? score_scale : sum;
        case(state)
        MUL_REQ: begin av=1;ac=7;aa={32'b0,query_read};ab={32'b0,operand};end
        ADD_REQ: begin av=1;aa={32'b0,score};ab={32'b0,product};end
        EXP_SUB_REQ: begin av=1;aa={32'b0,score_read};ab={32'b0,~maximum[31],maximum[30:0]};end
        SUM_REQ: begin av=1;aa={32'b0,sum};ab={32'b0,score_read};end
        VMUL_REQ: begin av=1;ac=7;aa={32'b0,score_read};ab={32'b0,operand};end
        VADD_REQ: begin av=1;aa={32'b0,accum_read};ab={32'b0,product};end
        MUL_WAIT,ADD_WAIT,EXP_SUB_WAIT,SUM_WAIT,VMUL_WAIT,VADD_WAIT:rr=1;
        default:begin end
        endcase
    end
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            state<=IDLE;done<=0;error<=0;head<=0;layer_q<=0;pos_q<=0;
            t<=0;dim<=0;score<=0;maximum<=0;sum<=0;operand<=0;product<=0;difference<=0;
            score_read<=0;accum_read<=0;
            // Performance counters (LIA-37)
            cycle_count <= 32'b0;
            for (int i = 0; i < 8; i++) event_counts[i] <= 32'b0;
        end else begin
            done<=0;
            
            // Performance counters: update when busy and not saturated (LIA-37)
            if (busy && cycle_count != 32'hFFFF_FFFF) begin
                cycle_count <= cycle_count + 32'd1;
                for (int i = 0; i < 8; i++) begin
                    if (event_fire[i])
                        event_counts[i] <= event_counts[i] + 32'd1;
                end
            end
            
            // Clear counters on start (LIA-37)
            if (start) begin
                cycle_count <= 32'b0;
                for (int i = 0; i < 8; i++) event_counts[i] <= 32'b0;
            end
            
            if(arithmetic_fault) begin
                error<=1;state<=FINISH;
            end else case(state)
            IDLE:if(start) begin
                error<=layer>=6;layer_q<=layer;pos_q<=position;
                head<=0;t<=0;dim<=0;score<=0;sum<=0;maximum<=0;
                for(k=0;k<48;k=k+1) accum[k]<=0;
                state<=layer>=6 ? FINISH : KREAD;
            end
            KREAD:if(read_ready) state<=KWAIT;
            VREAD:if(read_ready) state<=VWAIT;
            KWAIT,VWAIT:if(response_valid) begin
                if(response_error || response_bits[30:23]==255) begin error<=1;state<=FINISH;end
                else begin
                    operand<=response_bits;
                    if(state==VWAIT) score_read<=scores[t];
                    state<=state==KWAIT ? MUL_REQ : VMUL_REQ;
                end
            end
            MUL_REQ:if(ar) state<=MUL_WAIT;
            MUL_WAIT:if(rv) begin product<=az[31:0];state<=ADD_REQ;end
            ADD_REQ:if(ar) state<=ADD_WAIT;
            ADD_WAIT:if(rv) begin
                score<=az[31:0];
                if(dim==47) state<=SCALE_REQ;
                else begin dim<=dim+1'b1;state<=KREAD;end
            end
            SCALE_REQ:if(dr) state<=SCALE_WAIT;
            SCALE_WAIT:if(do_valid) begin
                scores[t]<=dz;
                if(t==0 || greater(dz,maximum)) maximum<=dz;
                dim<=0;score<=0;
                if(t==pos_q) begin t<=0;sum<=0;state<=EXP_LOAD;end
                else begin t<=t+1'b1;state<=KREAD;end
            end
            EXP_LOAD:begin score_read<=scores[t];state<=EXP_SUB_REQ;end
            EXP_SUB_REQ:if(ar) state<=EXP_SUB_WAIT;
            EXP_SUB_WAIT:if(rv) begin difference<=az[31:0];state<=EXP_REQ;end
            EXP_REQ:if(er) state<=EXP_WAIT;
            // Forward the newly written value: reading scores here would see
            // the old scaled score because these are nonblocking assignments.
            EXP_WAIT:if(eo) begin scores[t]<=ez;score_read<=ez;state<=SUM_REQ;end
            SUM_REQ:if(ar) state<=SUM_WAIT;
            SUM_WAIT:if(rv) begin
                sum<=az[31:0];
                if(t==pos_q) begin t<=0;state<=NORM_LOAD;end
                else begin t<=t+1'b1;state<=EXP_LOAD;end
            end
            NORM_LOAD:begin score_read<=scores[t];state<=NORM_REQ;end
            NORM_REQ:if(dr) state<=NORM_WAIT;
            NORM_WAIT:if(do_valid) begin
                scores[t]<=dz;
                if(t==pos_q) begin t<=0;dim<=0;state<=VREAD;end
                else begin t<=t+1'b1;state<=NORM_LOAD;end
            end
            VMUL_REQ:if(ar) state<=VMUL_WAIT;
            VMUL_WAIT:if(rv) begin
                product<=az[31:0];accum_read<=accum[dim];state<=VADD_REQ;
            end
            VADD_REQ:if(ar) state<=VADD_WAIT;
            VADD_WAIT:if(rv) begin
                accum[dim]<=az[31:0];
                if(dim==47) begin
                    dim<=0;
                    if(t==pos_q) state<=EMIT;
                    else begin t<=t+1'b1;state<=VREAD;end
                end else begin dim<=dim+1'b1;state<=VREAD;end
            end
            EMIT:if(output_ready) begin
                if(dim!=47) dim<=dim+1'b1;
                else if(head==5) state<=FINISH;
                else begin
                    head<=head+1'b1;dim<=0;t<=0;score<=0;maximum<=0;sum<=0;
                    for(k=0;k<48;k=k+1) accum[k]<=0;
                    state<=KREAD;
                end
            end
            FINISH:begin done<=1;state<=IDLE;end
            default:state<=IDLE;
            endcase
        end
    end
endmodule
