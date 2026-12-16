"""
pytest entry point: builds each testbench with Icarus and runs its cocotb tests.

    cd sim
    pytest -v test_all.py                 # everything
    pytest -v test_all.py -k mii          # one testbench
    WAVES=1 pytest test_all.py -k top     # also dump waveforms (sim_build/<name>/*.fst)

Parameters are shrunk (debounce 20 cycles, timeouts in microseconds) so the
whole suite runs in a few minutes; the RTL defaults are the real-board values.
"""
import os
from pathlib import Path

import pytest
from cocotb_tools.runner import get_runner

SIM = Path(__file__).resolve().parent
RTL = SIM.parent / "rtl"
WRAP = SIM / "wrappers"
TESTS = SIM / "tests"
WAVES = os.environ.get("WAVES", "0") == "1"


def rtl(*names):
    return [RTL / f"{n}.v" for n in names]


def run(name, sources, toplevel, test_module, parameters=None, testcase=None):
    runner = get_runner("icarus")
    build_dir = SIM / "sim_build" / name
    runner.build(sources=sources, hdl_toplevel=toplevel, parameters=parameters or {},
                 build_dir=build_dir, always=True, timescale=("1ns", "1ps"), waves=WAVES)
    results = runner.test(hdl_toplevel=toplevel, test_module=test_module,
                          build_dir=build_dir, test_dir=TESTS, waves=WAVES,
                          testcase=testcase, results_xml=str(build_dir / f"results_{testcase or name}.xml"),
                          extra_env={"PYTHONPATH": str(TESTS)})
    # fail the pytest test if any cocotb test failed
    from cocotb_tools.check_results import get_results
    total, failed = get_results(results)
    assert failed == 0, f"{failed} of {total} cocotb tests failed in {name}"


def test_sync_debounce():
    run("sync_debounce", rtl("sync_debounce"), "sync_debounce", "test_sync_debounce",
        {"DEBOUNCE_CYCLES": 20})


def test_btn_to_req():
    run("btn_to_req", rtl("btn_to_req"), "btn_to_req", "test_btn_to_req", {"JOG_STEPS": 3})


def test_crc32():
    run("crc32", rtl("crc32_d8"), "crc32_d8", "test_crc32")


def test_async_fifo():
    run("async_fifo", rtl("async_fifo"), "async_fifo", "test_async_fifo",
        {"WIDTH": 10, "ADDR_W": 4})


def test_uart_tx():
    run("uart_tx", rtl("uart_tx"), "uart_tx", "test_uart_tx", {"CLKS_PER_BIT": 8})


def test_mdio_init():
    run("mdio_init", rtl("mdio_init"), "mdio_init", "test_mdio_init", {"MDC_DIV": 4})


def test_mii():
    run("mii", rtl("crc32_d8", "async_fifo", "mii_tx", "mii_rx") + [WRAP / "mii_loop_tb.v"],
        "mii_loop_tb", "test_mii")


def test_eth_tx():
    run("eth_tx", rtl("crc32_d8", "async_fifo", "mii_tx", "eth_tx") + [WRAP / "ethtx_tb.v"],
        "ethtx_tb", "test_eth_tx")


@pytest.mark.parametrize("cfg", [1, 2])
def test_pico_cmd(cfg):
    if cfg == 1:     # single motor per axis, like the lab (two-digit slave address)
        p = dict(H_A_ADDR=0, H_A_CH=2, H_A_INV=0, H_B_EN=0,
                 V_A_ADDR=12, V_A_CH=3, V_A_INV=1, V_B_EN=0,
                 POS_LIMIT=5, LINE_GAP_CYCLES=50, TERM_CRLF=1)
    else:            # pair (tilt) mode
        p = dict(H_A_ADDR=0, H_A_CH=1, H_A_INV=0, H_B_EN=1, H_B_ADDR=3, H_B_CH=4, H_B_INV=1,
                 V_A_ADDR=1, V_A_CH=1, V_A_INV=0, V_B_EN=1, V_B_ADDR=1, V_B_CH=2, V_B_INV=0,
                 POS_LIMIT=5000, LINE_GAP_CYCLES=50, TERM_CRLF=1)
    run(f"pico_cmd_cfg{cfg}", rtl("pico_cmd"), "pico_cmd", f"test_pico_cmd_cfg{cfg}", p)


def test_net():
    run("net", rtl("crc32_d8", "async_fifo", "mii_tx", "mii_rx", "eth_rx", "eth_tx",
                   "arp_unit", "tcp_client") + [WRAP / "net_tb.v"],
        "net_tb", "test_net")


# top_poke has no reset pin (power-on reset only), so every scenario gets its
# own fresh simulation.
@pytest.mark.parametrize("case", ["buttons_to_motor_commands", "soft_limit_stops_motor",
                                  "abort_button", "no_command_without_link"])
def test_top(case):
    params = dict(RST_CYCLES=10, PHY_RST_CYCLES=20, PHY_WAKE_CYCLES=20, MDIO_EN=1, MDC_DIV=2,
                  DEBOUNCE_CYCLES=20, ALIVE_CYCLES=1000, CLKS_PER_BIT=8,
                  LOCAL_IP=0xC0A8000A, PEER_IP=0xC0A80014,
                  ARP_RETRY_CYCLES=20000, CONNECT_RETRY_CYCLES=20000, RTO_CYCLES=10000,
                  BACKOFF_CYCLES=2000, LINE_GAP_CYCLES=200, POS_LIMIT=3)
    run("top", rtl("sync_debounce", "btn_to_req", "pico_cmd", "crc32_d8", "async_fifo",
                   "mii_tx", "mii_rx", "eth_rx", "eth_tx", "arp_unit", "tcp_client",
                   "mdio_init", "uart_tx", "dbg_fmt", "top_poke") + [SIM / "stubs" / "IBUFDS.v"],
        "top_poke", "test_top", params, testcase=case)
