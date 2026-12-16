"""
Shared helpers for the pico_poke cocotb testbenches.

  - golden reference frames (byte-exact, checksums verified with scapy)
  - Ethernet FCS helpers
  - MII bus-functional models (drive the DUT's RX pins, capture its TX pins)
  - Fake8742: a scripted stand-in for the Newport 8742 on the other end of
    the cable (ARP, TCP server on port 23, banner, slave echo, fault knobs)
"""
import struct
import zlib

import cocotb
from cocotb.triggers import FallingEdge, RisingEdge, Timer

# --------------------------------------------------------------------------
# addresses used by the golden frames (test addresses, same byte format as
# the real 192.168.137.x network)
# --------------------------------------------------------------------------
FPGA_MAC = 0x020000000001
PEER_MAC = 0x020000000002
FPGA_IP = 0xC0A8000A      # 192.168.0.10
PEER_IP = 0xC0A80014      # 192.168.0.20


def hx(s):
    return bytes.fromhex(s.replace("\n", " "))


# 60 bytes + 4 FCS bytes each (see pico_poke_TB_GUIDE.md B.0)
GOLDEN_ARP = hx("""FF FF FF FF FF FF 02 00 00 00 00 01 08 06 00 01 08 00 06 04 00 01 02 00 00 00
00 01 C0 A8 00 0A 00 00 00 00 00 00 C0 A8 00 14 00 00 00 00 00 00 00 00 00 00
00 00 00 00 00 00 00 00 7A 13 C2 C5""")
GOLDEN_SYN = hx("""02 00 00 00 00 02 02 00 00 00 00 01 08 00 45 00 00 28 00 01 40 00 40 06 B9 60
C0 A8 00 0A C0 A8 00 14 C3 50 00 17 00 00 10 00 00 00 00 00 50 02 04 00 57 0C
00 00 00 00 00 00 00 00 25 03 D5 82""")
GOLDEN_DATA_PAD = hx("""02 00 00 00 00 02 02 00 00 00 00 01 08 00 45 00 00 2D 00 02 40 00 40 06 B9 5A
C0 A8 00 0A C0 A8 00 14 C3 50 00 17 00 00 10 01 20 00 00 01 50 18 04 00 A9 6D
00 00 31 50 52 31 0A 00 AE 6A 5A 0E""")
GOLDEN_DATA_CMD = hx("""02 00 00 00 00 02 02 00 00 00 00 01 08 00 45 00 00 2F 00 02 40 00 40 06 B9 58
C0 A8 00 0A C0 A8 00 14 C3 50 00 17 00 00 10 01 20 00 00 01 50 18 04 00 78 64
00 00 31 50 52 2B 31 0D 0A CF D2 87 36""")


def fcs_bytes(frame_wo_fcs: bytes) -> bytes:
    return struct.pack("<I", zlib.crc32(frame_wo_fcs) & 0xFFFFFFFF)


def with_fcs(frame_wo_fcs: bytes) -> bytes:
    f = frame_wo_fcs + b"\x00" * max(0, 60 - len(frame_wo_fcs))
    return f + fcs_bytes(f)


def mac_bytes(m: int) -> bytes:
    return m.to_bytes(6, "big")


def ip_str(ip: int) -> str:
    return ".".join(str((ip >> s) & 0xFF) for s in (24, 16, 8, 0))


def sig(v) -> int:
    """Value of a signal as int (X/Z -> -1)."""
    try:
        return int(v.value)
    except ValueError:
        return -1


# --------------------------------------------------------------------------
# MII bus-functional models
# --------------------------------------------------------------------------
class MiiDriver:
    """Drives rxd/rx_dv/rx_er (what the PHY sends into the FPGA)."""

    def __init__(self, clk, rxd, rx_dv, rx_er=None):
        self.clk, self.rxd, self.rx_dv, self.rx_er = clk, rxd, rx_dv, rx_er
        self.queue = []
        rxd.value = 0
        rx_dv.value = 0
        if rx_er is not None:
            rx_er.value = 0
        self._task = cocotb.start_soon(self._run())

    def send(self, frame_with_fcs: bytes, preamble=7, er_at=None, cut_at=None):
        self.queue.append((frame_with_fcs, preamble, er_at, cut_at))

    async def _run(self):
        while True:
            if not self.queue:
                await FallingEdge(self.clk)
                continue
            frame, pre, er_at, cut_at = self.queue.pop(0)
            nibbles = [0x5] * (2 * pre + 1) + [0xD]
            for b in frame:
                nibbles += [b & 0xF, b >> 4]
            if cut_at is not None:
                nibbles = nibbles[:cut_at]
            for i, n in enumerate(nibbles):
                await FallingEdge(self.clk)
                self.rxd.value = n
                self.rx_dv.value = 1
                if self.rx_er is not None:
                    self.rx_er.value = 1 if (er_at is not None and i == er_at) else 0
            await FallingEdge(self.clk)
            self.rx_dv.value = 0
            self.rxd.value = 0
            if self.rx_er is not None:
                self.rx_er.value = 0
            for _ in range(24):                       # inter-frame gap
                await FallingEdge(self.clk)


