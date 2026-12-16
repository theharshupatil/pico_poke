"""mii_tx + mii_rx with real async_fifos: tests M1-M7 with the golden frames."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, Timer
from common import (GOLDEN_ARP, GOLDEN_SYN, GOLDEN_DATA_PAD, GOLDEN_DATA_CMD,
                    MiiDriver, MiiMonitor)


async def setup(dut):
    Clock(dut.clk, 5, unit="ns").start()
    Clock(dut.tx_clk, 40, unit="ns").start()
    Clock(dut.rx_clk, 40.1, unit="ns").start()      # deliberately not related
    dut.tx_wr.value = 0
    dut.tx_wdata.value = 0
    dut.rx_rd.value = 0
    dut.rst.value = 1
    await Timer(400, unit="ns")
    dut.rst.value = 0
    await Timer(200, unit="ns")


async def push_frame(dut, frame60):
    for i, b in enumerate(frame60):
        await FallingEdge(dut.clk)
        while int(dut.tx_full.value):
            dut.tx_wr.value = 0
            await FallingEdge(dut.clk)
        dut.tx_wdata.value = (int(i == len(frame60) - 1) << 8) | b
        dut.tx_wr.value = 1
    await FallingEdge(dut.clk)
    dut.tx_wr.value = 0


async def pop_frame(dut, max_cycles=20000):
    """Read one frame from the RX FIFO: returns (bytes, bad_flag)."""
    data = []
    for _ in range(max_cycles):
        await FallingEdge(dut.clk)
        dut.rx_rd.value = 0
        if int(dut.rx_empty.value) == 0:
            w = int(dut.rx_rdata.value)
            data.append(w & 0xFF)
            dut.rx_rd.value = 1
            await FallingEdge(dut.clk)
            dut.rx_rd.value = 0
            if (w >> 8) & 1:
                return bytes(data), (w >> 9) & 1
    raise AssertionError("no frame in RX FIFO")


@cocotb.test()
async def tx_golden_frames(dut):
    await setup(dut)
    mon = MiiMonitor(dut.tx_clk, dut.txd, dut.tx_en)
    for g in (GOLDEN_ARP, GOLDEN_SYN):
        await push_frame(dut, g[:60])
    await Timer(30000, unit="ns")
    assert not mon.errors, mon.errors
    assert mon.frames == [GOLDEN_ARP, GOLDEN_SYN], "M1/M2 bytes on the wire"
    assert all(g >= 24 for g in mon.gaps[1:]), f"M2 inter-frame gap {mon.gaps}"
    assert int(dut.underrun.value) == 0


@cocotb.test()
async def tx_unpadded_61_byte_frame(dut):
    await setup(dut)
    mon = MiiMonitor(dut.tx_clk, dut.txd, dut.tx_en)
    await push_frame(dut, GOLDEN_DATA_CMD[:61])
    await Timer(20000, unit="ns")
    assert mon.frames == [GOLDEN_DATA_CMD] and not mon.errors


@cocotb.test()
async def rx_good_and_bad(dut):
    await setup(dut)
    drv = MiiDriver(dut.rx_clk, dut.rxd, dut.rx_dv, dut.rx_er)
    # M3 good frames
    for g in (GOLDEN_ARP, GOLDEN_DATA_PAD):
        drv.send(g)
        d, bad = await pop_frame(dut)
        assert d == g and bad == 0, f"M3 good frame: bad={bad}"
    # M4 FCS bit flipped
    b = bytearray(GOLDEN_SYN); b[63] ^= 0x01
    drv.send(bytes(b))
    d, bad = await pop_frame(dut)
    assert bad == 1, "M4 bad FCS must be flagged"
    # M5 RX_ER mid-frame
    drv.send(GOLDEN_SYN, er_at=40)
    d, bad = await pop_frame(dut)
    assert bad == 1, "M5 rx_er must be flagged"
    # M6 truncated frame (30 bytes)
    drv.send(GOLDEN_SYN, cut_at=16 + 60)
    d, bad = await pop_frame(dut)
    assert bad == 1 and len(d) == 30, f"M6 runt: bad={bad} len={len(d)}"
    # M7 short preamble still works
    drv.send(GOLDEN_ARP, preamble=2)
    d, bad = await pop_frame(dut)
    assert d == GOLDEN_ARP and bad == 0, "M7 short preamble"


@cocotb.test()
async def loopback(dut):
    """TX pins wired back into RX (done in Python): bytes survive the round trip."""
    await setup(dut)

    async def wire():
        while True:
            await FallingEdge(dut.rx_clk)
            dut.rxd.value = dut.txd.value
            dut.rx_dv.value = dut.tx_en.value
    dut.rx_er.value = 0
    cocotb.start_soon(wire())
    await push_frame(dut, GOLDEN_SYN[:60])
    d, bad = await pop_frame(dut)
    assert d == GOLDEN_SYN and bad == 0, "loopback"
