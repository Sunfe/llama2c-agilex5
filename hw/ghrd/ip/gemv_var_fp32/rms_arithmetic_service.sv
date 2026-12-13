module rms_arithmetic_service (
    input logic clk, reset, rms_owner,
    input logic att_valid, att_div,
    input logic [2:0] att_opcode,
    input logic [63:0] att_a, att_b, att_c,
    output logic att_ready, att_result_valid,
    input logic att_result_ready,
    output logic [63:0] att_result,
    output logic att_error,
    input logic rms_valid, rms_div,
    input logic [2:0] rms_opcode,
    input logic [31:0] rms_a, rms_b,
    output logic rms_ready, rms_result_valid,
    input logic rms_result_ready,
    output logic [31:0] rms_result,
    output logic rms_error,
    output wire [2:0] profile_class
);
    wire outstanding;
    logic held, owner_q, owner_next, div_q, pipeline_q, drain_error;
    logic last_rms, grant_held, grant_rms;
    logic [1:0] pending_count;
    logic [63:0] result_q;
    logic error_q;
    logic request_valid, request_div, request_ready, force_precise;
    logic [2:0] request_opcode;
    logic [63:0] request_a, request_b, request_c;
    logic alu_ready, alu_valid, alu_error, div_ready, div_valid, div_error;
    logic [63:0] alu_result;
    logic [31:0] div_result;
    logic [8:0] product_exponent;
    (* dont_retime *) logic multiply_class_valid, multiply_force_precise;

    wire select_rms=grant_held ? grant_rms :
        rms_owner && rms_valid && (!att_valid || !last_rms);
    wire pipeline_request=!request_div && (request_opcode<3'd6 || force_precise);
    wire classification_ready=!select_rms || rms_div || rms_opcode!=3'd7 || multiply_class_valid;
    wire request_capacity=!outstanding || (pending_count==1 && pipeline_q && pipeline_request);
    wire request_accept=request_valid && request_ready;
    wire response_capture=outstanding && !held && (div_q ? div_valid : alu_valid);
    wire response_consume=held && (owner_q ? rms_result_ready : att_result_ready);
    wire response_error=response_capture && (div_q ? div_error : alu_error);
    assign outstanding=pending_count!=0;
    assign request_valid = !reset && classification_ready && request_capacity && !held && !drain_error && !response_error &&
        (select_rms ? rms_valid && rms_owner : att_valid);
    assign request_div = select_rms ? rms_div : att_div;
    assign request_opcode = select_rms ? rms_opcode : att_opcode;
    assign request_a = select_rms ? {32'b0,rms_a} : att_a;
    assign request_b = select_rms ? {32'b0,rms_b} : att_b;
    assign request_c = select_rms ? 64'b0 : att_c;
    assign product_exponent = {1'b0,rms_a[30:23]}+{1'b0,rms_b[30:23]};
    assign force_precise = select_rms && (rms_opcode==3'd7 ? multiply_force_precise :
        (rms_a[30:23]==0 || rms_b[30:23]==0 ||
         (rms_opcode==3'd6 && rms_a[31]!=rms_b[31])));
    assign request_ready = !reset && classification_ready && request_capacity && !held && !drain_error && !response_error &&
        (request_div ? div_ready : alu_ready);
    assign att_ready = !select_rms && request_ready;
    assign rms_ready = select_rms && request_ready;
    assign att_result_valid = !reset && held && !owner_q;
    assign rms_result_valid = !reset && held && owner_q;
    assign att_result = result_q;
    assign rms_result = result_q[31:0];
    assign att_error = error_q;
    assign rms_error = error_q;

    att_arithmetic alu (
        .clk(clk),.reset(reset),.in_valid(request_valid && !request_div),
        .in_ready(alu_ready),.force_precise(force_precise),.opcode(request_opcode),
        .in_a(request_a),.in_b(request_b),.in_c(request_c),
        .out_valid(alu_valid),.out_ready(outstanding && !div_q && !held),
        .out_bits(alu_result),.out_error(alu_error),.profile_class(profile_class)
    );
    att_fp32_div divider (
        .clk(clk),.reset(reset),.in_valid(request_valid && request_div),
        .in_ready(div_ready),.numerator(request_a[31:0]),.denominator(request_b[31:0]),
        .out_valid(div_valid),.out_ready(outstanding && div_q && !held),
        .out_bits(div_result),.out_error(div_error)
    );
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            pending_count<=0;held<=0;owner_q<=0;owner_next<=0;div_q<=0;pipeline_q<=0;drain_error<=0;
            last_rms<=0;grant_held<=0;grant_rms<=0;
            multiply_class_valid<=0;multiply_force_precise<=0;
            result_q<=0; error_q<=0;
        end else begin
            if(request_accept || drain_error || response_error || !rms_owner || !rms_valid ||
               rms_div || rms_opcode!=3'd7) multiply_class_valid<=0;
            else if(select_rms && !multiply_class_valid) begin
                multiply_class_valid<=1;
                multiply_force_precise<=rms_a[30:23]==0 || rms_b[30:23]==0 || product_exponent<=9'd128;
            end
            if(!grant_held && (att_valid || (rms_owner && rms_valid)) && !request_accept) begin
                grant_held<=1;grant_rms<=select_rms;
            end
            if(request_accept || drain_error || response_error) grant_held<=0;
            if(grant_held && !(grant_rms ? rms_valid && rms_owner : att_valid)) grant_held<=0;
            if(request_accept) last_rms<=select_rms;
            if(response_error) drain_error<=1;
            else if(!outstanding && !held) drain_error<=0;
            case({request_accept,response_consume})
                2'b10:pending_count<=pending_count+1'b1;
                2'b01:pending_count<=pending_count-1'b1;
                default:begin end
            endcase
            if(response_consume) owner_q<=owner_next;
            if(request_accept) begin
                if(!outstanding) begin
                    owner_q<=select_rms;div_q<=request_div;pipeline_q<=pipeline_request;
                end else owner_next<=select_rms;
            end
            if (outstanding && !held && (div_q ? div_valid : alu_valid)) begin
                result_q<=div_q ? {32'b0,div_result} : alu_result;
                error_q<=div_q ? div_error : alu_error;
                held<=1;
            end
            if(response_consume) held<=0;
        end
    end
endmodule
