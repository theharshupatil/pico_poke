"""async_fifo (WIDTH 10, depth 16): order, full/empty, two unrelated clocks."""
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, Timer


async def setup(dut, wper, rper):
    Clock(dut.wclk, wper, unit="ns").start()
    Clock(dut.rclk, rper, unit="ns").start()
    dut.wr_en.value = 0
    dut.rd_en.value = 0
    dut.wdata.value = 0
    dut.wrst.value = 1
    dut.rrst.value = 1
    await Timer(10 * max(wper, rper), unit="ns")
    dut.wrst.value = 0
    dut.rrst.value = 0
    await Timer(2 * max(wper, rper), unit="ns")
    assert int(dut.empty.value) == 1 and int(dut.full.value) == 0, "F1"


async def writer(dut, items, duty, rnd):
    for x in items:
        while True:
            await FallingEdge(dut.wclk)
            if int(dut.full.value) == 0 and rnd.random() < duty:
                break
            dut.wr_en.value = 0
        dut.wdata.value = x
        dut.wr_en.value = 1
    await FallingEdge(dut.wclk)
    dut.wr_en.value = 0


async def reader(dut, n, duty, rnd):
    got = []
    while len(got) < n:
        await FallingEdge(dut.rclk)
        dut.rd_en.value = 0
        if int(dut.empty.value) == 0 and rnd.random() < duty:
            got.append(int(dut.rdata.value))
            dut.rd_en.value = 1
            await FallingEdge(dut.rclk)
            dut.rd_en.value = 0
    return got


async def transfer(dut, wper, rper, wd, rd, n=600, seed=0):
    rnd = random.Random(seed)
    items = [rnd.randrange(1024) for _ in range(n)]
    cocotb.start_soon(writer(dut, items, wd, rnd))
    got = await reader(dut, n, rd, random.Random(seed + 1))
    assert got == items, "data lost, duplicated or reordered"


@cocotb.test()
async def fast_writer_slow_reader(dut):
    await setup(dut, 5, 39.7)
    await transfer(dut, 5, 39.7, 1.0, 1.0)


@cocotb.test()
async def slow_writer_fast_reader(dut):
    await setup(dut, 39.7, 5)
    await transfer(dut, 39.7, 5, 1.0, 1.0, seed=3)


@cocotb.test()
async def random_duty(dut):
    await setup(dut, 7.3, 11.1)
    await transfer(dut, 7.3, 11.1, 0.4, 0.6, n=2000, seed=7)


@cocotb.test()
async def full_and_empty_flags(dut):
    await setup(dut, 5, 13)
    # fill: exactly 16 words fit
    n = 0
    for i in range(40):
        await FallingEdge(dut.wclk)
        if int(dut.full.value):
            break
        dut.wdata.value = i
        dut.wr_en.value = 1
        n += 1
        await FallingEdge(dut.wclk)
        dut.wr_en.value = 0
    assert n == 16, f"F4 full after {n} writes"
    await FallingEdge(dut.wclk)                    # write while full: ignored
    dut.wdata.value = 999
    dut.wr_en.value = 1
    await FallingEdge(dut.wclk)
    dut.wr_en.value = 0
    got = await reader(dut, 16, 1.0, random.Random(0))
    assert got == list(range(16)), "F4/F5 contents"
    await Timer(200, unit="ns")
    assert int(dut.empty.value) == 1, "F5 empty after draining"