class MiiMonitor:
    """Captures txd/tx_en (what the FPGA sends to the PHY).
    Each captured frame is checked for a correct preamble/SFD and FCS."""

    def __init__(self, clk, txd, tx_en, callback=None):
        self.clk, self.txd, self.tx_en = clk, txd, tx_en
        self.frames = []          # raw bytes incl. FCS (no preamble)
        self.errors = []
        self.gaps = []            # idle cycles before each frame
        self.callback = callback
        cocotb.start_soon(self._run())

    async def _run(self):
        nibs, idle, in_frame = [], 999, False
        while True:
            await RisingEdge(self.clk)
            en = sig(self.tx_en)
            if en == 1:
                if not in_frame:
                    self.gaps.append(idle)
                    in_frame, nibs = True, []
                nibs.append(sig(self.txd))
                idle = 0
            else:
                if in_frame:
                    in_frame = False
                    self._finish(nibs)
                idle += 1

    def _finish(self, nibs):
        try:
            sfd = nibs.index(0xD)
        except ValueError:
            self.errors.append("no SFD")
            return
        if sfd != 15 or any(n != 5 for n in nibs[:sfd]):
            self.errors.append(f"bad preamble ({sfd} nibbles before SFD)")
        body = nibs[sfd + 1:]
        if len(body) % 2:
            self.errors.append("odd nibble count")
            body = body[:-1]
        data = bytes(body[i] | (body[i + 1] << 4) for i in range(0, len(body), 2))
        if len(data) < 64:
            self.errors.append(f"runt frame ({len(data)} bytes)")
        if fcs_bytes(data[:-4]) != data[-4:]:
            self.errors.append("bad FCS")
        self.frames.append(data)
        if self.callback:
            self.callback(data)


