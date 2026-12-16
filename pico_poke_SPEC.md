# pico_poke: RTL spec (v2.1, FPGA talks to the 8742 over Ethernet)

**Goal:** press a KC705 pushbutton and the Picomotor mount moves one step, horizontally (Motor A) or vertically (Motor A′). The FPGA sends the 8742's ASCII commands **itself, over Ethernet (TCP, port 23)**. No laptop and no UART in the motor path.

You write every RTL file **and** every testbench. This document is the contract: what each module must do, its ports, and what has to be true on the wire. Nothing here is code.

> **Changed from v1 (10 Dec 2026):** the UART → laptop-bridge path is gone. The FPGA now has its own minimal network stack: MII MAC, ARP, IPv4 and a single-connection TCP client. `sync_debounce` (done) and `btn_to_req` are unchanged. `pico_cmd` keeps its request port and only its back end changes. `uart_tx` stays, but **only as an optional debug printer**.

> **Changed in v2.1 (10 Dec 2026), from Apurva's working PC code** (`picomotor_8742_driver.py`, `beam_align_hillclimb_8.py`):
> - **Axis mapping follows the lab's proven setup:** horizontal = **Motor A** (master 8742, motor 1), vertical = **Motor A′** (slave 8742, motor 1). **One motor per axis, so one line per press.** The two-motor tilt (pair) mode stays available as an option (§6.3).
> - **Command format confirmed on hardware:** `1PR+40\r\n`, i.e. explicit `+`/`-` sign and **CR+LF**. Slave commands go through the master's TCP socket with a `<addr>>` prefix (`1>1PR-5\r\n` in her config). **One TCP connection reaches both controllers.**
> - **Network:** the master 8742 is at **192.168.137.50**, port 23 (the 192.168.137.x subnet is Windows Internet Connection Sharing's, so check whether that IP is static or handed out by the laptop).
> - **The 8742 sends bytes you didn't ask for:** a **welcome banner on connect**, and **echo bytes after slave commands**. `tcp_client` must ACK and discard them.
> - **New safety features in `pico_cmd`:** soft position limits (±`POS_LIMIT`, default 5000 steps, same as her code) and **SW5 = abort** (sends `AB`).
> - **`MD?` (motion done) can take ~10 ms to update** after a `PR`, per her driver. That matters if you ever poll it.

---

## 0. Big picture

```
                         200 MHz system domain                                  │ PHY clock domains (25 MHz)
                                                                                │
SW4/2/6/3/5 → sync_debounce×5 → btn_to_req → pico_cmd ──line bytes──► tcp_client  │
                                           (move req)  (ASCII line)    │   ▲    │
                                                                       ▼   │    │
                                                 arp_unit ──────────► eth_tx ──► async_fifo ──► mii_tx ──► PHY ──► RJ-45 ──► 8742
                                                    ▲                          │                 (TX_CLK)
                                                    │                          │
                                                 eth_rx ◄──────────────────────── async_fifo ◄── mii_rx ◄── PHY ◄──
                                                                               │                 (RX_CLK)
```

**What actually goes over the cable** (TCP connection already open, default mapping):
```
press SW6 (right):
FPGA → 8742 :  Ethernet │ IPv4 │ TCP [PSH,ACK] │ "1PR+1\r\n"     (master, motor 1 = Motor A)
8742 → FPGA :  Ethernet │ IPv4 │ TCP [ACK]                      (8742 got it)

press SW4 (up):
FPGA → 8742 :  Ethernet │ IPv4 │ TCP [PSH,ACK] │ "1>1PR+1\r\n"   (slave addr 1, motor 1 = Motor A′)
8742 → FPGA :  Ethernet │ IPv4 │ TCP [ACK]
8742 → FPGA :  … possibly echo bytes from the slave → ACK them, ignore them
```
(Sign conventions, i.e. whether + is right/up, are set by the `*_INV` parameters once seen on the bench.)

**The design idea from v1 still holds.** Nothing upstream of `pico_cmd` knows about ASCII or networking; it only says "move horizontal by +1". The alignment FSM later drives the same request port.

### Honest scope note
This is roughly **5–8× the RTL of the UART version**. TCP isn't hard, but it has many small rules (handshake, sequence numbers, checksums, retransmission). That's why the build order below is a **ladder**: every rung ends in something you can see in Wireshark before the next one starts. Don't write the whole stack and then debug it all at once.

---

## 1. Conventions
- Main logic: `clk` = 200 MHz (SYSCLK through IBUFDS, in top only). `rst` active-high, synchronous.
- MII side: `rx_clk` / `tx_clk` = 25 MHz from the PHY (100 Mb/s). **Only `mii_rx` and `mii_tx` (and the FIFOs' one side) live in those domains.** Everything else is 200 MHz.
- Every `.v` file starts with `` `timescale 1ns/1ps`` + `` `default_nettype none`` and ends with `` `default_nettype wire`` plus a newline.
- All timing constants and network addresses are **parameters**.
- **Network byte order = big-endian.** A 16-bit field goes on the wire MSB byte first. The exception is the Ethernet FCS (CRC), which goes LSB byte first (§5).
- Lint clean with `verilator --lint-only -Wall`.

## 2. Hardware facts (from UG810, in the project)

**PHY:** Marvell 88E1111 (U37), 10/100/1000. KC705 default jumpers (J29 1-2, J30 1-2, J64 off) put it in **GMII/MII mode**, PHY address `0b00111`, auto-negotiation advertising 10/100/1000.

**Why MII and 100 Mb/s:** the 8742 port is 10/100 only, so a direct cable negotiates **100 Mb/s**, and in GMII/MII mode at 100 Mb/s the PHY uses the **MII** signals: 4-bit nibbles, `TX_CLK` and `RX_CLK` both **driven by the PHY at 25 MHz**. You never generate `GTXCLK` (that's only for 1000 Mb/s).

| Port (top) | Pin | Net | Dir (FPGA view) | Use |
|---|---|---|---|---|
| `phy_rx_clk` | U27 | PHY_RXCLK | in | 25 MHz RX clock |
| `phy_rx_dv` | R28 | PHY_REXCTL_RXDV | in | RX data valid |
| `phy_rx_er` | V26 | PHY_RXER | in | RX error (treat as bad frame) |
| `phy_rxd[3:0]` | `[3]=U28 [2]=T25 [1]=U25 [0]=U30` | PHY_RXD3..0 | in | RX nibble |
| `phy_tx_clk` | M28 | PHY_TXCLK | in | 25 MHz TX clock (from PHY) |
| `phy_tx_en` | M27 | PHY_TXCTL_TXEN | out | TX enable |
| `phy_tx_er` | N29 | PHY_TXER | out | tie 0 |
| `phy_txd[3:0]` | `[3]=L28 [2]=M29 [1]=N25 [0]=N27` | PHY_TXD3..0 | out | TX nibble |
| `phy_reset_n` | L20 | PHY_RESET | out | active-low PHY reset |
| `phy_mdc` | R23 | PHY_MDC | out | MDIO clock (only if you build `mdio_init`) |
| `phy_mdio` | J21 | PHY_MDIO | inout | MDIO data (only if you build `mdio_init`) |

All LVCMOS25. RXD[7:4] / TXD[7:4] / GTXCLK / CRS / COL / INT are unused at 100 Mb/s: leave them out of the XDC. Exception: if Vivado complains about a floating `PHY_TXD[7:4]`, drive them 0. **VERIFY** every pin against the master XDC (UG810 Appendix C) before the first bitstream.

**Link LEDs (free debug):** DS12's "100" LED shows link at 100 Mb/s. DS11/DS12 TX/RX blink on traffic.

**The 1000 Mb/s trap (laptop testing):** if you connect the KC705 to a gigabit laptop adapter or switch, auto-neg picks **1000 Mb/s**, the PHY switches to GMII (125 MHz, 8 bits), and your MII logic sees nothing. Three ways around it:
1. **Recommended:** build the small `mdio_init` module (§6.12). It tells the PHY to stop advertising 1000, so any partner settles at 100 FD.
2. Put a cheap **10/100 switch** (or a 10/100 USB-Ethernet adapter) between the KC705 and the laptop.
3. Don't force the Mac to "100baseTX manual". That usually disables auto-neg on one side only, which gives a duplex mismatch.

The 8742 itself is 10/100, so a **direct KC705 ↔ 8742 cable** works without any of this.

## 3. The 8742 side (what Apurva's code already tells us, and what's left for E0)
**Known from her working PC code (`picomotor_8742_driver.py`, `beam_align_hillclimb_8.py`):**
- Master 8742 at **192.168.137.50**, raw TCP **port 23**. That subnet is the default of Windows **Internet Connection Sharing**, so the lab laptop is probably 192.168.137.1 and may be **handing that IP out by DHCP**.
- **Terminator `\r\n`**, and positive moves written with an explicit sign: `1PR+40\r\n`.
- **Daisy chain over RS-485:** the slave 8742 is reached through the **same TCP connection** with a `<addr>>` prefix. Her config uses slave address **1** (`1>1PR-5\r\n`), and her code's own comment says "verify with `SA?`". Replies from the slave carry the prefix too (`1>1` for `MD?`).
- **The 8742 sends a welcome banner when you connect** (her driver waits 250 ms and throws it away). It may also send **echo bytes after slave commands** (her `query()` flushes them first).
- **`MD?` can lag ~10 ms** behind a new `PR` (her driver waits 15 ms before polling).
- Her motor settings: velocity 1750 steps/s, acceleration 100,000 steps/s², soft limit ±5000 steps from the start position.

**Still to check at rung E0 (laptop + Wireshark, with Apurva):**
- `IPMODE?` on the master: **static or DHCP?** If DHCP, the 8742 may lose its IP when the FPGA (not the laptop) is on the other end of the cable. Then, with her OK, set it static: `IPMODE 0`, `IPADDR 192.168.137.50`, `NETMASK 255.255.255.0`, `SM`, `RS`. Write down the old values first.
- `SA?` on the slave: confirm the slave address (1, or something else).
- `MACADDR?`: handy for Wireshark filters (the FPGA learns it via ARP anyway).
- Capture one session in Wireshark: the exact **banner bytes**, the **slave echo bytes**, how fast the 8742 ACKs, and whether it closes idle connections.
- Pick the FPGA's own IP: something on 192.168.137.x that nothing else uses (`ping` it first). Default below: .210.

## 4. Network parameters (defaults, all overridable)
| Parameter | Default | Note |
|---|---|---|
| `LOCAL_MAC` | `48'h02_00_00_00_00_01` | `02:` = locally administered, never clashes with a real vendor MAC |
| `LOCAL_IP` | `32'hC0A8_89D2` | 192.168.137.210. Check it's unused |
| `PEER_IP` | `32'hC0A8_8932` | 192.168.137.50, the master 8742 |
| `PEER_PORT` | `16'd23` | 8742 command port. For laptop tests use e.g. 5000 (`nc -l 5000`) |
| `LOCAL_PORT` | `16'd50000` | +1 on every reconnect, so the peer never confuses an old connection with a new one |
| `TCP_WINDOW` | `16'd1024` | we consume received bytes instantly, so any value is fine |

(The golden frames in the TB guide use 192.168.0.10 / .20 as **test addresses**. The byte format is identical.)

---

## 5. Wire formats you must produce and parse

### Ethernet frame (what `mii_tx` sends / `mii_rx` receives)
```
preamble 55×7 | SFD D5 | dst MAC 6 | src MAC 6 | EtherType 2 | payload ≥46 | FCS 4
                        └──────────── ≥ 60 bytes (pad with 00) ────────────┘
```
- **Nibble order on MII:** each byte goes **low nibble first**. So the SFD `D5` goes out as `5` then `D`.
- **FCS:** standard Ethernet CRC-32 (reflected polynomial `0xEDB88320`, init `0xFFFFFFFF`, final XOR `0xFFFFFFFF`) over dst MAC … end of padding. It's sent **least-significant byte first**. Check value: CRC-32 of ASCII `"123456789"` = `0xCBF43926`.
- **Minimum frame:** 60 bytes before the FCS. Shorter frames (every ARP and pure ACK) are padded with zeros **before** the CRC is computed.
- **Inter-frame gap:** ≥ 12 byte-times (24 `tx_clk` cycles) of `tx_en = 0` between frames.
- EtherTypes: `0x0806` ARP, `0x0800` IPv4. Ignore everything else.

### ARP (28 bytes after the Ethernet header)
```
htype 0001 | ptype 0800 | hlen 06 | plen 04 | oper (1 = request, 2 = reply)
sender MAC 6 | sender IP 4 | target MAC 6 | target IP 4
```
- **Request** (we look up the 8742's MAC): dst MAC `FF:FF:FF:FF:FF:FF`, oper 1, target MAC all 0, target IP = `PEER_IP`.
- **Reply** (someone asks for `LOCAL_IP`): dst MAC = asker's MAC, oper 2, sender = us, target = the asker's MAC/IP.

### IPv4 header (20 bytes, no options)
```
45 | 00 | total length | ID | 40 00 (DF, no fragments) | TTL 40 | proto 06 | header checksum | src IP | dst IP
```
- **Header checksum:** the one's-complement of the one's-complement sum of the ten 16-bit words, computed with the checksum field set to 0. A "one's-complement sum" adds the carry out of bit 15 back into bit 0.
- ID: increment per packet sent.
- RX: accept only version 4, IHL 5, protocol 6, dst = `LOCAL_IP`, src = `PEER_IP`. Silently drop anything else (including fragments). v1 may skip verifying RX IP and TCP checksums; the Ethernet CRC already protects the frame.

### TCP header (20 bytes, no options)
```
src port | dst port | sequence number 4 | ack number 4 | data offset 5 (0x50) | flags | window | checksum | urgent 0000
```
- Flags you use: `SYN 0x02`, `ACK 0x10`, `PSH|ACK 0x18`, `RST 0x04`, `FIN 0x01` (you handle a received FIN; you never send one in v1).
- **TCP checksum:** the same one's-complement sum, but over a **pseudo-header** (`src IP, dst IP, 00, 06, TCP length`) **plus** the TCP header (checksum field 0) **plus** the payload. Odd payload length: pad one zero byte for the sum only.

**Golden frames for all of this** (byte-exact, checksums and FCS verified with an independent tool) are in the TB guide, §B.0. Use them.

---

## 6. Modules

Build them in the ladder order of §8, not in this numbering.

### 6.1 `sync_debounce.v`: ✅ done (reference version reviewed 9 Dec)

### 6.2 `btn_to_req.v`: horizontal/vertical jog + abort
```verilog
module btn_to_req #(
    parameter integer JOG_STEPS = 1            // steps per press (1–9 in v1)
)(
    input  wire        clk,
    input  wire        rst,
    // 1-cycle press pulses from sync_debounce (.rise)
    input  wire        right_rise,   // SW6 -> H +
    input  wire        left_rise,    // SW3 -> H -
    input  wire        up_rise,      // SW4 -> V +
    input  wire        down_rise,    // SW2 -> V -
    input  wire        abort_rise,   // SW5 -> abort
    // to / from pico_cmd
    input  wire        busy,
    output reg         req_valid,    // 1-cycle pulse
    output reg  [1:0]  req_axis,     // 0 = H (Motor A), 1 = V (Motor A'), 2/3 reserved
    output reg         req_dir,      // 1 = +, 0 = -
    output reg  [15:0] req_steps,    // = JOG_STEPS
    output reg         abort_req     // 1-cycle pulse
);
```
| Button | Output |
|---|---|
| SW6 (right) | `req_axis = 0`, `req_dir = 1` |
| SW3 (left) | `req_axis = 0`, `req_dir = 0` |
| SW4 (up) | `req_axis = 1`, `req_dir = 1` |
| SW2 (down) | `req_axis = 1`, `req_dir = 0` |
| **SW5 (centre)** | `abort_req` |

- Outputs are registered: a rise in cycle *n* gives the pulse in cycle *n+1*.
- Move presses while `busy` are dropped (no queue). Same-cycle priority: up > down > right > left.
- **Abort is never dropped**, not even while busy.
- SW5 and a move button rising in the same cycle → **only the abort** is issued.
- `req_axis/dir/steps` only need to be valid in the `req_valid` cycle.

### 6.3 `pico_cmd.v`: move request → 8742 ASCII line(s)
**Mapping parameters.** Each axis has a motor **A** (always used) and an optional motor **B** (for the two-screw tilt mode):

| Parameter | Meaning | Default |
|---|---|---|
| `H_A_ADDR`, `H_A_CH`, `H_A_INV` | H axis, motor A: controller address (**0 = master, no prefix**; 1–31 = slave, prefix `<addr>>`), channel 1–4, 1 = flip sign | 0, 1, 0 (= Motor A) |
| `H_B_EN`, `H_B_ADDR`, `H_B_CH`, `H_B_INV` | optional second motor for H | 0 (disabled) |
| `V_A_ADDR`, `V_A_CH`, `V_A_INV` | V axis, motor A | 1, 1, 0 (= Motor A′, **verify the slave address with `SA?`**) |
| `V_B_EN`, `V_B_*` | optional second motor for V | 0 (disabled) |
| `TERM_CRLF` | 1 → lines end `\r\n` (confirmed by her driver); 0 → `\n` | 1 |
| `LINE_GAP_CYCLES` | idle wait after every line, so a motor finishes before the next command reaches the same controller | 2_000_000 (10 ms) |
| `POS_LIMIT` | soft limit: refuse any move that would take a motor beyond ±this many steps from where it was at reset | 5000 |

**Sign rule** (1 = positive): motor A sign = `req_dir ^ A_INV`. Motor B (only if enabled) sign = `~req_dir ^ B_INV`, so the pair moves in opposite directions, which is the tilt mode. With B disabled (default) each press is **one line**.

**Line format** (no spaces):
```
[<addr> ">"]  <ch>  "PR"  ("+" | "-")  <steps>  "\r\n"   (or "\n" if TERM_CRLF = 0)
 └ only if addr != 0; addr is 1 or 2 digits (1–31)
```
| Motor | Sign | Steps | Line |
|---|---|---|---|
| addr 0, ch 1 | + | 1 | `1PR+1\r\n` |
| addr 1, ch 1 | − | 1 | `1>1PR-1\r\n` |
| addr 12, ch 3 | + | 7 | `12>3PR+7\r\n` |
| (abort) | | | `AB\r\n` |

Longest line: `31>4PR-9\r\n` = 10 bytes. v1 steps are 1–9 (one ASCII digit). **Multi-digit steps (binary → decimal) become required before the alignment FSM**, because Apurva's algorithm uses steps of 5–320.

**Ports:**
```verilog
module pico_cmd #(
    parameter integer H_A_ADDR        = 0,          // 0 = master (no prefix), 1–31 = slave address
    parameter integer H_A_CH          = 1,          // 1–4
    parameter integer H_A_INV         = 0,
    parameter integer H_B_EN          = 0,          // 1 = also move a second motor (tilt mode)
    parameter integer H_B_ADDR        = 0,
    parameter integer H_B_CH          = 2,
    parameter integer H_B_INV         = 0,
    parameter integer V_A_ADDR        = 1,          // verify with SA? on the slave
    parameter integer V_A_CH          = 1,
    parameter integer V_A_INV         = 0,
    parameter integer V_B_EN          = 0,
    parameter integer V_B_ADDR        = 1,
    parameter integer V_B_CH          = 2,
    parameter integer V_B_INV         = 0,
    parameter integer TERM_CRLF       = 1,
    parameter integer LINE_GAP_CYCLES = 2_000_000,  // 10 ms
    parameter integer POS_LIMIT       = 5000
)(
    input  wire        clk,
    input  wire        rst,
    // move request (from btn_to_req today, alignment FSM later)
    input  wire        req_valid,    // 1-cycle pulse; accepted only when !busy
    input  wire [1:0]  req_axis,     // 0 = H, 1 = V, 2/3 reserved
    input  wire        req_dir,
    input  wire [15:0] req_steps,
    input  wire        abort_req,    // 1-cycle pulse, accepted any time
    output wire        busy,
    output reg         done,         // 1-cycle: request (or abort) fully finished
    output reg         req_rej,      // 1-cycle: request refused
    output reg         err,          // 1-cycle: request failed half-way (send_fail)
    output reg         pos_valid,    // 0 after an abort until reset
    // to / from tcp_client
    input  wire        link_ok,      // connection is ESTABLISHED
    output reg  [7:0]  line_data,
    output reg         line_valid,
    output reg         line_last,    // high with the last byte of the line
    input  wire        line_ready,
    input  wire        send_ok,      // 1-cycle: the 8742 ACKed the line
    input  wire        send_fail     // 1-cycle: tcp_client gave up on the line
);
```

**Behaviour:**
1. **Accept** `req_valid && !busy`, and **latch** axis/dir/steps in that cycle.
2. **Reject** (pulse `req_rej`, send nothing, `busy` stays low) if any of these: axis 2/3; steps 0 or > 9; `!link_ok`; `!pos_valid`; or **the move would take any involved motor beyond ±`POS_LIMIT`**.
3. **Position tracking:** keep a signed counter per motor that's in use (16 bits is enough for ±5000). Update it **only when `send_ok`** arrives for that motor's line.
4. **Per line:** stream the bytes with valid/ready (a byte moves in a cycle where `line_valid && line_ready`; keep `line_data` stable while stalled), wait for `send_ok`, then wait `LINE_GAP_CYCLES`. If motor B is enabled, then do the same for B.
5. **`send_fail`:** abandon the request (no line B), pulse `err` and `done`, drop `busy`.
6. **Abort** (`abort_req`, at any time):
   - If idle, send `AB\r\n` right away.
   - If a line is being streamed or waiting for its ACK, finish that line, then send `AB\r\n` **instead of** anything else still pending. You can't cut a TCP segment in half.
   - `AB` stops **all motors on all controllers** immediately, so position counters are no longer reliable: clear `pos_valid` (LED it). Only a reset sets it again.
   - Today's moves are 1–9 steps (≤ 5 ms), so abort mostly matters later, for the alignment FSM's big moves. Build it now anyway, so it's tested before you need it.

### 6.4 `crc32_d8.v`: Ethernet CRC, one byte per step (pure combinational)
```verilog
module crc32_d8 (
    input  wire [31:0] crc_in,   // running CRC register (start at 32'hFFFF_FFFF)
    input  wire [7:0]  data,     // next byte
    output wire [31:0] crc_out   // CRC register after absorbing `data`
);
```
- Reflected algorithm: for each of the 8 bits, LSB of data first: `crc = (crc >> 1) ^ (((crc ^ d) & 1) ? 32'hEDB88320 : 0)`.
- Writing it with a `for` loop inside an `always @*` is fine. Synthesis unrolls it into XORs.
- FCS to transmit = `~crc_out` after the last byte, sent LSB byte first.
- **RX check trick:** run the CRC over the whole frame **including** the 4 received FCS bytes. A good frame always leaves the register at the magic residue **`32'hDEBB20E3`**. (That's for the un-inverted register. If you invert first, it's `0x2144DF1C`.) Your TB will tell you which one you implemented.

### 6.5 `async_fifo.v`: the only safe way across clock domains
```verilog
module async_fifo #(
    parameter integer WIDTH  = 10,   // e.g. {bad, last, data[7:0]}
    parameter integer ADDR_W = 8     // depth = 2^ADDR_W
)(
    input  wire              wclk, wrst,
    input  wire              wr_en,
    input  wire [WIDTH-1:0]  wdata,
    output wire              full,
    input  wire              rclk, rrst,
    input  wire              rd_en,
    output wire [WIDTH-1:0]  rdata,
    output wire              empty
);
```
- Classic design: binary + **Gray-code** read/write pointers, each with ADDR_W+1 bits. Each Gray pointer crosses to the other domain through a **2-FF synchronizer** (`ASYNC_REG` again). `full` is computed in the write domain, `empty` in the read domain.
- Pick one read style (first-word-fall-through, or one cycle of read latency) and write it in the header comment. Both sides must agree.
- This is the most-asked FPGA interview question in existence. Understand **why** Gray code (only one bit changes per increment, so a half-synchronized pointer is off by at most one).
- Used twice: RX (`rx_clk` → `clk`) and TX (`clk` → `tx_clk`).

### 6.6 `mii_tx.v` (in `tx_clk` domain): bytes → wire
```verilog
module mii_tx (
    input  wire       tx_clk, rst,     // rst synchronized into tx_clk domain
    // from TX async_fifo (read side)
    input  wire [8:0] fifo_data,       // {last, byte}
    input  wire       fifo_empty,
    output reg        fifo_rd,
    // to PHY
    output reg  [3:0] txd,
    output reg        tx_en,
    // debug
    output reg        underrun        // sticky: FIFO ran empty before `last`
);
```
- Idle until the FIFO isn't empty. Then: 7 × `55`, `D5`, all bytes from the FIFO up to and including `last`, then the 4 FCS bytes. Each byte goes **low nibble first**. Then ≥ 24 cycles with `tx_en = 0`.
- CRC (`crc32_d8`) covers the FIFO bytes only (not the preamble or SFD).
- **Never underflow mid-frame.** `eth_tx` guarantees whole frames arrive fast (it's 16× faster), but if `fifo_empty` ever happens before `last`, that's a bug. Flag it on a debug output (`underrun`) instead of hiding it.
- Drive `txd`/`tx_en` from flops (put `IOB TRUE` on them in the XDC). The PHY samples them on the **rising** edge of `TX_CLK`, so update them on the rising edge too; the 40 ns period gives plenty of setup.

### 6.7 `mii_rx.v` (in `rx_clk` domain): wire → bytes
```verilog
module mii_rx (
    input  wire       rx_clk, rst,
    input  wire [3:0] rxd,
    input  wire       rx_dv,
    input  wire       rx_er,
    // to RX async_fifo (write side)
    output reg  [9:0] fifo_data,     // {bad, last, byte}
    output reg        fifo_wr,
    input  wire       fifo_full
);
```
- While `rx_dv`: skip the `5`s until the SFD (nibble `5` followed by `D`). Then pair nibbles (low first) into bytes and push each byte.
- On the falling edge of `rx_dv`: the frame is over. Mark the **last** byte with `last = 1` and `bad = 1` if any of these: CRC residue ≠ magic; `rx_er` was seen; FIFO overflowed; odd nibble count; shorter than 64 bytes. You find all of this out only at the end, which is exactly why `bad` rides on the **last** byte and `eth_rx` must wait for it before acting.
- Don't strip the FCS. Let `eth_rx` ignore the last 4 bytes (simpler than buffering 4 bytes here).

### 6.8 `eth_rx.v` (200 MHz): parse frames into events
Reads the RX FIFO, extracts only the fields you need into registers, and at the **last** byte, if `!bad`, fires one event:
```verilog
module eth_rx #(
    parameter [47:0] LOCAL_MAC = 48'h02_00_00_00_00_01,
    parameter [31:0] LOCAL_IP  = 32'hC0A8_89D2,   // 192.168.137.210
    parameter [31:0] PEER_IP   = 32'hC0A8_8932,   // 192.168.137.50
    parameter [15:0] PEER_PORT = 16'd23
)(
    input  wire        clk,
    input  wire        rst,
    // from RX async_fifo (read side, 200 MHz)
    input  wire [9:0]  fifo_data,       // {bad, last, byte}
    input  wire        fifo_empty,
    output reg         fifo_rd,
    input  wire [15:0] cur_local_port,  // from tcp_client
    // ARP seen (request for LOCAL_IP, or reply from PEER_IP) -> arp_unit
    output reg         arp_valid,       // 1-cycle
    output reg         arp_is_request,  // 1 = request for us, 0 = reply
    output reg  [47:0] arp_sha,         // sender MAC
    output reg  [31:0] arp_spa,         // sender IP
    // TCP segment from PEER_IP:PEER_PORT to LOCAL_IP:cur_local_port -> tcp_client
    output reg         tcp_valid,       // 1-cycle
    output reg  [7:0]  tcp_flags,
    output reg  [31:0] tcp_seq,
    output reg  [31:0] tcp_ack,
    output reg  [15:0] tcp_len,         // payload bytes = IP total length - 4*IHL - 4*data_offset
    // optional debug: payload bytes (e.g. banner, *IDN? reply)
    output reg  [7:0]  rx_pl_data,
    output reg         rx_pl_valid      // debug only: may include bytes of a frame later found bad
);
```
- Filter: dst MAC = `LOCAL_MAC` or broadcast. For ARP: target IP = `LOCAL_IP` (requests) or sender IP = `PEER_IP` (replies). For TCP: everything in §5's RX rules, plus the ports.
- Use a **byte counter** to know which field each byte belongs to. Fields are at fixed offsets because you don't accept IP options. **Read the TCP data offset** anyway, because the 8742 may send TCP options (e.g. MSS in its SYN-ACK), which shift where the payload starts.
- Handle `tcp_len` correctly when the peer's IP total length is less than the padded frame. Padding is not payload!

### 6.9 `arp_unit.v` (200 MHz)
```verilog
module arp_unit #(
    parameter [31:0] PEER_IP          = 32'hC0A8_8932,
    parameter integer ARP_RETRY_CYCLES = 200_000_000     // 1 s
)(
    input  wire        clk,
    input  wire        rst,
    // from eth_rx
    input  wire        arp_valid,
    input  wire        arp_is_request,
    input  wire [47:0] arp_sha,
    input  wire [31:0] arp_spa,
    // result
    output reg  [47:0] peer_mac,
    output reg         peer_mac_ok,
    // TX request to eth_tx (ARP frames only)
    output reg         arp_tx_req,      // hold high until arp_tx_ack
    output reg         arp_tx_is_reply, // 0 = request for PEER_IP, 1 = reply to an asker
    output reg  [47:0] arp_tx_tha,      // target MAC (reply only: the asker's MAC)
    output reg  [31:0] arp_tx_tpa,      // target IP (PEER_IP for requests, asker's IP for replies)
    input  wire        arp_tx_ack       // 1-cycle: eth_tx took the request
);
```
- After reset: send an ARP **request** for `PEER_IP`. Repeat every `ARP_RETRY_CYCLES` (1 s) until a reply arrives, then latch `peer_mac` and set `peer_mac_ok`.
- Any ARP request for `LOCAL_IP`, from anyone: answer with a **reply**. (The 8742 will ARP for you before it answers your SYN, and the laptop will too.)
- Keep requests pending in a 1-deep slot. If a second ARP request comes in while one reply is still waiting, dropping it is fine; the asker retries.

### 6.10 `tcp_client.v` (200 MHz): the protocol brain
One connection, client side, **stop-and-wait** (at most one unacknowledged data segment). That's slow for bulk data, but perfect for short command lines, and far simpler than real TCP.

```verilog
module tcp_client #(
    parameter [15:0]  LOCAL_PORT_BASE      = 16'd50000,
    parameter integer CONNECT_RETRY_CYCLES = 200_000_000,  // 1 s between SYNs
    parameter integer RTO_CYCLES           = 40_000_000,   // 200 ms
    parameter integer MAX_RETRIES          = 5,
    parameter integer BACKOFF_CYCLES       = 200_000_000   // 1 s in WAIT_RETRY
)(
    input  wire        clk,
    input  wire        rst,
    input  wire        peer_mac_ok,     // from arp_unit: don't connect before this
    // app side (pico_cmd)
    input  wire [7:0]  line_data,
    input  wire        line_valid,
    input  wire        line_last,
    output reg         line_ready,
    output reg         send_ok,         // 1-cycle
    output reg         send_fail,       // 1-cycle
    output reg         link_ok,         // ESTABLISHED
    // from eth_rx
    input  wire        tcp_valid,
    input  wire [7:0]  tcp_flags,
    input  wire [31:0] tcp_seq,
    input  wire [31:0] tcp_ack,
    input  wire [15:0] tcp_len,
    output reg  [15:0] cur_local_port,  // to eth_rx and eth_tx
    // TX request to eth_tx
    output reg         tcp_tx_req,      // hold high until tcp_tx_ack
    output reg  [7:0]  tcp_tx_flags,
    output reg  [31:0] tcp_tx_seq,
    output reg  [31:0] tcp_tx_ack_num,
    output reg  [6:0]  tcp_tx_len,      // payload bytes, 0..64 (0 for SYN/ACK/RST)
    input  wire        tcp_tx_ack,      // 1-cycle: eth_tx took the request
    // payload buffer read port (eth_tx reads, 1-cycle latency)
    input  wire [5:0]  pl_addr,
    output reg  [7:0]  pl_data,
    // debug
    output reg  [2:0]  state
);
```

**States:** `CLOSED → SYN_SENT → ESTABLISHED`, plus `WAIT_RETRY` (back-off before reconnecting).

| Event | Action |
|---|---|
| `peer_mac_ok` and in CLOSED | pick ISS (e.g. a free-running counter), `snd_nxt = ISS`, send **SYN** (seq = ISS), → SYN_SENT, start the timer |
| SYN_SENT, received **SYN+ACK** with ack = ISS+1 | `snd_nxt = ISS+1`, `rcv_nxt = their seq + 1`, send **ACK**, → ESTABLISHED, `link_ok = 1` |
| SYN_SENT, timer > `CONNECT_RETRY_CYCLES` (1 s) | resend SYN (count tries) |
| ESTABLISHED, app line complete (all bytes buffered) | send **PSH+ACK** with seq = `snd_nxt`, ack = `rcv_nxt`, payload = the line. Keep the line in the buffer. Start RTO |
| received ACK with ack = `snd_nxt + len` | the line is delivered: `snd_nxt += len`, pulse `send_ok`, buffer free |
| RTO (`RTO_CYCLES`, e.g. 200 ms) with no ACK | **retransmit the same segment** (same seq). After `MAX_RETRIES` (5): pulse `send_fail`, send RST, → WAIT_RETRY |
| received segment with payload and seq = `rcv_nxt` | `rcv_nxt += tcp_len`, send a pure **ACK** soon (within a few µs; don't wait) |
| received segment with payload and seq ≠ `rcv_nxt` | duplicate or out-of-order: re-send an ACK for `rcv_nxt`, ignore the data |
| received **RST** (seq inside our window) | → WAIT_RETRY, `link_ok = 0`; if a line was in flight, pulse `send_fail` |
| received **FIN** | `rcv_nxt += 1`, ACK it, then send RST, → WAIT_RETRY |
| WAIT_RETRY timer done | `LOCAL_PORT += 1`, → CLOSED (which reconnects) |

- **Payload buffer:** ≤ 64 bytes (the 8742's max line length), filled from the `line_*` stream (`line_ready` high only in ESTABLISHED with the buffer free). `eth_tx` reads it through a small read port (`pl_addr` → `pl_data`). The same buffer is your retransmission copy.
- **Sequence arithmetic is mod 2³²** (32-bit wrap is fine with unsigned adds). Compare ACKs with `==` against the exact expected value in v1. No window logic needed.
- **TX request port to eth_tx:** `tcp_tx_req` (held until `tcp_tx_ack`), `tcp_tx_flags`, `tcp_tx_seq`, `tcp_tx_ack_num`, `tcp_tx_len` (0 for SYN/ACK/RST), `cur_local_port`.
- Expose `state` (2–3 bits) for LEDs / the debug printer.
- **Unrequested incoming data is normal with the 8742**, as Apurva's driver shows: a welcome banner right after connecting, and echo bytes after slave (`1>…`) commands. ACK every byte (rows "received segment with payload" above) and pass it to `rx_pl_*` for the debug printer, nothing else. Never treat it as an error.

### 6.11 `eth_tx.v` (200 MHz): build frames
```verilog
module eth_tx #(
    parameter [47:0] LOCAL_MAC  = 48'h02_00_00_00_00_01,
    parameter [31:0] LOCAL_IP   = 32'hC0A8_89D2,
    parameter [31:0] PEER_IP    = 32'hC0A8_8932,
    parameter [15:0] PEER_PORT  = 16'd23,
    parameter [15:0] TCP_WINDOW = 16'd1024
)(
    input  wire        clk,
    input  wire        rst,
    input  wire [47:0] peer_mac,         // from arp_unit
    // ARP request port (from arp_unit)
    input  wire        arp_tx_req,
    input  wire        arp_tx_is_reply,
    input  wire [47:0] arp_tx_tha,
    input  wire [31:0] arp_tx_tpa,
    output reg         arp_tx_ack,       // 1-cycle: request accepted (fields latched)
    // TCP request port (from tcp_client)
    input  wire        tcp_tx_req,
    input  wire [7:0]  tcp_tx_flags,
    input  wire [31:0] tcp_tx_seq,
    input  wire [31:0] tcp_tx_ack_num,
    input  wire [6:0]  tcp_tx_len,
    input  wire [15:0] cur_local_port,
    output reg         tcp_tx_ack,       // 1-cycle: request accepted (fields latched)
    output reg  [5:0]  pl_addr,          // payload read port into tcp_client
    input  wire [7:0]  pl_data,          // valid 1 cycle after pl_addr
    // to TX async_fifo (write side, 200 MHz)
    output reg  [8:0]  fifo_data,        // {last, byte}
    output reg         fifo_wr,
    input  wire        fifo_full
);
```
- ARP request: dst MAC `FF:FF:FF:FF:FF:FF`. ARP reply: dst MAC = `arp_tx_tha`. TCP: dst MAC = `peer_mac`.
- Two request ports (ARP from `arp_unit`, TCP from `tcp_client`). If both are pending, **ARP wins**.
- **Two passes for TCP:**
  1. **Sum pass:** read the payload (`pl_addr` 0…len−1) and one's-complement-sum it together with the pseudo-header and header fields. At ≤ 64 bytes, this takes < 100 cycles = 0.5 µs.
  2. **Stream pass:** write every byte (Ethernet header, IP header with its checksum, TCP header with its checksum, payload, zero padding to 60) into the TX FIFO. **No gaps** except while `full`.
- The IP header checksum depends only on header fields. Compute it before streaming.
- Pulse `*_tx_ack` when you **accept** a request (latch every field at that moment, like every module so far).
- Payload bytes can be read again later for a retransmit. The buffer belongs to `tcp_client` and doesn't change until `send_ok`.

### 6.12 `mdio_init.v` (optional, strongly recommended for laptop testing)
```verilog
module mdio_init #(
    parameter [4:0]   PHY_ADDR = 5'b00111,     // KC705 strap value
    parameter integer MDC_DIV  = 40            // MDC = 200 MHz / (2*MDC_DIV) = 2.5 MHz
)(
    input  wire clk,
    input  wire rst,
    input  wire start,          // 1-cycle: PHY is out of reset and awake (from top)
    output reg  mdc,
    inout  wire mdio,           // drive with: assign mdio = mdio_oe ? mdio_out : 1'bz;
    output reg  done            // level: all register writes finished
);
```
A write-only MDIO master (IEEE 802.3 Clause 22, MDC ≤ 2.5 MHz):
`32 × 1` preamble | `01` start | `01` write | PHY addr `00111` | reg addr 5 bits | `10` turnaround | 16 data bits. Drive MDIO on the MDC falling edge.
- After the PHY comes out of reset: write **reg 9 (1000BASE-T control) = `16'h0000`**, so the PHY stops advertising 1000. Then **reg 0 (control) = soft reset + auto-neg enable + restart auto-neg**. **VERIFY both values in the 88E1111 datasheet before the first bitstream.** Register 9 bits 9:8 are the 1000 FD/HD advertisement, and on this PHY reg 9 changes only take effect after a soft reset. Ask for the datasheet if you don't have it; don't write values you haven't checked.
- Optional read support: reg 17 (PHY-specific status) gives link and speed. That's nice for LEDs.
- This is basically your I2C master again (open-drain-ish bit-banging, a clock divider, a shift register), so it's good practice.

### 6.13 Debug printer (optional): `uart_tx` + `dbg_fmt`
Reuse `uart_tx` on K24. `dbg_fmt` prints one short line (`\r\n`-terminated) per event, so you can read the state machine's story in a serial terminal without an ILA. It's not in the motor path.
```verilog
module dbg_fmt (
    input  wire       clk,
    input  wire       rst,
    input  wire       peer_mac_ok,   // rising edge -> "ARP OK"
    input  wire [2:0] tcp_state,     // any change  -> "S=<n>"
    input  wire       send_ok,       // -> "OK"
    input  wire       send_fail,     // -> "FAIL"
    input  wire       abort_req,     // -> "AB"
    input  wire [7:0] rx_pl_data,    // optional: printable bytes received from the 8742
    input  wire       rx_pl_valid,
    // to uart_tx (same handshake as report_fmt in fso_sfp)
    output reg  [7:0] tx_data,
    output reg        tx_start,
    input  wire       tx_busy
);
```
- Events that arrive while a line is printing may be dropped. It's a debug tool, so that's fine.

### 6.14 `top_poke.v`
```verilog
module top_poke #(
    parameter integer RST_CYCLES      = 200_000,       // 1 ms power-on reset
    parameter integer PHY_RST_CYCLES  = 4_000_000,     // 20 ms PHY reset low (VERIFY in 88E1111 datasheet)
    parameter integer PHY_WAKE_CYCLES = 1_000_000,     // 5 ms after release before MDIO/traffic
    parameter integer DEBOUNCE_CYCLES = 2_000_000,     // 10 ms
    parameter integer ALIVE_CYCLES    = 100_000_000,   // led1 toggles every 0.5 s
    parameter integer JOG_STEPS       = 1,
    parameter integer CLKS_PER_BIT    = 1736           // debug UART, 115200 baud
    // + every parameter of pico_cmd, eth_rx, eth_tx, arp_unit, tcp_client, mdio_init,
    //   passed straight down, so testbenches can shrink timings and change addresses
)(
    input  wire       sysclk_p, sysclk_n,   // AD12 / AD11, 200 MHz LVDS
    input  wire       sw6_w,                // AC6  right -> H +
    input  wire       sw3_e,                // AG5  left  -> H -
    input  wire       sw4_s,                // AB12 up    -> V +
    input  wire       sw2_n,                // AA12 down  -> V -
    input  wire       sw5_c,                // G12  abort
    // Ethernet PHY (MII)
    input  wire       phy_rx_clk,           // U27
    input  wire       phy_rx_dv,            // R28
    input  wire       phy_rx_er,            // V26
    input  wire [3:0] phy_rxd,              // U28 T25 U25 U30
    input  wire       phy_tx_clk,           // M28
    output wire       phy_tx_en,            // M27
    output wire       phy_tx_er,            // N29, tie 0
    output wire [3:0] phy_txd,              // L28 M29 N25 N27
    output wire       phy_reset_n,          // L20
    output wire       phy_mdc,              // R23
    inout  wire       phy_mdio,             // J21
    // debug
    output wire       uart_tx,              // K24
    output wire [4:0] led                   // AB8 AA8 AC9 AB9 AE26
);
```
- IBUFDS → `clk`. Power-on reset (`RST_CYCLES`).
- **PHY reset:** hold `phy_reset_n = 0` for `PHY_RST_CYCLES` after power-on, then 1. After `PHY_WAKE_CYCLES` more, pulse `mdio_init.start`. Start traffic after `mdio_init.done`, or right away if you skip `mdio_init`.
- Reset synchronizers for the `rx_clk` / `tx_clk` domains: assert asynchronously or just synchronize `rst` through 2 flops into each domain. Pick one and comment it.
- Instantiate everything in §0 and connect ports **by name**: every module above uses the same signal names on both ends.
- Buttons through 5 × `sync_debounce`, using each one's `.rise` output.
- LEDs: `led[0] = link_ok`, `led[1] = alive blink`, `led[2] = pico_cmd busy`, `led[3] = peer_mac_ok`, `led[4] = !pos_valid` (lit after an abort).

### 6.15 XDC
- Pins from §2, plus (UG810 Table 1-27; buttons active-high with pull-downs):

  | Port | Pin | IOSTANDARD |
  |---|---|---|
  | `sw4_s` (up) | AB12 | LVCMOS15 |
  | `sw2_n` (down) | AA12 | LVCMOS15 |
  | `sw6_w` (right) | AC6 | LVCMOS15 |
  | `sw3_e` (left) | AG5 | LVCMOS15 |
  | `sw5_c` (abort) | G12 | LVCMOS25 |
  | `led[0..3]` | AB8, AA8, AC9, AB9 | LVCMOS15 |
  | `led[4]` | AE26 | LVCMOS25 |
  | `uart_tx` (debug, optional) | K24 | LVCMOS25 |
- Clocks:
  ```
  create_clock -period 5.000  [get_ports sysclk_p]
  create_clock -period 40.000 [get_ports phy_rx_clk]
  create_clock -period 40.000 [get_ports phy_tx_clk]
  set_clock_groups -asynchronous -group sysclk_p -group phy_rx_clk -group phy_tx_clk
  ```
  (Use the clock names Vivado actually creates. Check `report_clocks`.) The `-asynchronous` line is honest only because **every** crossing goes through `async_fifo` or a 2-FF synchronizer. Never add it to hide a real crossing.
- `IOB TRUE` on `phy_txd`, `phy_tx_en` and the flops that capture `phy_rxd`/`phy_rx_dv`.
- If Vivado errors that `phy_rx_clk`/`phy_tx_clk` aren't on clock-capable pins (place 30-574), report it before working around it. At 25 MHz a `CLOCK_DEDICATED_ROUTE FALSE` is usually acceptable, but decide that with someone who knows Vivado (your lab helper).

---

## 7. Repo layout
```
rtl/     sync_debounce.v btn_to_req.v pico_cmd.v crc32_d8.v async_fifo.v mii_tx.v mii_rx.v
         eth_rx.v arp_unit.v tcp_client.v eth_tx.v mdio_init.v uart_tx.v dbg_fmt.v top_poke.v
sim/     tb_*.v (Icarus) for the small modules, cocotb/ for the protocol modules (see TB guide)
constr/  kc705_poke.xdc
Makefile
```

## 8. Build ladder (each rung = something you can SEE before moving on)
| Rung | Write / reuse | Proof on hardware |
|---|---|---|
| **E0** | nothing (laptop only) | With Apurva, using her laptop setup: Wireshark capture of a session (banner, a master `PR`, a slave `1>1PR`, their ACKs and echoes). `IPMODE?` and `SA?` answered. FPGA IP chosen (§3) |
| **E1** | `crc32_d8`, `async_fifo`, `mii_tx`, a tiny ROM holding the **golden ARP frame** (TB guide §B.0), `mdio_init` | KC705 → laptop (Wireshark): one ARP request per second, **no FCS error**. Link LED at 100. |
| **E2** | `mii_rx`, `eth_rx`, `arp_unit` (+ `eth_tx` for ARP frames only) | `ping 192.168.137.210` (your `LOCAL_IP`) from the laptop. The ping itself fails (no ICMP), but `arp -a` shows `02:00:00:00:00:01`. And the FPGA learns the laptop's MAC (LED). |
| **E3** | `tcp_client` + full `eth_tx`, debug printer | Laptop `nc -l 5000` (FPGA `PEER_IP` = laptop, `PEER_PORT` = 5000). Wireshark shows SYN / SYN-ACK / ACK, and the connection stays up. |
| **E4** | `pico_cmd`, `btn_to_req`, `sync_debounce` | Button presses print `1PR+1\r\n`, `1>1PR-1\r\n` etc. in `nc`. SW5 prints `AB`. Kill `nc` → the FPGA notices (RST) and reconnects when you restart it. Unplug the cable mid-line → retransmissions visible. |
| **E5** | `PEER_IP`/`PEER_PORT` = the master 8742, slave address from E0 | **With Apurva:** one press → one step on Motor A or A′; `1TP?` / `1>1TP?` from her laptop confirm ±1 (the 8742 allows several sockets, so her laptop can watch alongside). Then set the `*_INV` signs so right/up match what you see. |

## 9. Safety (unchanged + network rules)
- No motor moves without Apurva's OK. E0–E4 never touch the 8742's motors.
- The FPGA sends only `PR` commands with steps 1–9, `AB` (abort), and optionally `*IDN?` / `TP?` queries. Never `MV`, `XX`, `SM`, `IPMODE`/`IPADDR`, `SA`, or any other setting command.
- Soft limit ±`POS_LIMIT` (5000 steps, same as Apurva's code) is enforced in `pico_cmd`, and SW5 aborts all motors.
- Don't change the 8742's network settings without Apurva. Note the old values before any change.
- Keep the KC705 off the lab/institute network: use a **direct cable or a private switch** only. A bug in an RTL network stack can flood a network.
- Up to 130 V on the motor connectors. Never connect anything except New Focus motors to them.

## 10. Reference: Apurva's PC alignment code (what to reuse later)
`beam_align_hillclimb_8.py` is the algorithm the FPGA alignment FSM will replace. Things worth carrying over:
- **Sensor in her setup:** a photodiode read by a **TIVA C LaunchPad 12-bit ADC**, streamed over USB-UART. Ours is the SFP's DDM over I2C. **Ask Apurva** whether the SFP sits in the same optical path, and how the two readings compare.
- **Why her loop is slow:** each measurement waits **0.5 s settle + 0.5–3 s averaging**, so 1–3.5 s per sample. It's dominated by measurement time, not by computation or the network. Our DDM gives a fresh value every ~13 ms, but how much averaging it needs depends on **its noise**, so measure that (log a few hundred DDM readings at a fixed position).
- **Algorithm:** coordinate ascent: climb H, then V. Probe ±step. Keep "riding" a direction that improves. Grow the step (×1.5, up to 320) when stuck below the expected power, shrink it (×0.7, down to 5) near the peak. Also: noise guard (`IMPROVE_TOL`), global best tracking, return-to-best, random restarts, ±5000-step soft limit. It maps naturally to an FSM.
- **Scale:** her steps run 5–320, so beam features are probably **hundreds of steps** wide. That's a good first guess for the coarse-search spacing.