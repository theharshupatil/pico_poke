# pico_poke: how to write the testbenches (v2.1, Ethernet)

You write all of these yourself. Part A covers **how** to build a self-checking testbench. Part B gives the golden reference data and **exactly what** each testbench must prove. Every check is an automatic pass/fail. Waveforms are for debugging, never for deciding pass/fail.

**Two tools, split by layer:**
- **Plain Verilog TBs (Icarus):** the small, bit-level modules: `sync_debounce`, `btn_to_req`, `crc32_d8`, `async_fifo`, `mii_tx`/`mii_rx`, `mdio_init`, `pico_cmd`.
- **cocotb + scapy (Python driving the same Icarus sim):** the protocol modules: `eth_rx`, `eth_tx`, `arp_unit`, `tcp_client`, `top_poke`. Building and checking ARP/IP/TCP packets by hand in Verilog is painful. In Python, `scapy` builds a correct packet in one line and decodes yours, checksums included. cocotb was already in your "later" list, and this is the right moment. `pip install cocotb scapy`.

---

## Part A: anatomy of a good self-checking TB
(Same as before. `tb_pulse_burst.v` is the worked example.)

1. `` `timescale 1ns/1ps`` + `` `default_nettype none``, a module with no ports.
2. **Fast parameters** as `localparam`s. Expected timings are computed from them, never hard-coded.
3. **Clocks.** System: `always #2.5 clk = ~clk;` (200 MHz). MII: `always #20 rx_clk = ~rx_clk;` (25 MHz). Give `tx_clk` a **different** phase or slightly different period (e.g. `#20.1`). Real PHY clocks aren't aligned with your system clock, and a FIFO test with perfectly related clocks proves nothing.
4. DUT with **named** ports.
5. **Monitors:** `always @(posedge …)` blocks that only watch, count and flag.
6. **Stimulus tasks** that read like sentences (`send_frame(...)`, `press(...)`).
7. **One `check` task**, with an error counter.
8. **Watchdog** `initial` → `FAIL: timeout`.
9. **Report:** `*** PASS <tb> ***` / `*** FAIL <tb>: n errors ***`, then `$finish`. `$dumpfile/$dumpvars` at the start.

**Races:** drive inputs on `negedge` (or `#1` after `posedge`), and sample in monitors on `posedge`.
**Randomness:** `$random(seed)` with the seed printed.
**Mutation testing:** after a module passes, plant each bug from its list. The TB must FAIL on every one. Log them at the bottom of the TB.

### MII bus-functional models (write once, reuse everywhere)
- **`mii_send_frame` task (TB → `mii_rx`):** given a byte array and its length, drive `rx_dv = 1`, 7 × `55`, `D5`, the bytes, all **low nibble first**, one nibble per `rx_clk`, then `rx_dv = 0` for ≥ 24 clocks. Options: `corrupt_fcs` (flip one bit), `assert_rx_er` at nibble k, `truncate_at` k.
- **`mii_capture` monitor (`mii_tx` → TB):** while `tx_en`, collect nibbles, pair them low-first into bytes, and check the preamble/SFD. At `tx_en` falling, hand over the frame (without preamble) as an array + length, and measure the gap until the next `tx_en`.

### See your frames in Wireshark (highly recommended)
Have the capture monitor print each frame as a hexdump into `build/<tb>.txt`, **without the 4 FCS bytes** (check those in the TB):
```
000000 ff ff ff ff ff ff 02 00 00 00 00 01 08 06 00 01
000010 08 00 06 04 ...
```
(`$fwrite(fd, "%06x", offset)` then `" %02x"` per byte, a newline every 16 bytes, and a blank line between frames.) Then:
```
text2pcap build/tb_eth_tx.txt build/tb_eth_tx.pcap     # text2pcap ships with Wireshark
```
and open the `.pcap` in Wireshark. **Wireshark decodes every field and checks the IP/TCP checksums for you.** (Enable checksum validation under Preferences → Protocols → IPv4 / TCP.) It's the best second opinion you can get for free. In cocotb, scapy's `wrpcap()` does the same in one line.

---

## Part B: golden data + what each TB must prove

### B.0 Golden reference vectors (byte-exact; checksums and FCS cross-checked with scapy)
Addresses: FPGA `02:00:00:00:00:01` / 192.168.0.10, peer `02:00:00:00:00:02` / 192.168.0.20. Each frame below is 60 bytes + 4 FCS bytes (last 4, already in transmit order, i.e. LSB first).

