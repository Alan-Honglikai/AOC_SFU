#   Read in top module
source ../script/.synopsys_dc.setup
set src_files {
    ../src/sfu_pkg.sv
    ../src/fifo_async.sv
    ../src/sram_dual_port.sv
    ../src/skid_buffer.sv
    ../src/plf_unit_gelu.sv
    ../src/plf_unit_shared.sv
    ../src/gelu_sfu.sv
    ../src/layernorm_sfu.sv
    ../src/softmax_sfu.sv
    ../src/sfu_top.sv
}
analyze -format sverilog $src_files
elaborate sfu_top

#   SET POWER INTENT and ENVIRONMENT
current_design sfu_top
link

#   Set Design Environment
set_host_options -max_core 8
source ../script/DC.sdc
check_design
uniquify
set_fix_multiple_port_nets -all -buffer_constants [get_designs *]
set_max_area 0


#   Synthesize circuit
compile -map_effort high -area_effort high
#compile_ultra

#   Create Report
#timing report(setup time)
report_timing -path full -delay max -nworst 1 -max_paths 1 -significant_digits 4 -sort_by group > ../syn/sfu_top_timing_max_rpt.txt
#timing report(hold time)
report_timing -path full -delay min -nworst 1 -max_paths 1 -significant_digits 4 -sort_by group > ../syn/sfu_top_timing_min_rpt.txt
#area report
report_area -nosplit > ../syn/sfu_top_area_rpt.txt
#report power
report_power -analysis_effort low > ../syn/sfu_top_power_rpt.txt

#   Save syntheized file
write -hierarchy -format verilog -output {../syn/sfu_top_syn.v}
write_sdf -version 3.0 -context verilog {../syn/sfu_top_syn.sdf}
write_sdc ../syn/sfu_top_syn.sdc

