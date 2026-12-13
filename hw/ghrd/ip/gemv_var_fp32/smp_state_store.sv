// Sampler-only architectural configuration and transactional result storage.
// Port A writes, port B synchronously reads; CPU and CFG share port B.
module smp_state_store (
    input wire clk, reset, active_bank,
    output logic ready,
    input wire host_write,
    input wire [1:0] host_index,
    input wire [31:0] host_data,
    input wire result_write,
    input wire [2:0] result_index,
    input wire [31:0] result_data,
    input wire cfg_read,
    input wire [1:0] cfg_index,
    input wire csr_read,
    input wire [4:0] csr_address,
    output logic [31:0] read_data
);
    (* ramstyle="M20K" *) logic [31:0] words [0:31];
    logic [4:0] initialize_address;
    function automatic [4:0] config_address(input logic [1:0] index);
        config_address=index[1] ? {1'b1,active_bank,2'b11,index[0]} : {4'b0,index[0]};
    endfunction
    wire [4:0] write_address=!ready ? initialize_address : host_write ?
        config_address(host_index) : {1'b1,!active_bank,result_index};
    wire [31:0] write_data=!ready ? 32'b0 : host_write ? host_data : result_data;
    wire [4:0] read_address=cfg_read ? config_address(cfg_index) : csr_address;
    always_ff @(posedge clk) begin
        if(!reset && (!ready || host_write || result_write)) words[write_address]<=write_data;
        if(ready && (cfg_read || csr_read)) read_data<=words[read_address];
    end
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin ready<=0;initialize_address<=0;end
        else if(!ready) begin
            if(initialize_address==31) ready<=1;
            else initialize_address<=initialize_address+1'b1;
        end
    end
endmodule
