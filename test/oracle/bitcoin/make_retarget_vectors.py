#!/usr/bin/env python3
"""Build the every-retarget golden vectors from a full mainnet header file.

Usage:
    python3 test/oracle/bitcoin/fetch_headers.py 1 <tip> /tmp/all.bin   # heights 1..tip, ~80 MB
    python3 test/oracle/bitcoin/make_retarget_vectors.py /tmp/all.bin test/oracle/bitcoin/headers/mainnet-retargets.bin

The full file must start at height 1 and is checked to be one chain from genesis under mainnet's difficulty rules:
every header links to its parent, meets the proof of work of its nBits, and carries its period's nBits. The output holds, for every
period p up to the last retarget at or below the tip, the header of its first block (height 2016p) and, except for the
last period, of its last block (height 2016p + 2015):
    first(0) last(0) first(1) last(1) ... first(P)
The script also replays Bitcoin Core's CalculateNextWorkRequired over every retarget and refuses to write if any
result differs from the nBits the chain actually used.
"""

import hashlib
import struct
import sys

GENESIS = bytes.fromhex(
    "0100000000000000000000000000000000000000000000000000000000000000000000003ba3edfd7a7b12b27ac72c3e67768f617f"
    "c81bc3888a51323a9fb8aa4b1e5e4a29ab5f49ffff001d1dac2b7c"
)
PERIOD = 2016
POW_LIMIT = (1 << 224) - 1


def dsha(b: bytes) -> bytes:
    return hashlib.sha256(hashlib.sha256(b).digest()).digest()


def target(bits: int) -> int:
    return (bits & 0xFFFFFF) << (8 * ((bits >> 24) - 3))


def next_bits(bits: int, start: int, end: int) -> int:
    timespan = min(max(end - start, PERIOD * 600 // 4), PERIOD * 600 * 4)
    t = min(target(bits) * timespan // (PERIOD * 600), POW_LIMIT)
    size = (t.bit_length() + 7) // 8
    mantissa = t << (8 * (3 - size)) if size <= 3 else t >> (8 * (size - 3))
    if mantissa & 0x800000:
        mantissa >>= 8
        size += 1
    return mantissa | (size << 24)


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    data = open(sys.argv[1], "rb").read()
    if len(data) == 0 or len(data) % 80 != 0:
        sys.exit("input is not a whole number of headers")
    headers = [GENESIS] + [data[i : i + 80] for i in range(0, len(data), 80)]

    def bits(h):
        return struct.unpack_from("<I", headers[h], 72)[0]

    def time(h):
        return struct.unpack_from("<I", headers[h], 68)[0]

    prev = dsha(GENESIS)
    if prev[::-1].hex() != "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f":
        sys.exit("bad genesis")
    for h in range(1, len(headers)):
        if headers[h][4:36] != prev:
            sys.exit(f"header {h} does not link to its parent")
        prev = dsha(headers[h])
        if int.from_bytes(prev, "little") >= target(bits(h)):
            sys.exit(f"header {h} fails its proof of work")
        if h % PERIOD != 0 and bits(h) != bits(h - 1):
            sys.exit(f"header {h} changes nBits within a period")

    last_period = (len(headers) - 1) // PERIOD
    out = []
    for p in range(last_period + 1):
        out.append(headers[p * PERIOD])
        if p == last_period:
            break
        out.append(headers[p * PERIOD + PERIOD - 1])
        expected = next_bits(bits(p * PERIOD), time(p * PERIOD), time(p * PERIOD + PERIOD - 1))
        if expected != bits((p + 1) * PERIOD):
            sys.exit(f"reference disagrees with the chain at {(p + 1) * PERIOD}")
    open(sys.argv[2], "wb").write(b"".join(out))
    print(f"wrote periods 0..{last_period} ({last_period} retargets) to {sys.argv[2]}", file=sys.stderr)


if __name__ == "__main__":
    main()
