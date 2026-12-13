// Fixed-program sampler. Shares the existing FP32/exp units and AXI manager.
// Register and instruction storage are synchronous M20K; no host program port.
module smp_engine (
    input wire clk, reset, start, ctrl_start,
    output logic ctrl_active, nested_sample, sample_commit, rejected,
    output wire numeric_wait,
    output wire extension_valid,
    output wire [7:0] extension_opcode,
    output logic [31:0] extension_index,
    output wire [31:0] extension_value,
    input wire extension_ready, extension_error,
    input wire [31:0] extension_data,
    output logic done,
    output wire [31:0] error,
    output wire cfg_read,
    output wire [1:0] cfg_index,
    input wire [31:0] state_read_data,
    output wire state_write,
    output wire [2:0] state_index,
    output wire [31:0] state_data,
    output wire [31:0] debug_pc,
    output wire profile_clear, profile_event, profile_finish,
    output wire [5:0] profile_index,
    output wire op_valid, op_div, output wire [2:0] op_code,
    output wire [31:0] op_a, op_b, input wire op_ready,
    input wire result_valid, output wire result_ready,
    input wire [31:0] result_bits, input wire result_error,
    output wire exp_owner, exp_valid, exp_abort, output wire [31:0] exp_input,
    input wire exp_ready, exp_result_valid,
    output wire exp_result_ready, input wire [31:0] exp_result, input wire exp_error,
    output wire [31:0] araddr, awaddr, output wire arvalid, awvalid, wvalid,
    output wire [7:0] arlen, awlen, output wire wlast,
    input wire arready, awready, wready, rvalid, rlast, bvalid,
    input wire [127:0] rdata, input wire [1:0] rresp, bresp,
    input wire rid_bad, bid_bad,
    output wire rready, bready, output wire [127:0] wdata, output wire [15:0] wstrb
);
    localparam [7:0] HALT=0, LI=1, ADD=2, SUB=3, AND_=4, OR_=5, XOR_=6,
        SHL=7, SHR=8, MULLO=9, MULHI=10, LD=11, ST=12, BEQ=13, BNE=14,
        BLTU=15, BGEU=16, BFGT=17, FADD=18, FMUL=19, FDIV=20, EXP=21,
        CFG=22, OUT_=23, FAIL=24, FINITE=25, CFGW=26, GEMV=27, XREAD=28, CSRR=29, CSRW=30,
        SAMPLE=31, RESULT=32, MARK=33, PUBLISH=34, INFO=35, REJECT=36, CALL=37, RET=38,
        BCOPY=39, BFILL=40, BCHECK=41, ITERATE=42;
    typedef enum logic [5:0] {IDLE,FETCH,FETCH_WAIT,DECODE,READ_WAIT,EXEC,
        WRITEBACK,FP_SEND,FP_WAIT,EXP_SEND,EXP_WAIT,READ_ADDR,READ_DATA,
        WRITE_DATA,WRITE_RESP,FINISH,SHIFT,CFG_WAIT,EXT_WAIT,SAMPLE_RETURN,ADDRESS_WAIT,ADDRESS_CHECK,
        BLOCK_VALIDATE,BLOCK_PREP,BLOCK_READ_ADDR,BLOCK_READ_DATA,BLOCK_READ_CHECK,
        BLOCK_WRITE_PREFETCH,BLOCK_WRITE_DATA,BLOCK_WRITE_AWAIT,BLOCK_WRITE_RESP,BLOCK_ADVANCE,
        ITER_READ_CHECK,ITER_VALUE_CHECK,ITER_STORE,ITER_NEXT,ITER_FINISH,OPERAND_CAPTURE,
        ITER_CACHE_READ,ITER_DRAIN} state_t;
    state_t state;
    logic [11:0] pc, sample_return_pc;
    logic [11:0] return_pc [0:1];
    logic [1:0] call_depth;
    wire [63:0] instruction;
    logic [7:0] opcode;
    logic [4:0] rd,ra,rb;
    logic [31:0] imm;
    (* dont_retime *) logic cfg_index_valid;
    logic [31:0] a_read,b_read,write_value;
    logic [31:0] a_operand,b_operand;
    (* ramstyle="M20K" *) logic [31:0] registers_a [0:31];
    (* ramstyle="M20K" *) logic [31:0] registers_b [0:31];
    wire [31:0] a=a_operand;
    wire [31:0] b=b_operand;
    logic [4:0] shift_remaining;
    logic aw_sent,w_sent,read_bad;
    logic [7:0] error_q;
    logic [1:0] iter_mode,iter_stage;
    logic [14:0] iter_index,iter_count;
    logic [31:0] iter_value,iter_accumulator;
    typedef enum logic [2:0] {AHEAD_EMPTY,AHEAD_SUB_SEND,AHEAD_SUB_WAIT,AHEAD_CHECK,
        AHEAD_EXP_SEND,AHEAD_EXP_WAIT,AHEAD_BYPASS} ahead_t;
    ahead_t ahead_state;
    logic [31:0] ahead_value;
    logic ahead_fp_pending, iter_fp_pending;
    logic [1:0] iter_exp_pending;
    wire iter_active=opcode==ITERATE;
    wire iter_pipeline=iter_active && iter_mode==1;
    wire ahead_bad=ahead_state==AHEAD_CHECK && ahead_value!=32'hff800000 &&
        (ahead_value[30:23]==8'hff || (!ahead_value[31] && ahead_value[30:0]!=0));
    wire ahead_fp_fault=ahead_fp_pending && result_valid && result_error;
    wire iter_exp_fault=iter_pipeline && exp_result_valid &&
        (exp_error || exp_result[30:23]==8'hff);
    wire iter_bus_fault=iter_pipeline && state==WRITE_RESP && bvalid && (bresp!=0 || bid_bad);
    wire pipeline_fault=ahead_bad || ahead_fp_fault || iter_exp_fault || iter_bus_fault;
    wire ahead_ready=ahead_state==AHEAD_EXP_WAIT || ahead_state==AHEAD_BYPASS;
    wire iter_merge_write=iter_active && !iter_mode[0];
    wire [31:0] iter_read_address=(iter_mode==0 ? 32'hbf000040 : 32'hbf020040)+
        {15'b0,iter_index,2'b0};
    wire [31:0] iter_write_address=iter_mode==3 ?
        32'hbf040040+{14'b0,iter_count,3'b0}+{29'b0,iter_stage[0],2'b0} :
        32'hbf020040+{15'b0,iter_index,2'b0};
    wire iter_greater=(iter_value[30:0]==0 && iter_accumulator[30:0]==0) ? 1'b0 :
        iter_value[31]!=iter_accumulator[31] ? !iter_value[31] :
        iter_value[31] ? iter_value<iter_accumulator : iter_value>iter_accumulator;
    logic [31:0] block_source,block_destination,block_pattern;
    logic [13:0] block_remaining;
    logic [4:0] block_beats;
    logic [3:0] block_index;
    logic [1:0] block_mode;
    logic block_precheck,block_permission_second,block_read_second;
    logic block_read_last,block_read_bad;
    logic [7:0] block_error;
    logic [127:0] block_read_value,block_buffer_q;
    (* ramstyle="M20K" *) logic [127:0] block_buffer [0:15];
    wire block_opcode=opcode==BCOPY || opcode==BFILL || opcode==BCHECK;
    wire block_two_ranges=opcode==BCOPY || (opcode==BCHECK && block_mode==2);
    wire block_final_beat={1'b0,block_index}+5'd1==block_beats;
    wire block_write_phase=state==BLOCK_WRITE_PREFETCH || state==BLOCK_WRITE_DATA ||
        state==BLOCK_WRITE_AWAIT;
    wire [31:0] block_range_base=block_permission_second ? block_destination : block_source;
    wire [31:0] block_other_base=block_permission_second ? block_source : block_destination;
    wire [32:0] block_range_end={1'b0,block_range_base}+{15'b0,block_remaining,4'b0};
    wire block_input_alias=block_range_base>=32'hbf000040 && block_range_end<=33'h0bf01f440;
    wire [31:0] block_permission_base=block_input_alias ? block_range_base-32'h04bf0000 : block_range_base;
    wire [32:0] block_permission_end=block_input_alias ? block_range_end-33'h004bf0000 : block_range_end;
    wire block_permission_write=opcode==BFILL || (opcode==BCOPY && block_permission_second);
    wire [8:0] block_source_page=9'd256-{1'b0,block_source[11:4]};
    wire [8:0] block_destination_page=9'd256-{1'b0,block_destination[11:4]};
    logic [4:0] block_next_beats;
    always_comb begin
        block_next_beats=block_remaining<14'd16 ? block_remaining[4:0] : 5'd16;
        if(block_source_page<{4'b0,block_next_beats}) block_next_beats=block_source_page[4:0];
        if(block_two_ranges && block_destination_page<{4'b0,block_next_beats})
            block_next_beats=block_destination_page[4:0];
    end
    wire [127:0] block_pattern_value={
        b^(block_pattern+32'hdaa66d2b),b^(block_pattern+32'h3c6ef372),
        b^(block_pattern+32'h9e3779b9),b^block_pattern};
    wire [127:0] block_expected=block_mode==2 ? block_buffer_q :
        block_mode==1 ? block_pattern_value : {4{b}};
    wire block_finite_bad=block_read_value[30:23]==8'hff || block_read_value[62:55]==8'hff ||
        block_read_value[94:87]==8'hff || block_read_value[126:119]==8'hff;
    wire block_check_bad=opcode==BCHECK && (block_mode!=2 || block_read_second) &&
        block_read_value!=block_expected;
    wire [7:0] block_beat_error=block_read_bad ? 8'd9 :
        (opcode==BCOPY && block_finite_bad) ? 8'd6 :
        block_check_bad ? (block_precheck ? 8'd64 : 8'd66) : 8'd0;
    wire [7:0] block_next_error=(block_error==9 || block_beat_error==9) ? 8'd9 :
        block_error!=0 ? block_error : block_beat_error;
    always_ff @(posedge clk) begin
        block_buffer_q<=block_buffer[block_index];
        if((state==BLOCK_READ_DATA || (state==READ_DATA && iter_active)) && rvalid)
            block_read_value<=rdata;
        else if(state==ITER_STORE && iter_merge_write)
            block_read_value<={iter_value,block_read_value[127:32]};
        else if(state==ITER_NEXT && iter_active && !iter_merge_write)
            block_read_value<={block_read_value[31:0],block_read_value[127:32]};
        if(state==BLOCK_READ_DATA && rvalid) begin
            block_read_last<=rlast;
            block_read_bad<=rresp!=0 || rid_bad || rlast!=block_final_beat;
        end
        if(state==BLOCK_READ_CHECK &&
            (opcode==BCOPY || (block_mode==2 && !block_read_second)))
            block_buffer[block_index]<=block_read_value;
    end
    assign error={24'b0,error_q};
    wire [2:0] instruction_phase;
    logic [2:0] waiting_phase;
    wire [2:0] current_phase=(state==FETCH || state==FETCH_WAIT || state==DECODE ||
        state==READ_WAIT || state==OPERAND_CAPTURE || state==EXEC) ? instruction_phase : waiting_phase;
    wire [2:0] profile_category=iter_pipeline && state==EXP_WAIT && ahead_state==AHEAD_SUB_SEND ?
        (op_ready ? 3'd1 : 3'd2) :
        iter_pipeline && state==EXP_WAIT && ahead_state==AHEAD_SUB_WAIT ? 3'd3 :
        iter_pipeline && state==EXP_WAIT && ahead_state==AHEAD_EXP_SEND ? (exp_ready ? 3'd4 : 3'd5) :
        state==ITER_CACHE_READ ? 3'd0 :
        state==FP_SEND ? (op_ready ? 3'd1 : 3'd2) :
        state==FP_WAIT ? 3'd3 : state==EXP_SEND ? (exp_ready ? 3'd4 : 3'd5) :
        state==EXP_WAIT ? 3'd6 : (state==READ_ADDR || state==READ_DATA ||
        state==WRITE_DATA || state==WRITE_RESP || state==ADDRESS_WAIT || state==ADDRESS_CHECK) ? 3'd7 : 3'd0;
    assign profile_clear=(state==IDLE && (start || ctrl_start)) ||
        (state==EXEC && opcode==SAMPLE && ctrl_active && !nested_sample);
    assign profile_event=state!=IDLE && state!=FINISH && (!ctrl_active || nested_sample);
    assign profile_finish=state==EXEC && opcode==HALT && (!ctrl_active || nested_sample);
    assign profile_index={current_phase,profile_category};
    smp_rom u_rom(.clk(clk),.address(pc),.q(instruction),.profile_phase(instruction_phase));
    always_ff @(posedge clk or posedge reset) begin
        if(reset) waiting_phase<=0;
        else if(state==EXEC) waiting_phase<=instruction_phase;
    end
    always_ff @(posedge clk) begin
        a_read<=registers_a[ra]; b_read<=registers_b[rb];
        if(state==OPERAND_CAPTURE) begin
            a_operand<=ra==0 ? 32'b0 : a_read;
            b_operand<=rb==0 ? 32'b0 : b_read;
        end
        if(state==WRITEBACK && rd!=0) begin
            registers_a[rd]<=write_value; registers_b[rd]<=write_value;
        end
    end
    // Integer branch and finite FP comparison share the subtract carry chain.
    // IEEE +/- zero compare equal. FINITE is explicit in the immutable ROM.
    wire equal_operands=a==b;
    wire integer_sub=opcode==SUB || opcode==BLTU || opcode==BGEU || opcode==BFGT;
    wire [31:0] integer_b=(opcode==LD || opcode==ST) ? imm : b;
    wire [32:0] integer_extended={1'b0,a}+{1'b0,(integer_b^{32{integer_sub}})}+integer_sub;
    wire [31:0] integer_sum=integer_extended[31:0];
    wire [31:0] logical_result=((a&b)&{32{opcode!=XOR_}}) |
        ((a^b)&{32{opcode!=AND_}});
    wire unsigned_less=!integer_extended[32];
    wire fp_greater = (a[30:0]==0 && b[30:0]==0) ? 1'b0 :
        a[31]!=b[31] ? !a[31] : a[31] ? unsigned_less : (!unsigned_less && !equal_operands);
    wire [31:0] effective_address=integer_sum;
    wire vector_range=effective_address[16:0]>=17'h40 && effective_address[16:0]<17'h1f440;
    wire pair_range=effective_address[17:0]>=18'h40 && effective_address[17:0]<18'h3e840;
    wire input_range=effective_address[19:17]==0 && vector_range;
    wire writable_range=(effective_address[19:17]==1 && vector_range) ||
        ((effective_address[19:18]==1 || effective_address[19:18]==2) && pair_range) ||
        (effective_address[19:7]==13'h1800 && effective_address[6]);
    wire sampler_address_ok=effective_address[31:20]==12'hbf0 && effective_address[1:0]==0 &&
        (writable_range || (opcode==LD && input_range));
    // Immutable program permissions. Guard areas are read-only; neither
    // reserved boot gaps nor model/KV payloads are generic writable scratch.
    // Exact prior whitelist, serialized through immutable M20K storage.
    // Bounds are 64-byte aligned; word alignment/carry is checked before scan.
    (* ramstyle="M20K" *) logic [52:0] permission_words [0:31];
    logic [52:0] permission_q;
    logic [4:0] permission_index;
    initial begin
        permission_words[0]=53'h1ba40106e90051; // ba401040..ba401440 RW
        permission_words[1]=53'h1ba40186e90065; // ba401840..ba401940 RW
        permission_words[2]=53'h1ba40206e90093; // ba402040..ba4024c0 RW
        permission_words[3]=53'h1ba40406e90161; // ba404040..ba405840 RW
        permission_words[4]=53'h1ba40606e901b1; // ba406040..ba406c40 RW
        permission_words[5]=53'h1ba40806e90231; // ba408040..ba408c40 RW
        permission_words[6]=53'h1ba41006e90bd1; // ba410040..ba42f440 RW
        permission_words[7]=53'h1ba43006e90c05; // ba430040..ba430140 RW
        permission_words[8]=53'h1bff0002ffc030; // bff00000..bff00c00 RW
        permission_words[9]=53'h1bff1002ffc460; // bff10000..bff11800 RW
        permission_words[10]=53'h1ba32a02e8d280; // ba32a000..ba34a000 RW
        permission_words[11]=53'h0ba40006e9000b; // ba400040..ba4002c0 R
        permission_words[12]=53'h0ba40042e90015; // ba400400..ba400540 R
        permission_words[13]=53'h0ba40082e90032; // ba400800..ba400c80 R
        permission_words[14]=53'h0ba40102e90052; // ba401000..ba401480 R
        permission_words[15]=53'h0ba40182e90066; // ba401800..ba401980 R
        permission_words[16]=53'h0ba40202e90094; // ba402000..ba402500 R
        permission_words[17]=53'h0ba40402e90162; // ba404000..ba405880 R
        permission_words[18]=53'h0ba40602e901b2; // ba406000..ba406c80 R
        permission_words[19]=53'h0ba40802e90232; // ba408000..ba408c80 R
        permission_words[20]=53'h0ba41002e90bd2; // ba410000..ba42f480 R
        permission_words[21]=53'h0ba43002e90c06; // ba430000..ba430180 R
        permission_words[22]=53'h0bfefffeffc031; // bfefffc0..bff00c40 R
        permission_words[23]=53'h0bff0ffeffc461; // bff0ffc0..bff11840 R
        permission_words[24]=53'h0b800002e00040; // b8000000..b8001000 R
        permission_words[25]=53'h0ba32902e8ca80; // ba329000..ba32a000 R
        permission_words[26]=53'h0ba34a02e8d2c0; // ba34a000..ba34b000 R
        permission_words[27]=53'h0ba8800aefd232; // ba880080..bbf48c80 R
        permission_words[28]=53'h0bc00002f00001; // bc000000..bc000040 R
        permission_words[29]=53'h0be32806f8ca02; // be328040..be328080 R
        permission_words[30]=53'h0bf9fffefe8000; // bf9fffc0..bfa00000 R
        permission_words[31]=53'h0bfd6002ff5801; // bfd60000..bfd60040 R
    end
    always_ff @(posedge clk) permission_q<=permission_words[permission_index];
    wire permission_match=write_value[31:6]>=permission_q[51:26] &&
        write_value[31:6]<permission_q[25:0] && (opcode==LD || permission_q[52]);
    wire block_permission_match=block_permission_base[31:6]>=permission_q[51:26] &&
        block_permission_end<={1'b0,permission_q[25:0],6'b0} &&
        (!block_permission_write || permission_q[52]);
    wire basic_address_ok=!integer_extended[32] && effective_address[1:0]==0;
    wire ctrl_input_range=effective_address>=32'hbf000040 && effective_address<32'hbf01f440;
    assign debug_pc={20'b0,pc};
    assign numeric_wait=ctrl_active && !nested_sample && opcode==GEMV && state==EXT_WAIT;
    assign extension_valid=state==EXT_WAIT;
    assign extension_opcode=opcode;
    assign extension_value=a;

    assign op_valid=!pipeline_fault && !(iter_pipeline && error_q!=0) && state!=ITER_DRAIN &&
        (state==FP_SEND || ahead_state==AHEAD_SUB_SEND);
    assign op_div=iter_active ? (iter_mode==0 || iter_mode==2) : opcode==FDIV;
    assign op_code=opcode==FMUL ? 3'd7 : 3'd6;
    assign op_a=ahead_state==AHEAD_SUB_SEND ? ahead_value :
        iter_active ? (iter_stage==2 ? iter_accumulator : iter_value) : a;
    assign op_b=ahead_state==AHEAD_SUB_SEND ? a :
        iter_active ? (iter_stage==2 ? iter_value : a) : b;
    assign result_ready=state==FP_WAIT || ahead_fp_pending || iter_fp_pending;
    assign exp_owner=state==EXP_SEND || state==EXP_WAIT || iter_pipeline;
    assign exp_abort=iter_pipeline && (state==ITER_DRAIN || pipeline_fault || error_q!=0);
    assign exp_valid=!pipeline_fault && !(iter_pipeline && error_q!=0) && state!=ITER_DRAIN &&
        (state==EXP_SEND || ahead_state==AHEAD_EXP_SEND);
    assign exp_input=ahead_state==AHEAD_EXP_SEND ? ahead_value : iter_active ? iter_value : a;
    assign exp_result_ready=(state==ITER_DRAIN && iter_exp_pending!=0) ||
        (state==EXP_WAIT && (!iter_pipeline || iter_index[1:0]==3 || ahead_ready || iter_exp_fault));
    // write_value holds the effective address for the complete AXI transaction.
    // ra/rb and register RAM outputs remain unchanged until the next DECODE.
    assign araddr=iter_active ? {iter_read_address[31:4],4'b0} :
        block_opcode ? (block_read_second ? block_destination : block_source) :
        {write_value[31:4],4'b0};
    assign awaddr=iter_active ? {iter_write_address[31:4],4'b0} :
        block_opcode ? (opcode==BFILL ? block_source : block_destination) :
        {write_value[31:4],4'b0};
    assign arlen=block_opcode ? {3'b0,block_beats}-8'd1 : 8'd0;
    assign awlen=arlen;
    assign arvalid=state==READ_ADDR || state==BLOCK_READ_ADDR;
    assign rready=state==READ_DATA || state==BLOCK_READ_DATA;
    assign awvalid=(state==WRITE_DATA || block_write_phase) && !aw_sent;
    assign wvalid=(state==WRITE_DATA && !w_sent) || state==BLOCK_WRITE_DATA;
    assign bready=state==WRITE_RESP || state==BLOCK_WRITE_RESP;
    assign wdata=iter_merge_write ? block_read_value :
        iter_active ? {4{iter_mode==3 && iter_stage[0] ? {17'b0,iter_index} : iter_value}} :
        opcode==BCOPY ? block_buffer_q : {4{b}};
    assign wstrb=(block_opcode || iter_merge_write) ? 16'hffff :
        16'h000f << {iter_active ? iter_write_address[3:2] : write_value[3:2],2'b0};
    assign wlast=!block_opcode || block_final_beat;
    // Keep datapath updates outside the control-state case. Each select is
    // mutually exclusive, so the data mux has no nested state/opcode priority.
    wire exec_cycle=state==EXEC;
    wire select_imm=exec_cycle && opcode==LI;
    wire select_integer=exec_cycle && (opcode==ADD || opcode==SUB ||
        ((opcode==LD || opcode==ST) && basic_address_ok));
    wire select_logic=exec_cycle && (opcode==AND_ || opcode==OR_ || opcode==XOR_);
    wire select_operand=exec_cycle && (opcode==SHL || opcode==SHR);
    wire select_cfg=state==CFG_WAIT;
    wire select_shift=state==SHIFT && shift_remaining!=0;
    wire select_fp=state==FP_WAIT && result_valid && !result_error;
    wire select_exp=state==EXP_WAIT && exp_result_valid && !exp_error;
    wire select_read=state==READ_DATA && rvalid && rlast && !read_bad && rresp==0 && !rid_bad;
    wire select_extension=state==EXT_WAIT && extension_ready && !extension_error;
    wire select_zero=exec_cycle && opcode==EXP && a==32'hff800000;
    wire select_iterator=state==ITER_FINISH;
    assign cfg_read=exec_cycle && opcode==CFG && cfg_index_valid;
    assign cfg_index=imm[1:0];
    assign state_write=exec_cycle && opcode==OUT_ && imm<=7;
    assign state_index=imm[2:0];
    assign state_data=a;
    wire [31:0] shifted_value=opcode==SHL ? {write_value[30:0],1'b0} : {1'b0,write_value[31:1]};
    wire [1:0] read_lane_index=iter_active ? iter_read_address[3:2] : write_value[3:2];
    wire [31:0] read_lane=rdata[read_lane_index*32 +:32];
    wire write_enable=select_imm || select_integer || select_logic || select_operand ||
        select_cfg || select_shift || select_fp || select_exp || select_read || select_zero || select_extension ||
        select_iterator;
    wire [31:0] write_data=({32{select_imm}} & imm) |
        ({32{select_integer}} & integer_sum) | ({32{select_logic}} & logical_result) |
        ({32{select_operand}} & a) | ({32{select_cfg}} & state_read_data) |
        ({32{select_shift}} & shifted_value) | ({32{select_fp}} & result_bits) |
        ({32{select_exp}} & exp_result) | ({32{select_read}} & read_lane) |
        ({32{select_extension}} & extension_data) |
        ({32{select_iterator}} & (iter_mode==3 ? {17'b0,iter_count} : iter_accumulator));
    always_ff @(posedge clk or posedge reset) begin
        if(reset) write_value<=0;
        else if(write_enable) write_value<=write_data;
    end
    // OUT writes only the inactive RAM bank. The top-level successful done
    // switches one bank bit, atomically committing results and the full RNG.
    task automatic fault(input logic [31:0] code);
        begin error_q<=code[7:0]; state<=iter_pipeline ? ITER_DRAIN : FINISH; end
    endtask
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            state<=IDLE; done<=0; pc<=0; opcode<=0; rd<=0; ra<=0; rb<=0;imm<=0;cfg_index_valid<=1;
            shift_remaining<=0; error_q<=0;
            aw_sent<=0;w_sent<=0;read_bad<=0;
            ctrl_active<=0;nested_sample<=0;sample_commit<=0;rejected<=0;
            sample_return_pc<=0;extension_index<=0;call_depth<=0;permission_index<=0;
            block_source<=0;block_destination<=0;block_pattern<=0;block_remaining<=0;
            block_beats<=1;block_index<=0;block_mode<=0;block_precheck<=0;
            block_permission_second<=0;block_read_second<=0;block_error<=0;
            iter_mode<=0;iter_stage<=0;iter_index<=0;iter_count<=0;
            iter_value<=0;iter_accumulator<=0;
            ahead_state<=AHEAD_EMPTY;ahead_value<=0;ahead_fp_pending<=0;iter_fp_pending<=0;iter_exp_pending<=0;
        end else begin
            done<=0;sample_commit<=0;
            if(block_write_phase && awready) aw_sent<=1;
            case(state)
                IDLE: if(start || ctrl_start) begin
                    error_q<=0;pc<=ctrl_start ? 12'd512 : 12'd0;state<=FETCH;
                    ctrl_active<=ctrl_start;nested_sample<=0;rejected<=0;call_depth<=0;
                end
                FETCH: state<=FETCH_WAIT;
                FETCH_WAIT: state<=DECODE;
                DECODE: begin
                    opcode<=instruction[63:56];rd<=instruction[55:51];
                    ra<=instruction[50:46];rb<=instruction[45:41];
                    imm<=instruction[31:0];
                    cfg_index_valid<=instruction[31:2]==0;
                    state<=READ_WAIT;
                end
                READ_WAIT: state<=OPERAND_CAPTURE;
                OPERAND_CAPTURE: state<=EXEC;
                EXEC: begin
                    pc<=pc+1'b1; state<=FETCH;
                    case(opcode)
                        // Only the top-level successful done commits these
                        // private pending RNG outputs to the architectural CSR.
                        HALT: if(nested_sample) begin
                            sample_commit<=1;nested_sample<=0;pc<=sample_return_pc;state<=SAMPLE_RETURN;
                        end else state<=FINISH;
                        SAMPLE: if(!ctrl_active || nested_sample) fault(5); else begin
                            sample_return_pc<=pc+1'b1;pc<=0;nested_sample<=1;
                        end
                        CALL: if(!ctrl_active || nested_sample || call_depth>=2 || imm<512 || imm>=4096)
                            fault(5);else begin
                                return_pc[call_depth[0]]<=pc+1'b1;call_depth<=call_depth+1'b1;pc<=imm[11:0];
                            end
                        RET: if(!ctrl_active || nested_sample || call_depth==0) fault(5);else begin
                            pc<=return_pc[call_depth==2];call_depth<=call_depth-1'b1;
                        end
                        REJECT: if(!ctrl_active || nested_sample) fault(5); else begin
                            rejected<=1;fault(imm);
                        end
                        CFGW,GEMV,XREAD,CSRR,CSRW,RESULT,MARK,PUBLISH,INFO:
                            if(!ctrl_active || nested_sample) fault(5); else begin
                                extension_index<=(opcode==INFO && imm==32'hffffffff) ? a : imm;state<=EXT_WAIT;
                            end
                        LI,ADD,SUB,AND_,OR_,XOR_:state<=WRITEBACK;
                        SHL,SHR: begin shift_remaining<=imm[4:0];state<=SHIFT;end
                        // Former multiplier opcodes remain reserved and fail;
                        // immutable RNG program now uses exact shift/add loops.
                        MULLO,MULHI: fault(32'd5);
                        LD,ST: if(!basic_address_ok) fault(32'd4); else begin
                            read_bad<=0;aw_sent<=0;w_sent<=0;
                            if(sampler_address_ok || (ctrl_active && !nested_sample && ctrl_input_range))
                                state<=opcode==LD ? READ_ADDR : WRITE_DATA;
                            else if(ctrl_active && !nested_sample) begin
                                permission_index<=0;state<=ADDRESS_WAIT;
                            end else fault(32'd4);
                        end
                        BCOPY,BFILL,BCHECK:
                            if(!ctrl_active || nested_sample || imm[31:19]!=0 ||
                                imm[15:0]==0 || imm[1:0]!=0 ||
                                (opcode!=BCHECK && imm[18:16]!=0) ||
                                (opcode==BCHECK && (imm[17:16]==3 ||
                                    (imm[18] && imm[17:16]!=0)))) fault(5);
                            else begin
                                block_source<=a;block_destination<=b;block_remaining<=imm[15:2];
                                block_mode<=imm[17:16];block_precheck<=imm[18];
                                block_permission_second<=0;block_pattern<=0;state<=BLOCK_VALIDATE;
                            end
                        BEQ,BNE,BLTU,BGEU,BFGT: begin
                            if(imm>=4096 || ((!ctrl_active || nested_sample) && imm>=512)) fault(32'd5);
                            else if ((opcode==BEQ && equal_operands) || (opcode==BNE && !equal_operands) ||
                                (opcode==BLTU && unsigned_less) || (opcode==BGEU && !unsigned_less) ||
                                (opcode==BFGT && fp_greater)) pc<=imm[11:0];
                        end
                        FADD,FMUL,FDIV: state<=FP_SEND;
                        ITERATE:if((ctrl_active && !nested_sample) || imm>3) fault(5);
                            else begin
                                iter_mode<=imm[1:0];iter_stage<=0;iter_index<=0;iter_count<=0;
                                ahead_state<=AHEAD_EMPTY;
                                iter_accumulator<=imm==0 ? 32'hff7fffff : 32'b0;
                                read_bad<=0;state<=READ_ADDR;
                            end
                        EXP: if(a==32'hff800000) state<=WRITEBACK;
                             else if(a[30:23]==8'hff || (!a[31] && a[30:0]!=0)) fault(32'd6);
                             else state<=EXP_SEND;
                        CFG:if(imm>3) fault(32'd5);else state<=CFG_WAIT;
                        OUT_:if(imm>7) fault(32'd5);
                        FAIL:fault(imm);
                        FINITE:if(a[30:23]==8'hff) fault(32'd6);
                        default:fault(32'd5);
                    endcase
                end
                WRITEBACK:state<=FETCH;
                CFG_WAIT:state<=WRITEBACK;
                SHIFT:if(shift_remaining==0) state<=WRITEBACK;
                    else begin
                        shift_remaining<=shift_remaining-1'b1;
                    end
                FP_SEND:if(op_ready) state<=FP_WAIT;
                FP_WAIT:if(result_valid) begin
                    if(result_error) fault(32'd7);
                    else if(iter_active) begin
                        iter_value<=result_bits;
                        if(iter_stage==2) begin
                            iter_accumulator<=result_bits;state<=ITER_NEXT;
                        end else state<=ITER_VALUE_CHECK;
                    end
                    else state<=WRITEBACK;
                end
                EXP_SEND:if(exp_ready) state<=EXP_WAIT;
                EXP_WAIT:if(exp_result_valid && exp_result_ready) begin
                    if(exp_error) fault(32'd8);
                    else if(iter_active) begin iter_value<=exp_result;state<=ITER_VALUE_CHECK;end
                    else state<=WRITEBACK;
                end
                ADDRESS_WAIT:state<=ADDRESS_CHECK;
                ADDRESS_CHECK:if(block_opcode && block_permission_match) begin
                        if(block_two_ranges && !block_permission_second) begin
                            block_permission_second<=1;state<=BLOCK_VALIDATE;
                        end else state<=BLOCK_PREP;
                    end else if(!block_opcode && permission_match) state<=opcode==LD ? READ_ADDR : WRITE_DATA;
                    else if(permission_index==31) fault(32'd4);
                    else begin permission_index<=permission_index+1'b1;state<=ADDRESS_WAIT;end
                BLOCK_VALIDATE:if(block_range_base[3:0]!=0 || block_range_end[32] ||
                        (opcode==BCOPY && block_other_base>block_range_base &&
                            {1'b0,block_other_base}<block_range_end)) fault(4);
                    else begin permission_index<=0;state<=ADDRESS_WAIT;end
                BLOCK_PREP:begin
                    block_beats<=block_next_beats;block_index<=0;block_read_second<=0;
                    block_error<=0;aw_sent<=0;
                    state<=opcode==BFILL ? BLOCK_WRITE_DATA : BLOCK_READ_ADDR;
                end
                BLOCK_READ_ADDR:if(arready) state<=BLOCK_READ_DATA;
                BLOCK_READ_DATA:if(rvalid) state<=BLOCK_READ_CHECK;
                BLOCK_READ_CHECK:begin
                    block_error<=block_next_error;
                    if(opcode==BCHECK && block_mode==1) block_pattern<=block_pattern+32'h78dde6e4;
                    if(block_read_last) begin
                        if(block_next_error!=0) begin
                            if(block_next_error==64) rejected<=1;
                            fault({24'b0,block_next_error});
                        end else if(opcode==BCHECK && block_mode==2 && !block_read_second) begin
                            block_read_second<=1;block_index<=0;state<=BLOCK_READ_ADDR;
                        end else if(opcode==BCOPY) begin
                            block_index<=0;state<=BLOCK_WRITE_PREFETCH;
                        end else state<=BLOCK_ADVANCE;
                    end else begin
                        if(block_index!=15) block_index<=block_index+1'b1;
                        state<=BLOCK_READ_DATA;
                    end
                end
                BLOCK_WRITE_PREFETCH:state<=BLOCK_WRITE_DATA;
                BLOCK_WRITE_DATA:if(wready) begin
                    if(block_final_beat) state<=(aw_sent || awready) ? BLOCK_WRITE_RESP : BLOCK_WRITE_AWAIT;
                    else begin
                        block_index<=block_index+1'b1;
                        if(opcode==BCOPY) state<=BLOCK_WRITE_PREFETCH;
                    end
                end
                BLOCK_WRITE_AWAIT:if(awready) state<=BLOCK_WRITE_RESP;
                BLOCK_WRITE_RESP:if(bvalid) begin
                    if(bresp!=0 || bid_bad) fault(10);else state<=BLOCK_ADVANCE;
                end
                BLOCK_ADVANCE:if(block_remaining=={9'b0,block_beats}) state<=FETCH;
                    else begin
                        block_remaining<=block_remaining-{9'b0,block_beats};
                        block_source<=block_source+{23'b0,block_beats,4'b0};
                        if(block_two_ranges) block_destination<=block_destination+{23'b0,block_beats,4'b0};
                        state<=BLOCK_PREP;
                    end
                READ_ADDR:if(arready) state<=READ_DATA;
                READ_DATA:if(rvalid) begin
                    read_bad<=read_bad || rresp!=0 || rid_bad || !rlast;
                    if(rlast) begin
                        if(read_bad || rresp!=0 || rid_bad) fault(32'd9);
                        else if(iter_active) begin iter_value<=read_lane;state<=ITER_READ_CHECK;end
                        else state<=WRITEBACK;
                    end
                end
                WRITE_DATA:begin
                    if(awready) aw_sent<=1;
                    if(wready) w_sent<=1;
                    if((aw_sent || awready) && (w_sent || wready)) state<=WRITE_RESP;
                end
                WRITE_RESP:if(bvalid) begin
                    if(iter_pipeline && error_q!=0) state<=ITER_DRAIN;
                    else if(bresp!=0 || bid_bad) fault(32'd10);
                    else if(iter_active) begin
                        if(iter_mode==1) begin iter_stage<=2;state<=FP_SEND;end
                        else if(iter_mode==3 && iter_stage==0) begin iter_stage<=1;state<=ITER_STORE;end
                        else begin
                            if(iter_mode==3) iter_count<=iter_count+1'b1;
                            state<=ITER_NEXT;
                        end
                    end else state<=FETCH;
                end
                ITER_READ_CHECK:if(iter_mode==0 && iter_value[30:23]==8'hff) fault(6);
                    else if(iter_mode==3) state<=iter_value<a ? ITER_NEXT : ITER_STORE;
                    else state<=FP_SEND;
                ITER_VALUE_CHECK:if(iter_mode==1 && iter_stage==0) begin
                        iter_stage<=1;
                        if(iter_value==32'hff800000) begin iter_value<=0;state<=ITER_STORE;end
                        else if(iter_value[30:23]==8'hff || (!iter_value[31] && iter_value[30:0]!=0)) fault(6);
                        else state<=EXP_SEND;
                    end else if(iter_value[30:23]==8'hff) fault(6);
                    else begin
                        if(iter_mode==0 && iter_greater) iter_accumulator<=iter_value;
                        state<=ITER_STORE;
                    end
                ITER_STORE:if(iter_merge_write && iter_index[1:0]!=2'b11) state<=ITER_NEXT;
                    else begin aw_sent<=0;w_sent<=0;state<=WRITE_DATA;end
                ITER_CACHE_READ:begin iter_value<=block_read_value[31:0];state<=ITER_READ_CHECK;end
                ITER_NEXT:if(iter_index==15'd31999) state<=ITER_FINISH;
                    else begin
                        iter_index<=iter_index+1'b1;iter_stage<=0;read_bad<=0;
                        if(iter_pipeline && ahead_state==AHEAD_EXP_WAIT) begin
                            iter_stage<=1;state<=EXP_WAIT;ahead_state<=AHEAD_EMPTY;
                        end else if(iter_pipeline && ahead_state==AHEAD_BYPASS) begin
                            iter_stage<=1;iter_value<=0;state<=ITER_STORE;ahead_state<=AHEAD_EMPTY;
                        end else state<=iter_index[1:0]==2'b11 ? READ_ADDR : ITER_CACHE_READ;
                    end
                ITER_DRAIN:if(iter_exp_pending==0 && !ahead_fp_pending && !iter_fp_pending) begin
                    ahead_state<=AHEAD_EMPTY;state<=FINISH;
                end
                ITER_FINISH:state<=WRITEBACK;
                EXT_WAIT:if(extension_ready) begin
                    if(extension_error) fault(11);else state<=WRITEBACK;
                end
                SAMPLE_RETURN:state<=FETCH;
                FINISH:begin done<=1;state<=IDLE;ctrl_active<=0;nested_sample<=0;end
                default:fault(32'd5);
            endcase
            if(iter_pipeline) begin
                if(state==FP_SEND && op_valid && op_ready) iter_fp_pending<=1;
                if(iter_fp_pending && result_valid) iter_fp_pending<=0;
                case({exp_valid && exp_ready,exp_result_valid && exp_result_ready})
                    2'b10:iter_exp_pending<=iter_exp_pending+1'b1;
                    2'b01:iter_exp_pending<=iter_exp_pending-1'b1;
                    default:begin end
                endcase
                if(state==EXP_WAIT && ahead_state==AHEAD_EMPTY && iter_index[1:0]!=3 && !pipeline_fault) begin
                    ahead_value<=block_read_value[63:32];ahead_state<=AHEAD_SUB_SEND;
                end
                if(ahead_state==AHEAD_SUB_SEND && op_valid && op_ready) begin
                    ahead_fp_pending<=1;ahead_state<=AHEAD_SUB_WAIT;
                end
                if(ahead_fp_pending && result_valid) begin
                    ahead_fp_pending<=0;ahead_value<=result_bits;
                    ahead_state<=state==ITER_DRAIN ? AHEAD_EMPTY : AHEAD_CHECK;
                end
                if(ahead_state==AHEAD_CHECK && state!=ITER_DRAIN && !pipeline_fault)
                    ahead_state<=ahead_value==32'hff800000 ? AHEAD_BYPASS : AHEAD_EXP_SEND;
                if(ahead_state==AHEAD_EXP_SEND && exp_valid && exp_ready) ahead_state<=AHEAD_EXP_WAIT;
                if(pipeline_fault && error_q==0 && state!=ITER_DRAIN) begin
                    error_q<=ahead_fp_fault ? 8'd7 : iter_bus_fault ? 8'd10 :
                        (iter_exp_fault && exp_error) ? 8'd8 : 8'd6;
                    if(state!=WRITE_DATA && (state!=WRITE_RESP || bvalid)) state<=ITER_DRAIN;
                end
            end
        end
    end
endmodule