**CRC:**
- CRC-32 of ASCII `"123456789"` = `CBF43926`.
- Register after running over a whole good frame **including** its FCS = `DEBB20E3` (un-inverted register) or `2144DF1C` if you invert first.

**ARP request** (FPGA asks "who has 192.168.0.20?"):
```
FF FF FF FF FF FF 02 00 00 00 00 01 08 06 00 01 08 00 06 04 00 01 02 00 00 00
00 01 C0 A8 00 0A 00 00 00 00 00 00 C0 A8 00 14 00 00 00 00 00 00 00 00 00 00
00 00 00 00 00 00 00 00 7A 13 C2 C5
```

**TCP SYN** (FPGA → peer, port 50000 → 23, seq `00001000`, window 1024, IP ID 1). IP checksum `B960`, TCP checksum `570C`:
```
02 00 00 00 00 02 02 00 00 00 00 01 08 00 45 00 00 28 00 01 40 00 40 06 B9 60
C0 A8 00 0A C0 A8 00 14 C3 50 00 17 00 00 10 00 00 00 00 00 50 02 04 00 57 0C
00 00 00 00 00 00 00 00 25 03 D5 82
```

**TCP data `"1PR1\n"`** (PSH+ACK, seq `00001001`, ack `20000001`, IP ID 2). IP checksum `B95A`, TCP checksum `A96D`:
```
02 00 00 00 00 02 02 00 00 00 00 01 08 00 45 00 00 2D 00 02 40 00 40 06 B9 5A
C0 A8 00 0A C0 A8 00 14 C3 50 00 17 00 00 10 01 20 00 00 01 50 18 04 00 A9 6D
00 00 31 50 52 31 0A 00 AE 6A 5A 0E
```
Note in the data frame: IP total length is `002D` = 45 (20 IP + 20 TCP + 5 payload), but the frame is padded to 60. The single `00` after `0A` is **padding, not payload**. `eth_rx` must not count it (test X6).

**TCP data `"1PR+1\r\n"`**, the confirmed 8742 format (same fields as above). 61 bytes, so **no padding**. IP checksum `B958`, TCP checksum `7864`:
```
02 00 00 00 00 02 02 00 00 00 00 01 08 00 45 00 00 2F 00 02 40 00 40 06 B9 58
C0 A8 00 0A C0 A8 00 14 C3 50 00 17 00 00 10 01 20 00 00 01 50 18 04 00 78 64
00 00 31 50 52 2B 31 0D 0A CF D2 87 36
```
Keep both data frames: `"1PR1\n"` is your **padding** test case, `"1PR+1\r\n"` the **real command** case. (192.168.0.10/.20 are test addresses; the real network is 192.168.137.x, and the format is the same.)

How to use them:
- `mii_tx` TB: feed the bytes **without** the FCS through the FIFO and expect exactly these 64 bytes on the wire.
- `mii_rx` TB: send all 64 → must arrive with `bad = 0`. Flip any bit → `bad = 1`.
- `eth_tx` TB: request SYN / data with these fields → must produce these bytes (before FCS).
- Rung E1 on hardware: the ARP frame is your first real transmission.

---

### B.1 `tb_sync_debounce.v` (Icarus, `DEBOUNCE_CYCLES = 20`): unchanged
D1 reset, D2 clean press timing `[N, N+4]`, D3 no repeat while held, D4 no rise on release, D5 bouncy press (timed from the last bounce), D6 bouncy release, D7 glitch N−2 → nothing, D8 N+5 → one rise, D9 async edges (`#3.3`), D10 rise never 2 cycles wide, D11 reset mid-count.
**Mutations:** 1 flop instead of 2, counter not cleared on bounce, compare with `N/2`, rise on both edges, rise as a level, counter not reset.

### B.2 `tb_btn_to_req.v` (Icarus, `JOG_STEPS = 3`)
| # | Test | Pass condition |
|---|---|---|
| R1 | Each move button alone (`busy = 0`) | exactly one 1-cycle `req_valid`: SW6 → H+, SW3 → H−, SW4 → V+, SW2 → V−; `req_steps == 3` |
| R2 | Each move button while `busy = 1` | nothing, then or later (no hidden queue) |
| R3 | Move-button combinations in one cycle | priority up > down > right > left |
| R4 | SW5 alone, with `busy = 0` **and** with `busy = 1` | exactly one `abort_req` pulse each time |
| R5 | SW5 + a move button in the same cycle | `abort_req` only, no `req_valid` |
| R6 | Idle for 1000 cycles | nothing |
**Mutations:** swap H and V; swap a direction; ignore `busy`; drop abort while busy; issue the move alongside the abort.

