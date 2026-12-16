"""Shared helpers for the pico_cmd tests: a fake tcp_client on the line port."""
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, Timer


class FakeTcp:
    """Accepts line bytes with random back-pressure; after `line_last` waits a
    few cycles then pulses send_ok (or send_fail if fail_next is set)."""
    def __init__(self, dut, seed=1, ack_delay=20):
        self.dut, self.rnd = dut, random.Random(seed)
        self.lines, self.cur = [], b""
        self.fail_next = False
        self.hold_ack = False           # True: never ACK (stays in S_WAIT)
        self.ack_delay = ack_delay
        dut.line_ready.value = 0
        dut.send_ok.value = 0
        dut.send_fail.value = 0
        cocotb.start_soon(self._run())

    async def _run(self):
        d = self.dut
        while True:
            await FallingEdge(d.clk)
            d.line_ready.value = 1 if self.rnd.random() < 0.6 else 0
            await RisingEdge(d.clk)
            if int(d.line_valid.value) and int(d.line_ready.value):
                self.cur += bytes([int(d.line_data.value)])
                if int(d.line_last.value):
                    self.lines.append(self.cur)
                    self.cur = b""
                    cocotb.start_soon(self._ack(self.fail_next))
                    self.fail_next = False

    async def _ack(self, fail):
        await Timer(self.ack_delay * 5, unit="ns")
        while self.hold_ack:
            await Timer(50, unit="ns")
        await FallingEdge(self.dut.clk)
        (self.dut.send_fail if fail else self.dut.send_ok).value = 1
        await FallingEdge(self.dut.clk)
        self.dut.send_fail.value = 0
        self.dut.send_ok.value = 0


async def setup(dut):
    Clock(dut.clk, 5, unit="ns").start()
    for n in ("req_valid", "req_axis", "req_dir", "req_steps", "abort_req"):
        getattr(dut, n).value = 0
    dut.link_ok.value = 1
    dut.rst.value = 1
    tcp = FakeTcp(dut)
    for _ in range(5):
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst.value = 0
    return tcp


class Watch:
    """Counts done / req_rej / err pulses."""
    def __init__(self, dut):
        self.done = self.rej = self.err = 0
        cocotb.start_soon(self._run(dut))

    async def _run(self, dut):
        while True:
            await RisingEdge(dut.clk)
            self.done += int(dut.done.value)
            self.rej += int(dut.req_rej.value)
            self.err += int(dut.err.value)


async def move(dut, axis, plus, steps=1):
    """One-cycle request pulse (only when idle, like btn_to_req)."""
    await FallingEdge(dut.clk)
    while int(dut.busy.value):
        await FallingEdge(dut.clk)
    dut.req_axis.value = axis
    dut.req_dir.value = 1 if plus else 0
    dut.req_steps.value = steps
    dut.req_valid.value = 1
    await FallingEdge(dut.clk)
    dut.req_valid.value = 0


async def abort(dut):
    await FallingEdge(dut.clk)
    dut.abort_req.value = 1
    await FallingEdge(dut.clk)
    dut.abort_req.value = 0


async def idle(dut, extra=5):
    await FallingEdge(dut.clk)
    for _ in range(4000):
        if not int(dut.busy.value):
            break
        await FallingEdge(dut.clk)
    else:
        raise AssertionError("pico_cmd stuck busy")
    for _ in range(extra):
        await FallingEdge(dut.clk)
