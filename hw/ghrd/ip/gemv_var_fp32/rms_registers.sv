module rms_registers (
    input logic clk, reset, busy, write_commit,
    input logic [11:0] write_address, read_address,
    input logic [31:0] write_data,
    input logic [3:0] write_strobe,
    output logic write_allowed, read_decoded,
    output logic [31:0] read_data,
    output logic [31:0] enable_reg, layer_reg, type_reg,
    output logic [12:0] valid_banks,
    input logic [11:0] weight_address,
    output logic [31:0] weight_data,
    input logic [31:0] status, error_code, cycles, requests,
    output logic [8:0] debug_index,
    input logic [31:0] debug_data,
    input logic debug_valid
);
    (* ramstyle = "M20K" *) logic [31:0] weights [0:4095];
    logic [31:0] index_reg, debug_reg;
    logic [31:0] expected_index;
    logic [8:0] loaded_count;
    logic [3:0] loading_bank, indexed_bank;
    logic bank_start, valid_index;
    logic accepted;

    function automatic [31:0] merge_word(
        input logic [31:0] previous, incoming, input logic [3:0] strobe);
        for (int byte_index=0; byte_index<4; byte_index++)
            merge_word[byte_index*8 +: 8] = strobe[byte_index] ?
                incoming[byte_index*8 +: 8] : previous[byte_index*8 +: 8];
    endfunction

    always_comb begin
        indexed_bank=0; bank_start=0; valid_index=index_reg<32'd3744;
        for (int bank_index=0; bank_index<13; bank_index++) begin
            if (index_reg>=32'(bank_index*288) && index_reg<32'((bank_index+1)*288))
                indexed_bank=4'(bank_index);
            if (index_reg==32'(bank_index*288)) bank_start=1;
        end
        write_allowed=0;
        if (!busy) case (write_address)
            12'h800,12'h804,12'h808,12'h818,12'h830: write_allowed=1;
            12'h81c: write_allowed=valid_index && write_strobe==4'hf && write_data[30:23]!=8'hff;
            12'h824: write_allowed=write_strobe==4'hf && write_data<13 &&
                write_data=={28'b0,loading_bank} && loaded_count==288 && index_reg==expected_index;
            default: begin end
        endcase
    end
    assign accepted = !reset && write_commit && write_allowed;
    assign debug_index = debug_reg<288 ? debug_reg[8:0] : 9'b0;
    always_ff @(posedge clk) begin
        weight_data<=weights[busy ? weight_address : valid_index ? index_reg[11:0] : 12'b0];
        if (accepted && write_address==12'h81c) weights[index_reg[11:0]]<=write_data;
    end
    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            enable_reg<=0; layer_reg<=0; type_reg<=0; index_reg<=0; debug_reg<=0;
            valid_banks<=0; expected_index<=0; loaded_count<=0; loading_bank<=0;
        end else if (accepted) case (write_address)
            12'h800: enable_reg<=merge_word(enable_reg,write_data,write_strobe);
            12'h804: layer_reg<=merge_word(layer_reg,write_data,write_strobe);
            12'h808: type_reg<=merge_word(type_reg,write_data,write_strobe);
            12'h830: debug_reg<=merge_word(debug_reg,write_data,write_strobe);
            12'h818: if (|write_strobe) begin
                index_reg<=merge_word(index_reg,write_data,write_strobe); loaded_count<=0;
            end
            12'h81c: begin
                valid_banks[indexed_bank]<=0;
                index_reg<=index_reg+32'd1; expected_index<=index_reg+32'd1;
                if (bank_start) begin loading_bank<=indexed_bank; loaded_count<=1; end
                else if (loaded_count!=0 && loaded_count<288 && index_reg==expected_index &&
                         loading_bank==indexed_bank) loaded_count<=loaded_count+9'd1;
                else loaded_count<=0;
            end
            12'h824: begin valid_banks[loading_bank]<=1; loaded_count<=0; end
            default: begin end
        endcase
    end
    always_comb begin
        read_decoded=1; read_data=0;
        case (read_address)
            12'h800: read_data=enable_reg;
            12'h804: read_data=layer_reg;
            12'h808: read_data=type_reg;
            12'h80c: read_data=status;
            12'h810: read_data=32'h524d534e;
            12'h814: read_data=32'h00010001;
            12'h818: read_data=index_reg;
            12'h81c: read_data=valid_index && !busy ? weight_data : 32'b0;
            12'h820: read_data={19'b0,valid_banks};
            12'h824: read_data=0;
            12'h828: read_data=cycles;
            12'h82c: read_data=error_code;
            12'h830: read_data=debug_reg;
            12'h834: read_data=debug_reg<288 && !busy && debug_valid ? debug_data : 32'b0;
            12'h838: read_data=requests;
            default: read_decoded=0;
        endcase
    end
endmodule
