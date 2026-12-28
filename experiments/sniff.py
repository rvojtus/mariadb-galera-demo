"""Minimal packet capture (no tcpdump needed): writes a pcap file for Wireshark.

Runs inside the network namespace of a database node.
usage: sniff.py OUTPUT.pcap SECONDS
"""
import socket, struct, sys, time

out, seconds = sys.argv[1], float(sys.argv[2])
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3))
s.bind(("eth0", 0))
s.setsockopt(socket.SOL_SOCKET, 33, 64 * 1024 * 1024)  # SO_RCVBUFFORCE
s.settimeout(0.5)
end = time.time() + seconds
with open(out, "wb") as f:
    f.write(struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 262144, 1))
    print("ready", flush=True)
    while time.time() < end:
        try:
            data = s.recv(262144)
        except socket.timeout:
            continue
        now = time.time()
        f.write(struct.pack("<IIII", int(now), int(now % 1 * 1e6), len(data), len(data)) + data)
        f.flush()
