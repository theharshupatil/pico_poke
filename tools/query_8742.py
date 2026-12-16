#!/usr/bin/env python3

import socket
import sys
import time

HOST, PORT = "192.168.137.50", 23
DEFAULT = ["*IDN?", "IPMODE?", "IPADDR?", "NETMASK?", "GATEWAY?", "HOSTNAME?", "MACADDR?"]


def read_all(s, wait=0.3):
    """Collect whatever the 8742 sends within `wait` seconds."""
    s.settimeout(wait)
    data = b""
    try:
        while True:
            chunk = s.recv(4096)
            if not chunk:
                break
            data += chunk
    except socket.timeout:
        pass
    return data


def main():
    queries = sys.argv[1:] or DEFAULT
    for q in queries:
        if not q.strip().endswith("?"):
            sys.exit(f"refusing '{q}': only queries ending in '?' are allowed")

    with socket.create_connection((HOST, PORT), timeout=3) as s:
        banner = read_all(s, 0.5)                    # 8742 greets on connect
        print(f"connected to {HOST}:{PORT}")
        print(f"banner: {banner!r}\n")
        for q in queries:
            s.sendall(q.strip().encode() + b"\r\n")
            time.sleep(0.05)
            reply = read_all(s, 0.5)
            print(f"{q:<12} -> {reply.decode(errors='replace').strip()!r}")


if __name__ == "__main__":
    main()
