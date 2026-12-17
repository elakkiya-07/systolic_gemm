# Build og_systolic_gemm + Zynq PS + 2x AXI DMA, then bitstream and reports.
# Run from anywhere:  vivado -mode batch -source vivado/build_vivado.tcl
# Expects the HLS IP to be packaged first (see README).
set here     [file dirname [file normalize [info script]]]
set proj_dir $here/build
set ip_repo  [file normalize $here/../og_systolic_gemm/og_systolic_gemm_rebuild/hls/impl/ip]

create_project -force og_systolic_gemm_vivado $proj_dir -part xc7z020clg400-1
set bp [lindex [get_board_parts -quiet *pynq-z2*] end]
puts "BOARD_PART: $bp"
if {$bp ne ""} { set_property board_part $bp [current_project] }

set_property ip_repo_paths $ip_repo [current_project]
update_ip_catalog

create_bd_design design_1

# --- Zynq PS
set ps [create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7 processing_system7_0]
apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
    -config {make_external "FIXED_IO, DDR" apply_board_preset "1" Master "Disable" Slave "Disable"} $ps
set_property -dict [list CONFIG.PCW_USE_S_AXI_HP0 {1} \
                         CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ {100}] $ps

# --- DMAs
set dma0 [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_dma axi_dma_0]
set_property -dict [list CONFIG.c_include_sg {0} CONFIG.c_include_mm2s {1} CONFIG.c_include_s2mm {1} \
                         CONFIG.c_m_axis_mm2s_tdata_width {32} CONFIG.c_s_axis_s2mm_tdata_width {32}] $dma0
set dma1 [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_dma axi_dma_1]
set_property -dict [list CONFIG.c_include_sg {0} CONFIG.c_include_mm2s {1} CONFIG.c_include_s2mm {0} \
                         CONFIG.c_m_axis_mm2s_tdata_width {32}] $dma1

# --- HLS IP
set acc [create_bd_cell -type ip -vlnv xilinx.com:hls:og_systolic_gemm:1.0 og_systolic_gemm_0]

# --- Streams
connect_bd_intf_net [get_bd_intf_pins axi_dma_0/M_AXIS_MM2S] [get_bd_intf_pins og_systolic_gemm_0/in_A]
connect_bd_intf_net [get_bd_intf_pins axi_dma_1/M_AXIS_MM2S] [get_bd_intf_pins og_systolic_gemm_0/in_B]
connect_bd_intf_net [get_bd_intf_pins og_systolic_gemm_0/out_C] [get_bd_intf_pins axi_dma_0/S_AXIS_S2MM]

# --- Control: GP0 -> accelerator CTRL + DMA lite ports
foreach slv {/og_systolic_gemm_0/s_axi_CTRL /axi_dma_0/S_AXI_LITE /axi_dma_1/S_AXI_LITE} {
    apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
        -config [list Clk_master {/processing_system7_0/FCLK_CLK0 (100 MHz)} \
                      Clk_slave {Auto} Clk_xbar {Auto} \
                      Master {/processing_system7_0/M_AXI_GP0} Slave $slv \
                      ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}] \
        [get_bd_intf_pins $slv]
}

# --- Data: DMA memory ports -> HP0, all three masters through ONE interconnect
set fclk {/processing_system7_0/FCLK_CLK0 (100 MHz)}
apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
    -config [list Clk_master $fclk Clk_slave $fclk Clk_xbar $fclk \
                  Master {/axi_dma_0/M_AXI_MM2S} Slave {/processing_system7_0/S_AXI_HP0} \
                  ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}] \
    [get_bd_intf_pins /processing_system7_0/S_AXI_HP0]
set hp_ic [lindex [get_bd_cells -of_objects [get_bd_intf_nets -of_objects [get_bd_intf_pins /processing_system7_0/S_AXI_HP0]] -filter {NAME != processing_system7_0}] 0]
puts "HP0_INTERCONNECT: $hp_ic"
foreach mst {/axi_dma_0/M_AXI_S2MM /axi_dma_1/M_AXI_MM2S} {
    apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
        -config [list Clk_master $fclk Clk_slave $fclk Clk_xbar $fclk \
                      Master $mst Slave {/processing_system7_0/S_AXI_HP0} \
                      ddr_seg {Auto} intc_ip "/$hp_ic" master_apm {0}] \
        [get_bd_intf_pins $mst]
}

assign_bd_address
# Hard check: every DMA master address space must map DDR through HP0
foreach sp {axi_dma_0/Data_MM2S axi_dma_0/Data_S2MM axi_dma_1/Data_MM2S} {
    set segs [get_bd_addr_segs -quiet -of_objects [get_bd_addr_spaces $sp]]
    puts "ADDRSPACE $sp -> $segs"
    if {[llength $segs] == 0} { error "Address space $sp has no mapped segment" }
}
regenerate_bd_layout
validate_bd_design
save_bd_design

puts "FCLK0_ACTUAL: [get_property CONFIG.PCW_ACT_FPGA0_PERIPHERAL_FREQMHZ $ps]"
foreach c [get_bd_addr_segs -quiet] { if {[get_property -quiet OFFSET $c] ne ""} { puts "ADDR: $c [get_property OFFSET $c] [get_property RANGE $c]" } }

set bd_file [get_files design_1.bd]
set wrapper [make_wrapper -files $bd_file -top]
add_files -norecurse $wrapper
set_property top design_1_wrapper [current_fileset]
update_compile_order -fileset sources_1

launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
puts "IMPL_STATUS: [get_property STATUS [get_runs impl_1]]"
puts "SYNTH_STATUS: [get_property STATUS [get_runs synth_1]]"

open_run impl_1
file mkdir $proj_dir/reports
report_timing_summary -max_paths 10 -file $proj_dir/reports/timing_summary_routed.rpt
report_utilization -file $proj_dir/reports/utilization_placed.rpt
report_clocks -file $proj_dir/reports/clocks.rpt
puts "DONE"
