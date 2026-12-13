# Run by the independent builder, from hw/ghrd, before BUILD_ID finalization.
package require qsys
load_system qsys_top.qsys
load_component gemv_var_fp32_0
save_component
load_component cls_bw_probe_0
save_component
foreach component {gemv_4x4_test_1 fp32_board_test_0} {
    load_component $component
    save_component
}
foreach {source destination} {ctrl_fixed gemv_4x4_test_1 ctrl_fp fp32_board_test_0} {
    set ownerlink gemv_var_fp32_0.$source/$destination.ctrl_ownership
    if {[lsearch -exact [get_connections] $ownerlink] < 0} {
        add_connection gemv_var_fp32_0.$source $destination.ctrl_ownership
    }
}
set link gemv_var_fp32_0.ctrl_csr_master/cls_bw_probe_0.ctrl_slave
if {[lsearch -exact [get_connections] $link] < 0} {
    add_connection gemv_var_fp32_0.ctrl_csr_master cls_bw_probe_0.ctrl_slave
}
set_connection_parameter_value $link baseAddress 0x00000000
set_connection_parameter_value $link arbitrationPriority 1
set_connection_parameter_value $link defaultConnection false
set_connection_parameter_value $link qsys_mm.clockCrossingAdapter AUTO
save_system qsys_top.qsys
