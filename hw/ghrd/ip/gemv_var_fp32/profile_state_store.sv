// One mutually exclusive state event per clock. Physical writes lag events
// by one clock; forwarding makes the architectural count visible at AR time.
module profile_state_store #(parameter INDEX_W=4) (
    input wire clk, reset, clear,
    input wire increment,
    input wire [INDEX_W-1:0] event_index,
    input wire csr_read,
    input wire [INDEX_W-1:0] csr_index,
    output wire [31:0] csr_data
);
    localparam ENTRIES=1<<INDEX_W;
    (* ramstyle="M20K" *) logic [31:0] event_words [0:ENTRIES-1];
    (* ramstyle="M20K" *) logic [31:0] csr_words [0:ENTRIES-1];
    logic [31:0] event_q,csr_q;
    logic [ENTRIES-1:0] initialized;
    logic pending,pending_initialized;
    logic [INDEX_W-1:0] pending_index;
    logic last_valid;
    logic [INDEX_W-1:0] last_index;
    logic [31:0] last_data;
    logic response_forward,response_initialized;
    logic [31:0] response_data;

    wire [31:0] pending_base=(last_valid && last_index==pending_index) ? last_data :
        pending_initialized ? event_q : 32'b0;
    // Original counters wrap at 32 bits. The top gates events on cycle_count.
    wire [31:0] pending_value=pending_base+32'd1;
    wire commit=pending && !reset && !clear;
    wire csr_collision=pending && pending_index==csr_index;
    assign csr_data=response_forward ? response_data : response_initialized ? csr_q : 32'b0;

    always_ff @(posedge clk) begin
        if(commit) begin
            event_words[pending_index]<=pending_value;
            csr_words[pending_index]<=pending_value;
        end
        if(increment && !reset && !clear) event_q<=event_words[event_index];
        // Same-address read/write never consumes RAM's mixed-port result.
        if(csr_read && !csr_collision) csr_q<=csr_words[csr_index];
    end
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            initialized<=0;pending<=0;pending_initialized<=0;pending_index<=0;
            last_valid<=0;last_index<=0;last_data<=0;
        end else if(clear) begin
            initialized<=0;pending<=0;pending_initialized<=0;pending_index<=0;
            last_valid<=0;last_index<=0;last_data<=0;
        end else begin
            // Commit independently of increment: retain the final busy event.
            last_valid<=commit;
            if(commit) begin
                initialized[pending_index]<=1;
                last_index<=pending_index;
                last_data<=pending_value;
            end
            pending<=increment;
            if(increment) begin
                pending_index<=event_index;
                pending_initialized<=initialized[event_index];
            end
        end
    end
    // clear intentionally does not reset an AR snapshot. AR on the clear edge
    // observes pre-clear state, just as the original FF bank did.
    always_ff @(posedge clk or posedge reset) begin
        if(reset) begin
            response_forward<=0;response_initialized<=0;response_data<=0;
        end else if(csr_read) begin
            response_forward<=csr_collision;
            response_initialized<=initialized[csr_index];
            if(csr_collision) response_data<=pending_value;
        end
    end
endmodule
