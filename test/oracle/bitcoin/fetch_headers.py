#!/usr/bin/env python3
"""Fetch consecutive Bitcoin mainnet block headers over the P2P protocol.

Usage:
    python3 test/oracle/bitcoin/fetch_headers.py <fromHeight> <count> <out.bin> [node[:port]]

Writes `count` raw 80-byte headers, for heights fromHeight .. fromHeight + count - 1, back to back into out.bin.
The starting block hash and the hash of the last header are looked up on mempool.space and checked, and every header
is checked to link to its parent, so a dishonest peer cannot hand back a different chain.

Headers come from `getheaders`, which returns up to 2000 headers per message, so 20k headers take ~11 round trips.
"""

import hashlib
import json
import random
import socket
import struct
import sys
import time
import urllib.request

MAGIC = bytes.fromhex("f9beb4d9")
MAX_MESSAGE = 4_000_000  # Bitcoin Core's MAX_PROTOCOL_MESSAGE_LENGTH
MAX_HEADERS = 2000  # Bitcoin Core's MAX_HEADERS_RESULTS
PEER_DEADLINE = 120  # seconds a single peer may take to serve everything
API = "https://mempool.space/api"
DNS_SEEDS = ["seed.bitcoin.sipa.be", "dnsseed.bluematt.me", "seed.bitcoin.jonasschnelli.ch", "seed.btc.petertodd.net"]


def dsha(b: bytes) -> bytes:
    return hashlib.sha256(hashlib.sha256(b).digest()).digest()


def api(path: str) -> str:
    req = urllib.request.Request(API + path, headers={"User-Agent": "headers-fetcher"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read(1024).decode()


def varint(n: int) -> bytes:
    if n < 0xFD:
        return bytes([n])
    if n <= 0xFFFF:
        return b"\xfd" + struct.pack("<H", n)
    if n <= 0xFFFFFFFF:
        return b"\xfe" + struct.pack("<I", n)
    return b"\xff" + struct.pack("<Q", n)


def read_varint(b: bytes, o: int):
    p = b[o]
    if p < 0xFD:
        return p, o + 1
    if p == 0xFD:
        return struct.unpack_from("<H", b, o + 1)[0], o + 3
    if p == 0xFE:
        return struct.unpack_from("<I", b, o + 1)[0], o + 5
    return struct.unpack_from("<Q", b, o + 1)[0], o + 9


def msg(cmd: str, payload: bytes) -> bytes:
    return MAGIC + cmd.encode().ljust(12, b"\0") + struct.pack("<I", len(payload)) + dsha(payload)[:4] + payload


class Peer:
    def __init__(self, host: str, port: int):
        self.s = socket.create_connection((host, port), timeout=20)
        self.buf = b""
        self.deadline = time.monotonic() + PEER_DEADLINE

    def send(self, cmd: str, payload: bytes = b""):
        self.s.sendall(msg(cmd, payload))

    def _read(self, n: int) -> bytes:
        while len(self.buf) < n:
            if time.monotonic() > self.deadline:
                raise ConnectionError("peer too slow")
            chunk = self.s.recv(1 << 16)
            if not chunk:
                raise ConnectionError("peer closed connection")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def recv(self):
        hdr = self._read(24)
        if hdr[:4] != MAGIC:
            raise ConnectionError("bad magic")
        cmd = hdr[4:16].rstrip(b"\0").decode()
        (length,) = struct.unpack("<I", hdr[16:20])
        if length > MAX_MESSAGE:
            raise ConnectionError("message too large")
        payload = self._read(length)
        if dsha(payload)[:4] != hdr[20:24]:
            raise ConnectionError("bad checksum")
        return cmd, payload

    def handshake(self):
        addr = struct.pack("<Q", 0) + b"\0" * 10 + b"\xff\xff" + b"\0" * 4 + struct.pack(">H", 8333)
        version = (
            struct.pack("<iQq", 70016, 0, int(time.time()))
            + addr
            + addr
            + struct.pack("<Q", random.getrandbits(64))
            + varint(0)  # empty user agent
            + struct.pack("<i", 0)  # start height
            + b"\0"  # no tx relay
        )
        self.send("version", version)
        got_version = got_verack = False
        while not (got_version and got_verack):
            cmd, payload = self.recv()
            if cmd == "version":
                got_version = True
                self.send("verack")
            elif cmd == "verack":
                got_verack = True

    def getheaders(self, locator_le: bytes) -> list:
        self.send("getheaders", struct.pack("<I", 70016) + varint(1) + locator_le + b"\0" * 32)
        while True:
            cmd, payload = self.recv()
            if cmd == "ping":
                self.send("pong", payload)
            elif cmd == "headers":
                n, o = read_varint(payload, 0)
                if n > MAX_HEADERS or len(payload) != o + 81 * n:
                    raise ValueError("malformed headers message")
                out = []
                for _ in range(n):
                    if payload[o + 80] != 0:
                        raise ValueError("headers message with transactions")
                    out.append(payload[o : o + 80])
                    o += 81  # header + tx count (always 0)
                return out


def candidates(arg):
    if arg:
        host, _, port = arg.partition(":")
        yield host, int(port or 8333)
        return
    addrs = []
    for seed in DNS_SEEDS:
        try:
            addrs += [i[4][0] for i in socket.getaddrinfo(seed, 8333, socket.AF_INET, socket.SOCK_STREAM)]
        except OSError:
            pass
    random.shuffle(addrs)
    for a in dict.fromkeys(addrs):
        yield a, 8333


def main():
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    start, count, out = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
    node = sys.argv[4] if len(sys.argv) > 4 else None

    parent_hash = api(f"/block-height/{start - 1}").strip()
    last_hash = api(f"/block-height/{start + count - 1}").strip()

    for host, port in candidates(node):
        try:
            print(f"connecting to {host}:{port}", file=sys.stderr)
            peer = Peer(host, port)
            peer.handshake()
            headers = []
            prev = bytes.fromhex(parent_hash)[::-1]
            while len(headers) < count:
                batch = peer.getheaders(prev)
                if not batch:
                    raise ConnectionError("peer returned no headers")
                for h in batch:
                    if h[4:36] != prev:
                        raise ValueError("header does not link to its parent")
                    prev = dsha(h)
                    headers.append(h)
                    if len(headers) == count:
                        break
                print(f"  {len(headers)}/{count}", file=sys.stderr)
            if prev[::-1].hex() != last_hash:
                raise ValueError(f"last header hash {prev[::-1].hex()} != {last_hash}")
            with open(out, "wb") as f:
                f.write(b"".join(headers))
            print(f"wrote {count} headers ({start}..{start + count - 1}) to {out}", file=sys.stderr)
            return
        except (OSError, ValueError, IndexError, struct.error) as e:
            print(f"  failed: {e}", file=sys.stderr)
    sys.exit("no peer served the headers")


if __name__ == "__main__":
    main()
