// Full strict classifier; historical name preserves the proven200MHz topology.
module cls_bw_probe (
    input logic clk, reset,
    input logic [11:0] csr_awaddr, input logic [2:0] csr_awprot,
    input logic csr_awvalid, output logic csr_awready,
    input logic [31:0] csr_wdata, input logic [3:0] csr_wstrb,
    input logic csr_wvalid, output logic csr_wready,
    output logic [1:0] csr_bresp, output logic csr_bvalid, input logic csr_bready,
    input logic [11:0] csr_araddr, input logic [2:0] csr_arprot,
    input logic csr_arvalid, output logic csr_arready,
    output logic [31:0] csr_rdata, output logic [1:0] csr_rresp,
    output logic csr_rvalid, input logic csr_rready,
    input logic [11:0] ctrl_awaddr, input logic [2:0] ctrl_awprot,
    input logic ctrl_awvalid, output logic ctrl_awready,
    input logic [31:0] ctrl_wdata, input logic [3:0] ctrl_wstrb,
    input logic ctrl_wvalid, output logic ctrl_wready,
    output logic [1:0] ctrl_bresp, output logic ctrl_bvalid, input logic ctrl_bready,
    input logic [11:0] ctrl_araddr, input logic [2:0] ctrl_arprot,
    input logic ctrl_arvalid, output logic ctrl_arready,
    output logic [31:0] ctrl_rdata, output logic [1:0] ctrl_rresp,
    output logic ctrl_rvalid, input logic ctrl_rready,
    output logic [0:0] axi_awid, output logic [31:0] axi_awaddr,
    output logic [7:0] axi_awlen, output logic [2:0] axi_awsize,
    output logic [1:0] axi_awburst, output logic axi_awlock,
    output logic [3:0] axi_awcache, output logic [2:0] axi_awprot,
    output logic [3:0] axi_awqos, output logic axi_awvalid, input logic axi_awready,
    output logic [255:0] axi_wdata, output logic [31:0] axi_wstrb,
    output logic axi_wlast, axi_wvalid, input logic axi_wready,
    input logic [0:0] axi_bid, input logic [1:0] axi_bresp,
    input logic axi_bvalid, output logic axi_bready,
    output logic [0:0] axi_arid, output logic [31:0] axi_araddr,
    output logic [7:0] axi_arlen, output logic [2:0] axi_arsize,
    output logic [1:0] axi_arburst, output logic axi_arlock,
    output logic [3:0] axi_arcache, output logic [2:0] axi_arprot,
    output logic [3:0] axi_arqos, output logic axi_arvalid, input logic axi_arready,
    input logic [0:0] axi_rid, input logic [255:0] axi_rdata,
    input logic [1:0] axi_rresp, input logic axi_rlast, axi_rvalid,
    output logic axi_rready
);
    // Lock the initiator from the first accepted write channel through B.
    // AW and W may arrive in either order; a partial host write cannot borrow
    // a private W beat. Busy-at-arrival remains captured by the legacy queue.
    logic write_locked, write_private, read_private;
    logic [31:0] lease_id;
    logic release_granted;
    wire select_private = write_locked ? write_private : (ctrl_awvalid || ctrl_wvalid);
    wire select_read_private = ctrl_arvalid;
    wire [11:0] bus_awaddr = select_private ? ctrl_awaddr : csr_awaddr;
    wire [31:0] bus_wdata = select_private ? ctrl_wdata : csr_wdata;
    wire [3:0] bus_wstrb = select_private ? ctrl_wstrb : csr_wstrb;
    wire bus_awvalid = select_private ? ctrl_awvalid : csr_awvalid;
    wire bus_wvalid = select_private ? ctrl_wvalid : csr_wvalid;
    wire bus_bready = write_private ? ctrl_bready : csr_bready;
    wire [11:0] bus_araddr = select_read_private ? ctrl_araddr : csr_araddr;
    wire bus_arvalid = select_read_private ? ctrl_arvalid : csr_arvalid;
    wire bus_rready = read_private ? ctrl_rready : csr_rready;
    wire bus_awready, bus_wready, bus_arready;
    logic bus_bvalid, bus_rvalid;
    logic [1:0] bus_bresp, bus_rresp;
    logic [31:0] bus_rdata;
    assign csr_awready = bus_awready && !select_private;
    assign ctrl_awready = bus_awready && select_private;
    assign csr_wready = bus_wready && !select_private;
    assign ctrl_wready = bus_wready && select_private;
    assign csr_bvalid = bus_bvalid && !write_private;
    assign ctrl_bvalid = bus_bvalid && write_private;
    assign csr_bresp = bus_bresp; assign ctrl_bresp = bus_bresp;
    assign csr_arready = bus_arready && !select_read_private;
    assign ctrl_arready = bus_arready && select_read_private;
    assign csr_rvalid = bus_rvalid && !read_private;
    assign ctrl_rvalid = bus_rvalid && read_private;
    assign csr_rresp = bus_rresp; assign ctrl_rresp = bus_rresp;
    assign csr_rdata = bus_rdata; assign ctrl_rdata = bus_rdata;
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin write_locked<=0;write_private<=0;read_private<=0;end
        else begin
            if((bus_awvalid && bus_awready) || (bus_wvalid && bus_wready)) begin
                write_locked<=1;write_private<=select_private;
            end
            if(bus_bvalid && bus_bready) write_locked<=0;
            if(bus_arvalid && bus_arready) read_private<=select_read_private;
        end
    end
    localparam logic [127:0] BUILD_ID = 128'h72c577666f002939e2907cbffc62d588;
    localparam logic [1:0] IDLE=0, RUN=1, FATAL=2;
    localparam logic [1:0] W_IDLE=0, W_ADDR=1, W_DATA=2, W_RESP=3;
    logic [1:0] state, writer;
    logic done, rejected, completed;
    logic [31:0] start_seq, prior_done, wbase, ybase;
    logic [31:0] cycles, error_code, error_address, error_meta;
    logic [13:0] bursts_left, ar_count;
    logic [20:0] r_count, add_count;
    logic [8:0] aw_count, b_count;
    logic [11:0] w_count;
    logic [2:0] outstanding, maximum_outstanding, w_beat;
    logic [6:0] page_beat;
    logic [31:0] w_stalls, r_stalls;
    logic [8:0] column, x_written;
    logic [2:0] slot;
    logic [8:0] valid_pipe, first_pipe, last_pipe;
    logic [2:0] slot_pipe[0:8];
    logic [5:0] fifo_write, fifo_read;
    wire [5:0] fifo_count = fifo_write-fifo_read;
    wire ar_fire = axi_arvalid && axi_arready;
    wire r_fire = axi_rvalid && axi_rready && (outstanding!=0 || ar_fire);
    wire r_end = r_fire && page_beat==127;
    wire aw_fire = axi_awvalid && axi_awready;
    wire w_fire = axi_wvalid && axi_wready;
    wire b_fire = axi_bvalid && axi_bready;
    wire push = valid_pipe[8] && last_pipe[8];
    wire [4:0] fifo_read_address = fifo_read[4:0] + (w_fire ? 5'd1 : 5'd0);
    logic [255:0] fifo_data;
    logic [31:0] x_value;
    (* ramstyle="M20K" *) logic [31:0] x_memory[0:511];
    wire [8:0] x_address = r_fire && slot==7 ?
        (column==287 ? 9'd0 : column+9'd1) : column;
    logic aw_held, data_held, aw_blocked, data_blocked;
    logic [11:0] aw_address;
    logic [31:0] held_data;
    logic [3:0] held_strobes;
    logic [31:0] read_value, status_word, fault;
    logic read_address_valid;
    wire bus_write = aw_held && data_held && !bus_bvalid;
    wire private_write_allowed = lease_id!=0 && write_private;
    wire host_write_allowed = lease_id==0 && !write_private;
    wire ordinary_write_allowed = private_write_allowed || host_write_allowed;
    wire host_conflict_completion = !write_private && lease_id!=0 && held_strobes==15 &&
        ((aw_address==12'h000 && (held_data==1 || held_data==2)) ||
         aw_address==12'h008 || aw_address==12'h00c || aw_address==12'h08c ||
         (aw_address==12'h088 && held_data==0) || aw_address==12'h090 || aw_address==12'h098);
    wire [1:0] rejected_write_response = host_conflict_completion ? 2'b00 : 2'b10;
    wire x_write = ordinary_write_allowed && bus_write && state==IDLE && !aw_blocked && !data_blocked &&
        aw_address==12'h08c && held_strobes==15 && x_written<288 && fault==0;

    assign bus_awready=!reset && !aw_held && !bus_bvalid;
    assign bus_wready=!reset && !data_held && !bus_bvalid;
    assign bus_arready=!reset && !bus_rvalid;
    assign axi_arid=0; assign axi_arlen=127; assign axi_arsize=5;
    assign axi_arburst=1; assign axi_arlock=0; assign axi_arcache=2;
    assign axi_arprot=3; assign axi_arqos=0;
    assign axi_rready=!reset && state==RUN && fifo_count<16;
    assign axi_awid=0; assign axi_awlen=7; assign axi_awsize=5;
    assign axi_awburst=1; assign axi_awlock=0; assign axi_awcache=2;
    assign axi_awprot=3; assign axi_awqos=0;
    assign axi_awvalid=!reset && writer==W_ADDR;
    assign axi_wvalid=!reset && writer==W_DATA;
    assign axi_wlast=w_beat==7;
    assign axi_wstrb=32'hffffffff;
    assign axi_wdata=fifo_data;
    assign axi_bready=!reset && writer==W_RESP;

    // Unreset data RAMs. Valid/first-column bypass establishes visibility.
    // Tags move EVERY wall-clock edge, including DDR stalls.
    always_ff @(posedge clk) begin
        if(x_write) x_memory[x_written]<=held_data;
        x_value<=x_memory[x_address];
    end
    generate for(genvar lane=0;lane<8;lane=lane+1) begin : arithmetic
        (* ramstyle="M20K" *) logic [31:0] accumulator[0:7];
        (* ramstyle="M20K" *) logic [31:0] output_words[0:31];
        logic [31:0] accumulator_q, output_q;
        wire [31:0] product, sum;
        logic [31:0] product_d0, product_d1;
        wire [31:0] add_a = first_pipe[3] ? 32'b0 : accumulator_q;
        gemv_fp32_mul_ip mul (
            .clk(clk),.clr0(reset),.clr1(reset),.ena(3'b111),
            .fp32_mult_a(axi_rdata[lane*32+:32]),.fp32_mult_b(x_value),.fp32_result(product));
        gemv_fp32_add_ip add (
            .clk(clk),.clr0(reset),.clr1(reset),.ena(3'b111),
            .fp32_adder_a(add_a),.fp32_adder_b(product_d1),.fp32_result(sum));
        always_ff @(posedge clk) begin
            product_d0<=product; product_d1<=product_d0;
            accumulator_q<=accumulator[slot_pipe[2]];
            if(!reset && valid_pipe[8]) accumulator[slot_pipe[8]]<=sum;
            if(!reset && push) output_words[fifo_write[4:0]]<=sum;
            output_q<=output_words[fifo_read_address];
        end
        assign fifo_data[lane*32+:32]=output_q;
    end endgenerate

    always_comb begin
        status_word=0;
        status_word[0]=state!=IDLE;
        status_word[1]=done; status_word[2]=rejected; status_word[3]=state==FATAL;
        status_word[5]=axi_arvalid; status_word[6]=outstanding!=0;
        status_word[7]=writer!=W_IDLE;
        read_value=0; read_address_valid=1;
        case(bus_araddr)
            12'h090: read_value=lease_id;
            12'h094: read_value={27'b0, (bus_rvalid && read_private),
                write_locked, (writer!=W_IDLE), (outstanding!=0 || axi_arvalid), (state!=IDLE)};
            12'h004: read_value=status_word;
            12'h008: read_value=wbase;
            12'h00c: read_value=ybase;
            12'h010: read_value=36864000;
            12'h014: read_value=32000;
            12'h018: read_value=200000000;
            12'h01c: read_value=32'h434c5333;
            12'h020: read_value=1;
            12'h024: read_value=31;
            12'h028: read_value=BUILD_ID[31:0];
            12'h02c: read_value=BUILD_ID[63:32];
            12'h030: read_value=BUILD_ID[95:64];
            12'h034: read_value=BUILD_ID[127:96];
            12'h038: read_value=start_seq;
            12'h03c: read_value=completed ? start_seq : prior_done;
            12'h040: read_value=error_code;
            12'h044: read_value=cycles;
            12'h048: read_value={18'b0,ar_count};
            12'h04c: read_value={11'b0,r_count};
            12'h050: read_value={17'b0,b_count,6'b0};
            12'h054: read_value={23'b0,aw_count};
            12'h058: read_value={20'b0,w_count};
            12'h05c: read_value={23'b0,b_count};
            12'h060: read_value={29'b0,maximum_outstanding};
            12'h064: read_value=error_address;
            12'h068: read_value=error_meta;
            12'h06c,12'h088: read_value={23'b0,x_written};
            12'h070: read_value={8'b0,r_count,3'b0};
            12'h074: read_value={8'b0,add_count,3'b0};
            12'h078: read_value=w_stalls;
            12'h07c: read_value=r_stalls;
            default: read_address_valid=0;
        endcase
        fault=0;
        if(state!=FATAL) begin
            if(axi_bvalid && writer!=W_RESP) fault=8;
            else if(b_fire && (axi_bresp!=0 || axi_bid!=0)) fault=9;
            else if(axi_rvalid && state==IDLE) fault=4;
            else if(axi_rvalid && state==RUN && outstanding==0 && !ar_fire) fault=4;
            else if(r_fire && axi_rresp!=0) fault=5;
            else if(r_fire && axi_rid!=0) fault=6;
            else if(r_fire && axi_rlast!=(page_beat==127)) fault=7;
            else if(state==RUN && cycles==32'hffffffff) fault=3;
            else if(push && fifo_count==32) fault=10;
            else if(b_fire && b_count==499 && (ar_count!=9000 ||
                r_count!=1152000 || add_count!=1152000 || aw_count!=500 ||
                w_count!=4000 || bursts_left!=0 || outstanding!=0 || axi_arvalid ||
                valid_pipe!=0 || fifo_count!=0)) fault=11;
        end
    end

    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            lease_id<=0;release_granted<=0;
            state<=IDLE; writer<=W_IDLE; done<=0; rejected<=0; completed<=0;
            start_seq<=0; prior_done<=0; wbase<=0; ybase<=0;
            cycles<=0; error_code<=0; error_address<=0; error_meta<=0;
            bursts_left<=0; ar_count<=0; r_count<=0; add_count<=0;
            aw_count<=0; b_count<=0; w_count<=0; outstanding<=0;
            maximum_outstanding<=0; page_beat<=0; w_beat<=0;
            column<=0; slot<=0; x_written<=0;
            valid_pipe<=0; first_pipe<=0; last_pipe<=0;
            for(integer k=0;k<9;k=k+1) slot_pipe[k]<=0;
            fifo_write<=0; fifo_read<=0; w_stalls<=0; r_stalls<=0;
            axi_arvalid<=0; axi_araddr<=0; axi_awaddr<=0;
            aw_held<=0; data_held<=0; aw_blocked<=0; data_blocked<=0;
            aw_address<=0; held_data<=0; held_strobes<=0;
            bus_bvalid<=0; bus_bresp<=0; bus_rvalid<=0; bus_rresp<=0; bus_rdata<=0;
        end else begin
            valid_pipe<={valid_pipe[7:0],r_fire};
            first_pipe<={first_pipe[7:0],column==0};
            last_pipe<={last_pipe[7:0],column==287};
            slot_pipe[0]<=slot;
            for(integer k=1;k<9;k=k+1) slot_pipe[k]<=slot_pipe[k-1];
            if(valid_pipe[8]) add_count<=add_count+21'd1;
            if(push) fifo_write<=fifo_write+6'd1;
            if(bus_awvalid && bus_awready) begin
                aw_held<=1; aw_address<=bus_awaddr; aw_blocked<=state!=IDLE || fault!=0;
            end
            if(bus_wvalid && bus_wready) begin
                data_held<=1; held_data<=bus_wdata; held_strobes<=bus_wstrb;
                data_blocked<=state!=IDLE || fault!=0;
            end
            if(bus_bvalid && bus_bready) bus_bvalid<=0;
            if(bus_rvalid && bus_rready) bus_rvalid<=0;
            if(bus_arvalid && bus_arready) begin
                bus_rvalid<=1; bus_rdata<=read_value;
                bus_rresp<=(read_address_valid && (!select_read_private || lease_id!=0)) ? 2'b00 : 2'b10;
            end
            if(bus_write) begin
                aw_held<=0; data_held<=0; bus_bvalid<=1; bus_bresp<=0;
                if(state!=IDLE || fault!=0 || aw_blocked || data_blocked || held_strobes!=15)
                    bus_bresp<=rejected_write_response;
                else if(aw_address==12'h090 && !write_private) begin
                    // The master must already have retired its CDC responses.
                    // Reject any private traffic overlapping the handoff edge.
                    if(writer!=W_IDLE || outstanding!=0 || axi_arvalid || valid_pipe!=0 ||
                       fifo_count!=0 || ctrl_awvalid || ctrl_wvalid || ctrl_arvalid ||
                       (bus_rvalid && read_private) ||
                       (held_data!=0 && lease_id!=0) ||
                       (held_data==0 && (lease_id==0 || !release_granted))) bus_bresp<=rejected_write_response;
                    else begin lease_id<=held_data;release_granted<=0;end
                end else if(aw_address==12'h098) begin
                    // Only the isolated controller can certify whole-chain retirement.
                    if(!private_write_allowed || held_data!=lease_id || writer!=W_IDLE ||
                       outstanding!=0 || axi_arvalid || valid_pipe!=0 || fifo_count!=0)
                        bus_bresp<=rejected_write_response;
                    else release_granted<=1;
                end else if(!ordinary_write_allowed) bus_bresp<=rejected_write_response;
                else case(aw_address)
                    12'h008: wbase<=held_data;
                    12'h00c: ybase<=held_data;
                    12'h088: if(held_data==0) x_written<=0; else bus_bresp<=rejected_write_response;
                    12'h08c: if(x_written<288) x_written<=x_written+9'd1; else bus_bresp<=rejected_write_response;
                    12'h000: begin
                        if(held_data!=1 && held_data!=2) bus_bresp<=rejected_write_response;
                        else if(held_data==1 && (wbase!=32'hb8001000 || ybase!=32'hba32a000 ||
                            x_written!=288 || start_seq==32'hffffffff)) begin
                            rejected<=1; error_code<=1;
                        end else begin
                            done<=0; rejected<=0; error_code<=0; error_address<=0; error_meta<=0;
                            cycles<=0; ar_count<=0; r_count<=0; add_count<=0;
                            aw_count<=0; w_count<=0; b_count<=0; maximum_outstanding<=0;
                            w_stalls<=0; r_stalls<=0; fifo_write<=0; fifo_read<=0;
                            column<=0; slot<=0; page_beat<=0; outstanding<=0; valid_pipe<=0;
                            if(held_data==1) begin
                                prior_done<=completed ? start_seq : prior_done; completed<=0;
                                start_seq<=start_seq+32'd1; state<=RUN;
                                axi_araddr<=wbase; axi_arvalid<=1; bursts_left<=9000;
                                axi_awaddr<=ybase; x_written<=0;
                            end
                        end
                    end
                    default: bus_bresp<=rejected_write_response;
                endcase
            end
            if(state==RUN) begin
                cycles<=cycles+32'd1;
                if(axi_wvalid && !axi_wready) w_stalls<=w_stalls+32'd1;
                if(axi_rvalid && !axi_rready) r_stalls<=r_stalls+32'd1;
                if(!axi_arvalid && bursts_left!=0 && outstanding<4) axi_arvalid<=1;
                if(ar_fire) begin
                    axi_arvalid<=0; axi_araddr<=axi_araddr+32'd4096;
                    bursts_left<=bursts_left-14'd1; ar_count<=ar_count+14'd1;
                    if(!r_end && outstanding>=maximum_outstanding)
                        maximum_outstanding<=outstanding+3'd1;
                end
                case({ar_fire,r_end})
                    2'b10: outstanding<=outstanding+3'd1;
                    2'b01: outstanding<=outstanding-3'd1;
                    default: begin end
                endcase
                if(r_fire) begin
                    r_count<=r_count+21'd1; page_beat<=page_beat+7'd1;
                    slot<=slot+3'd1;
                    if(slot==7) column<=column==287 ? 9'd0 : column+9'd1;
                end
                if(writer==W_IDLE && fifo_count>=8) writer<=W_ADDR;
                if(b_fire && b_count==499 && axi_bresp==0 && axi_bid==0) begin
                    state<=IDLE; done<=1; completed<=1;
                end
            end
            if(aw_fire) begin writer<=W_DATA; aw_count<=aw_count+9'd1; w_beat<=0; end
            if(w_fire) begin
                fifo_read<=fifo_read+6'd1; w_count<=w_count+12'd1;
                w_beat<=w_beat+3'd1;
                if(w_beat==7) writer<=W_RESP;
            end
            if(b_fire) begin
                writer<=W_IDLE; b_count<=b_count+9'd1; axi_awaddr<=axi_awaddr+32'd256;
            end
            // Never retract a presented AR; fatal retains mapping/ownership.
            if(state==FATAL && ar_fire) axi_arvalid<=0;
            if(fault!=0) begin
                state<=FATAL; done<=0; error_code<=fault;
                error_address<=b_fire ? axi_awaddr : wbase+{6'b0,r_count,5'b0};
                error_meta<={24'b0,axi_bvalid,axi_bresp,axi_rvalid,axi_rlast,axi_rid,axi_rresp};
                if(!axi_arvalid || ar_fire) axi_arvalid<=0;
            end
        end
    end
endmodule
