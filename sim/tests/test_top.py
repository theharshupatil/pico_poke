"""Full top_poke: buttons (with bounce) -> debounce -> btn_to_req -> pico_cmd
-> TCP/IP -> MII pins -> fake 8742. Small timing parameters (see test_all.py):
JOG_STEPS 1, POS_LIMIT 3, H = master ch1, V = slave 1 ch1."""
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, Timer
from common import MiiDriver, MiiMonitor, Fake8742, wait_until, sig

BTN = {"right": "sw6_w", "left": "sw3_e", "up": "sw4_s", "down": "sw2_n", "abort": "sw5_c"}
CPB = 8                     # UART clocks per bit in this test


class Uart:
    def __init__(self, dut):
        self.dut, self.text = dut, b""
        cocotb.start_soon(self._run())

    async def _run(self):
        d = self.dut
        while True:
            await FallingEdge(d.u_ibuf.O)
            if sig(d.uart_tx) != 0:
                continue
            for _ in range(CPB // 2):
                await RisingEdge(d.u_ibuf.O)
            b = 0
            for i in range(8):
                for _ in range(CPB):
                    await RisingEdge(d.u_ibuf.O)
                b |= (sig(d.uart_tx) & 1) << i
            for _ in range(CPB):
                await RisingEdge(d.u_ibuf.O)
            self.text += bytes([b])


async def setup(dut):
    Clock(dut.sysclk_p, 5, unit="ns").start()
    dut.sysclk_n.value = 0
    Clock(dut.phy_tx_clk, 40, unit="ns").start()
    Clock(dut.phy_rx_clk, 40, unit="ns").start()
    for b in BTN.values():
        getattr(dut, b).value = 0
    drv = MiiDriver(dut.phy_rx_clk, dut.phy_rxd, dut.phy_rx_dv, dut.phy_rx_er)
    fake = Fake8742(drv, log=dut._log)
    mon = MiiMonitor(dut.phy_tx_clk, dut.phy_txd, dut.phy_tx_en, callback=fake.on_frame)
    uart = Uart(dut)
    await wait_until(dut.u_ibuf.O, lambda: sig(dut.led) >= 0 and (sig(dut.led) & 1) == 1,
                     3000 * 200, "link LED")
    await Timer(30, unit="us")                   # banner exchange
    return fake, mon, uart


async def press(dut, name, rnd=random.Random(3)):
    """Press with contact bounce, hold, release with bounce."""
    s = getattr(dut, BTN[name])
    for _ in range(4):
        s.value = 1
        await Timer(rnd.randint(5, 40), unit="ns")
        s.value = 0
        await Timer(rnd.randint(5, 40), unit="ns")
    s.value = 1
    await Timer(1, unit="us")                    # 200 clk >> DEBOUNCE 20
    for _ in range(3):
        s.value = 0
        await Timer(rnd.randint(5, 40), unit="ns")
        s.value = 1
        await Timer(rnd.randint(5, 40), unit="ns")
    s.value = 0
    await Timer(1, unit="us")


async def press_and_wait(dut, fake, name, expect_new):
    n = len(fake.lines)
    await press(dut, name)
    await Timer(60, unit="us")
    assert len(fake.lines) == n + expect_new, (name, fake.lines)


@cocotb.test()
async def buttons_to_motor_commands(dut):
    fake, mon, uart = await setup(dut)
    assert sig(dut.phy_reset_n) == 1
    await press_and_wait(dut, fake, "right", 1)
    await press_and_wait(dut, fake, "left", 1)
    await press_and_wait(dut, fake, "up", 1)
    await press_and_wait(dut, fake, "down", 1)
    assert fake.lines == [b"1PR+1\r\n", b"1PR-1\r\n", b"1>1PR+1\r\n", b"1>1PR-1\r\n"], fake.lines
    assert not fake.errors and not mon.errors and fake.dup_segments == 0
    await Timer(50, unit="us")
    assert b"ARP OK" in uart.text and uart.text.count(b"OK\r\n") >= 5, uart.text


@cocotb.test()
async def soft_limit_stops_motor(dut):
    """POS_LIMIT 3: three right presses move, the fourth is refused; left still works."""
    fake, mon, uart = await setup(dut)
    for _ in range(3):
        await press_and_wait(dut, fake, "right", 1)
    await press_and_wait(dut, fake, "right", 0)
    await press_and_wait(dut, fake, "left", 1)
    assert fake.lines == [b"1PR+1\r\n"] * 3 + [b"1PR-1\r\n"]


@cocotb.test()
async def abort_button(dut):
    fake, mon, uart = await setup(dut)
    await press_and_wait(dut, fake, "up", 1)
    await press_and_wait(dut, fake, "abort", 1)
    assert fake.lines[-1] == b"AB\r\n"
    assert (sig(dut.led) >> 4) & 1 == 1, "LED4 = positions not trusted"
    await press_and_wait(dut, fake, "right", 0)       # locked out until reset
    await Timer(20, unit="us")
    assert b"AB" in uart.text


@cocotb.test()
async def no_command_without_link(dut):
    """8742 unplugged: button presses send nothing (and nothing is queued)."""
    Clock(dut.sysclk_p, 5, unit="ns").start()
    dut.sysclk_n.value = 0
    Clock(dut.phy_tx_clk, 40, unit="ns").start()
    Clock(dut.phy_rx_clk, 40, unit="ns").start()
    for b in BTN.values():
        getattr(dut, b).value = 0
    drv = MiiDriver(dut.phy_rx_clk, dut.phy_rxd, dut.phy_rx_dv, dut.phy_rx_er)
    fake = Fake8742(drv, log=dut._log)
    fake.answer_arp = False
    MiiMonitor(dut.phy_tx_clk, dut.phy_txd, dut.phy_tx_en, callback=fake.on_frame)
    await Timer(20, unit="us")
    await press(dut, "right")
    await press(dut, "up")
    fake.answer_arp = True                          # 8742 "plugged in" now
    await Timer(400, unit="us")
    assert fake.connected and fake.lines == [], "old presses must not be replayed"
