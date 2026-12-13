// Qualify the asynchronous reset request for the new 200 MHz domain.
// Qsys probe_reset_ctrl captures assertion and synchronizes release.
module cls_probe_reset (
    input logic system_reset_n,
    input logic pll_locked,
    output logic reset_request_200
);
    assign reset_request_200=!(system_reset_n && pll_locked);
endmodule
