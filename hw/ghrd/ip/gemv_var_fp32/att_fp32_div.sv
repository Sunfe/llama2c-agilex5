// Sequential IEEE binary32 division, round-to-nearest ties-to-even.
// Gradual underflow. No vendor IP dependency. Result flags report invalid
// operands (NaN, 0/0, inf/inf); ordinary underflow is not an error.
// ATT1 uses finite numerator and positive finite nonzero denominator.
// Unverified source: not yet instantiated in the GEMV top level.
module att_fp32_div (
    input logic clk, reset,
    input logic in_valid,
    output logic in_ready,
    input logic [31:0] numerator, denominator,
    output logic out_valid,
    input logic out_ready,
    output logic [31:0] out_bits,
    output logic out_error
);
    typedef enum logic [2:0] {IDLE,DECODE,NORMALIZE,DIVIDE,PACK,RESULT} state_t;
    state_t state;
    logic sign_q;
    (* dont_retime *) logic [23:0] a, b;
    (* dont_retime *) logic signed [12:0] exponent_a, exponent_b;
    logic signed [12:0] exponent_q;
    logic [24:0] remainder_q;
    logic [26:0] quotient_q;
    logic [5:0] count;
    logic [24:0] reduced;
    logic next_bit;
    logic [26:0] shifted;
    logic sticky;
    logic [24:0] rounded;
    logic [7:0] packed_exp;
    integer shift_count;
    integer j;

    assign in_ready = !reset && state==IDLE;
    assign out_valid = !reset && state==RESULT;
    always_comb begin
        next_bit = remainder_q >= {1'b0,b};
        reduced = next_bit ? remainder_q-{1'b0,b} : remainder_q;
        // quotient has 24 significant bits followed by guard, round,
        // sticky-position bits. Preserve all discarded information.
        shifted=quotient_q;
        sticky=(remainder_q!=0);
        shift_count=0;
        if (exponent_q < -126) shift_count=-126-exponent_q;
        if (shift_count>=27) begin
            sticky=sticky || (quotient_q!=0);
            shifted=0;
        end else if (shift_count>0) begin
            shifted=quotient_q>>shift_count;
            for (j=0;j<27;j=j+1)
                if (j<shift_count) sticky=sticky || quotient_q[j];
        end
        shifted[0]=shifted[0] || sticky;
        rounded={1'b0,shifted[26:3]}+
            (shifted[2] && (shifted[1] || shifted[0] || shifted[3]));
        packed_exp=0;
        if (exponent_q>=-126) packed_exp=exponent_q+127;
    end

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            state<=IDLE; sign_q<=0; a<=0; b<=0;
            exponent_a<=0; exponent_b<=0; exponent_q<=0;
            remainder_q<=0; quotient_q<=0; count<=0;
            out_bits<=0; out_error<=0;
        end else case(state)
        IDLE: if(in_valid) begin
            sign_q<=numerator[31]^denominator[31];
            a<={numerator[30:23]!=0,numerator[22:0]};
            b<={denominator[30:23]!=0,denominator[22:0]};
            exponent_a<=$signed({5'b0,numerator[30:23]});
            exponent_b<=$signed({5'b0,denominator[30:23]});
            out_error<=0;
            state<=DECODE;
        end
        DECODE: begin
            if ((exponent_a==13'sd255 && a[22:0]!=0) ||
                (exponent_b==13'sd255 && b[22:0]!=0) ||
                (exponent_a==0 && a[22:0]==0 && exponent_b==0 && b[22:0]==0) ||
                (exponent_a==13'sd255 && exponent_b==13'sd255)) begin
                out_error<=1; out_bits<=32'h7fc00000; state<=RESULT;
            end else if ((exponent_b==0 && b[22:0]==0) || exponent_a==13'sd255) begin
                out_bits<={sign_q,8'hff,23'b0};
                state<=RESULT;
            end else if ((exponent_a==0 && a[22:0]==0) || exponent_b==13'sd255) begin
                out_bits<={sign_q,31'b0};
                state<=RESULT;
            end else begin
                exponent_a<=exponent_a==0 ? -13'sd126 : exponent_a-13'sd127;
                exponent_b<=exponent_b==0 ? -13'sd126 : exponent_b-13'sd127;
                state<=NORMALIZE;
            end
        end
        NORMALIZE: begin
            if (!a[23]) begin a<=a<<1; exponent_a<=exponent_a-1'b1; end
            if (!b[23]) begin b<=b<<1; exponent_b<=exponent_b-1'b1; end
            if (a[23] && b[23]) begin
                exponent_q<=exponent_a-exponent_b-(a<b ? 13'sd1 : 13'sd0);
                remainder_q<=a<b ? {a,1'b0} : {1'b0,a};
                quotient_q<=0; count<=0; state<=DIVIDE;
            end
        end
        DIVIDE: begin
            quotient_q<={quotient_q[25:0],next_bit};
            remainder_q<=reduced<<1;
            if (count==26) state<=PACK;
            else count<=count+1'b1;
        end
        PACK: begin
            if (exponent_q>127 || (exponent_q==127 && rounded[24]))
                out_bits<={sign_q,8'hff,23'b0};
            else if (exponent_q < -126) begin
                // Rounding can promote the largest subnormal to min normal.
                out_bits<={sign_q,7'b0,rounded[23:0]};
            end else if (rounded[24])
                out_bits<={sign_q,(packed_exp+8'd1),rounded[23:1]};
            else out_bits<={sign_q,packed_exp,rounded[22:0]};
            state<=RESULT;
        end
        RESULT: if(out_ready) state<=IDLE;
        default: state<=IDLE;
        endcase
    end
endmodule
