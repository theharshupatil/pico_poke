"""btn_to_req (JOG_STEPS = 3): tests R1-R6."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge

BTN = ["right_rise", "left_rise", "up_rise", "down_rise", "abort_rise"]


async def setup(dut):
    Clock(dut.clk, 5, unit="ns").start()
    for b in BTN:
        getattr(dut, b).value = 0
    dut.busy.value = 0
    dut.rst.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0


async def press(dut, names, busy=0, watch=4):
    """1-cycle pulse on the named inputs; return list of (valid, axis, dir, steps, abort)."""
    await FallingEdge(dut.clk)
    dut.busy.value = busy
    for n in names:
        getattr(dut, n).value = 1
    await FallingEdge(dut.clk)
    for n in names:
        getattr(dut, n).value = 0
    out = []
    for _ in range(watch):
        await RisingEdge(dut.clk)
        v, a = int(dut.req_valid.value), int(dut.abort_req.value)
        if v or a:
            out.append((v, int(dut.req_axis.value), int(dut.req_dir.value),
                        int(dut.req_steps.value), a))
    await FallingEdge(dut.clk)
    dut.busy.value = 0
    return out


@cocotb.test()
async def mapping_priority_abort(dut):
    await setup(dut)
    # R1
    assert await press(dut, ["right_rise"]) == [(1, 0, 1, 3, 0)], "SW6 -> H+"
    assert await press(dut, ["left_rise"]) == [(1, 0, 0, 3, 0)], "SW3 -> H-"
    assert await press(dut, ["up_rise"]) == [(1, 1, 1, 3, 0)], "SW4 -> V+"
    assert await press(dut, ["down_rise"]) == [(1, 1, 0, 3, 0)], "SW2 -> V-"
    # R2
    for b in BTN[:4]:
        assert await press(dut, [b], busy=1) == [], f"{b} must be dropped while busy"
    # R3 priority up > down > right > left
    assert (await press(dut, ["right_rise", "up_rise"]))[0][1:3] == (1, 1)
    assert (await press(dut, ["down_rise", "left_rise"]))[0][1:3] == (1, 0)
    assert (await press(dut, ["right_rise", "left_rise"]))[0][1:3] == (0, 1)
    assert (await press(dut, BTN[:4]))[0][1:3] == (1, 1)
    # R4 abort alone, idle and busy
    r = await press(dut, ["abort_rise"])
    assert len(r) == 1 and r[0][0] == 0 and r[0][4] == 1, "abort when idle"
    r = await press(dut, ["abort_rise"], busy=1)
    assert len(r) == 1 and r[0][4] == 1, "abort while busy must not be dropped"
    # R5 abort + move in the same cycle -> abort only
    r = await press(dut, ["abort_rise", "up_rise"])
    assert len(r) == 1 and r[0][0] == 0 and r[0][4] == 1, "abort only"
    # R6 idle
    for _ in range(200):
        await RisingEdge(dut.clk)
        assert int(dut.req_valid.value) == 0 and int(dut.abort_req.value) == 0
