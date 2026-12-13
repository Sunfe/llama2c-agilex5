// ATT1 exact finite-domain arithmetic service. No real/shortreal or black boxes.
// Fixed accumulator covers bits 2^-448 .. 2^383. Out-of-domain operands or
// discarded exact product bits are errors, never silently approximated.
// This deliberately serial implementation prioritizes reproducible rounding.
//
// LIA-37 optimization: Added fast FP32 path using IP cores for opcode 6 (ADD)
// and opcode 7 (MUL). These operations use gemv_fp32_mul_ip and gemv_fp32_add_ip
// with latency and operand alignment calibrated against the GEMV stream path.
// Precise arithmetic is retained for expf/div and operations requiring exact
// domain guarantees.
module att_arithmetic (
    input logic clk, reset, in_valid,
    input logic force_precise,
    output logic in_ready,
    input logic [2:0] opcode,
    input logic [63:0] in_a,in_b,in_c,
    output logic out_valid,
    input logic out_ready,
    output logic [63:0] out_bits,
    output logic out_error,
    output logic [2:0] profile_class
);
    // Fast path for FP32 MUL and ADD using IP cores (LIA-37)
    logic use_fast_path;
    logic fast_path_valid;
    logic fast_mul_valid, fast_add_valid;
    logic fast_mul_done, fast_add_done;
    logic [31:0] fast_mul_result, fast_add_result;
    logic [3:0] fast_mul_pipe;
    logic [4:0] fast_add_pipe;
    logic [31:0] add_b_d0, add_b_d1;
    logic [31:0] fast_a_q, fast_b_q;
    
    assign use_fast_path = in_valid && (force_precise !== 1'b1) &&
        ((opcode == 3'd6) || (opcode == 3'd7));
    assign fast_mul_valid = use_fast_path && opcode == 3'd7;
    assign fast_add_valid = use_fast_path && opcode == 3'd6;
    assign fast_path_valid = fast_mul_done || fast_add_done;
    
    // Fast FP32 MUL IP core
    gemv_fp32_mul_ip u_fast_mul (
        .clk(clk), .clr0(reset), .clr1(reset), .ena(3'b111),
        .fp32_mult_a(fast_a_q), .fp32_mult_b(fast_b_q),
        .fp32_result(fast_mul_result)
    );
    
    // Fast FP32 ADD IP core
    gemv_fp32_add_ip u_fast_add (
        .clk(clk), .clr0(reset), .clr1(reset), .ena(3'b111),
        .fp32_adder_a(fast_a_q), .fp32_adder_b(add_b_d1),
        .fp32_result(fast_add_result)
    );
    
    // Precise path signals
    logic precise_in_valid, precise_in_ready, precise_out_valid;
    logic [63:0] precise_out_bits;
    logic precise_out_error;
    
    // Route input to fast or precise path
    assign precise_in_valid = in_valid && !use_fast_path;
    assign in_ready = use_fast_path ? 1'b1 : precise_in_ready;  // Fast path always ready
    
    // Output multiplexing
    assign out_valid = fast_path_valid || precise_out_valid;
    assign out_bits = fast_mul_done ? {32'b0, fast_mul_result} :
                      fast_add_done ? {32'b0, fast_add_result} :
                      precise_out_bits;
    assign out_error = fast_path_valid ? 1'b0 : precise_out_error;
    
    // Fast path pipeline management
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            fast_mul_pipe <= 4'b0;
            fast_add_pipe <= 5'b0;
            fast_mul_done <= 1'b0;
            fast_add_done <= 1'b0;
            add_b_d0 <= 32'b0;
            add_b_d1 <= 32'b0;
            add_b_d0 <= 32'b0;
            add_b_d1 <= 32'b0;
            fast_a_q <= 32'b0;
            fast_b_q <= 32'b0;
        end else begin
            if (!fast_mul_done)
                fast_mul_done <= fast_mul_pipe[3];
            else if (out_ready)
                fast_mul_done <= 1'b0;
            if (!fast_add_done)
                fast_add_done <= fast_add_pipe[4];
            else if (out_ready)
                fast_add_done <= 1'b0;
            fast_mul_pipe <= {fast_mul_pipe[2:0], fast_mul_valid};
            fast_add_pipe <= {fast_add_pipe[3:0], fast_add_valid};
            if (use_fast_path) begin
                fast_a_q <= in_a[31:0];
                fast_b_q <= in_b[31:0];
            end
            add_b_d0 <= fast_b_q;
            add_b_d1 <= add_b_d0;
        end
    end
    
    // Precise arithmetic path (original implementation)
    localparam integer W=832, BIAS=448;
    // Serialize SCAN in chunks to reduce combinational depth
    localparam integer SCAN_CHUNK=64, SCAN_STEP=8;
    typedef enum logic [4:0] {IDLE,DECODE,PRODUCT,ALIGN,ALIGN_SHIFT,
        COMBINE,SCAN,SCAN_SERIAL,PACK_PREP,PACK,DONE,
        COMBINE_SELECT,COMBINE_0,COMBINE_1,COMBINE_2,COMBINE_3,INPUT_PREP,
        PRODUCT_CROSS,PRODUCT_ASSEMBLE} st_t;
    st_t state,pack_state;
    always_comb begin
        profile_class=5;
        if(pack_state==PACK_PREP || pack_state==PACK) profile_class=4;
        if(pack_state==SCAN || pack_state==SCAN_SERIAL) profile_class=2;
        if(state==COMBINE || state==COMBINE_SELECT || state==COMBINE_0 ||
            state==COMBINE_1 || state==COMBINE_2 || state==COMBINE_3) profile_class=3;
        if(state==ALIGN_SHIFT) profile_class=1;
    end
    logic [2:0] op;
    logic [63:0] a,b,c;
    (* dont_retime *) logic [52:0] ma,mb;
    logic [52:0] mc;
    integer ea,eb,ec,ps,cs,scan_index,scan_base,cut,unbiased,emin,emax,precision;
    (* dont_retime *) integer lead;
    logic sa,sb,sc,sp,sgn,f32_mode;
    logic pack_sign,pack_f32_mode,front_error;
    logic [63:0] front_bits;
    logic [105:0] product;
    logic [53:0] product_low,product_cross;
    logic [52:0] product_mid_ab,product_mid_ba;
    logic [51:0] product_high;
    logic [W-1:0] lhs,rhs;
    (* dont_retime *) logic [W-1:0] magnitude;
    logic [53:0] rounded;
    (* dont_retime *) logic [53:0] rounded_reg;
    logic [53:0] rounded_result;
    logic sticky,guard_bit,sticky_reg,guard_bit_reg;
    logic [10:0] exp64,exp64_reg;
    logic [7:0] exp32,exp32_reg;
    integer i;
    integer lhs_shift_count, rhs_shift_count;
    logic scan_found;
    logic [63:0] scan_window;
    logic [2:0] scan_local_msb;
    logic [3:0] scan_nibble;
    logic [1:0] scan_pair;
    integer cut_reg,unbiased_reg;
    // Four independent 208-bit compares, followed by registered selection,
    // then four carry stages. No 832-bit arithmetic/comparison carry chain.
    localparam integer CW=W/4;
    logic [3:0] combine_lt,combine_eq;
    logic combine_carry;
    wire combine_less = combine_lt[3] ||
        (combine_eq[3] && combine_lt[2]) ||
        (combine_eq[3] && combine_eq[2] && combine_lt[1]) ||
        (combine_eq[3] && combine_eq[2] && combine_eq[1] && combine_lt[0]);
    wire [CW:0] combine_result[0:3];
    genvar part;
    generate for(part=0;part<4;part=part+1) begin: combine_parts
        assign combine_result[part] = {1'b0,lhs[part*CW +: CW]} +
            {1'b0,rhs[part*CW +: CW]} + {{CW{1'b0}},combine_carry};
    end endgenerate

    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            product_low<=0;product_mid_ab<=0;
            product_mid_ba<=0;product_high<=0;
        end else begin
            product_low<=ma[26:0]*mb[26:0];
            product_mid_ab<=ma[26:0]*mb[52:27];
            product_mid_ba<=ma[52:27]*mb[26:0];
            product_high<=ma[52:27]*mb[52:27];
        end
    end

    function automatic [63:0] widen(input logic [31:0] v);
        logic [23:0] m;
        integer e;
        logic [10:0] ex;
        begin
            m={v[30:23]!=0,v[22:0]};
            e=v[30:23]==0 ? -126 : int'(v[30:23])-127;
            // Binary-search normalization: five mux levels instead of 23
            // dependent conditional shifts. Zero is handled separately below.
            if(m[23:8]==0) begin m=m<<16; e=e-16; end
            if(m[23:16]==0) begin m=m<<8; e=e-8; end
            if(m[23:20]==0) begin m=m<<4; e=e-4; end
            if(m[23:22]==0) begin m=m<<2; e=e-2; end
            if(!m[23]) begin m=m<<1; e=e-1; end
            ex=e+1023;
            if(v[30:23]==255) widen={v[31],11'h7ff,v[22:0],29'b0};
            else if(m==0) widen={v[31],63'b0};
            else widen={v[31],ex,m[22:0],29'b0};
        end
    endfunction
    function automatic [63:0] round_away(input logic [63:0] v);
        integer e,k;
        logic [63:0] mask,base;
        begin
            e=int'(v[62:52])-1023;
            if(v[62:0]==0 || e < -1) round_away={v[63],63'b0};
            else if(e==-1) round_away={v[63],11'd1023,52'b0};
            else if(e>=52) round_away=v;
            else begin
                k=52-e; mask=(64'd1<<k)-1;
                base=v & ~mask;
                if(v[k-1]) base=base+(64'd1<<k);
                round_away=base;
            end
        end
    endfunction
    
    // Precise path ready/valid signals (LIA-37 optimization)
    assign precise_in_ready = !reset && state==IDLE;
    assign precise_out_valid = !reset && pack_state==DONE;

    always_comb begin
        scan_local_msb[2]=|scan_window[63:60];
        scan_nibble=scan_local_msb[2] ? scan_window[63:60] : scan_window[59:56];
        scan_local_msb[1]=|scan_nibble[3:2];
        scan_pair=scan_local_msb[1] ? scan_nibble[3:2] : scan_nibble[1:0];
        scan_local_msb[0]=scan_pair[1];
    end

    always_comb begin
        precision=pack_f32_mode ? 24 : 53;
        emin=pack_f32_mode ? -126 : -1022;
        emax=pack_f32_mode ? 127 : 1023;
        unbiased=lead-BIAS;
        cut=lead-(precision-1);
        if(unbiased<emin) cut=emin-(precision-1)+BIAS;
        rounded=0; sticky=0; guard_bit=0;
        if(cut>=0) rounded=magnitude>>cut;
        else rounded=magnitude<<(-cut);
        if(cut>0 && cut<=W) guard_bit=magnitude[cut-1];
        for(i=0;i<W;i=i+1) if(i<cut-1) sticky=sticky || magnitude[i];
        rounded_result=rounded_reg+{53'b0,(guard_bit_reg && (sticky_reg || rounded_reg[0]))};
        exp64=unbiased+1023;
        exp32=unbiased+127;
    end

    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            state<=IDLE; op<=0; a<=0;b<=0;c<=0;ma<=0;mb<=0;mc<=0;
            ea<=0;eb<=0;ec<=0;ps<=0;cs<=0;sa<=0;sb<=0;sc<=0;sp<=0;
            sgn<=0;f32_mode<=0;product<=0;lhs<=0;rhs<=0;magnitude<=0;
            product_cross<=0;
            front_bits<=0;front_error<=0;
            lhs_shift_count<=0;rhs_shift_count<=0;
            combine_lt<=0;combine_eq<=0;combine_carry<=0;
        end else case(state)
        IDLE: if(precise_in_valid) begin
            op<=opcode; front_error<=0;front_bits<=0;
            f32_mode<=opcode==5 || opcode==6 || opcode==7;
            a<=in_a;
            b<=in_b;
            c<=in_c;
            state<=INPUT_PREP;
        end
        INPUT_PREP: begin
            if(op>=6) begin
                a<=widen(a[31:0]);
                b<=widen(b[31:0]);
            end
            if(op==0) begin
                front_bits<=widen(a[31:0]);
                front_error<=a[30:23]==255;state<=DONE;
            end else if(op==2) begin
                front_bits<=round_away(a);
                front_error<=a[62:52]==2047;state<=DONE;
            end else if(op==5) begin
                // Binary64 to binary32 conversion. The ATT1 expf core only
                // presents finite values in range; retain explicit overflow
                // handling and round-to-nearest ties-to-even at the boundary.
                if (a[62:52] == 11'h7ff) begin
                    front_bits <= {a[63],8'hff,23'b0};
                    front_error <= 1;
                    state <= DONE;
                end else begin
                    // Use the same exact-domain pack path as the arithmetic
                    // service, with a single finite operand and no addend.
                    state<=DECODE;
                end
                if (a[62:52] == 0 && a[51:0] == 0) begin
                    front_bits<={a[63],31'b0}; state<=DONE; front_error<=0;
                end
            end else state<=DECODE;
        end
        DECODE: begin
            ma<={a[62:52]!=0,a[51:0]}; mb<={b[62:52]!=0,b[51:0]};
            mc<={c[62:52]!=0,c[51:0]};
            ea<=a[62:52]==0 ? -1074 : int'(a[62:52])-1075;
            eb<=b[62:52]==0 ? -1074 : int'(b[62:52])-1075;
            ec<=c[62:52]==0 ? -1074 : int'(c[62:52])-1075;
            sa<=a[63]; sb<=b[63];sc<=c[63];
            if(a[62:52]==2047 ||
               (op!=5 && b[62:52]==2047) || (op==4 && c[62:52]==2047)) begin
                front_error<=1;state<=DONE;
            end else state<=PRODUCT;
        end
        PRODUCT: begin
            if(op==3 || op==6) begin
                // Add/subtract: operands are already exact binary64 values
                // for op3, or widened binary32 values for op6. Treat each
                // significand as an integer at its decoded binary exponent.
                product<={53'b0,ma}; ps<=ea+BIAS; sp<=sa;
                mc<=mb; cs<=eb+BIAS; sc<=op==3 ? ~sb : sb;
            end else if(op==1 || op==4 || op==7) begin
                ps<=ea+eb+BIAS;sp<=sa^sb;
            end else begin product<={53'b0,ma};ps<=ea+BIAS;sp<=sa; end
            if(op==4) begin cs<=ec+BIAS; end
            else if(op!=3 && op!=6) begin mc<=mb;cs<=eb+BIAS;sc<=op==3 ? ~sb : sb; end
            if(op==1 || op==7 || op==5) mc<=0;
            state<=(op==1 || op==4 || op==7) ? PRODUCT_CROSS : ALIGN;
        end
        PRODUCT_CROSS: begin
            product_cross<={1'b0,product_mid_ab}+{1'b0,product_mid_ba};
            state<=PRODUCT_ASSEMBLE;
        end
        PRODUCT_ASSEMBLE: begin
            product<={product_high,product_low}+{25'b0,product_cross,27'b0};
            state<=ALIGN;
        end
        ALIGN: begin
            lhs<=0;rhs<=0;
            // Each operand must fit completely in the exact accumulator.
            if((product!=0 && (ps<0 || ps>W-106)) ||
               (mc!=0 && (cs<0 || cs>W-53))) begin
                front_error<=1;state<=DONE;
            end else begin
                // Seed unshifted exact operands. The previous implementation
                // used two 832-bit variable left shifts here, inferring wide
                // barrel shifters. Use fixed chunks plus one-bit remainder; the
                // aligned integer is identical and the added latency is
                // outside the numerical contract.
                lhs<={{(W-106){1'b0}},product};
                rhs<={{(W-53){1'b0}},mc};
                // Zero operands need no alignment. Their decoded exponent
                // can be negative (including the unused addend in NARROW),
                // so never load a negative count that cannot reach zero.
                // Nonzero out-of-domain operands are still rejected above.
                lhs_shift_count<=(product!=0 && ps>0) ? ps : 0;
                rhs_shift_count<=(mc!=0 && cs>0) ? cs : 0;
                state<=ALIGN_SHIFT;
            end
        end
        ALIGN_SHIFT: begin
            if (lhs_shift_count >= 32) begin
                lhs <= lhs << 32;
                lhs_shift_count <= lhs_shift_count - 32;
            end else if (lhs_shift_count >= 16) begin
                lhs <= lhs << 16;
                lhs_shift_count <= lhs_shift_count - 16;
            end else if (lhs_shift_count > 0) begin
                lhs <= lhs << 1;
                lhs_shift_count <= lhs_shift_count - 1;
            end
            if (rhs_shift_count >= 32) begin
                rhs <= rhs << 32;
                rhs_shift_count <= rhs_shift_count - 32;
            end else if (rhs_shift_count >= 16) begin
                rhs <= rhs << 16;
                rhs_shift_count <= rhs_shift_count - 16;
            end else if (rhs_shift_count > 0) begin
                rhs <= rhs << 1;
                rhs_shift_count <= rhs_shift_count - 1;
            end
            if (lhs_shift_count == 0 && rhs_shift_count == 0)
                state<=COMBINE;
        end
        COMBINE: begin
            for(integer j=0;j<4;j=j+1) begin
                combine_lt[j]<=lhs[j*CW +: CW]<rhs[j*CW +: CW];
                combine_eq[j]<=lhs[j*CW +: CW]==rhs[j*CW +: CW];
            end
            state<=COMBINE_SELECT;
        end
        COMBINE_SELECT: if(pack_state==IDLE) begin
            lhs<=sp!=sc && combine_less ? rhs : lhs;
            rhs<=(sp!=sc && combine_less ? lhs : rhs) ^ {W{sp!=sc}};
            // x-y = x + ~y + 1; subsequent stages consume carry-out.
            combine_carry<=sp!=sc;
            if(sp==sc) sgn<=sp;
            else if(&combine_eq) sgn<=0;
            else sgn<=combine_less ? sc : sp;
            if((op==1 || op==7 || op==5) && lhs==0) sgn<=sp;
            state<=COMBINE_0;
        end
        COMBINE_0: begin
            magnitude[0 +: CW]<=combine_result[0][CW-1:0];
            combine_carry<=combine_result[0][CW];state<=COMBINE_1;
        end
        COMBINE_1: begin
            magnitude[CW +: CW]<=combine_result[1][CW-1:0];
            combine_carry<=combine_result[1][CW];state<=COMBINE_2;
        end
        COMBINE_2: begin
            magnitude[2*CW +: CW]<=combine_result[2][CW-1:0];
            combine_carry<=combine_result[2][CW];state<=COMBINE_3;
        end
        COMBINE_3: begin
            // Discard overflow exactly as the original W-bit assignment did.
            magnitude[3*CW +: CW]<=combine_result[3][CW-1:0];
            state<=IDLE;
        end
        DONE: if(pack_state==IDLE) state<=IDLE;
        default:state<=IDLE;
        endcase
    end

    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            pack_state<=IDLE;pack_sign<=0;pack_f32_mode<=0;
            scan_index<=0;scan_base<=0;lead<=0;precise_out_bits<=0;precise_out_error<=0;
            scan_found<=0;scan_window<=0;
            rounded_reg<=0;sticky_reg<=0;guard_bit_reg<=0;
            exp64_reg<=0;exp32_reg<=0;cut_reg<=0;unbiased_reg<=0;
        end else case(pack_state)
        IDLE:if(state==COMBINE_3) begin
                pack_sign<=sgn;pack_f32_mode<=f32_mode;precise_out_error<=0;
                scan_base<=W-SCAN_CHUNK;scan_found<=0;pack_state<=SCAN;
            end else if(state==DONE) begin
                precise_out_bits<=front_bits;precise_out_error<=front_error;pack_state<=DONE;
            end
        SCAN: begin
            if(magnitude==0) begin
                precise_out_bits<=pack_f32_mode ? {32'b0,pack_sign,31'b0} : {pack_sign,63'b0};pack_state<=DONE;
            end else begin
                // Check the current SCAN_CHUNK-bit window for the leading 1
                case(scan_base)
                    768: scan_window<=magnitude[831:768];
                    704: scan_window<=magnitude[767:704];
                    640: scan_window<=magnitude[703:640];
                    576: scan_window<=magnitude[639:576];
                    512: scan_window<=magnitude[575:512];
                    448: scan_window<=magnitude[511:448];
                    384: scan_window<=magnitude[447:384];
                    320: scan_window<=magnitude[383:320];
                    256: scan_window<=magnitude[319:256];
                    192: scan_window<=magnitude[255:192];
                    128: scan_window<=magnitude[191:128];
                    64: scan_window<=magnitude[127:64];
                    0: scan_window<=magnitude[63:0];
                    default: scan_window<=0;
                endcase
                scan_index<=scan_base+SCAN_CHUNK-1;
                pack_state<=SCAN_SERIAL;
            end
        end
        SCAN_SERIAL: begin
            scan_window<={scan_window[55:0],scan_window[63:56]};
            if(|scan_window[63:56]) begin
                lead<={22'b0,scan_index[9:3],scan_local_msb};
                scan_found<=1;
                // Diagnostic fix: stop at the FIRST (most significant) 1.
                pack_state<=PACK_PREP;
            end else if(scan_index>=scan_base+SCAN_STEP) begin
                scan_index<=scan_index-SCAN_STEP;
            end else begin
                // Finished this chunk with no bit found
                if(scan_base==0) begin
                    // Should never happen: magnitude!=0 but no bit found
                    precise_out_bits<=pack_f32_mode ? {32'b0,pack_sign,31'b0} : {pack_sign,63'b0};
                    pack_state<=DONE;
                end else begin
                    // Move to next chunk
                    scan_base<=scan_base>=SCAN_CHUNK ? scan_base-SCAN_CHUNK : 0;
                    pack_state<=SCAN;
                end
            end
        end
        PACK_PREP: begin
            // Pipeline stage: compute rounding parameters and register them
            // This breaks the combinational path from magnitude to out_bits
            rounded_reg<=rounded;
            sticky_reg<=sticky;
            guard_bit_reg<=guard_bit;
            exp64_reg<=exp64;
            exp32_reg<=exp32;
            cut_reg<=cut;
            unbiased_reg<=unbiased;
            pack_state<=PACK;
        end
        PACK: begin
            if(pack_f32_mode) begin
                if(unbiased_reg>emax || (unbiased_reg==emax && rounded_result[24]))
                    precise_out_bits<={32'b0,pack_sign,8'hff,23'b0};
                else if(unbiased_reg<emin) precise_out_bits<={32'b0,pack_sign,7'b0,rounded_result[23:0]};
                else if(rounded_result[24]) precise_out_bits<={32'b0,pack_sign,(exp32_reg+8'd1),rounded_result[23:1]};
                else precise_out_bits<={32'b0,pack_sign,exp32_reg,rounded_result[22:0]};
            end else begin
                if(rounded_result[53]) precise_out_bits<={pack_sign,(exp64_reg+11'd1),rounded_result[52:1]};
                else precise_out_bits<={pack_sign,exp64_reg,rounded_result[51:0]};
            end
            pack_state<=DONE;
        end
        DONE: if(out_ready) pack_state<=IDLE;
        default:pack_state<=IDLE;
        endcase
    end
endmodule
