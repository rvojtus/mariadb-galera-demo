"""Counts bytes per TCP port in a pcap and how often a marker is readable.

usage: analyze.py FILE.pcap MARKER
"""
import struct, sys

path, marker = sys.argv[1], sys.argv[2].encode()
ports = {4567: "replication", 4444: "SST", 4568: "IST"}
stats = {p: [0, {}] for p in ports}  # port -> [bytes, {flow direction: stream}]
with open(path, "rb") as f:
    f.read(24)
    while header := f.read(16):
        frame = f.read(struct.unpack("<IIII", header)[2])
        if frame[12:14] != b"\x08\x00" or frame[23] != 6:  # IPv4 + TCP only
            continue
        ip = 14
        tcp = ip + (frame[ip] & 0x0F) * 4
        sport, dport = struct.unpack("!HH", frame[tcp:tcp + 4])
        total = struct.unpack("!H", frame[ip + 2:ip + 4])[0]
        payload = frame[tcp + (frame[tcp + 12] >> 4) * 4: ip + total if total else len(frame)]
        for p in ports:
            if p in (sport, dport):
                stats[p][0] += len(payload)
                flow = (frame[ip + 12:ip + 20], sport, dport)
                stats[p][1].setdefault(flow, bytearray()).extend(payload)
for p, name in ports.items():
    size, flows = stats[p]
    found = sum(stream.count(marker) for stream in flows.values())
    print(f"  port {p} {name:<11} {size:>10} bytes, marker readable {found} times")
