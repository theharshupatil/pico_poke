# Vivado non-project build for pico_poke (KC705, XC7K325T-2FFG900)
# usage (from the pico_poke folder):  vivado -mode batch -source scripts/build.tcl
set out build_vivado
file mkdir $out
read_verilog [glob rtl/*.v]
read_xdc constr/kc705_poke.xdc
synth_design -top top_poke -part xc7k325tffg900-2
write_checkpoint -force $out/post_synth.dcp
opt_design
place_design
phys_opt_design
route_design
report_timing_summary -file $out/timing.rpt
report_utilization    -file $out/util.rpt
report_clock_interaction -file $out/clocks.rpt
write_checkpoint -force $out/post_route.dcp
write_bitstream -force $out/top_poke.bit
puts "\n>>> Check $out/timing.rpt : WNS and WHS must be >= 0 <<<"
