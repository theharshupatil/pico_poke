"""mdio_init: decode both Clause-22 write frames from MDC/MDIO."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge


@cocotb.test()
async def two_writes(dut):
    Clock(dut.clk, 5, unit="ns").start()
    dut.start.value = 0
    dut.rst.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    await FallingEdge(dut.clk)
    dut.start.value = 1
    await FallingEdge(dut.clk)
    dut.start.value = 0
    bits = []
    # sample MDIO at every MDC rising edge while it is driven
    prev = 0
    period_ok = True
    last_rise, cyc = None, 0
    while int(dut.done.value) == 0 and cyc < 20000:
        await RisingEdge(dut.clk)
        cyc += 1
        m = int(dut.mdc.value)
        if m and not prev:
            if last_rise is not None and cyc - last_rise < 8:   # MDC_DIV=4 -> 8 clk
                period_ok = False
            last_rise = cyc
            v = dut.mdio.value
            if v.is_resolvable:
                bits.append(int(v))
            else:
                bits.append(None)
        prev = m
    assert int(dut.done.value) == 1, "never finished"
    assert period_ok, "MDC too fast"
    # split into frames: driven bits only (None = released)
    frames, cur = [], []
    for b in bits:
        if b is None:
            if cur:
                frames.append(cur)
                cur = []
        else:
            cur.append(b)
    if cur:
        frames.append(cur)
    assert len(frames) == 2, f"expected 2 frames, got {len(frames)}"
    expect = [(9, 0x0000), (0, 0x9200)]
    for f, (reg, val) in zip(frames, expect):
        assert len(f) == 64, f"frame length {len(f)}"
        assert f[:32] == [1] * 32, "preamble"
        word = int("".join(map(str, f[32:])), 2)
        assert (word >> 30) == 0b01 and ((word >> 28) & 3) == 0b01, "start/write op"
        assert ((word >> 23) & 0x1F) == 0b00111, "PHY address"
        assert ((word >> 18) & 0x1F) == reg, f"register {(word >> 18) & 0x1F}"
        assert ((word >> 16) & 3) == 0b10, "turnaround"
        assert (word & 0xFFFF) == val, f"data {word & 0xFFFF:04X}"