### B.3 `tb_crc32_d8.v` (Icarus)
| # | Test | Pass condition |
|---|---|---|
| C1 | `"123456789"` from `FFFFFFFF` | `~crc == CBF43926` |
| C2 | Golden ARP frame (60 bytes) | `~crc` bytes, LSB first = `7A 13 C2 C5` |
| C3 | Golden frame + its FCS (64 bytes) | residue `DEBB20E3` (or the inverted variant you chose) |
| C4 | Same with one random bit flipped | residue ≠ magic |
**Mutations:** MSB-first bit order; wrong polynomial (`04C11DB7` un-reflected); init 0 instead of all-ones.

### B.4 `tb_async_fifo.v` (Icarus, two unrelated clocks, e.g. 5 ns and 39.7 ns, both orders)
| # | Test | Pass condition |
|---|---|---|
| F1 | Reset | `empty = 1`, `full = 0` |
| F2 | Write 1000 random words (fast → slow), read them all | same order, no loss, no duplicates (scoreboard queue in TB) |
| F3 | Reverse speeds (slow writer → fast reader) | same |
| F4 | Fill completely | `full` goes high exactly at depth; a write while `full` is ignored |
| F5 | Drain completely | `empty` goes high after the last word; a read while `empty` doesn't change data or pointers |
| F6 | Random `wr_en`/`rd_en` duty cycles for 10,000 cycles | scoreboard still matches |
**Mutations:** binary pointers crossing instead of Gray; one synchronizer flop; `full` compare missing the extra MSB (FIFO reports full at half depth, or never). Also mutate the TB itself: make both clocks identical. Does any test still catch the binary-pointer bug? (Usually not, which shows why clock choice matters.)

### B.5 `tb_mii.v` (Icarus): `mii_tx` + `mii_rx` together, plus the BFMs
| # | Test | Pass condition |
|---|---|---|
| M1 | Push the golden ARP (60 bytes) into the TX FIFO | capture = 7×`55`, `D5`, exactly the 64 golden bytes, low nibble first; ≥ 24 idle cycles after |
| M2 | Push SYN and DATA back-to-back | two frames, each byte-exact, gap ≥ 24 between them |
| M3 | Loopback: wire `txd/tx_en` → `rxd/rx_dv` | RX FIFO receives the same 64 bytes with `last` on byte 64 and `bad = 0` |
| M4 | `mii_send_frame` with one FCS bit flipped | `bad = 1` on the last byte |
| M5 | `rx_er` pulse mid-frame | `bad = 1` |
| M6 | Frame cut after 30 bytes | `bad = 1` (too short / CRC) |
| M7 | Preamble with only 5 × `55` (some PHYs eat nibbles) | still received correctly. Sync on the SFD, not on the preamble count |
| M8 | Underrun: TB starves the TX FIFO mid-frame | `underrun` flag set (and the TB reports it, not a silent pass) |
**Mutations:** high nibble first; FCS MSB-byte first; IFG of 12 cycles instead of 24; `bad` on the wrong byte; skipping SFD detection.

### B.6 `tb_mdio_init.v` (Icarus)
Capture MDC/MDIO in the TB and decode every frame: 32 ones, `01`, `01`, PHY address `00111`, register, `10`, 16 data bits. Check the exact sequence of (register, value) writes matches what you decided from the datasheet, MDC frequency ≤ 2.5 MHz, MDIO stable around the MDC rising edge, and nothing happens before the PHY-reset wait is over.

### B.7 `tb_pico_cmd.v` (Icarus)
Use a **fake `tcp_client`** in the TB: random `line_ready` back-pressure (ready ~50 % of cycles), collect the bytes, and pulse `send_ok` N cycles after `line_last` (or `send_fail` when a test asks for it). Use **two parameter sets**, with every field different so a swapped field can't hide:

