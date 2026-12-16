#!/usr/bin/env python3
"""Pretend to be the Newport 8742 so pico_poke can be tested with NO motors.

Run on the PC that is cabled straight to the KC705:
    python tools/fake_8742.py

PC IP must be 192.168.137.50 (= PEER_IP in top_poke.v); the FPGA is .210.
It listens on TCP port 23, sends a welcome banner like the real 8742,
prints every line the FPGA sends, decodes it, and keeps a step count per
motor (like the 8742's TP?). Ctrl+C to quit.
"""
import re
import socket
import time

PORT = 23
BANNER = b"Welcome to the FAKE 8742 (no motors)\r\n"
CMD = re.compile(r"^(?:(\d+)>)?(\d)PR([+-]\d+)$")

pos = {}                                    # (controller, motor) -> steps


def describe(line):
    if line == "AB":
        return "ABORT all motors"
    m = CMD.match(line)
    if not m:
        return "?? not a command pico_poke should send"
    ctrl = "master" if m.group(1) is None else f"slave {m.group(1)}"
    motor, steps = int(m.group(2)), int(m.group(3))
    key = (ctrl, motor)
    pos[key] = pos.get(key, 0) + steps
    return f"{ctrl} motor {motor}: {steps:+d} step(s)  -> count {pos[key]:+d}"


def serve(conn, addr):
    print(f"\n[{time.strftime('%H:%M:%S')}] FPGA connected from {addr[0]}:{addr[1]}")
    conn.sendall(BANNER)
    buf = b""
    while True:
        data = conn.recv(1024)
        if not data:
            print(f"[{time.strftime('%H:%M:%S')}] connection closed by FPGA")
            return
        buf += data
        while b"\n" in buf:
            raw, buf = buf.split(b"\n", 1)
            line = raw.decode(errors="replace").strip()
            if line:
                shown = repr(raw + b"\n")
                print(f"[{time.strftime('%H:%M:%S')}] {shown:<16}  {describe(line)}")


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("", PORT))
    srv.listen(4)
    print(f"fake 8742 listening on port {PORT} ... (Ctrl+C to quit)")
    while True:
        conn, addr = srv.accept()
        with conn:
            try:
                serve(conn, addr)
            except (ConnectionResetError, ConnectionAbortedError):
                print(f"[{time.strftime('%H:%M:%S')}] connection reset (FPGA reconnects by itself)")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
