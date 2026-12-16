"""sync_debounce (DEBOUNCE_CYCLES = 20): tests D1-D11 of the TB guide."""
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, Timer

N = 20


class Mon:
    def __init__(self, dut):
        self.dut, self.rises, self.cycle, self.rise_cycles, self.errors = dut, 0, 0, [], []
        cocotb.start_soon(self._run())

    async def _run(self):
        prev = 0
        while True:
            await RisingEdge(self.dut.clk)
            self.cycle += 1
            r = int(self.dut.rise.value)
            if r:
                self.rises += 1
                self.rise_cycles.append(self.cycle)
                if prev:
                    self.errors.append("rise high 2 cycles")
            prev = r


async def setup(dut):
    Clock(dut.clk, 5, unit="ns").start()
    dut.btn_in.value = 0
    dut.rst.value = 1
    for _ in range(5):
        await RisingEdge(dut.clk)
    assert int(dut.btn_out.value) == 0 and int(dut.rise.value) == 0, "D1 reset values"
    dut.rst.value = 0
    return Mon(dut)


async def hold(dut, level, cycles):
    await FallingEdge(dut.clk)
    dut.btn_in.value = level
    for _ in range(cycles):
        await RisingEdge(dut.clk)


@cocotb.test()
async def clean_press_and_release(dut):
    m = await setup(dut)
    await FallingEdge(dut.clk)
    t0 = m.cycle
    await hold(dut, 1, 10 * N)                      # D2 + D3
    assert m.rises == 1, f"D2/D3 expected 1 rise, got {m.rises}"
    lat = m.rise_cycles[0] - t0
    assert N <= lat <= N + 4, f"D2 latency {lat} not in [{N},{N+4}]"
    assert int(dut.btn_out.value) == 1
    await hold(dut, 0, 10 * N)                      # D4
    assert m.rises == 1 and int(dut.btn_out.value) == 0, "D4 release"
    assert not m.errors, m.errors


@cocotb.test()
async def bouncy_press_release(dut):
    m = await setup(dut)
    rnd = random.Random(1)
    for i in range(2 * rnd.randint(3, 7)):          # D5: 1,0,1,0,... ends low
        await hold(dut, 1 - (i % 2), rnd.randint(1, N // 2))
    last_edge = m.cycle
    await hold(dut, 1, 5 * N)
    assert m.rises == 1, f"D5 expected 1 rise, got {m.rises}"
    assert m.rise_cycles[0] - last_edge >= N, "D5 timed from the last bounce"
    for i in range(2 * rnd.randint(3, 7)):          # D6: 0,1,0,1,... ends high
        await hold(dut, i % 2, rnd.randint(1, N // 2))
    await hold(dut, 0, 5 * N)
    assert m.rises == 1 and int(dut.btn_out.value) == 0, "D6"
    assert not m.errors, m.errors


@cocotb.test()
async def glitch_boundaries(dut):
    m = await setup(dut)
    await hold(dut, 1, N - 2)                       # D7
    await hold(dut, 0, 3 * N)
    assert m.rises == 0, "D7 short glitch must be ignored"
    await hold(dut, 1, N + 5)                       # D8
    await hold(dut, 0, 3 * N)
    assert m.rises == 1, "D8 long-enough press must count"


@cocotb.test()
async def async_edges_and_reset(dut):
    m = await setup(dut)
    await Timer(3.3, unit="ns")                     # D9: edge between clocks
    dut.btn_in.value = 1
    await Timer(5 * N * 5 + 0.7, unit="ns")
    assert m.rises == 1, "D9"
    dut.btn_in.value = 0
    await Timer(5 * N * 5, unit="ns")
    await hold(dut, 1, N // 2)                      # D11: reset mid-count
    dut.rst.value = 1
    await hold(dut, 1, 2)
    dut.rst.value = 0
    await hold(dut, 0, 3 * N)
    assert m.rises == 1, "D11 half-counted press must not fire after reset"