| Param | Config 1 (single motor per axis, like the lab) | Config 2 (pair / tilt mode) |
|---|---|---|
| H_A addr, ch, inv | 0, 2, 0 | 0, 1, 0 |
| H_B en, addr, ch, inv | 0 | 1, 3, 4, 1 |
| V_A addr, ch, inv | **12**, 3, 1 | 1, 1, 0 |
| V_B en, addr, ch, inv | 0 | 1, 1, 2, 0 |
| `POS_LIMIT` | 5 | 5000 |
| `TERM_CRLF`, `LINE_GAP_CYCLES` | 1, 50 | 1, 50 |

**Work out every expected line by hand first** and write them into the TB as the golden reference. Two anchors to check your derivation against:
- Config 1, H+ steps 1 → `2PR+1\r\n`. V+ steps 1: sign = `1 ^ INV(1)` = 0 → `12>3PR-1\r\n`.
- Config 2, H+ → `1PR+1\r\n` then B: sign = `~1 ^ 1` = 1 → `3>4PR+1\r\n`.

| # | Test | Pass condition |
|---|---|---|
| P1 | Config 1: H+, H−, V+, V− (steps 1) | exactly **one** line each, byte-exact, `\r\n` endings, explicit `+`/`-` |
| P2 | Config 1: V moves | two-digit address prefix `12>` correct |
| P3 | Config 2: all 4 directions | two lines each, A then B, opposite-sign rule, gap ≥ `LINE_GAP_CYCLES` between them |
| P4 | Steps 7; input latching (`'bx` after `req_valid`); rejects: axis 2/3, steps 0 and 10, `!link_ok` | as specified: `req_rej`, no bytes, `busy` stays low |
| P5 | **Soft limit** (Config 1, steps 3): H+ → OK (pos 3); H+ again → would be 6 > 5 → `req_rej`, no bytes; H− twice → OK (3 → 0 → −3) | counters and rejects exactly as described |
| P6 | `send_fail` on a line | counter **not** updated; `err` + `done` once; Config 2: no line B |
| P7 | `line_ready` back-pressure | no byte lost or duplicated; `line_data` stable while `valid && !ready` |
| P8 | **Abort when idle** | `AB\r\n` sent at once; `pos_valid` falls; the next move request → `req_rej` |
| P9 | **Abort mid-line** (Config 2, during line A's bytes) | line A completes intact, then `AB\r\n`, **no** line B; `done` once |
| P10 | Request while busy | ignored |
**Mutations:** drop the `+`; print `1>` instead of `12>`; update the counter on send instead of on `send_ok`; compare the limit with `>=` instead of `>`; cut line A in half on abort; forget to clear `pos_valid`; B with the same sign as A.

---

### Protocol layers: cocotb + scapy
Each cocotb test is a Python `async def` that drives and checks the same Verilog DUT running in Icarus. The pieces you'll write (once, in `sim/cocotb/common.py`):
- **MII driver/monitor coroutines:** Python versions of the BFMs above, used for `top_poke`.
- Or, for `eth_rx` / `eth_tx` alone, drive and read the **FIFO-side** ports directly (bytes + `last`/`bad`). No nibbles needed.
- **`Fake8742` peer:** a small Python class that reacts to frames the way the real 8742 would: answers ARP for 192.168.0.20, answers SYN with SYN-ACK (optionally with an MSS option, as real stacks do), ACKs every data segment, and records the payload lines. Knobs: `drop_next_ack`, `send_rst`, `send_fin`, `greeting_on_connect=b"..."`, `echo_after_slave_cmd=True`, `ack_delay_us`. **By default, behave like the real 8742 as Apurva's driver shows it: send a banner right after the handshake, and some echo bytes after any `N>` command.** Use the exact bytes from your E0 Wireshark capture once you have it.

### B.8 `test_eth_rx.py`
| # | Test | Pass condition |
|---|---|---|
| X1 | ARP request for 192.168.0.10 | one `arp_valid`, `is_request = 1`, correct sha/spa |
| X2 | ARP request for another IP | nothing |
| X3 | ARP reply from the peer | `arp_valid`, `is_request = 0` |
| X4 | TCP SYN-ACK from peer (with MSS option, data offset 6) | `tcp_valid`, flags `0x12`, seq/ack right, `tcp_len = 0` |
| X5 | TCP segment with payload `"ok\r\n"` | `tcp_len = 4`, payload bytes on `rx_pl_*` |
| X6 | Short segment padded to 60 bytes (same shape as the golden DATA frame, sent from the peer) | `tcp_len = 5`, padding not counted |
| X7 | Wrong dst MAC / wrong IP / wrong port / UDP / IPv6 / bad flag on last byte | no event at all |
| X8 | 100 random valid + junk frames back-to-back | events match scapy's own parse, one for one |

### B.9 `test_eth_tx.py`
| # | Test | Pass condition |
|---|---|---|
| T1 | Request SYN with golden fields | bytes == golden SYN (without FCS) |
| T2 | Request DATA `"1PR1\n"` with golden fields | bytes == golden DATA |
| T3 | ARP request and ARP reply | scapy parses them; every field correct |
| T4 | 200 random TCP requests (random flags, seq, ack, payload 0–64 bytes) | `scapy` recomputes the IP and TCP checksums: identical to yours. Frames ≥ 60 bytes |
| T5 | ARP and TCP requested in the same cycle | ARP frame first |
| T6 | Odd payload lengths (1, 3, 63) | checksum still right (the padding-byte rule) |
**Mutations:** checksum without the carry fold; pseudo-header missing; payload not included in the TCP length; little-endian 16-bit fields; padding counted in the IP total length.

### B.10 `test_arp_unit.py`
Requests repeat every `ARP_RETRY_CYCLES` until a reply arrives, then stop and `peer_mac_ok` goes high; every request for our IP gets exactly one reply to the right MAC; requests for other IPs are ignored.

### B.11 `test_tcp_client.py` (connect `tcp_client` + `eth_tx` + `eth_rx` + `arp_unit` at the FIFO ports, `Fake8742` on the other side)
| # | Test | Pass condition |
|---|---|---|
| K1 | Connect | ARP → SYN → SYN-ACK → ACK; `link_ok` high; the ACK's ack number = peer ISS + 1 |
| K2 | Send one line | peer receives exactly `"1PR+1\r\n"`; `send_ok` once (with the default banner already received and ACKed) |
| K3 | 50 lines in a row | peer receives all 50 in order; seq numbers continuous (scapy checks) |
| K4 | Peer drops one ACK | segment retransmitted after `RTO_CYCLES` with the **same seq**; peer sees one line, not two; `send_ok` once |
| K5 | Peer never ACKs | exactly `MAX_RETRIES` retransmits, then `send_fail`, RST, reconnect on a **new local port** |
| K6 | Peer sends RST | `link_ok` falls; reconnect after back-off |
| K7 | Peer sends FIN | ACKed (ack = their seq + 1), then RST, reconnect |
| K8 | Peer sends data (`greeting_on_connect`, or replies to `*IDN?`) | every byte ACKed (`rcv_nxt` correct); no effect on our sending |
| K9 | Peer repeats an old segment | duplicate ACK; `rcv_nxt` unchanged |
| K10 | SYN not answered | SYN resent every `CONNECT_RETRY_CYCLES` |
| K11 | Sequence wrap: start ISS at `FFFF_FFF0`, send 10 lines | everything still works across the 2³² wrap |
**Mutations:** new seq on retransmit; `snd_nxt` advanced before the ACK; `rcv_nxt` not advanced on SYN-ACK (+1 forgotten); same local port on reconnect; ACK number from the padded frame length.

### B.12 `test_top_poke.py` (whole design, MII pins, fast params)
Fake8742 behind the MII BFMs. Default mapping: press each move button (with bounce) → the peer receives exactly the one expected line (`1PR±1\r\n` for H, `1>1PR±1\r\n` for V), ACKed, and the slave echo is ACKed and ignored. SW5 → `AB\r\n`, and `led4` lights. Hold the button → one pair only. Peer RST mid-press → `send_fail` path, then reconnect, then the next press works. Write every frame on the wire to `build/top.pcap` and look at it in Wireshark at least once: it's a great sanity check, and the same view you'll see on the bench.

---

## Part C: when you're stuck
1. Read the FAIL message. If it doesn't say which check failed and what it expected vs got, fix the message first.
2. Protocol bugs: open the `.pcap` in Wireshark. It usually names the problem outright ("bad checksum", "TCP retransmission", "ACKed unseen segment").
3. Bit-level bugs: VCD in Surfer, jump to the FAIL time, put the state register, counters and the relevant bus side by side.
4. Still stuck: paste the module, the test and the exact FAIL output here, and say what you've already ruled out.