"""Whole network stack against a fake 8742 (scapy): ARP, connect, banner,
lines, slave echo, retransmit, give-up + reconnect, peer RST, peer FIN."""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, Timer
from common import MiiDriver, MiiMonitor, Fake8742, wait_until, sig

US = 200     # clk cycles per microsecond


class Rig:
    def __init__(self, dut):
        self.dut = dut
        self.drv = MiiDriver(dut.rx_clk, dut.rxd, dut.rx_dv, dut.rx_er)
        self.fake = Fake8742(self.drv, log=dut._log)
        self.tx_frames = []
        self.mon = MiiMonitor(dut.tx_clk, dut.txd, dut.tx_en, callback=self._on)
        self.ok = self.fail = 0
        cocotb.start_soon(self._count())

    def _on(self, data):
        self.tx_frames.append(data)
        self.fake.on_frame(data)

    async def _count(self):
        while True:
            await RisingEdge(self.dut.clk)
            self.ok += max(0, sig(self.dut.send_ok))
            self.fail += max(0, sig(self.dut.send_fail))

    def data_frames(self):
        from scapy.all import Ether, TCP, IP
        out = []
        for f in self.tx_frames:
            p = Ether(f[:-4])
            if TCP in p:
                n = p[IP].len - 4 * p[IP].ihl - 4 * p[TCP].dataofs
                if n > 0:
                    out.append(bytes(p[TCP].payload)[:n])
        return out

    async def link(self, us=2000):
        await wait_until(self.dut.clk, lambda: int(self.dut.link_ok.value) == 1, us * US, "link_ok")

    async def send_line(self, line: bytes, us=1000):
        """Push one line into tcp_client and wait for send_ok/send_fail."""
        d = self.dut
        ok0, fail0 = self.ok, self.fail
        i = 0
        await FallingEdge(d.clk)
        while i < len(line):
            d.line_data.value = line[i]
            d.line_last.value = int(i == len(line) - 1)
            d.line_valid.value = 1
            await RisingEdge(d.clk)
            if int(d.line_ready.value):
                i += 1
            await FallingEdge(d.clk)
        d.line_valid.value = 0
        d.line_last.value = 0
        await wait_until(d.clk, lambda: self.ok > ok0 or self.fail > fail0, us * US, "send_ok/fail")
        return self.ok > ok0


async def setup(dut):
    Clock(dut.clk, 5, unit="ns").start()
    Clock(dut.tx_clk, 40, unit="ns").start()
    Clock(dut.rx_clk, 40, unit="ns").start()
    dut.line_data.value = 0
    dut.line_valid.value = 0
    dut.line_last.value = 0
    dut.rst.value = 1
    rig = Rig(dut)
    await Timer(500, unit="ns")
    await FallingEdge(dut.clk)
    dut.rst.value = 0
    return rig


@cocotb.test()
async def connect_banner_lines(dut):
    rig = await setup(dut)
    await rig.link()
    f = rig.fake
    assert f.arp_requests >= 1 and f.syn_seen == 1 and f.cport == 50000
    await Timer(40, unit="us")                       # banner arrives and gets ACKed
    assert f.acked_banner, "FPGA must ACK the 8742 banner"
    for line in (b"1PR+1\r\n", b"1>1PR-1\r\n", b"1PR-1\r\n", b"AB\r\n"):
        assert await rig.send_line(line)
        await Timer(20, unit="us")                   # let the slave echo come back
    assert f.lines == [b"1PR+1\r\n", b"1>1PR-1\r\n", b"1PR-1\r\n", b"AB\r\n"], f.lines
    assert not f.errors and not rig.mon.errors, (f.errors, rig.mon.errors)
    assert f.dup_segments == 0 and f.rst_seen == 0 and rig.fail == 0


@cocotb.test()
async def retransmit_on_lost_ack(dut):
    rig = await setup(dut)
    await rig.link()
    rig.fake.drop_acks = 1
    assert await rig.send_line(b"1PR+1\r\n")
    assert rig.fake.lines == [b"1PR+1\r\n"], "delivered exactly once"
    assert rig.data_frames().count(b"1PR+1\r\n") == 2, "one retransmission"
    assert not rig.fake.errors


@cocotb.test()
async def give_up_and_reconnect(dut):
    """8742 never ACKs: after MAX_RETRIES -> send_fail, RST, reconnect on port+1."""
    rig = await setup(dut)
    await rig.link()
    rig.fake.drop_acks = 100
    ok = await rig.send_line(b"1PR+1\r\n", us=3000)
    assert not ok and rig.fail == 1
    await Timer(15, unit="us")                       # one frame takes ~6 us on the wire
    assert rig.fake.rst_seen >= 1, "FPGA must reset the dead connection"
    rig.fake.drop_acks = 0
    await rig.link(3000)
    assert rig.fake.cport == 50001, f"new local port, got {rig.fake.cport}"
    assert await rig.send_line(b"1PR-1\r\n")
    assert rig.fake.lines == [b"1PR-1\r\n"]


@cocotb.test()
async def peer_rst(dut):
    rig = await setup(dut)
    await rig.link()
    await Timer(30, unit="us")
    rig.fake.send_rst()
    await wait_until(dut.clk, lambda: int(dut.link_ok.value) == 0, 50 * US, "link drop")
    await rig.link(3000)
    assert rig.fake.cport == 50001 and rig.fake.syn_seen == 2
    assert await rig.send_line(b"2PR+3\r\n")


@cocotb.test()
async def peer_fin(dut):
    rig = await setup(dut)
    await rig.link()
    await Timer(30, unit="us")
    rig.fake.send_fin()
    await wait_until(dut.clk, lambda: int(dut.link_ok.value) == 0, 50 * US, "link drop")
    await rig.link(3000)
    assert rig.fake.syn_seen == 2
    assert await rig.send_line(b"1PR+1\r\n")
    assert not rig.fake.errors


@cocotb.test()
async def answers_peer_arp(dut):
    from scapy.all import Ether, ARP
    rig = await setup(dut)
    await rig.link()
    n0 = len(rig.tx_frames)
    rig.fake.send_arp_request()
    await Timer(30, unit="us")
    arps = [Ether(f[:-4]) for f in rig.tx_frames[n0:]]
    arps = [p for p in arps if ARP in p and p[ARP].op == 2]
    assert len(arps) == 1 and arps[0][ARP].psrc == "192.168.0.10"
    assert int(dut.link_ok.value) == 1, "ARP must not disturb TCP"


@cocotb.test()
async def no_peer_no_link(dut):
    """8742 absent: ARP keeps retrying, no SYN is ever sent, link stays down."""
    rig = await setup(dut)
    rig.fake.answer_arp = False
    await Timer(500, unit="us")
    assert rig.fake.arp_requests >= 4 and rig.fake.syn_seen == 0
    assert int(dut.link_ok.value) == 0 and int(dut.peer_mac_ok.value) == 0
