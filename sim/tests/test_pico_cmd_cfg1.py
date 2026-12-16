"""pico_cmd, cfg1: one motor per axis. H = master ch2, V = slave 12 ch3 (inverted).
POS_LIMIT = 5 so the soft limit is easy to hit."""
import cocotb
from cocotb.triggers import Timer
from pico_common import setup, move, abort, idle, Watch


@cocotb.test()
async def lines_and_signs(dut):
    tcp = await setup(dut); w = Watch(dut)
    await move(dut, 0, True);  await idle(dut)
    await move(dut, 0, False); await idle(dut)
    await move(dut, 1, True);  await idle(dut)
    await move(dut, 1, False, 4); await idle(dut)   # 9 would exceed POS_LIMIT=5
    assert tcp.lines == [b"2PR+1\r\n", b"2PR-1\r\n", b"12>3PR-1\r\n", b"12>3PR+4\r\n"], tcp.lines
    assert w.done == 4 and w.rej == 0 and w.err == 0


@cocotb.test()
async def bad_requests_rejected(dut):
    tcp = await setup(dut); w = Watch(dut)
    await move(dut, 0, True, 0);  await idle(dut)     # 0 steps
    await move(dut, 0, True, 10); await idle(dut)     # >9 steps
    await move(dut, 2, True, 1);  await idle(dut)     # bad axis
    dut.link_ok.value = 0
    await move(dut, 0, True, 1);  await idle(dut)     # link down
    assert tcp.lines == [] and w.rej == 4, (tcp.lines, w.rej)


@cocotb.test()
async def soft_limit(dut):
    """Limit 5: +3 ok (3), +3 refused (would be 6), -3 -3 ok (-3), -3 refused (-6)."""
    tcp = await setup(dut); w = Watch(dut)
    for plus, expect_line in ((True, True), (True, False), (False, True),
                              (False, True), (False, False)):
        n = len(tcp.lines)
        await move(dut, 0, plus, 3); await idle(dut)
        assert (len(tcp.lines) == n + 1) == expect_line, tcp.lines
    assert w.rej == 2
    # V axis is inverted (+ button -> '-' to the motor): limit is on the MOTOR count
    await move(dut, 1, True, 5); await idle(dut)      # motor V -5: ok
    await move(dut, 1, True, 1); await idle(dut)      # motor V -6: refused
    assert tcp.lines[-1] == b"12>3PR-5\r\n" and w.rej == 3


@cocotb.test()
async def failed_send_does_not_count(dut):
    """send_fail: err pulse, position not updated (the move may not have happened)."""
    tcp = await setup(dut); w = Watch(dut)
    tcp.fail_next = True
    await move(dut, 0, True, 5); await idle(dut)
    assert w.err == 1
    await move(dut, 0, True, 5); await idle(dut)      # still allowed: count is 0
    assert w.rej == 0 and tcp.lines[-1] == b"2PR+5\r\n"


@cocotb.test()
async def abort_when_idle_locks_out(dut):
    tcp = await setup(dut); w = Watch(dut)
    await abort(dut); await idle(dut)
    assert tcp.lines == [b"AB\r\n"]
    assert int(dut.pos_valid.value) == 0
    await move(dut, 0, True); await idle(dut)
    assert w.rej == 1 and tcp.lines == [b"AB\r\n"], "moves must be refused after abort"


@cocotb.test()
async def link_lost_mid_line(dut):
    tcp = await setup(dut); w = Watch(dut)
    tcp.hold_ack = True
    await move(dut, 0, True)
    await Timer(50, unit="ns")
    dut.link_ok.value = 0
    await idle(dut)
    assert w.err == 1
