"""uart_tx (CLKS_PER_BIT 8): bytes decoded like a laptop would."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge

CPB = 8


async def rx_byte(dut):
    while int(dut.tx.value) == 1:
        await RisingEdge(dut.clk)
    for _ in range(CPB // 2):
        await RisingEdge(dut.clk)
    assert int(dut.tx.value) == 0, "false start"
    v = 0
    for i in range(8):
        for _ in range(CPB):
            await RisingEdge(dut.clk)
        v |= int(dut.tx.value) << i
    for _ in range(CPB):
        await RisingEdge(dut.clk)
    assert int(dut.tx.value) == 1, "framing error"
    return v


@cocotb.test()
async def send_bytes(dut):
    Clock(dut.clk, 5, unit="ns").start()
    dut.start.value = 0
    dut.data.value = 0
    dut.rst.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    msg = b"\x55\xA3\x00\xFFOK\r\n"
    for b in msg:
        while int(dut.busy.value):
            await RisingEdge(dut.clk)
        await FallingEdge(dut.clk)
        dut.data.value = b
        dut.start.value = 1
        await FallingEdge(dut.clk)
        dut.start.value = 0
        got = await rx_byte(dut)
        assert got == b, f"sent {b:02X} got {got:02X}"
