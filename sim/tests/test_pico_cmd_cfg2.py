"""pico_cmd, cfg2: two motors per axis (tilt pairs).
H: A = master ch1, B = slave 3 ch4 (inverted).  V: A = slave1 ch1, B = slave1 ch2."""
import cocotb
from cocotb.triggers import Timer, FallingEdge
from pico_common import setup, move, abort, idle, Watch


@cocotb.test()
async def pairs(dut):
    tcp = await setup(dut); w = Watch(dut)
    await move(dut, 0, True);  await idle(dut)
    await move(dut, 1, True);  await idle(dut)
    await move(dut, 1, False, 4); await idle(dut)
    assert tcp.lines == [b"1PR+1\r\n", b"3>4PR+1\r\n",
                         b"1>1PR+1\r\n", b"1>2PR-1\r\n",
                         b"1>1PR-4\r\n", b"1>2PR+4\r\n"], tcp.lines
    assert w.done == 3 and w.err == 0


@cocotb.test()
async def line_gap_respected(dut):
    """The B line must start at least LINE_GAP_CYCLES after A's send_ok."""
    tcp = await setup(dut)
    await move(dut, 0, True)
    # wait for A's line + ack
    while len(tcp.lines) < 1:
        await FallingEdge(dut.clk)
    while int(dut.send_ok.value) == 0:
        await FallingEdge(dut.clk)
    n = 0
    while int(dut.line_valid.value) == 0:
        await FallingEdge(dut.clk); n += 1
    assert n >= 50, f"B line started {n} cycles after ACK"
    await idle(dut)


@cocotb.test()
async def abort_mid_pair(dut):
    """Abort while A is waiting for its ACK: A completes, B is skipped, then AB."""
    tcp = await setup(dut); w = Watch(dut)
    tcp.hold_ack = True
    await move(dut, 1, True)
    await Timer(300, unit="ns")
    await abort(dut)
    tcp.hold_ack = False
    await idle(dut, 20); await idle(dut)
    assert tcp.lines == [b"1>1PR+1\r\n", b"AB\r\n"], tcp.lines
    assert int(dut.pos_valid.value) == 0


@cocotb.test()
async def big_count(dut):
    """Many moves near the 5000 limit: the counter keeps up, no wrap."""
    tcp = await setup(dut); w = Watch(dut)
    for _ in range(12):
        await move(dut, 0, True, 9); await idle(dut, 1)
    assert w.rej == 0 and len(tcp.lines) == 24


@cocotb.test()
async def step_range_enforced(dut):
    """With the big 5000 limit, only the 1..9 rule can refuse these."""
    tcp = await setup(dut); w = Watch(dut)
    for n in (0, 10, 15, 100):
        await move(dut, 0, True, n); await idle(dut)
    assert w.rej == 4 and tcp.lines == [], tcp.lines
