# cls_bw_probe_hw.tcl
# Platform Designer component definition for cls_bw_probe

package require qsys

set_module_property NAME cls_bw_probe
set_module_property DISPLAY_NAME "CLS1 Strict Full Classifier"
set_module_property VERSION 1.0
set_module_property GROUP "Memory Test"
set_module_property DESCRIPTION \
    "Eight-lane separately rounded FP32 full classifier with four-outstanding reads"
set_module_property AUTHOR "Custom"
set_module_property INSTANTIATE_IN_SYSTEM_MODULE true

# ------------------------------------------------------------
# Filesets
# ------------------------------------------------------------

add_fileset QUARTUS_SYNTH QUARTUS_SYNTH "" ""
set_fileset_property QUARTUS_SYNTH TOP_LEVEL cls_bw_probe
set_fileset_property QUARTUS_SYNTH ENABLE_RELATIVE_INCLUDE_PATHS false

add_fileset_file cls_bw_probe.sv SYSTEM_VERILOG \
    PATH cls_bw_probe.sv TOP_LEVEL_FILE

add_fileset SIM_VERILOG SIM_VERILOG "" ""
set_fileset_property SIM_VERILOG TOP_LEVEL cls_bw_probe

add_fileset_file cls_bw_probe.sv SYSTEM_VERILOG \
    PATH cls_bw_probe.sv

# ------------------------------------------------------------
# One clock / one active-high reset
# ------------------------------------------------------------

add_interface clk clock end
set_interface_property clk clockRate 0
add_interface_port clk clk clk Input 1

add_interface reset reset end
set_interface_property reset associatedClock clk
set_interface_property reset synchronousEdges DEASSERT
add_interface_port reset reset reset Input 1

# ------------------------------------------------------------
# AXI4-Lite CSR subordinate
# 12-bit byte address -> 4 KiB aperture
# ------------------------------------------------------------

add_interface csr_slave axi4lite end
set_interface_property csr_slave associatedClock clk
set_interface_property csr_slave associatedReset reset
set_interface_property csr_slave readAcceptanceCapability 1
set_interface_property csr_slave writeAcceptanceCapability 1
set_interface_property csr_slave combinedAcceptanceCapability 2

foreach port_spec {
    {csr_awaddr  awaddr  Input  12}
    {csr_awprot  awprot  Input  3}
    {csr_awvalid awvalid Input  1}
    {csr_awready awready Output 1}

    {csr_wdata   wdata   Input  32}
    {csr_wstrb   wstrb   Input  4}
    {csr_wvalid  wvalid  Input  1}
    {csr_wready  wready  Output 1}

    {csr_bresp   bresp   Output 2}
    {csr_bvalid  bvalid  Output 1}
    {csr_bready  bready  Input  1}

    {csr_araddr  araddr  Input  12}
    {csr_arprot  arprot  Input  3}
    {csr_arvalid arvalid Input  1}
    {csr_arready arready Output 1}

    {csr_rdata   rdata   Output 32}
    {csr_rresp   rresp   Output 2}
    {csr_rvalid  rvalid  Output 1}
    {csr_rready  rready  Input  1}
} {
    add_interface_port csr_slave {*}$port_spec
}

add_interface ctrl_slave axi4lite end
set_interface_property ctrl_slave associatedClock clk
set_interface_property ctrl_slave associatedReset reset
set_interface_property ctrl_slave readAcceptanceCapability 1
set_interface_property ctrl_slave writeAcceptanceCapability 1
set_interface_property ctrl_slave combinedAcceptanceCapability 2

foreach port_spec {
    {ctrl_awaddr  awaddr  Input  12}
    {ctrl_awprot  awprot  Input  3}
    {ctrl_awvalid awvalid Input  1}
    {ctrl_awready awready Output 1}

    {ctrl_wdata   wdata   Input  32}
    {ctrl_wstrb   wstrb   Input  4}
    {ctrl_wvalid  wvalid  Input  1}
    {ctrl_wready  wready  Output 1}

    {ctrl_bresp   bresp   Output 2}
    {ctrl_bvalid  bvalid  Output 1}
    {ctrl_bready  bready  Input  1}

    {ctrl_araddr  araddr  Input  12}
    {ctrl_arprot  arprot  Input  3}
    {ctrl_arvalid arvalid Input  1}
    {ctrl_arready arready Output 1}

    {ctrl_rdata   rdata   Output 32}
    {ctrl_rresp   rresp   Output 2}
    {ctrl_rvalid  rvalid  Output 1}
    {ctrl_rready  rready  Input  1}
} {
    add_interface_port ctrl_slave {*}$port_spec
}

# ------------------------------------------------------------
# AXI4 memory manager
# ID zero only; one local ID bit leaves routing bits within the DDR agent's 5 bits.
# ------------------------------------------------------------

add_interface axi_master axi4 start
set_interface_property axi_master associatedClock clk
set_interface_property axi_master associatedReset reset
set_interface_property axi_master readIssuingCapability 4
set_interface_property axi_master writeIssuingCapability 1
set_interface_property axi_master combinedIssuingCapability 5

foreach port_spec {
    {axi_awid    awid    Output 1}
    {axi_awaddr  awaddr  Output 32}
    {axi_awlen   awlen   Output 8}
    {axi_awsize  awsize  Output 3}
    {axi_awburst awburst Output 2}
    {axi_awlock  awlock  Output 1}
    {axi_awcache awcache Output 4}
    {axi_awprot  awprot  Output 3}
    {axi_awqos   awqos   Output 4}
    {axi_awvalid awvalid Output 1}
    {axi_awready awready Input  1}

    {axi_wdata   wdata   Output 256}
    {axi_wstrb   wstrb   Output 32}
    {axi_wlast   wlast   Output 1}
    {axi_wvalid  wvalid  Output 1}
    {axi_wready  wready  Input  1}

    {axi_bid     bid     Input  1}
    {axi_bresp   bresp   Input  2}
    {axi_bvalid  bvalid  Input  1}
    {axi_bready  bready  Output 1}

    {axi_arid    arid    Output 1}
    {axi_araddr  araddr  Output 32}
    {axi_arlen   arlen   Output 8}
    {axi_arsize  arsize  Output 3}
    {axi_arburst arburst Output 2}
    {axi_arlock  arlock  Output 1}
    {axi_arcache arcache Output 4}
    {axi_arprot  arprot  Output 3}
    {axi_arqos   arqos   Output 4}
    {axi_arvalid arvalid Output 1}
    {axi_arready arready Input  1}

    {axi_rid     rid     Input  1}
    {axi_rdata   rdata   Input  256}
    {axi_rresp   rresp   Input  2}
    {axi_rlast   rlast   Input  1}
    {axi_rvalid  rvalid  Input  1}
    {axi_rready  rready  Output 1}
} {
    add_interface_port axi_master {*}$port_spec
}
