module rms_fp32_sqrt (
    input logic clk, reset, in_valid,
    output logic in_ready,
    input logic [31:0] in_bits,
    output logic out_valid,
    input logic out_ready,
    output logic [31:0] out_bits,
    output logic out_error
);
    typedef enum logic [2:0] {IDLE,NORMALIZE,PREPARE,ITERATE,ROUND,PACK,RESULT} state_t;
    state_t state;
    logic [23:0] significand;
    logic signed [10:0] exponent;
    logic [47:0] radicand;
    logic [24:0] root, rounded;
    logic [26:0] remainder_value, shifted_remainder, trial;
    logic [4:0] count;
    logic take_bit;
    logic [7:0] packed_exponent;

    assign in_ready = !reset && state==IDLE;
    assign out_valid = !reset && state==RESULT;
    assign shifted_remainder = {remainder_value[24:0],radicand[47:46]};
    assign trial = {root,2'b01};
    assign take_bit = shifted_remainder >= trial;
    assign packed_exponent = 8'(exponent + 11'sd127);

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            state<=IDLE; significand<=0; exponent<=0; radicand<=0;
            root<=0; rounded<=0; remainder_value<=0; count<=0;
            out_bits<=0; out_error<=0;
        end else case (state)
            IDLE: if (in_valid) begin
                out_error<=0;
                if (in_bits[30:0]==0 || in_bits==32'h7f800000) begin
                    out_bits<=in_bits; state<=RESULT;
                end else if (in_bits[31] || in_bits[30:23]==8'hff) begin
                    out_bits<=32'h7fc00000; out_error<=1; state<=RESULT;
                end else begin
                    significand<={in_bits[30:23]!=0,in_bits[22:0]};
                    exponent<=in_bits[30:23]==0 ? -11'sd126 :
                        $signed({3'b0,in_bits[30:23]})-11'sd127;
                    state<=NORMALIZE;
                end
            end
            NORMALIZE: if (significand[23]) state<=PREPARE;
                else begin significand<=significand<<1; exponent<=exponent-11'sd1; end
            PREPARE: begin
                radicand<=exponent[0] ? {significand,24'b0} : {1'b0,significand,23'b0};
                exponent<=exponent >>> 1;
                root<=0; remainder_value<=0; count<=0; state<=ITERATE;
            end
            ITERATE: begin
                remainder_value<=take_bit ? shifted_remainder-trial : shifted_remainder;
                root<={root[23:0],take_bit};
                radicand<=radicand<<2;
                if (count==5'd23) state<=ROUND;
                else count<=count+5'd1;
            end
            ROUND: begin
                rounded<=root+25'(remainder_value>{2'b0,root}); state<=PACK;
            end
            PACK: begin
                out_bits<=rounded[24] ? {1'b0,packed_exponent+8'd1,rounded[23:1]} :
                    {1'b0,packed_exponent,rounded[22:0]};
                state<=RESULT;
            end
            RESULT: if (out_ready) state<=IDLE;
            default: state<=IDLE;
        endcase
    end
endmodule
