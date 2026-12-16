# pico_poke convenience targets
.PHONY: test lint waves build clean
test:
	cd sim && python3 -m pytest -q test_all.py
lint:
	verilator --lint-only -Wall -Isim/stubs rtl/*.v sim/stubs/IBUFDS.v --top-module top_poke
waves:
	cd sim && WAVES=1 python3 -m pytest -q test_all.py
build:
	vivado -mode batch -source scripts/build.tcl
clean:
	rm -rf sim/sim_build sim/__pycache__ sim/tests/__pycache__ build_vivado
