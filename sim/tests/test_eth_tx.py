"""eth_tx (+FIFO+mii_tx): golden frames byte-exact, then random TCP frames
checked by scapy (IP/TCP checksums, lengths, padding)."""
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, Timer
from common import (GOLDEN_ARP, GOLDEN_SYN, GOLDEN_DATA_PAD, GOLDEN_DATA_CMD,
                    PEER_MAC, MiiMonitor)


class Payload:
    """Emulates tcp_client's registered payload read port."""
    def __init__(self, dut):
        self.dut, self.data = dut, b""
        cocotb.start_soon(self._run())

    async def _run(self):
        while True:
            await RisingEdge(self.dut.clk)
            a = int(self.dut.pl_addr.value)
            self.dut.pl_data.value = self.data[a] if a < len(self.data) else 0


async def setup(dut):
    Clock(dut.clk, 5, unit="ns").start()
    Clock(dut.tx_clk, 40, unit="ns").start()
    for n in ("arp_tx_req", "arp_tx_is_reply", "arp_tx_tha", "arp_tx_tpa", "tcp_tx_req",
              "tcp_tx_flags", "tcp_tx_seq", "tcp_tx_ack_num", "tcp_tx_len", "pl_data"):
        getattr(dut, n).value = 0
    dut.peer_mac.value = PEER_MAC
    dut.cur_local_port.value = 50000
    dut.rst.value = 1
    await Timer(400, unit="ns")
    dut.rst.value = 0
    await Timer(400, unit="ns")
    return MiiMonitor(dut.tx_clk, dut.txd, dut.tx_en), Payload(dut)


async def req(dut, prefix):
    await FallingEdge(dut.clk)
    getattr(dut, prefix + "_tx_req").value = 1
    while True:
        await RisingEdge(dut.clk)
        if int(getattr(dut, prefix + "_tx_ack").value):
            break
    await FallingEdge(dut.clk)
    getattr(dut, prefix + "_tx_req").value = 0


async def tcp(dut, pl, flags, seq, ack, payload):
    pl.data = payload
    dut.tcp_tx_flags.value = flags
    dut.tcp_tx_seq.value = seq
    dut.tcp_tx_ack_num.value = ack
    dut.tcp_tx_len.value = len(payload)
    await req(dut, "tcp")
    await Timer(1000, unit="ns")   # tcp_client keeps its buffer until ACKed; mimic that


@cocotb.test()
async def golden_frames(dut):
    mon, pl = await setup(dut)
    dut.arp_tx_is_reply.value = 0
    dut.arp_tx_tpa.value = 0xC0A80014
    await req(dut, "arp")                                         # ARP request
    await tcp(dut, pl, 0x02, 0x00001000, 0, b"")                  # SYN, IP ID 1
    await tcp(dut, pl, 0x18, 0x00001001, 0x20000001, b"1PR1\n")   # IP ID 2 (padded)
    await tcp(dut, pl, 0x18, 0x00001001, 0x20000001, b"1PR+1\r\n")  # IP ID 3
    await Timer(40000, unit="ns")
    assert not mon.errors, mon.errors
    assert mon.frames[0] == GOLDEN_ARP, "ARP request"
    assert mon.frames[1] == GOLDEN_SYN, "SYN"
    assert mon.frames[2] == GOLDEN_DATA_PAD, "DATA 1PR1\\n (padding case)"
    # the 4th frame has IP ID 3 instead of 2: compare everything else via scapy
    from scapy.all import Ether, IP, TCP
    got, ref = Ether(mon.frames[3][:-4]), Ether(GOLDEN_DATA_CMD[:-4])
    assert bytes(got[TCP]) [:16] == bytes(ref[TCP])[:16]
    assert bytes(got[TCP].payload) == b"1PR+1\r\n"
    assert got[IP].id == 3


@cocotb.test()
async def arp_reply(dut):
    mon, pl = await setup(dut)
    dut.arp_tx_is_reply.value = 1
    dut.arp_tx_tha.value = 0x112233445566
    dut.arp_tx_tpa.value = 0xC0A80063
    await req(dut, "arp")
    await Timer(10000, unit="ns")
    from scapy.all import Ether, ARP
    p = Ether(mon.frames[0][:-4])
    assert p.dst == "11:22:33:44:55:66" and p[ARP].op == 2
    assert p[ARP].hwdst == "11:22:33:44:55:66" and p[ARP].pdst == "192.168.0.99"
    assert p[ARP].psrc == "192.168.0.10" and p[ARP].hwsrc == "02:00:00:00:00:01"


@cocotb.test()
async def random_tcp_checksums(dut):
    from scapy.all import Ether, IP, TCP
    mon, pl = await setup(dut)
    rnd = random.Random(5)
    sent = []
    for i in range(60):
        n = rnd.choice([0, 1, 2, 3, 7, 10, 33, 63, 64, rnd.randrange(65)])
        payload = bytes(rnd.randrange(256) for _ in range(n))
        flags = rnd.choice([0x02, 0x10, 0x18, 0x14, 0x11])
        seq, ack = rnd.getrandbits(32), rnd.getrandbits(32)
        await tcp(dut, pl, flags, seq, ack, payload)
        sent.append((flags, seq, ack, payload))
        await Timer(rnd.choice([1, 50, 3000]), unit="ns")
    await Timer(200000, unit="ns")
    assert not mon.errors, mon.errors
    assert len(mon.frames) == len(sent), f"{len(mon.frames)} frames for {len(sent)} requests"
    for k, (data, (flags, seq, ack, payload)) in enumerate(zip(mon.frames, sent)):
        p = Ether(data[:-4])
        ip, t = p[IP], p[TCP]
        c_ip, c_tcp = ip.chksum, t.chksum
        del ip.chksum
        del t.chksum
        q = Ether(bytes(p))
        assert q[IP].chksum == c_ip, f"frame {k}: IP checksum"
        assert q[TCP].chksum == c_tcp, f"frame {k}: TCP checksum (len {len(payload)})"
        assert int(t.flags) == flags and t.seq == seq and t.ack == ack
        assert ip.len == 40 + len(payload)
        assert bytes(t.payload)[:len(payload)] == payload
        assert len(data) == max(64, 14 + 40 + len(payload) + 4)
