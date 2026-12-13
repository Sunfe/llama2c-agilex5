// Finite request ownership, slot credit, and private classifier CSR manager.
// Numerical scheduling and validation are immutable instructions in smp_rom.
module ctrl_control (
    input wire clk, reset,
    input wire host_write, input wire [11:0] host_address,
    input wire [31:0] host_data, input wire [3:0] host_strobe,
    output logic host_allowed,
    input wire [11:0] read_address, output logic [31:0] read_data,
    input wire numerical_idle, fabric_idle, peers_idle, state_ready,
    output logic start, output wire leased, output logic running,
    input wire engine_done, input wire [31:0] engine_error, engine_pc,
    input wire engine_rejected, sample_commit,
    input wire ext_valid, input wire [7:0] ext_opcode,
    input wire [31:0] ext_index, ext_value,
    output logic ext_ready, ext_error, output logic [31:0] ext_data,
    output wire cfg_write, input wire cfg_allowed,
    output wire [11:0] cfg_address, output wire [31:0] cfg_data,
    output wire child_start, input wire [31:0] child_status,
    output wire [11:0] child_read_address, output wire info_read, input wire [31:0] child_read_data,
    output wire [8:0] x_index, input wire [8:0] x_limit, input wire [31:0] x_data,
    output wire result_read, output wire [2:0] result_index,
    input wire [31:0] result_data,
    output wire [31:0] master_awaddr, output wire [2:0] master_awprot,
    output wire master_awvalid, input wire master_awready,
    output wire [31:0] master_wdata, output wire [3:0] master_wstrb,
    output wire master_wvalid, input wire master_wready,
    input wire [1:0] master_bresp, input wire master_bvalid, output wire master_bready,
    output wire [31:0] master_araddr, output wire [2:0] master_arprot,
    output wire master_arvalid, input wire master_arready,
    input wire [31:0] master_rdata, input wire [1:0] master_rresp,
    input wire master_rvalid, output wire master_rready
);
    localparam [3:0] E_IDLE=0,E_LAUNCH=1,E_NUMERIC=2,E_READ1=3,E_READ2=4,
        E_CSR_AR=5,E_CSR_R=6,E_CSR_W=7,E_CSR_B=8,E_CREDIT=9,E_REPLY=10;
    logic [3:0] estate;
    logic [31:0] lease_id, request_id, last_request;
    logic [8:0] slot_sequence, forwards, samples;
    logic [31:0] base_sequence, w_min, w_max, model_tag, max_forwards, generation;
    logic [3:0] stage;
    logic [10:0] location;
    logic [8:0] first_error;
    logic success, rejected, fatal, slot_valid, ack_qualified, aw_sent, w_sent;
    logic reply_error;
    logic release_transaction, release_granted;
    logic [31:0] reply_data;
    wire whole_idle=numerical_idle && fabric_idle && peers_idle && estate==E_IDLE && !slot_valid && !running;
    assign leased=lease_id!=0;
    wire selected=host_address>=12'h900 && host_address<=12'h95c;
    always_comb begin
        host_allowed=0;
        if(selected && host_strobe==15 && host_address[1:0]==0) begin
            case(host_address)
                12'h908: host_allowed=host_data==1 ?
                    (leased && whole_idle && state_ready && !fatal && !release_granted && request_id==lease_id &&
                     request_id>last_request && max_forwards!=0 && max_forwards<=256 &&
                     base_sequence<=32'hffffffff-max_forwards) :
                    (host_data==4 && !leased && whole_idle && !fatal);
                12'h910: host_allowed=!leased && whole_idle && !fatal && host_data>last_request;
                12'h918: host_allowed=slot_valid && host_data==request_id;
                12'h91c: host_allowed=slot_valid && ack_qualified && host_data==slot_sequence;
                12'h930: host_allowed=whole_idle && !fatal &&
                    ((!leased && host_data!=0 && host_data==request_id) ||
                     (leased && host_data==0 && release_granted));
                12'h95c: host_allowed=host_data==lease_id && leased && whole_idle && !fatal &&
                    !release_granted && (success || rejected || request_id>last_request);
                12'h93c,12'h940,12'h944,12'h948,12'h94c,12'h950:
                    host_allowed=!leased && whole_idle && !fatal;
                default: host_allowed=0;
            endcase
        end
    end
    always_comb begin
        read_data=0;
        case(read_address)
            12'h900: read_data=32'h43545231;
            12'h904: read_data=1;
            12'h90c: read_data={25'b0,rejected,leased,slot_valid,slot_valid,first_error!=0,success,running};
            12'h910: read_data=request_id;
            12'h914: read_data=slot_sequence;
            12'h920: read_data=stage;
            12'h924: read_data=location;
            12'h928: read_data=first_error;
            12'h92c: read_data=engine_pc;
            12'h930: read_data=lease_id;
            12'h934,12'h938: read_data=forwards;
            12'h93c: read_data=base_sequence;
            12'h940: read_data=w_min;
            12'h944: read_data=w_max;
            12'h948: read_data=model_tag;
            12'h94c: read_data=max_forwards;
            12'h950: read_data=generation;
            12'h954: read_data={26'b0,!peers_idle,!fabric_idle,!numerical_idle,estate!=E_IDLE,slot_valid,running};
            12'h958: read_data=samples;
            12'h95c: read_data={30'b0,release_transaction,release_granted};
            default: read_data=0;
        endcase
    end
    wire config_offset=ext_index==0 || ext_index==8 || ext_index==12 || ext_index==16 ||
        ext_index==20 || ext_index==24 || ext_index==28 || ext_index==44 || ext_index==48 ||
        ext_index==32'h604 || ext_index==32'h608 || ext_index==32'h644 ||
        ext_index==32'h648 || ext_index==32'h684 || ext_index==32'h688 ||
        ext_index==32'h800 || ext_index==32'h804 || ext_index==32'h808 ||
        ext_index==32'h840 || ext_index==32'h884 || ext_index==32'h888 ||
        ext_index==32'h88c || ext_index==32'h890;
    wire private_write_offset=ext_index==0 || ext_index==8 || ext_index==12 ||
        ext_index==32'h88 || ext_index==32'h8c;
    wire private_read_offset=ext_index[1:0]==0 &&
        ((ext_index>=4 && ext_index<=32'h7c) || ext_index==32'h88 || ext_index==32'h90 || ext_index==32'h94);
    assign cfg_write=estate==E_IDLE && ext_valid && ext_opcode==26 && config_offset && numerical_idle && state_ready;
    assign cfg_address=ext_index[11:0]; assign cfg_data=ext_value;
    assign child_start=estate==E_LAUNCH;
    assign child_read_address=ext_index[11:0];
    assign info_read=estate==E_READ1 && ext_opcode==35;
    assign x_index=ext_value[8:0];
    assign result_read=estate==E_READ1 && ext_opcode==32;
    assign result_index=ext_index[2:0];
    assign master_awaddr=release_transaction ? 32'h98 : {20'b0,ext_index[11:0]};assign master_awprot=0;
    assign master_awvalid=estate==E_CSR_W && !aw_sent;
    assign master_wdata=release_transaction ? lease_id : ext_value;assign master_wstrb=15;
    assign master_wvalid=estate==E_CSR_W && !w_sent;
    assign master_bready=estate==E_CSR_B;
    assign master_araddr={20'b0,ext_index[11:0]};assign master_arprot=0;
    assign master_arvalid=estate==E_CSR_AR;
    assign master_rready=estate==E_CSR_R;
    always_comb begin
        ext_ready=estate==E_REPLY;
        ext_error=reply_error;
        ext_data=reply_data;
    end
    task automatic reply(input logic bad,input logic [31:0] data);
        begin reply_error<=bad;reply_data<=data;estate<=E_REPLY;end
    endtask
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            estate<=E_IDLE;lease_id<=0;request_id<=0;last_request<=0;slot_sequence<=0;
            base_sequence<=0;w_min<=0;w_max<=0;model_tag<=0;max_forwards<=0;generation<=0;
            forwards<=0;samples<=0;stage<=0;location<=0;first_error<=0;
            success<=0;rejected<=0;fatal<=0;slot_valid<=0;ack_qualified<=0;
            aw_sent<=0;w_sent<=0;reply_error<=0;reply_data<=0;start<=0;running<=0;
            release_transaction<=0;release_granted<=0;
        end else begin
            start<=0;
            if(host_write && (host_address==12'h918 || host_address==12'h91c)) ack_qualified<=0;
            if(sample_commit) begin
                if(samples<256) samples<=samples+1'b1;
                else begin fatal<=1;if(first_error==0) first_error<=9'h102;end
            end
            if(host_write && host_allowed) begin
                case(host_address)
                    12'h910: begin
                        request_id<=host_data;success<=0;rejected<=0;first_error<=0;
                        forwards<=0;samples<=0;slot_sequence<=0;
                    end
                    12'h930: begin lease_id<=host_data;release_granted<=0;end
                    12'h95c: begin
                        release_transaction<=1;aw_sent<=0;w_sent<=0;estate<=E_CSR_W;
                    end
                    12'h93c: base_sequence<=host_data;
                    12'h940: w_min<=host_data;
                    12'h944: w_max<=host_data;
                    12'h948: model_tag<=host_data;
                    12'h94c: max_forwards<=host_data;
                    12'h950: generation<=host_data;
                    12'h918: ack_qualified<=1;
                    12'h91c: begin slot_valid<=0;ack_qualified<=0;end
                    12'h908: begin
                        success<=0;rejected<=0;first_error<=0;
                        if(host_data==1) begin
                            start<=1;running<=1;last_request<=request_id;
                            slot_sequence<=0;forwards<=0;samples<=0;stage<=0;location<=0;ack_qualified<=0;
                        end
                    end
                    default: begin end
                endcase
            end
            if(engine_done && running) begin
                running<=0;success<=engine_error==0 && !slot_valid && estate==E_IDLE;
                rejected<=engine_rejected && forwards==0 && samples==0;
                if(engine_error!=0) begin
                    if(first_error==0) first_error<=engine_error>511 ? 9'h103 : engine_error[8:0];
                    fatal<=!(engine_rejected && forwards==0 && samples==0);
                end
            end
            case(estate)
                E_IDLE: if(ext_valid) begin
                    case(ext_opcode)
                        26: if(!config_offset || !numerical_idle) reply(1,0);
                            else if(state_ready) reply(!cfg_allowed,0);
                        27: if(!numerical_idle || !fabric_idle) reply(1,0);else estate<=E_LAUNCH;
                        28: if(!numerical_idle || child_status!=2 || ext_value>={23'b0,x_limit}) reply(1,0);
                            else estate<=E_READ1;
                        29: if(!leased || !private_read_offset) reply(1,0);else estate<=E_CSR_AR;
                        30: if(!leased || !private_write_offset) reply(1,0);else begin
                            aw_sent<=0;w_sent<=0;estate<=E_CSR_W;
                        end
                        32: if(ext_index>7) reply(1,0);else if(state_ready) estate<=E_READ1;
                        33: begin
                            case(ext_index)
                                0: if(ext_value<=15) stage<=ext_value[3:0];
                                1: if(ext_value<=1535) location<=ext_value[10:0];
                                2: if(forwards<max_forwards && forwards<256) forwards<=forwards+1'b1;
                                default: begin end
                            endcase
                            reply(ext_index>2 || (ext_index==0 && ext_value>15) ||
                                (ext_index==1 && ext_value>1535) ||
                                (ext_index==2 && (forwards>=max_forwards || forwards>=256)),0);
                        end
                        34: if(!numerical_idle || !fabric_idle || slot_valid || slot_sequence>=max_forwards)
                                reply(1,0);
                            else begin slot_valid<=1;ack_qualified<=0;slot_sequence<=slot_sequence+1'b1;estate<=E_CREDIT;end
                        35: if(ext_index>4095 || ext_index[1:0]!=0) reply(1,0);
                            else if(state_ready) estate<=E_READ1;
                        default: reply(1,0);
                    endcase
                end
                E_LAUNCH: estate<=E_NUMERIC;
                E_NUMERIC: if(numerical_idle && child_status[1]) reply(child_status!=2,child_status);
                    else if(child_status[2]) reply(1,child_status);
                E_READ1: estate<=E_READ2;
                E_READ2: reply(0,ext_opcode==32 ? result_data : ext_opcode==35 ? child_read_data : x_data);
                E_CSR_AR: if(master_arready) estate<=E_CSR_R;
                E_CSR_R: if(master_rvalid) reply(master_rresp!=0,master_rdata);
                E_CSR_W: begin
                    if(master_awready) aw_sent<=1;
                    if(master_wready) w_sent<=1;
                    if((aw_sent || master_awready) && (w_sent || master_wready)) estate<=E_CSR_B;
                end
                E_CSR_B: if(master_bvalid) begin
                    if(release_transaction) begin
                        release_transaction<=0;estate<=E_IDLE;
                        if(master_bresp==0) release_granted<=1;
                        else begin fatal<=1;if(first_error==0) first_error<=32'h101;end
                    end else reply(master_bresp!=0,0);
                end
                E_CREDIT: if(!slot_valid) reply(0,0);
                E_REPLY: estate<=E_IDLE;
                default: begin fatal<=1;if(first_error==0) first_error<=32'h100;end
            endcase
        end
    end
endmodule
