# pico_poke — KC705 pushbuttons → Newport 8742 → Picomotors (over Ethernet)

Stage 2 of the FSO alignment project. Press a KC705 button, and the FPGA sends one
ASCII command over TCP (port 23) to the 8742. The 8742 then moves one Picomotor by
1 step (< 30 nm).

```
SW6/SW3/SW4/SW2/SW5 ─► sync_debounce ─► btn_to_req ─► pico_cmd ─► tcp_client ─► eth_tx ─► FIFO ─► mii_tx ─► 88E1111 PHY ─► cable ─► 8742
                                                         ▲             ▲
                                     soft limits, abort  │             │  eth_rx ◄─ FIFO ◄─ mii_rx ◄─ PHY
                                                                       └─ arp_unit
```

## Buttons → commands (defaults in `top_poke.v`)

| Button | Meaning | Line sent (default mapping) |
|---|---|---|
| SW6 (W) | H + | `1PR+1\r\n` — master, motor 1 |
| SW3 (E) | H − | `1PR-1\r\n` |
| SW4 (S) | V + | `1>1PR+1\r\n` — slave addr 1, motor 1 |
| SW2 (N) | V − | `1>1PR-1\r\n` |
| SW5 (C) | ABORT | `AB\r\n` — stops all motors on all controllers |

Each press sends one command and nothing repeats while the button is held. A press
made while a command is still in flight is ignored; this is deliberate.

LEDs: `GPIO_LED_0` link up (TCP connected) · `1` alive blink · `2` busy · `3` 8742 MAC
known (ARP OK) · `4` **positions not trusted** (after an abort; reprogram the FPGA to clear it).

UART (USB-UART, 115200 8N1) prints `ARP OK`, `S=n` (TCP state), `OK` per ACKed line,
`FAIL`, and `AB`.

## Speeds and timings

