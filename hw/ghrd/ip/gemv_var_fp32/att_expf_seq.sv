module att_expf_seq (
    input logic clk, reset, in_valid,
    output wire in_ready,
    input logic [31:0] in_bits,
    input logic abort_request,
    output wire out_valid,
    input logic out_ready,
    output wire [31:0] out_bits,
    output wire out_error, op_valid,
    input logic op_ready,
    output logic [2:0] op_code,
    output logic [63:0] op_a, op_b, op_c,
    input logic result_valid,
    output wire result_ready,
    input logic [63:0] result_bits,
    input logic result_error,
    input logic [2:0] profile_class,
    output wire [31:0] profile_words [0:11]
);
    localparam logic [2:0] WIDEN32=0, MUL64=1, ROUND_AWAY64=2,
        SUB64=3, FMA64=4, NARROW32=5;
    localparam logic [63:0] ONE=64'h3ff0000000000000;
    logic front_valid, front_done, front_wait, front_shortcut, front_error;
    logic back_valid, back_done, back_error, sequence_failed;
    logic [1:0] front_step, back_pending, pending_count;
    logic [3:0] back_step, back_retire;
    logic [63:0] front_value, front_n, front_scale;
    logic [63:0] back_value, back_p, back_q, back_scale;
    logic tag_head, tag_next, last_front, grant_held, grant_front;
    logic profile_front, profile_active, profile_complete, profile_overflow, profile_error;
    logic [31:0] profile_sequence, profile_input, profile_output, profile_cycles;
    logic [31:0] profile_bins [0:5];
    wire front_issue=front_valid && !front_done && !front_wait;
    wire back_issue=back_valid && !back_done && back_step<10 &&
        ((back_step>=4 && back_step<=6) || back_pending==0);
    wire select_front=grant_held ? grant_front : front_issue && (!back_issue || !last_front);
    wire stop_issue=sequence_failed || (abort_request === 1'b1) || (result_valid && result_error);
    wire issue_accept=op_valid && op_ready;
    wire retire_accept=result_valid && result_ready;
    wire front_retire=retire_accept && tag_head;
    wire back_retire_accept=retire_accept && !tag_head;
    wire transfer=front_valid && front_done && !back_valid && pending_count==0;
    wire [63:0] rounded_integer=integer_bits(result_bits);
    wire profile_finished=profile_active && !profile_front && back_valid && back_done;
    wire [2:0] profile_bin=(profile_front ? front_issue : back_issue) ? 3'd0 :
        (profile_class>=1 && profile_class<=4) ? profile_class : 3'd5;
    assign in_ready=!reset && !front_valid && !stop_issue && !(back_valid && back_error);
    assign out_valid=!reset && back_valid && back_done;
    assign out_bits=back_value[31:0];
    assign out_error=back_error;
    assign op_valid=!reset && !stop_issue && pending_count<2 && (select_front ? front_issue : back_issue);
    assign result_ready=!reset && pending_count!=0;
    assign profile_words[0]=32'h45585001;
    assign profile_words[1]={28'b0,profile_error,profile_overflow,profile_complete,profile_active};
    assign profile_words[2]=profile_sequence;
    assign profile_words[3]=profile_input;
    assign profile_words[4]=profile_output;
    assign profile_words[5]=profile_cycles;
    for(genvar profile_index=0;profile_index<6;profile_index=profile_index+1) begin:profile_outputs
        assign profile_words[6+profile_index]=profile_bins[profile_index];
    end
    function automatic logic [63:0] lookup(input logic [4:0] index);
        case (index)
         0: lookup=64'h3ff0000000000000;  1: lookup=64'h3fefd9b0d3158574;
         2: lookup=64'h3fefb5586cf9890f;  3: lookup=64'h3fef9301d0125b51;
         4: lookup=64'h3fef72b83c7d517b;  5: lookup=64'h3fef54873168b9aa;
         6: lookup=64'h3fef387a6e756238;  7: lookup=64'h3fef1e9df51fdee1;
         8: lookup=64'h3fef06fe0a31b715;  9: lookup=64'h3feef1a7373aa9cb;
        10: lookup=64'h3feedea64c123422; 11: lookup=64'h3feece086061892d;
        12: lookup=64'h3feebfdad5362a27; 13: lookup=64'h3feeb42b569d4f82;
        14: lookup=64'h3feeab07dd485429; 15: lookup=64'h3feea47eb03a5585;
        16: lookup=64'h3feea09e667f3bcd; 17: lookup=64'h3fee9f75e8ec5f74;
        18: lookup=64'h3feea11473eb0187; 19: lookup=64'h3feea589994cce13;
        20: lookup=64'h3feeace5422aa0db; 21: lookup=64'h3feeb737b0cdc5e5;
        22: lookup=64'h3feec49182a3f090; 23: lookup=64'h3feed503b23e255d;
        24: lookup=64'h3feee89f995ad3ad; 25: lookup=64'h3feeff76f2fb5e47;
        26: lookup=64'h3fef199bdd85529c; 27: lookup=64'h3fef3720dcef9069;
        28: lookup=64'h3fef5818dcfba487; 29: lookup=64'h3fef7c97337b9b5f;
        30: lookup=64'h3fefa4afa2a490da; 31: lookup=64'h3fefd0765b6e4540;
        endcase
    endfunction

    // FRINTA output is an integral binary64 in [-4770,4096], hence its
    // magnitude fits 13 bits. Zero (including -0) is handled explicitly.
    function automatic logic [63:0] integer_bits(input logic [63:0] value);
        logic [63:0] magnitude;
        begin
            magnitude = 0;
            if (value[62:52] >= 1023 && value[62:52] <= 1035)
                magnitude = {11'b0,1'b1,value[51:0]} >> (1075-value[62:52]);
            integer_bits = value[63] ? (~magnitude + 64'd1) : magnitude;
        end
    endfunction

    always_comb begin
        op_code=WIDEN32;op_a=front_value;op_b=0;op_c=0;
        if(select_front) begin
            case(front_step)
                0:begin op_code=WIDEN32;end
                1:begin op_code=MUL64;op_b=64'h40471547652b82fe;end
                2:begin op_code=ROUND_AWAY64;end
                3:begin op_code=SUB64;op_b=front_n;end
            endcase
        end else begin
            case(back_step)
                4:begin op_code=FMA64;op_a=64'h3ebc6af84b912394;op_b=back_value;op_c=64'h3f2ebfce50fac4f3;end
                5:begin op_code=FMA64;op_a=64'h3f962e42ff0c52d6;op_b=back_value;op_c=ONE;end
                6:begin op_code=MUL64;op_a=back_value;op_b=back_value;end
                7:begin op_code=FMA64;op_a=back_p;op_b=back_value;op_c=back_q;end
                8:begin op_code=MUL64;op_a=back_value;op_b=back_scale;end
                9:begin op_code=NARROW32;op_a=back_value;end
                default:begin end
            endcase
        end
    end
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            front_valid<=0;front_done<=0;front_wait<=0;front_shortcut<=0;front_error<=0;
            back_valid<=0;back_done<=0;back_error<=0;sequence_failed<=0;
            front_step<=0;back_step<=4;back_retire<=4;back_pending<=0;pending_count<=0;
            front_value<=0;front_n<=0;front_scale<=0;
            back_value<=0;back_p<=0;back_q<=0;back_scale<=0;
            tag_head<=0;tag_next<=0;last_front<=0;grant_held<=0;grant_front<=0;
        end else begin
            if(op_valid && !op_ready) begin grant_held<=1;grant_front<=select_front;end
            if(issue_accept || stop_issue) grant_held<=0;
            if(issue_accept) last_front<=select_front;
            case({issue_accept,retire_accept})
                2'b10:pending_count<=pending_count+1'b1;
                2'b01:pending_count<=pending_count-1'b1;
                default:begin end
            endcase
            if(retire_accept) tag_head<=tag_next;
            if(issue_accept) begin
                if(pending_count==0 || (pending_count==1 && retire_accept)) tag_head<=select_front;
                else tag_next<=select_front;
            end
            case({issue_accept && !select_front,back_retire_accept})
                2'b10:back_pending<=back_pending+1'b1;
                2'b01:back_pending<=back_pending-1'b1;
                default:begin end
            endcase
            if(in_valid && in_ready) begin
                front_valid<=1;front_done<=0;front_wait<=0;front_shortcut<=0;front_error<=0;
                front_step<=0;front_value<={32'b0,in_bits};
                if(in_bits[30:0]>31'h7f800000) begin
                    front_error<=1;front_value<=0;front_shortcut<=1;front_done<=1;sequence_failed<=1;
                end else if(!in_bits[31] && in_bits[30:0]>=31'h42b17218) begin
                    front_value<=64'h7f800000;front_shortcut<=1;front_done<=1;
                end else if(in_bits[31] && in_bits[30:0]>31'h42cff1b4) begin
                    front_value<=0;front_shortcut<=1;front_done<=1;
                end else if(in_bits[31] && in_bits[30:0]>=31'h42ce8ecf) begin
                    front_value<=1;front_shortcut<=1;front_done<=1;
                end
            end
            if(issue_accept && select_front) front_wait<=1;
            if(issue_accept && !select_front) back_step<=back_step+1'b1;
            if(front_retire) begin
                front_wait<=0;
                if(!result_error && !sequence_failed) begin
                    if(front_step==2) begin
                        front_n<=result_bits;
                        front_scale<=lookup(rounded_integer[4:0])+(rounded_integer<<47);
                    end else front_value<=result_bits;
                    if(front_step==3) front_done<=1;
                    else front_step<=front_step+1'b1;
                end
            end
            if(back_retire_accept) begin
                back_retire<=back_retire+1'b1;
                if(!result_error && !sequence_failed) begin
                    case(back_retire)
                        4:back_p<=result_bits;
                        5:back_q<=result_bits;
                        6,7,8:back_value<=result_bits;
                        9:begin back_value<={32'b0,result_bits[31:0]};back_done<=1;end
                        default:sequence_failed<=1;
                    endcase
                end
            end
            if(transfer) begin
                front_valid<=0;
                back_valid<=1;back_step<=4;back_retire<=4;back_pending<=0;
                back_value<=sequence_failed ? 64'b0 : front_value;
                back_scale<=front_scale;back_error<=front_error || sequence_failed;
                back_done<=front_shortcut || sequence_failed;
            end
            if(out_valid && out_ready) back_valid<=0;
            if((abort_request === 1'b1) || (retire_accept && result_error)) sequence_failed<=1;
            if(sequence_failed && pending_count==0) begin
                if(front_valid) begin front_done<=1;front_error<=1;front_shortcut<=1;front_value<=0;end
                if(back_valid && !back_done) begin back_done<=1;back_error<=1;back_value<=0;end
                if(!front_valid && !back_valid && !(abort_request === 1'b1)) sequence_failed<=0;
            end
        end
    end
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            profile_sequence<=0;profile_input<=0;profile_output<=0;profile_cycles<=0;
            profile_front<=0;profile_active<=0;profile_complete<=0;profile_overflow<=0;profile_error<=0;
            for(integer profile_index=0;profile_index<6;profile_index=profile_index+1) profile_bins[profile_index]<=0;
        end else if(in_valid && in_ready) begin
            profile_sequence<=profile_sequence+1'b1;profile_input<=in_bits;profile_output<=0;
            profile_front<=1;profile_active<=1;profile_complete<=0;profile_overflow<=0;profile_error<=0;
            profile_cycles<=0;
            for(integer profile_index=0;profile_index<6;profile_index=profile_index+1) profile_bins[profile_index]<=0;
        end else begin
            if(transfer) profile_front<=0;
            if(profile_finished) begin
                profile_active<=0;profile_complete<=1;profile_output<=out_bits;profile_error<=out_error;
            end else if(profile_active) begin
                if(profile_cycles==32'hffffffff || profile_bins[profile_bin]==32'hffffffff) profile_overflow<=1;
                else begin
                    profile_cycles<=profile_cycles+1'b1;
                    profile_bins[profile_bin]<=profile_bins[profile_bin]+1'b1;
                end
            end
        end
    end
endmodule
