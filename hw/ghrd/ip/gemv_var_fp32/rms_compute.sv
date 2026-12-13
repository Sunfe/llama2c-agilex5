module rms_compute (
    input logic clk, reset, start,
    input logic [3:0] bank,
    output logic busy, done, error,
    output logic [31:0] cycles, requests,
    output logic x_read, x_write,
    output logic [6:0] x_address,
    input logic [127:0] x_read_data,
    output logic [127:0] x_write_data,
    output logic [11:0] weight_address,
    input logic [31:0] weight_data,
    output logic op_valid, op_div,
    output logic [2:0] op_code,
    output logic [31:0] op_a, op_b,
    input logic op_ready, result_valid,
    output logic result_ready,
    input logic [31:0] result_bits,
    input logic result_error
);
    typedef enum logic [4:0] {
        IDLE,READ_X,WAIT_X,CAPTURE_X,SELECT_WORD,
        SQUARE_REQ,SQUARE_WAIT,SUM_REQ,SUM_WAIT,
        MEAN_REQ,MEAN_WAIT,EPS_REQ,EPS_WAIT,SQRT_REQ,SQRT_WAIT,
        INV_REQ,INV_WAIT,SCALE_REQ,SCALE_WAIT,WEIGHT_REQ,WEIGHT_WAIT,
        WRITE_X,FINISH,WAIT_WEIGHT
    } state_t;
    state_t state;
    logic [6:0] beat;
    logic [1:0] lane;
    logic scaling;
    logic [11:0] weight_base;
    logic [127:0] raw_beat, packed_beat;
    logic [31:0] operand, weight_q, sum, product, inverse;
    logic sqrt_ready, sqrt_valid, sqrt_error;
    logic [31:0] sqrt_bits;

    assign busy = state!=IDLE;
    assign x_address = beat;
    assign x_read = !reset && state==READ_X;
    assign x_write = !reset && state==WRITE_X;
    assign x_write_data = packed_beat;
    assign weight_address = weight_base+{3'b0,beat,lane};
    assign result_ready = !reset && (state==SQUARE_WAIT || state==SUM_WAIT ||
        state==MEAN_WAIT || state==EPS_WAIT || state==INV_WAIT ||
        state==SCALE_WAIT || state==WEIGHT_WAIT);
    rms_fp32_sqrt square_root (
        .clk(clk),.reset(reset),.in_valid(state==SQRT_REQ),.in_ready(sqrt_ready),
        .in_bits(sum),.out_valid(sqrt_valid),.out_ready(state==SQRT_WAIT),
        .out_bits(sqrt_bits),.out_error(sqrt_error)
    );
    always_comb begin
        op_valid=0; op_div=0; op_code=3'd7; op_a=0; op_b=0;
        case (state)
            SQUARE_REQ: begin op_valid=1; op_a=operand; op_b=operand; end
            SUM_REQ: begin op_valid=1; op_code=3'd6; op_a=sum; op_b=product; end
            MEAN_REQ: begin op_valid=1; op_div=1; op_a=sum; op_b=32'h43900000; end
            EPS_REQ: begin op_valid=1; op_code=3'd6; op_a=sum; op_b=32'h3727c5ac; end
            INV_REQ: begin op_valid=1; op_div=1; op_a=32'h3f800000; op_b=sum; end
            SCALE_REQ: begin op_valid=1; op_a=inverse; op_b=operand; end
            WEIGHT_REQ: begin op_valid=1; op_a=weight_q; op_b=product; end
            default: begin end
        endcase
        if (reset) op_valid=0;
    end
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            state<=IDLE; beat<=0; lane<=0; scaling<=0; weight_base<=0;
            raw_beat<=0; packed_beat<=0; operand<=0; weight_q<=0;
            sum<=0; product<=0; inverse<=0; done<=0; error<=0;
            cycles<=0; requests<=0;
        end else begin
            done<=0;
            if (busy && cycles!=32'hffffffff) cycles<=cycles+32'd1;
            if (op_valid && op_ready && requests!=32'hffffffff) requests<=requests+32'd1;
            if (result_valid && result_ready && (result_error || result_bits[30:23]==8'hff)) begin
                error<=1; state<=FINISH;
            end else case (state)
                IDLE: if (start) begin
                    beat<=0; lane<=0; scaling<=0; sum<=0; error<=0;
                    cycles<=0; requests<=0; weight_base<=12'(bank)*12'd288;
                    if (bank>=13) begin error<=1; state<=FINISH; end
                    else state<=READ_X;
                end
                READ_X: state<=WAIT_X;
                WAIT_X: state<=CAPTURE_X;
                CAPTURE_X: begin raw_beat<=x_read_data; state<=SELECT_WORD; end
                WAIT_WEIGHT: state<=SELECT_WORD;
                SELECT_WORD: begin
                    operand<=raw_beat[lane*32 +: 32]; weight_q<=weight_data;
                    if (raw_beat[lane*32+23 +: 8]==8'hff ||
                        (scaling && weight_data[30:23]==8'hff)) begin
                        error<=1; state<=FINISH;
                    end else state<=scaling ? SCALE_REQ : SQUARE_REQ;
                end
                SQUARE_REQ: if (op_ready) state<=SQUARE_WAIT;
                SQUARE_WAIT: if (result_valid) begin product<=result_bits; state<=SUM_REQ; end
                SUM_REQ: if (op_ready) state<=SUM_WAIT;
                SUM_WAIT: if (result_valid) begin
                    sum<=result_bits;
                    if (lane!=3) begin lane<=lane+2'd1; state<=SELECT_WORD; end
                    else if (beat==71) state<=MEAN_REQ;
                    else begin beat<=beat+7'd1; lane<=0; state<=READ_X; end
                end
                MEAN_REQ: if (op_ready) state<=MEAN_WAIT;
                MEAN_WAIT: if (result_valid) begin sum<=result_bits; state<=EPS_REQ; end
                EPS_REQ: if (op_ready) state<=EPS_WAIT;
                EPS_WAIT: if (result_valid) begin sum<=result_bits; state<=SQRT_REQ; end
                SQRT_REQ: if (sqrt_ready) state<=SQRT_WAIT;
                SQRT_WAIT: if (sqrt_valid) begin
                    if (sqrt_error || sqrt_bits[30:23]==8'hff || sqrt_bits[30:0]==0) begin
                        error<=1; state<=FINISH;
                    end else begin sum<=sqrt_bits; state<=INV_REQ; end
                end
                INV_REQ: if (op_ready) state<=INV_WAIT;
                INV_WAIT: if (result_valid) begin
                    inverse<=result_bits; scaling<=1; beat<=0; lane<=0; state<=READ_X;
                end
                SCALE_REQ: if (op_ready) state<=SCALE_WAIT;
                SCALE_WAIT: if (result_valid) begin product<=result_bits; state<=WEIGHT_REQ; end
                WEIGHT_REQ: if (op_ready) state<=WEIGHT_WAIT;
                WEIGHT_WAIT: if (result_valid) begin
                    packed_beat[lane*32 +: 32]<=result_bits;
                    if (lane==3) state<=WRITE_X;
                    else begin lane<=lane+2'd1; state<=WAIT_WEIGHT; end
                end
                WRITE_X: if (beat==71) state<=FINISH;
                    else begin beat<=beat+7'd1; lane<=0; state<=READ_X; end
                FINISH: begin done<=1; state<=IDLE; end
                default: begin error<=1; state<=FINISH; end
            endcase
        end
    end
endmodule