# --------------------------------------------------------------------------
# Fake 8742 (behaves like the real one as far as Apurva's driver shows)
# --------------------------------------------------------------------------
class Fake8742:
    def __init__(self, driver: MiiDriver, my_mac=PEER_MAC, my_ip=PEER_IP,
                 fpga_ip=FPGA_IP, port=23, banner=b"Welcome to 8742\r\n",
                 echo_after_slave_cmd=True, log=None):
        from scapy.all import ARP, IP, TCP, Ether  # noqa: F401
        self.drv = driver
        self.mac, self.ip, self.fpga_ip, self.port = my_mac, my_ip, fpga_ip, port
        self.banner = banner
        self.echo = echo_after_slave_cmd
        self.log = log
        # knobs
        self.answer_arp = True
        self.answer_syn = True
        self.drop_acks = 0               # number of data segments to not ACK
        self.syn_mss_option = True
        # state / records
        self.fpga_mac = None
        self.connected = False
        self.cport = None
        self.my_seq = 0x20000000
        self.rcv_nxt = None              # next seq expected from the FPGA
        self.lines = []                  # payloads received (in order, no dups)
        self.dup_segments = 0
        self.rst_seen = 0
        self.syn_seen = 0
        self.arp_requests = 0
        self.errors = []
        self.acked_banner = False

    # ---------------- helpers ----------------
    def _send(self, pkt):
        self.drv.send(with_fcs(bytes(pkt)))

    def _eth(self):
        from scapy.all import Ether
        return Ether(src=_mac_str(self.mac), dst=_mac_str(self.fpga_mac))

    def _tcp(self, flags, payload=b"", options=None):
        from scapy.all import IP, TCP
        t = TCP(sport=self.port, dport=self.cport, flags=flags, seq=self.my_seq,
                ack=self.rcv_nxt, window=4096, options=options or [])
        return self._eth() / IP(src=ip_str(self.ip), dst=ip_str(self.fpga_ip), flags="DF") / t / payload

    def send_data(self, payload: bytes):
        self._send(self._tcp("PA", payload))
        self.my_seq = (self.my_seq + len(payload)) & 0xFFFFFFFF

    def send_rst(self):
        self._send(self._tcp("R"))
        self.connected = False

    def send_fin(self):
        self._send(self._tcp("FA"))
        self.my_seq = (self.my_seq + 1) & 0xFFFFFFFF
        self.connected = False

    def send_arp_request(self):
        from scapy.all import ARP, Ether
        p = Ether(src=_mac_str(self.mac), dst="ff:ff:ff:ff:ff:ff") / ARP(
            op=1, hwsrc=_mac_str(self.mac), psrc=ip_str(self.ip), pdst=ip_str(self.fpga_ip))
        self._send(p)

    # ---------------- frame handler (called by MiiMonitor) ----------------
    def on_frame(self, data: bytes):
        from scapy.all import ARP, IP, TCP, Ether
        p = Ether(data[:-4])
        if ARP in p:
            a = p[ARP]
            if a.op == 1 and a.pdst == ip_str(self.ip):
                self.arp_requests += 1
                self.fpga_mac = int(a.hwsrc.replace(":", ""), 16)
                if self.answer_arp:
                    r = Ether(src=_mac_str(self.mac), dst=a.hwsrc) / ARP(
                        op=2, hwsrc=_mac_str(self.mac), psrc=ip_str(self.ip),
                        hwdst=a.hwsrc, pdst=a.psrc)
                    self._send(r)
            elif a.op == 2:
                self.fpga_mac = int(a.hwsrc.replace(":", ""), 16)
                if self.log:
                    self.log.info("fake8742: ARP reply from FPGA %s", a.hwsrc)
            return
        if IP not in p or TCP not in p:
            self.errors.append("unexpected frame type")
            return
        ip, t = p[IP], p[TCP]
        # checksum check (scapy recomputes)
        chk_ip, chk_tcp = ip.chksum, t.chksum
        del ip.chksum
        del t.chksum
        q = Ether(bytes(p))
        if q[IP].chksum != chk_ip:
            self.errors.append("bad IP checksum")
        if q[TCP].chksum != chk_tcp:
            self.errors.append("bad TCP checksum")
        if ip.dst != ip_str(self.ip) or t.dport != self.port:
            self.errors.append("wrong destination")
            return
        flags = int(t.flags)
        payload = bytes(t.payload)[:max(0, ip.len - 4 * ip.ihl - 4 * t.dataofs)]  # drop padding
        if flags & 0x04:                                   # RST
            self.rst_seen += 1
            self.connected = False
            return
        if flags & 0x02:                                   # SYN
            self.syn_seen += 1
            if not self.answer_syn:
                return
            self.cport = t.sport
            self.rcv_nxt = (t.seq + 1) & 0xFFFFFFFF
            self.my_seq = 0x20000000
            opts = [("MSS", 1460)] if self.syn_mss_option else []
            self._send(self._tcp("SA", options=opts))
            self.my_seq = (self.my_seq + 1) & 0xFFFFFFFF
            self.connected = True
            self.banner_pending = True
            return
        if not self.connected or t.sport != self.cport:
            return
        # pure ACK of our SYN-ACK -> send banner once
        if getattr(self, "banner_pending", False) and len(payload) == 0:
            self.banner_pending = False
            if self.banner:
                self.send_data(self.banner)
            return
        if len(payload) == 0:
            if t.ack == self.my_seq:
                self.acked_banner = True
            return
        # data segment from the FPGA
        if t.seq != self.rcv_nxt:
            self.dup_segments += 1
            self._send(self._tcp("A"))                     # re-ACK
            return
        if self.drop_acks > 0:                             # pretend it got lost
            self.drop_acks -= 1
            return
        self.lines.append(payload)
        self.rcv_nxt = (self.rcv_nxt + len(payload)) & 0xFFFFFFFF
        if t.ack == self.my_seq:
            self.acked_banner = True
        self._send(self._tcp("A"))
        if self.echo and b">" in payload:                  # slave command echo
            self.send_data(payload.split(b">")[0] + b">\r\n")


def _mac_str(m: int) -> str:
    return ":".join(f"{(m >> s) & 0xFF:02x}" for s in range(40, -8, -8))


async def wait_until(clk, cond, max_cycles, what="condition"):
    for _ in range(max_cycles):
        if cond():
            return
        await RisingEdge(clk)
    raise AssertionError(f"timeout waiting for {what}")


async def settle(t_ns=1):
    await Timer(t_ns, unit="ns")