| Thing | Value | Where |
|---|---|---|
| System clock | 200 MHz (5 ns), from the board's LVDS SYSCLK | `top_poke` |
| Ethernet | 100 Mb/s MII: 4-bit nibbles at 25 MHz (TX_CLK and RX_CLK both come from the PHY) | `mii_tx/mii_rx` |
| Smallest frame on the wire | 64 B + 8 B preamble ≈ 5.8 µs; inter-frame gap ≥ 0.96 µs | |
| PHY reset | 1 ms power-on → PHY held in reset 20 ms → 5 ms wake → MDIO setup | `RST/PHY_RST/PHY_WAKE_CYCLES` |
| MDIO | MDC 2.5 MHz; writes reg9 = 0x0000 (don't advertise 1000M) and reg0 = 0x9200 (re-autoneg) | `mdio_init` — **check these values against the 88E1111 datasheet** |
| Debounce | **10 ms** (2,000,000 cycles). The input must be stable for 10 ms before a press counts. | `DEBOUNCE_CYCLES` |
| Steps per press | 1 (`JOG_STEPS`) — hardware allows only 1..9 | `btn_to_req`, `pico_cmd` |
| Gap between the two lines of a pair (tilt mode only) | 10 ms | `LINE_GAP_CYCLES` |
| ARP retry (while the 8742 has not answered) | every 1 s | `ARP_RETRY_CYCLES` |
| SYN retry (connect) | every 1 s, 5 tries, then back off | `CONNECT_RETRY_CYCLES` |
| Retransmit timeout | 200 ms, 5 retries, then `FAIL` + RST + reconnect | `RTO_CYCLES`, `MAX_RETRIES` |
| Back-off before reconnect | 1 s, then a new local port (50000, 50001, …) | `BACKOFF_CYCLES` |
| Debug UART | 115200 baud (1736 clk/bit) | `CLKS_PER_BIT` |
| 8742 motor speed | up to 2000 steps/s (its own setting; the FPGA never changes it) | 8742 |
| SFP DDM refresh (measured) | ~70–80 Hz (~13 ms) — the future alignment loop's ceiling | |

**Latency from button press to motor motion** ≈ 10 ms debounce + < 0.1 ms
network + 8742 processing. The debounce dominates. In the alignment loop (next
stage) there is no debounce, so FPGA → 8742 takes tens of µs. The real limits are
the 8742's own response time and the ~13 ms DDM refresh.

## Safety nets (please read before touching the motors)

1. **Soft limit ±5000 steps per motor** (`POS_LIMIT`). `pico_cmd` keeps a signed
   count for each motor and refuses any move that would take it past ±5000. The
   count only changes when the 8742 **TCP-ACKs** the line. A line that fails is not
   counted.
2. **1..9 steps only.** Every other value is refused. The FPGA can never send a big move.
3. **Whitelist of commands.** The FPGA can only send `xPR±n` (relative move, n ≤ 9)
   and `AB`. It **never** sends `MV` (continuous move), `PA`, `SM`/`SA`/`XX`,
   `IPMODE`/`IPADDR`, or any other setting command. These strings do not exist in the RTL.
4. **SW5 = abort.** It is checked before everything else and is never dropped. If a
   line is in flight, that line finishes and then `AB` goes out right after. Abort
   also sets LED4 and locks out all further moves until the FPGA is reprogrammed,
   because after an abort the counted positions are no longer trustworthy.
5. **No link, no move.** Presses made while TCP is down are refused, not queued, so
   plugging the cable in later never replays old presses. This is tested.
6. **Stop-and-wait.** Only one command is ever in flight, and a new one is accepted
   only after the previous one is ACKed. No bursts.
7. **Dead link handling.** If the 8742 stops ACKing, the FPGA retries 5×, reports
   `FAIL`, resets the connection and reconnects. A failed line is not counted as moved.

**What the safety nets can NOT do. Know these before going to the bench:**
- The soft limit is **relative to wherever the motors were when the FPGA was
  programmed**. Reprogramming resets the counts to 0. So 3 sessions of +5000 each
  could add up to +15000 in total. Before reprogramming, think about where the mount
  actually is. Newport picomotors are open loop: there is no encoder, no home
  switch, and no hard-limit signal for the FPGA to read.
- 5000 steps × < 30 nm ≈ < 0.15 mm of screw travel. This is small compared with the
  8081-M range, but **ask Apurva what a safe window is for your setup** and set
  `POS_LIMIT` to match. Smaller is better to start with (e.g. 500).
- Direction signs (`*_INV`) must be checked on the bench with **one** press and a
  look at the beam or the 8742's `TP?`. Fix the sign if needed.

Lab rules still apply: no moves without Apurva's OK. Don't change the 8742's network
settings (note the old values first if you ever must). Use a direct cable or a
private switch only, never the lab/institute network. Never plug a non-New-Focus
device into the motor ports (up to 130 V).

## Files

```
rtl/            15 synthesizable Verilog files (top = top_poke.v)
constr/         kc705_poke.xdc  (all pins, clocks, I/O timing, async clock groups)
sim/test_all.py pytest runner: builds and runs every cocotb testbench with Icarus
sim/tests/      cocotb tests + common.py (golden frames, MII driver/monitor, Fake8742)
sim/wrappers/   small Verilog wrappers that join modules for the integration tests
sim/stubs/      IBUFDS.v (simulation-only stand-in for the Xilinx primitive)
scripts/build.tcl  Vivado non-project build → bitstream
```

## Running the tests

```bash
python3 -m pip install -r requirements.txt     # cocotb 2.1, pytest, scapy
# also needs Icarus Verilog 12 (brew install icarus-verilog)
cd sim
python3 -m pytest -q test_all.py               # all 15 groups, ~35 s
python3 -m pytest -q test_all.py -k pico       # just one group
WAVES=1 python3 -m pytest -q test_all.py -k net   # + waveforms in sim/sim_build/<name>/ (open with Surfer/GTKWave)
make lint                                      # Verilator -Wall on the full design
```

| Test group | What it proves |
|---|---|
| sync_debounce | 2-FF sync, bounce rejection, one 1-cycle `rise` per press |
| btn_to_req | button → axis/direction mapping, priority, abort never dropped, ignored while busy |
| crc32 | CRC-32 check value CBF43926, residue DEBB20E3 |
| async_fifo | ordering, full/empty, random rates across two clocks |
| uart_tx / mdio_init | bit timing; MDIO frame bits |
| mii | golden ARP/SYN bytes on the wire; bad FCS / RX_ER / runt flagged; short preamble OK; loopback |
| eth_tx | ARP, SYN and data frames byte-exact vs scapy-built golden frames; 60 random TCP frames with checked checksums |
| pico_cmd (2 configs) | exact command text, sign inversion, 2-digit addresses, pairs + 10 ms gap, **soft limit**, step range, failed send not counted, abort + lockout |
| net | full TCP stack vs fake 8742: ARP, connect, banner ACK, slave echo, retransmit, give-up + reconnect on a new port, peer RST, peer FIN, no peer → no SYN |
| top (4 runs) | whole chip: bouncy button → exact line at the fake 8742; soft limit; abort LED and lockout; presses while the link is down are not replayed |

Mutation checks were also run: the soft limit removed, abort not locking out, steps > 9
allowed, retransmit removed, debounce removed, FCS check removed, and moves allowed with
the link down. **Each one made at least one test fail**, so the tests really guard these
features.

## Flow after the RTL (bring-up, in order — stop at the first failure)

**E0 Simulate** — `pytest` all green.

**E1 Build** — `vivado -mode batch -source scripts/build.tcl` (part xc7k325tffg900-2).
Check the timing report: WNS ≥ 0 on all clocks. If placement complains about MII clocks
on non-clock pins, uncomment the `CLOCK_DEDICATED_ROUTE FALSE` lines in the XDC.

**E2 Board alone, no 8742** — program over JTAG. LED1 blinks (alive). The UART stays
quiet because ARP is not answered yet, and no LEDs 0/3. Buttons do nothing (no link).

**E3 Laptop instead of the 8742** — direct cable. Laptop IP 192.168.137.50/24, set
its NIC to **100 Mb/s full duplex** (or leave it on auto; mdio_init stops the PHY
from offering 1000). Run `nc -l 23` (Mac: `nc -l 23` needs sudo; or use port 23
with a small Python server). Expect: `ARP OK`, `S=1`, `S=2` on the UART, LED0+LED3
on. Press buttons and watch `1PR+1` etc. appear in nc. Wireshark on the laptop
should show clean frames with no checksum errors. Press SW5 → `AB`, then LED4
lights and further presses are ignored. **This step moves no motor, so do as many
runs here as you want.**

**E4 8742, motors disconnected** — only with Apurva's OK. Note the 8742's current
IP settings first. Connect the FPGA directly. You should see the banner exchange
and `OK` per press. Check the 8742's own position counter (`1TP?` from the PC, *after*
the FPGA is unplugged, or ask Apurva) moves by ±1 per press.

**E5 One motor, one step** — with Apurva present. Single presses. Confirm the
direction on the beam/camera and set `*_INV`. Set `POS_LIMIT` to the window
Apurva agrees on.

Changing a parameter means rebuilding the bitstream (they are Verilog parameters).
Network addresses: `LOCAL_IP` 192.168.137.210, `PEER_IP` 192.168.137.50, MAC 02:00:00:00:00:01.

## Known simplifications

- TCP: one connection, stop-and-wait, no window scaling, no out-of-order buffering.
  This is fine for one short line at a time to one peer, and not a general TCP stack.
- The FPGA ACKs but ignores everything the 8742 sends (banner, echoes). It does not
  read error replies (`TB?`); that is a good next-stage addition.
- MII 100 Mb/s only. If the partner forces 1000, mdio_init's advertisement setting is
  what prevents it. Verify reg values on the bench (LED0 never lighting = suspect this).
