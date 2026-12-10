#!/usr/bin/env python3
"""Fetch, verify and write the BtcProof golden vectors.

Usage:
    python3 -I fetch_vectors.py <out_dir>            # fetch everything, verify, write <out_dir>/...
    python3 -I fetch_vectors.py <out_dir> --check    # fetch and verify, compare with the files in <out_dir>, write nothing

Standard library only. Every real vector is fetched from public explorers (mempool.space, falling back to
blockstream.info) and checked here before anything is written:
  1. the explorer's transaction hex is parsed and its witness stripped by this script; double SHA-256 of the stripped
     serialization must equal the txid (and, for a SegWit transaction, the full serialization must not);
  2. the 80-byte header must double-SHA-256 to the block hash the explorer reports for that height;
  3. the block's full txid list is fetched, the transaction must sit at the explorer's position, the Merkle tree is
     rebuilt from all txids and must reach the header's Merkle root, and the sibling path derived from that tree must
     equal the explorer's merkle-proof;
  4. the declared properties of the vector (version, input/output counts, script types, sizes...) must hold.
If any vector fails any check nothing is written and the script exits non-zero. Output goes to a temporary directory
first and replaces <out_dir>/{real,derived.json,synthetic.json,index.json,blocks} only when everything passed.

Byte orders in the output match what BtcProof expects:
  txId, siblings, block hashes: display order (as explorers print them; BtcProof reverses them internally);
  header, rawTx, scripts: serialization order.
"""

import hashlib
import json
import os
import shutil
import struct
import sys
import tempfile
import time
import urllib.request

APIS = ["https://mempool.space/api", "https://blockstream.info/api"]
UA = {"User-Agent": "Mozilla/5.0 (compatible; btc-vector-fetcher/1.0)"}
PAUSE = 0.35  # seconds between requests
MAX_SUPPLY_SATS = 21_000_000 * 100_000_000

# --------------------------------------------------------------------------------------------------------------------
# Manifest of real vectors. Only txids, the outputs to read and the properties the vector must have are listed here;
# everything else is fetched. `expect` is the result the verifier must produce:
#   "accept"          the reader returns the listed outputs (validateTx / validateTxData semantics below)
#   "reject_format"   the reader rejects the transaction (version outside 1..3, or exactly 64 bytes)
# `tagged` lists output indices for which validateTxData must also return the next output's script; `last_payment`
# lists output indices that are the last output (validateTxData must revert there).
# --------------------------------------------------------------------------------------------------------------------
MANIFEST = [
    # Payments that lifi-oif's Bitcoin integration tests also use, re-fetched so both suites agree.
    dict(name="payout_a_p2pkh_v1_only_output", txid="f1051a6d34f90d86f11587773334c29811634c4027fcf8e979da9a652ba29cfb",
         why="Existing fixture A: v1, 2 SegWit inputs (empty signature scripts), single P2PKH output (payment is the last output).",
         outputs=[0], last_payment=[0], props=dict(version=1, n_out=1, segwit=True, types={0: "p2pkh"})),
    dict(name="payout_b_p2pkh_then_opreturn", txid="ab0c02d14dee6f5fcbb19bcc2ac932ab661773a42ded8f2ff046bd90140d815c",
         why="Existing fixture B: tx index 1, P2PKH payment followed by an OP_RETURN with a direct push (0x20) and "
             "value 0.",
         outputs=[0, 1], tagged=[0], last_payment=[1],
         props=dict(version=1, types={0: "p2pkh", 1: "opreturn"}, values={1: 0}, index=1)),
    dict(name="payout_c_p2wpkh_v2_rbf", txid="0ba0835aabf1b7826c229aa806f7a6718fee98f08bfb4f32a5c04f04925ca64d",
         why="Existing fixture C: v2, sequence 0xfffffffd (non-final, RBF), single P2WPKH output.",
         outputs=[0], last_payment=[0], props=dict(version=2, n_out=1, types={0: "p2wpkh"}, nonfinal=True)),
    # Versions.
    dict(name="v3_truc_p2wpkh_1in_1out", txid="9e7e048af0f56c810817bad49bc232c91d7df54682aa77922aa020b04c490980",
         why="Version 3 (TRUC, BIP 431) transaction; SegWit, 1 input and 1 output, 82 bytes stripped.",
         outputs=[0], last_payment=[0], props=dict(version=3, n_in=1, n_out=1, segwit=True, types={0: "p2wpkh"})),
    dict(name="coinbase_version_0x3f6cb43e", txid="2db6c87ec1a1ccd55e9044163999b760d69a80327c59e37c30c83f7229180cba",
         why="Confirmed coinbase whose nVersion is 0x3f6cb43e (miners may use any coinbase version). Inclusion "
             "proof is valid, the output reader must reject it for its version.",
         outputs=[0], expect="reject_format", props=dict(version=0x3F6CB43E, index=0, segwit=True)),
    # Positions in a deep block (978347: 3645 transactions, depth 12, odd at level 0).
    dict(name="deep_first_coinbase_segwit", txid="2b0725e00cd7a0ec28bf3f5bd5698ebac0021469b22d397ae1505ab724787275",
         why="Coinbase (index 0) of a 3645-tx block (depth 12); coinbase carries a witness that must be stripped; "
             "its P2SH payout is followed by the witness-commitment OP_RETURN, which validateTxData returns as tag.",
         outputs=[0, 1, 2], tagged=[1], props=dict(index=0, segwit=True, depth_min=12, types={1: "p2sh", 2: "opreturn"})),
    dict(name="deep_last_duplicated_node", txid="695782832b5d69a771959baf60857dc0d27d6f2ab66fb5f58d07be30b317b04a",
         why="Last transaction (index 3644) of a block with 3645 transactions: at level 0 its sibling is itself "
             "(Bitcoin duplicates the last node of an odd level).",
         outputs=[0], props=dict(depth_min=12, last=True, self_sibling=True)),
    dict(name="deep_middle_opreturn_then_payment_last",
         txid="66f28a15976a9966c866523e8348838dc73c9d2588f74265c9c21275ad7f9994",
         why="Middle of the depth-12 block; OP_RETURN first and the payment as the LAST output: validateTx accepts "
             "the payment, validateTxData at the payment reverts (no next output).",
         outputs=[0, 1], last_payment=[1], props=dict(depth_min=12, n_out=2, types={0: "opreturn"})),
    # Payment output types followed by an OP_RETURN (tagged-fill shape).
    dict(name="p2pkh_then_opreturn", txid="741680c60e03be211449868396d63a56cc75934b5dbdbfe1218d2b082e0d41f1",
         why="P2PKH payment at output 1 followed by an OP_RETURN (direct push).",
         outputs=[1, 2], tagged=[1], props=dict(types={1: "p2pkh", 2: "opreturn"})),
    dict(name="p2sh_then_opreturn", txid="72242822a6ba5af011a12e09545c58b4510a7fa123285fd9406b6b9456955329",
         why="P2SH payment at output 1 followed by an OP_RETURN (direct push).",
         outputs=[1, 2], tagged=[1], props=dict(types={1: "p2sh", 2: "opreturn"})),
    dict(name="p2wsh_then_opreturn", txid="155faeb54031dabe28c670d99c68d49f0963d71540e31d9ecc433e0a25b469bd",
         why="P2WSH payment at output 3 followed by an OP_RETURN (direct push).",
         outputs=[3, 4], tagged=[3], props=dict(types={3: "p2wsh", 4: "opreturn"})),
    dict(name="p2tr_then_opreturn", txid="b39a36f54ed58f94f89b63a66adb7dc324c03d50932e16fbd641379d55eb5935",
         why="P2TR payment at output 1 followed by an OP_RETURN (direct push).",
         outputs=[1, 2], tagged=[1], props=dict(types={1: "p2tr", 2: "opreturn"})),
    dict(name="p2wpkh_then_opreturn_pushdata1", txid="7c695ab482cdbd69738f4b5932cdf799b387c64ebe58dc30fc30dfdaecdd40e1",
         why="P2WPKH payment at output 0 followed by an OP_RETURN pushed with OP_PUSHDATA1 (6a4c4d); a payment is "
             "also the last output.",
         outputs=[0, 1, 2], tagged=[0], last_payment=[2],
         props=dict(types={0: "p2wpkh", 1: "opreturn"}, script_prefix={1: "6a4c"})),
    dict(name="p2wpkh_then_opreturn_direct64", txid="f8d3b16a2110901584e1b55b4eaa1f070a4fb3b55710c68f270ea4bc88363f9e",
         why="Payment followed by OP_RETURN with a minimal direct push of 64 bytes (6a40...): the shape standard "
             "wallets produce for 64 bytes. BitcoinOracle expects the same push for 64 bytes of callbackData.",
         outputs=[0, 1], tagged=[0], props=dict(types={0: "p2wpkh", 1: "opreturn"}, script_prefix={1: "6a40"},
                                                script_len={1: 66})),
    # Compact-size boundaries.
    dict(name="sigscript_252_bytes", txid="f1f4bef83a344e66828e54e73f47fb450955e0eb36eec3211c6de43f984fdeac",
         why="Input 0 signature script is 252 bytes: largest length with a 1-byte compact size (0xfc).",
         outputs=[0], props=dict(sig_len={0: 252})),
    dict(name="sigscript_253_bytes", txid="93b81662e1eacbdddb971b54a6c73d46c58d4d9ba763f82ac63e18f5cdd5adcb",
         why="Input 0 signature script is 253 bytes: smallest length with a 3-byte compact size (fd fd 00).",
         outputs=[0], props=dict(sig_len={0: 253})),
    dict(name="outscript_opreturn_pushdata2_813", txid="760421c063056423b93e981445e36ec8921954c818af8a40b0103ed30de5279b",
         why="Output 0 is an 813-byte OP_RETURN (OP_PUSHDATA2, standard since Core 30): output script length "
             "needs a 3-byte compact size.",
         outputs=[0], props=dict(script_len_min={0: 253}, types={0: "opreturn"})),
    dict(name="inputs_250", txid="4386e18464e70605463febbeaf0b012964b026ad46c24c9c68f6589f36afe0a9",
         why="250 inputs: input count still a 1-byte compact size.",
         outputs=[0], props=dict(n_in=250)),
    dict(name="inputs_260_outputs_311", txid="f1ef78764ae622fdd55a7ab1ca871c6433a07d4c01df90e73b13d5b195e8d95a",
         why="260 inputs and 311 outputs: both counts are 3-byte compact sizes; outputs 252, 253 and the last are "
             "read across the boundary.",
         outputs=[0, 252, 253, 310], props=dict(n_in=260, n_out=311)),
    dict(name="inputs_253_exact_large", txid="f5a7be06fe720329047106b8122ee003c593e3f292c1dc61d1a8afaadcad1c8b",
         why="Exactly 253 inputs (smallest 3-byte compact size, fd fd 00), 196 outputs, ~44 KB legacy transaction: "
             "the largest vector and the gas benchmark; outputs 0 and the last are read.",
         outputs=[0, 195], last_payment=[195], props=dict(n_in=253, n_out=196, size_min=40000, segwit=False)),
    dict(name="coinbase_zero_value_nonstandard_output",
         txid="5a11457bbf64770e8341319fc98babe606da256dbefd0c721043548492b1bc99",
         why="Coinbase of block 530000 with a zero-value output whose script is not OP_RETURN (RSK merge-mining tag).",
         outputs=[2], props=dict(index=0, values={2: 0}, types={2: "other"})),
    # SegWit and mixing.
    dict(name="mixed_legacy_and_segwit_inputs", txid="06a151762ecedb93ca348cb3f13c624ba4fcef7de486ddb5c63d6e036a0dc9fa",
         why="Input 0 is legacy (empty witness, signature script present), other inputs are SegWit.",
         outputs=[0], props=dict(segwit=True, mixed=True)),
    dict(name="segwit_1in_1out_82_bytes", txid="d6484e3f1f2dfc3053a08b1dc4fa23a2d5e5385b78f6c5af6f00b41224899a85",
         why="Smallest common real shape (82 bytes stripped, 1 SegWit input, 1 P2WPKH output): 18 bytes away from "
             "the 64-byte shape; the full serialization must not hash to the txid.",
         outputs=[0], last_payment=[0], props=dict(segwit=True, n_in=1, n_out=1, size=82)),
    # Values, locktime, sequences.
    dict(name="large_value_1907_btc", txid="310710225027c211c6c73a0c99433aa06f40dcd115b161160f72b102525df450",
         why="Output 1 carries 1907.37748529 BTC (value uses 5 of 8 bytes).",
         outputs=[1], props=dict(value_min={1: 1000 * 10**8})),
    dict(name="dust_330_p2tr", txid="6c3e480a9eb52788b0180df95d4a4c67bc9ad97b31cf1b0383fe7c71147b57cd",
         why="Output 1 is a 330-sat P2TR output (dust-level value).",
         outputs=[1], props=dict(values={1: 330}, types={1: "p2tr"})),
    dict(name="locktime_and_nonfinal_sequence", txid="0b27ace6f87b1bb11332d84138711d943d85fad2c0ac61e6749741ad3a00506e",
         why="Non-zero locktime (978346, anti fee sniping) and sequence 0xfffffffd; index 1 of its block.",
         outputs=[0], props=dict(locktime_nonzero=True, nonfinal=True, index=1)),
    # Tree shapes.
    dict(name="single_tx_block_400010", txid=None, height=400010, index=0,
         why="Block with a single transaction (its coinbase): the Merkle root is the txid and the proof is empty.",
         outputs=[0], props=dict(index=0, depth=0)),
    dict(name="two_tx_block_400063_index1", txid=None, height=400063, index=1,
         why="Block with two transactions; index 1 with a single sibling (the coinbase).",
         outputs=[0], props=dict(index=1, depth=1)),
    # The 64-byte transactions of mainnet (list from bitcoin/bips bip-0053/64byte-tx-mainnet.txt).
    dict(name="tx64_v2_block419606", txid="7f2efc6546011ad3227b2da678be0d30c7f4b08e2ce57b5edadd437f9e27a612",
         why="Confirmed 64-byte transaction (v2, k=3, OP_RETURN output). Inclusion proof is valid; the reader must "
             "reject it for its length; its halves must be refused as a node pair.",
         outputs=[0], expect="reject_format", props=dict(size=64, tx64=True)),
    dict(name="tx64_v1_block384931_a", txid="bbf71454857438c6dfd64c0d92a7c5360a8d8d57c9202f5806449e5b0d26b848",
         why="Confirmed 64-byte transaction, version 1.", outputs=[0], expect="reject_format",
         props=dict(size=64, tx64=True)),
    dict(name="tx64_v1_block384931_b", txid="5302e01dc4b7e34314a34c7c3347107e612b9524be684d388cd4d2ca35ff1ec9",
         why="Confirmed 64-byte transaction, version 1 (same block as _a).", outputs=[0], expect="reject_format",
         props=dict(size=64, tx64=True)),
    dict(name="tx64_v2_block419370", txid="6713d61a83e3d095582211ea8d6db452ac7561e863decba7c4046fb9f6d88aa0",
         why="Confirmed 64-byte transaction, version 2.", outputs=[0], expect="reject_format",
         props=dict(size=64, tx64=True)),
    dict(name="tx64_v2_block419462", txid="892f44a49de6f5b212cdbea514d09e692d9fed5d897f37bcef14bd0eedebf193",
         why="Confirmed 64-byte transaction, version 2.", outputs=[0], expect="reject_format",
         props=dict(size=64, tx64=True)),
]

# Block whose full txid list is written for the whole-block Merkle sweep (small, odd at several levels).
SWEEP_BLOCK = 978354
# Full SegWit serializations are stored (for the "full serialization is not the txid" test) up to this size.
FULL_TX_LIMIT = 4096

# --------------------------------------------------------------------------------------------------------------------
# Network
# --------------------------------------------------------------------------------------------------------------------
_cache = {}


def get(path, binary=False):
    if path in _cache:
        return _cache[path]
    last = None
    for base in APIS:
        for attempt in range(3):
            try:
                time.sleep(PAUSE)
                with urllib.request.urlopen(urllib.request.Request(base + path, headers=UA), timeout=60) as r:
                    data = r.read()
                out = data if binary else data.decode()
                _cache[path] = out
                return out
            except Exception as e:  # noqa: BLE001 - any failure falls back to the next attempt / explorer
                last = e
                time.sleep(2 * (attempt + 1))
    raise RuntimeError(f"all explorers failed for {path}: {last}")


def get_json(path):
    return json.loads(get(path))


# --------------------------------------------------------------------------------------------------------------------
# Bitcoin primitives (independent of the Solidity code)
# --------------------------------------------------------------------------------------------------------------------
def dsha(b):
    return hashlib.sha256(hashlib.sha256(b).digest()).digest()


def disp(b):  # internal byte order -> display hex
    return b[::-1].hex()


def compact(n):
    if n < 0xFD:
        return bytes([n])
    if n <= 0xFFFF:
        return b"\xfd" + struct.pack("<H", n)
    if n <= 0xFFFFFFFF:
        return b"\xfe" + struct.pack("<I", n)
    return b"\xff" + struct.pack("<Q", n)


def read_compact(b, o):
    p = b[o]
    if p < 0xFD:
        return p, o + 1
    n = {0xFD: 2, 0xFE: 4, 0xFF: 8}[p]
    v = int.from_bytes(b[o + 1 : o + 1 + n], "little")
    if v < {0xFD: 0xFD, 0xFE: 0x10000, 0xFF: 0x100000000}[p]:
        raise ValueError("non-canonical compact size")
    return v, o + 1 + n


def parse_tx(b):
    """Parse a full (possibly SegWit) serialization; return fields and the witness-stripped serialization."""
    o = 0
    version = struct.unpack_from("<I", b, o)[0]
    o += 4
    segwit = b[o] == 0x00
    if segwit:
        if b[o + 1] != 0x01:
            raise ValueError("bad segwit flag")
        o += 2
    body = o
    n_in, o = read_compact(b, o)
    ins = []
    for _ in range(n_in):
        prev, idx = b[o : o + 32], struct.unpack_from("<I", b, o + 32)[0]
        o += 36
        ln, o = read_compact(b, o)
        ins.append(dict(prev=disp(prev), vout=idx, script=b[o : o + ln], seq=struct.unpack_from("<I", b, o + ln)[0]))
        o += ln + 4
    n_out, o = read_compact(b, o)
    outs = []
    for _ in range(n_out):
        val = struct.unpack_from("<Q", b, o)[0]
        o += 8
        ln, o = read_compact(b, o)
        outs.append(dict(value=val, script=b[o : o + ln]))
        o += ln
    body_end = o
    wit = []
    if segwit:
        for _ in range(n_in):
            n, o = read_compact(b, o)
            items = []
            for _ in range(n):
                ln, o = read_compact(b, o)
                items.append(b[o : o + ln])
                o += ln
            wit.append(items)
    locktime = struct.unpack_from("<I", b, o)[0]
    o += 4
    if o != len(b):
        raise ValueError("trailing bytes after transaction")
    stripped = b[0:4] + b[body:body_end] + b[o - 4 : o]
    return dict(version=version, segwit=segwit, ins=ins, outs=outs, wit=wit, locktime=locktime, stripped=stripped)


def stype(s):
    if len(s) == 25 and s[:3] == b"\x76\xa9\x14" and s[23:] == b"\x88\xac":
        return "p2pkh"
    if len(s) == 23 and s[:2] == b"\xa9\x14" and s[22] == 0x87:
        return "p2sh"
    if len(s) == 22 and s[:2] == b"\x00\x14":
        return "p2wpkh"
    if len(s) == 34 and s[:2] == b"\x00\x20":
        return "p2wsh"
    if len(s) == 34 and s[:2] == b"\x51\x20":
        return "p2tr"
    if len(s) == 4 and s == bytes.fromhex("51024e73"):
        return "p2a"
    if len(s) >= 1 and s[0] == 0x6A:
        return "opreturn"
    return "other"


def merkle_levels(leaves):
    """All levels of Bitcoin's Merkle tree, leaves in internal byte order."""
    levels = [list(leaves)]
    while len(levels[-1]) > 1:
        cur = levels[-1]
        if len(cur) % 2:
            cur = cur + [cur[-1]]
        levels.append([dsha(cur[i] + cur[i + 1]) for i in range(0, len(cur), 2)])
    return levels


def merkle_path(levels, index):
    sib = []
    for lvl in levels[:-1]:
        j = index ^ 1
        sib.append(lvl[j] if j < len(lvl) else lvl[index])
        index >>= 1
    return sib


def fold(leaf, index, siblings):
    """Plain path fold (what getTxMerkleRoot computes, without its checks). Internal byte order."""
    cur = leaf
    for s in siblings:
        cur = dsha(cur + s) if index & 1 == 0 else dsha(s + cur)
        index >>= 1
    return cur, index


def is_tx64(p):
    """The NEW node-pair predicate (exact 64-byte transaction shape, no version condition)."""
    if len(p) != 64 or p[4] != 0x01:
        return False
    k = p[41]
    if k > 4 or p[46 + k] != 0x01 or p[55 + k] != 4 - k:
        return False
    return int.from_bytes(p[47 + k : 55 + k], "little") <= MAX_SUPPLY_SATS


def old_check(p):
    """Python model of the CURRENT checkIfBitcoinTransaction: True / False / 'panic' (out-of-bounds read)."""
    size = len(p)
    if size < 56:
        return False
    if not 1 <= p[0] <= 3 or p[1:4] != b"\0\0\0":
        return False
    n_in, off = p[4], 5
    if n_in * 41 + off > size:
        return False
    try:
        for _ in range(n_in):
            off += 36
            ln = p[off]
            if ln + off > size:
                return False
            off += ln + 1 + 4
        n_out = p[off]
        if n_out * 9 + off > size:
            return False
        off += 1
        for _ in range(n_out):
            off += 8
            ln = p[off]
            if ln + off > size:
                return False
            off += ln + 1
    except IndexError:
        return "panic"
    return off + 4 == size


def read_output_model(raw, ix):
    """Model of the NEW output reader: returns (value, script, next_script|None) or raises ValueError(reason)."""
    if len(raw) == 64:
        raise ValueError("length64")
    if len(raw) < 4:
        raise ValueError("truncated")
    version = struct.unpack_from("<I", raw, 0)[0]
    if not 1 <= version <= 3:
        raise ValueError("version")
    try:
        o = 4
        n_in, o = read_compact(raw, o)
        for _ in range(n_in):
            o += 36
            ln, o = read_compact(raw, o)
            o += ln + 4
        n_out, o = read_compact(raw, o)
        outs = []
        for _ in range(n_out):
            val = int.from_bytes(raw[o : o + 8], "little")
            if o + 8 > len(raw):
                raise ValueError("truncated")
            o += 8
            ln, o = read_compact(raw, o)
            outs.append((val, raw[o : o + ln]))
            o += ln
        o += 4
    except IndexError:
        raise ValueError("truncated")
    if o != len(raw):
        raise ValueError("length")
    if ix >= len(outs):
        raise ValueError("index")
    nxt = outs[ix + 1][1] if ix + 1 < len(outs) else None
    return outs[ix][0], outs[ix][1], nxt


# --------------------------------------------------------------------------------------------------------------------
# Real vectors
# --------------------------------------------------------------------------------------------------------------------
class CheckFailed(Exception):
    pass


def check(cond, msg):
    if not cond:
        raise CheckFailed(msg)


_block_cache = {}


def block_info(block_hash):
    if block_hash not in _block_cache:
        header = bytes.fromhex(get(f"/block/{block_hash}/header").strip())
        check(len(header) == 80, "header is not 80 bytes")
        check(disp(dsha(header)) == block_hash, "header does not hash to the block hash")
        txids = get_json(f"/block/{block_hash}/txids")
        leaves = [bytes.fromhex(t)[::-1] for t in txids]
        levels = merkle_levels(leaves)
        check(levels[-1][0] == header[36:68], "Merkle root of the block's txids does not match the header")
        _block_cache[block_hash] = (header, txids, levels)
    return _block_cache[block_hash]


def fetch_real(m):
    if m["txid"] is None:
        bh = get(f"/block-height/{m['height']}").strip()
        txids = get_json(f"/block/{bh}/txids")
        m = dict(m, txid=txids[m["index"]])
    txid = m["txid"]
    full = bytes.fromhex(get(f"/tx/{txid}/hex").strip())
    tx = parse_tx(full)
    check(disp(dsha(tx["stripped"])) == txid, "stripped serialization does not hash to the txid")
    if tx["segwit"]:
        check(disp(dsha(full)) != txid, "full SegWit serialization hashes to the txid")
    status = get_json(f"/tx/{txid}/status")
    check(status.get("confirmed"), "transaction not confirmed")
    height, block_hash = status["block_height"], status["block_hash"]
    check(get(f"/block-height/{height}").strip() == block_hash, "block is not in the best chain at its height")
    header, txids, levels = block_info(block_hash)
    proof = get_json(f"/tx/{txid}/merkle-proof")
    pos = proof["pos"]
    check(proof["block_height"] == height, "merkle-proof height differs from tx status")
    check(txids[pos] == txid, "txid not at the explorer's position")
    siblings = merkle_path(levels, pos)
    check([disp(s) for s in siblings] == proof["merkle"], "explorer merkle-proof differs from the rebuilt tree")
    root, rest = fold(bytes.fromhex(txid)[::-1], pos, siblings)
    check(root == header[36:68] and rest == 0, "sibling path does not reach the header's Merkle root")
    pairs = []
    cur, idx = bytes.fromhex(txid)[::-1], pos
    for s in siblings:
        pair = cur + s if idx & 1 == 0 else s + cur
        pairs.append(pair)
        cur, idx = dsha(pair), idx >> 1
    check(not any(is_tx64(p) for p in pairs), "a node pair on the real path matches the 64-byte predicate")
    check(not any(old_check(p) for p in pairs), "a node pair on the real path trips the old check")

    raw, outs, ins = tx["stripped"], tx["outs"], tx["ins"]
    p = m.get("props", {})
    depth = len(siblings)
    for key, val in p.items():
        if key == "version":
            check(tx["version"] == val, f"version {tx['version']} != {val}")
        elif key == "n_in":
            check(len(ins) == val, f"n_in {len(ins)} != {val}")
        elif key == "n_out":
            check(len(outs) == val, f"n_out {len(outs)} != {val}")
        elif key == "segwit":
            check(tx["segwit"] == val, "segwit flag")
        elif key == "types":
            for i, t in val.items():
                check(stype(outs[i]["script"]) == t, f"output {i} is {stype(outs[i]['script'])}, not {t}")
        elif key == "values":
            for i, v in val.items():
                check(outs[i]["value"] == v, f"output {i} value")
        elif key == "value_min":
            for i, v in val.items():
                check(outs[i]["value"] >= v, f"output {i} value too small")
        elif key == "script_prefix":
            for i, v in val.items():
                check(outs[i]["script"].hex().startswith(v), f"output {i} prefix")
        elif key == "script_len":
            for i, v in val.items():
                check(len(outs[i]["script"]) == v, f"output {i} script length")
        elif key == "script_len_min":
            for i, v in val.items():
                check(len(outs[i]["script"]) >= v, f"output {i} script too short")
        elif key == "sig_len":
            for i, v in val.items():
                check(len(ins[i]["script"]) == v, f"input {i} signature script length {len(ins[i]['script'])}")
        elif key == "index":
            check(pos == val, f"index {pos} != {val}")
        elif key == "depth":
            check(depth == val, f"depth {depth} != {val}")
        elif key == "depth_min":
            check(depth >= val, f"depth {depth} < {val}")
        elif key == "last":
            check(pos == len(txids) - 1, "not the last transaction")
        elif key == "self_sibling":
            check(siblings[0] == bytes.fromhex(txid)[::-1], "level-0 sibling is not the node itself")
        elif key == "mixed":
            empty = [len(w) == 0 for w in tx["wit"]]
            check(any(empty) and not all(empty), "inputs are not mixed legacy/SegWit")
            check(any(len(ins[i]["script"]) > 0 for i, e in enumerate(empty) if e), "legacy input has no script")
        elif key == "size":
            check(len(raw) == val, f"stripped size {len(raw)} != {val}")
        elif key == "size_min":
            check(len(raw) >= val, f"stripped size {len(raw)} < {val}")
        elif key == "locktime_nonzero":
            check(tx["locktime"] != 0, "locktime is zero")
        elif key == "nonfinal":
            check(any(i["seq"] < 0xFFFFFFFE for i in ins), "no non-final sequence")
        elif key == "tx64":
            check(is_tx64(raw) and old_check(raw) is True, "64-byte predicate does not match the real 64-byte tx")
        else:
            raise CheckFailed(f"unknown property {key}")

    expect = m.get("expect", "accept")
    out_records = []
    for i in m["outputs"]:
        rec = dict(index=i, value=outs[i]["value"], script="0x" + outs[i]["script"].hex(), type=stype(outs[i]["script"]))
        if expect == "accept":
            v, s, nxt = read_output_model(raw, i)
            check(v == outs[i]["value"] and s == outs[i]["script"], "reader model disagrees with the parser")
            rec["hasNext"] = nxt is not None
            if nxt is not None:
                rec["nextScript"] = "0x" + nxt.hex()
        out_records.append(rec)
    if expect == "reject_format":
        try:
            read_output_model(raw, m["outputs"][0])
            raise CheckFailed("reader model accepts a vector expected to be rejected")
        except ValueError as e:
            reason = str(e)
    for i in m.get("tagged", []):
        check(i + 1 < len(outs), "tagged output has no successor")
    for i in m.get("last_payment", []):
        check(i == len(outs) - 1, "last_payment is not the last output")

    vec = dict(
        name=m["name"],
        kind="real",
        why=m["why"],
        height=height,
        blockHash="0x" + block_hash,
        blockHeader="0x" + header.hex(),
        merkleRoot="0x" + disp(header[36:68]),
        blockTxCount=len(txids),
        txId="0x" + txid,
        txIndex=pos,
        depth=depth,
        siblings=["0x" + disp(s) for s in siblings],
        txMerkleProof="0x" + "".join(disp(s) for s in siblings),
        rawTx="0x" + raw.hex(),
        rawTxLength=len(raw),
        segwit=tx["segwit"],
        version=tx["version"],
        locktime=tx["locktime"],
        nInputs=len(ins),
        nOutputs=len(outs),
        outputIndexes=[r["index"] for r in out_records],
        outputs=out_records,
        tagged=m.get("tagged", []),
        lastPayment=m.get("last_payment", []),
        expect=expect,
    )
    if expect == "reject_format":
        vec["rejectReason"] = reason
    if tx["segwit"]:
        vec["wtxid"] = "0x" + disp(dsha(full))
        vec["hasFullTx"] = len(full) <= FULL_TX_LIMIT  # keep the committed set small
        if vec["hasFullTx"]:
            vec["fullTx"] = "0x" + full.hex()
    return vec


# --------------------------------------------------------------------------------------------------------------------
# Derived vectors: real chain data, rearranged into an attack or a negative case. Expected values are computed here.
# --------------------------------------------------------------------------------------------------------------------
def derived_vectors(real):
    by = {v["name"]: v for v in real}
    out = []

    def b(h):
        return bytes.fromhex(h[2:])

    # 1. A real 64-byte transaction split into two "nodes": the fake leaf is the left half (or right half) one level
    #    below the real tx; the path still reaches the real Merkle root, so only the node-pair check stops it.
    for name in ("tx64_v2_block419606", "tx64_v1_block384931_a"):
        v = by[name]
        raw = b(v["rawTx"])
        left, right = raw[:32], raw[32:]
        sibs = [b(s)[::-1] for s in v["siblings"]]
        for side in ("left", "right"):
            leaf, sib, idx = (left, right, 2 * v["txIndex"]) if side == "left" else (right, left, 2 * v["txIndex"] + 1)
            root, rest = fold(leaf, idx, [sib] + sibs)
            check(root == b(v["blockHeader"])[36:68] and rest == 0, "split-tx path does not reach the root")
            out.append(dict(
                name=f"{name}_split_{side}", kind="derived", source=name,
                why="Real 64-byte tx presented as two Merkle nodes; without the node-pair check this proves the "
                    f"{side} half as a txid under the real root.",
                blockHeader=v["blockHeader"], blockHash=v["blockHash"],
                txId="0x" + disp(leaf), txIndex=idx,
                txMerkleProof="0x" + disp(sib) + "".join(disp(s) for s in sibs),
                expect="revert", error="InvalidMerkleNodePair",
                errorArgs=[idx, "0x" + leaf.hex(), "0x" + sib.hex()],
                note="errorArgs are (txIndex, current node, sibling) in INTERNAL byte order, as BtcProof emits them",
            ))

    # 2. Interior node presented as a transaction: rawTx = the 64 bytes of a level-0 pair of real txids. Its hash is a
    #    real level-1 node, so header, Merkle path and txid all check out; only the reader's 64-byte rule rejects it.
    v = by["deep_last_duplicated_node"]
    h, levels = None, None
    for bh, (hdr, txids, lv) in _block_cache.items():
        if "0x" + bh == v["blockHash"]:
            h, levels = hdr, lv
    i = 6  # pair (12, 13) of block 978347
    pair = levels[0][2 * i] + levels[0][2 * i + 1]
    check(dsha(pair) == levels[1][i], "pair does not hash to the level-1 node")
    sibs = merkle_path(levels[1:], i)
    root, rest = fold(levels[1][i], i, sibs)
    check(root == h[36:68] and rest == 0, "interior node path does not reach the root")
    check(not is_tx64(pair), "interior pair unexpectedly tx-shaped")
    out.append(dict(
        name="interior_node_as_tx", kind="derived", source="deep_last_duplicated_node",
        why="64 bytes of two real sibling txids (indices 12, 13 of block 978347) offered as rawTx: txid, Merkle path and "
            "header all verify; the reader must reject the 64-byte rawTx.",
        blockHeader=v["blockHeader"], blockHash=v["blockHash"],
        txId="0x" + disp(levels[1][i]), txIndex=i,
        txMerkleProof="0x" + "".join(disp(s) for s in sibs), rawTx="0x" + pair.hex(),
        expect="revert", error="reader_rejects_64_bytes",
        merkleRootAccepts=True,
    ))

    # 3. Phantom index: the last tx of an odd level-0 also verifies at index+1 (pair is node||node either way).
    idx = v["txIndex"] + 1
    sibs = [b(s)[::-1] for s in v["siblings"]]
    root, rest = fold(b(v["txId"])[::-1], idx, sibs)
    check(root == b(v["blockHeader"])[36:68] and rest == 0, "phantom index does not verify")
    out.append(dict(
        name="deep_last_phantom_index", kind="derived", source="deep_last_duplicated_node",
        why="Bitcoin's duplicated last node: the last tx also proves at txIndex = count (no tx there). Accepted by "
            "the Merkle check; consumers must not key anything on txIndex.",
        blockHeader=v["blockHeader"], blockHash=v["blockHash"], txId=v["txId"], txIndex=idx,
        txMerkleProof=v["txMerkleProof"], rawTx=v["rawTx"], expect="accept_root",
        merkleRoot=v["merkleRoot"],
    ))

    # 4. Negative cases on a real proof (p2tr_then_opreturn): each changes one thing.
    v = by["p2tr_then_opreturn"]
    sib = v["siblings"]
    depth = v["depth"]

    def neg(name, why, error, **kw):
        base = dict(blockHeader=v["blockHeader"], blockHash=v["blockHash"], txId=v["txId"], txIndex=v["txIndex"],
                    txMerkleProof=v["txMerkleProof"], rawTx=v["rawTx"], outputIndex=1)
        base.update(kw)
        out.append(dict(name=name, kind="derived", source=v["name"], why=why, expect="revert", error=error, **base))

    wrong = bytearray(b(sib[3]))
    wrong[31] ^= 0x01
    neg("neg_wrong_sibling", "One bit flipped in sibling 3.", "TxMerkleRootMismatch",
        txMerkleProof="0x" + "".join(s[2:] if k != 3 else wrong.hex() for k, s in enumerate(sib)))
    neg("neg_wrong_index", "txIndex with bit 0 flipped (still within the tree).", "TxMerkleRootMismatch",
        txIndex=v["txIndex"] ^ 1)
    neg("neg_extra_index_bits", "txIndex + 2^depth: same path, one bit left after the last level.", "TxIndexNot0",
        txIndex=v["txIndex"] + (1 << depth), errorArgs=[1])
    neg("neg_missing_sibling", "Last sibling dropped (proof one level short).", "TxMerkleRootMismatch",
        txMerkleProof="0x" + "".join(s[2:] for s in sib[:-1]))
    neg("neg_sibling_little_endian", "Siblings given in internal instead of display order.", "TxMerkleRootMismatch",
        txMerkleProof="0x" + "".join(b(s)[::-1].hex() for s in sib))
    neg("neg_txid_internal_order", "txId given in internal order (reversed).", "TxMerkleRootMismatch",
        txId="0x" + b(v["txId"])[::-1].hex())
    neg("neg_wrong_block_hash", "blockHash of another block.", "BlockHashMismatch",
        blockHash=by["p2wsh_then_opreturn"]["blockHash"])
    neg("neg_header_79_bytes", "Header truncated to 79 bytes.", "revert_any",
        blockHeader=v["blockHeader"][:-2])
    neg("neg_rawtx_is_full_segwit", "rawTx is the full SegWit serialization (hashes to the wtxid).",
        "TxIDMismatch", rawTx=v["fullTx"]) if v.get("fullTx") else None
    neg("neg_output_one_past_end", "Output index == number of outputs.", "reader_index", outputIndex=v["nOutputs"])
    neg("neg_tagged_payment_is_last", "validateTxData at the last output (no fill tag after it).", "reader_index",
        outputIndex=v["nOutputs"] - 1, call="validateTxData")
    return out


# --------------------------------------------------------------------------------------------------------------------
# Synthetic vectors: constructed here, never seen on chain.
# --------------------------------------------------------------------------------------------------------------------
def shape64(version, k, value=0, n_in=1, n_out=1, out_len=None, prev=None):
    prev = prev if prev is not None else hashlib.sha256(b"prev").digest()
    out_len = 4 - k if out_len is None else out_len
    tx = (struct.pack("<I", version) + bytes([n_in]) + prev + b"\0\0\0\0" + bytes([k]) + b"\x51" * k
          + b"\xfd\xff\xff\xff" + bytes([n_out]) + struct.pack("<Q", value) + bytes([out_len]))
    tx += b"\x6a" * (64 - 4 - len(tx))
    tx += b"\0\0\0\0"
    return tx


def synthetic_vectors(real):
    out = []

    def pair_vec(name, why, p, expect_tx):
        check(len(p) == 64, f"{name} is not 64 bytes")
        check(is_tx64(p) == expect_tx, f"{name}: predicate model disagrees with expectation")
        left, right = p[:32], p[32:]
        out.append(dict(
            name=name, kind="synthetic", group="pair64", why=why, pair="0x" + p.hex(), isTx64=expect_tx,
            oldCheck=old_check(p),
            # getTxMerkleRoot(txId=display(left), 0, display(right)) and the mirrored index-1 call
            txIdLeft="0x" + disp(left), siblingRight="0x" + disp(right),
            expect="revert" if expect_tx else "accept_root",
            rootIfAccepted="0x" + disp(dsha(p)),
        ))

    for version in (1, 2, 3, 0, 4, 0xFFFFFFFF, 0x3F6CB43E):
        for k in range(5):
            pair_vec(f"pair64_k{k}_v{version:x}", f"64-byte shape, signature script {k} bytes, version {version:#x}.",
                     shape64(version, k), True)
    max_value = shape64(2, 0, value=MAX_SUPPLY_SATS)
    pair_vec("pair64_value_21M_btc", "Output value exactly 21,000,000 BTC: still tx-shaped.", max_value, True)
    pair_vec("pair64_value_21M_btc_plus_1", "Output value 21,000,000 BTC + 1 sat: not a transaction.",
             shape64(2, 0, value=MAX_SUPPLY_SATS + 1), False)
    pair_vec("pair64_value_max_u64", "Output value 2^64-1.", shape64(2, 0, value=2**64 - 1), False)
    for k in range(5):
        base = bytearray(shape64(2, k))
        for name, pos, val in (("inputs0", 4, 0), ("inputs2", 4, 2), (f"outputs0", 46 + k, 0),
                               ("outputs2", 46 + k, 2), ("outlen_plus1", 55 + k, 5 - k)):
            p = bytearray(base)
            p[pos] = val
            pair_vec(f"pair64_k{k}_near_{name}", f"k={k}, byte {pos} set to {val:#x}.", bytes(p), False)
        if k < 4:
            p = bytearray(base)
            p[55 + k] = 3 - k
            pair_vec(f"pair64_k{k}_near_outlen_minus1", f"k={k}, output script length {3 - k}.", bytes(p), False)
    p = bytearray(shape64(2, 0))
    p[41] = 5
    pair_vec("pair64_k5", "Signature script length 5 (no room).", bytes(p), False)
    for k in (18, 20, 23):
        p = bytearray(shape64(2, 0))
        p[41] = k
        pair_vec(f"pair64_k{k}_old_check_oob", f"Signature script length {k}: the check before isTransaction64 read past "
                 "the 64 bytes (Panic 0x32) instead of returning false.", bytes(p), False)
    # the real 64-byte transactions themselves, for the predicate
    for v in real:
        if v["rawTxLength"] == 64:
            pair_vec(f"pair64_real_{v['name']}", "Real 64-byte transaction bytes.", bytes.fromhex(v["rawTx"][2:]), True)

    # Reader mutations of a real transaction (p2tr_then_opreturn, legacy-free stripped form).
    base_v = next(v for v in real if v["name"] == "p2tr_then_opreturn")
    raw = bytes.fromhex(base_v["rawTx"][2:])
    tx = parse_tx(raw)

    def reader_vec(name, why, data, ix, expect, value=None, script=None, nxt=None):
        try:
            got = read_output_model(data, ix)
            model = ("accept",) + got
        except ValueError as e:
            model = ("reject", str(e))
        if expect == "accept":
            check(model[0] == "accept" and model[1] == value and model[2] == script, f"{name}: model disagrees")
        else:
            check(model[0] == "reject" and model[1] == expect, f"{name}: model gave {model}")
        rec = dict(name=name, kind="synthetic", group="reader", why=why, rawTx="0x" + data.hex(), outputIndex=ix,
                   expect=expect, hasNext=nxt is not None)
        if script is not None:
            rec.update(value=value, script="0x" + script.hex())
        if nxt is not None:
            rec["nextScript"] = "0x" + nxt.hex()
        out.append(rec)

    o1 = tx["outs"][1]
    reader_vec("reader_base", "Unmodified base transaction.", raw, 1, "accept", o1["value"], o1["script"],
               tx["outs"][2]["script"])
    reader_vec("reader_truncated_1", "Last byte removed.", raw[:-1], 1, "length")
    reader_vec("reader_truncated_locktime", "Locktime removed.", raw[:-4], 1, "length")
    reader_vec("reader_overlong_1", "One byte appended.", raw + b"\0", 1, "length")
    for ver in (0, 4, 0xFFFFFFFF, 0x80000002):
        reader_vec(f"reader_version_{ver:x}", f"Version {ver:#x}.", struct.pack("<I", ver) + raw[4:], 1, "version")
    reader_vec("reader_index_past_end", "Output index == nOutputs.", raw, len(tx["outs"]), "index")
    last = len(tx["outs"]) - 1
    reader_vec("reader_last_output", "Last output (no next).", raw, last, "accept", tx["outs"][last]["value"],
               tx["outs"][last]["script"], None)
    # non-canonical compact size for the output count (n -> fd n 00). Not hashable to any real txid.
    n_out = len(tx["outs"])
    off = 4
    n_in, off = read_compact(raw, off)
    for _ in range(n_in):
        off += 36
        ln, off = read_compact(raw, off)
        off += ln + 4
    check(raw[off] == n_out, "output count position")
    nc = raw[:off] + b"\xfd" + struct.pack("<H", n_out) + raw[off + 1:]
    out.append(dict(name="reader_noncanonical_output_count", kind="synthetic", group="reader",
                    why="Output count re-encoded as fd 03 00 (non-canonical). Bitcoin Core rejects this encoding; no "
                        "such serialization can hash to a confirmed txid. Expected result is an open decision.",
                    rawTx="0x" + nc.hex(), outputIndex=1, expect="decision", value=o1["value"],
                    script="0x" + o1["script"].hex()))
    # segwit marker/flag left in: the reader must not accept a full serialization
    if base_v.get("fullTx"):
        full = bytes.fromhex(base_v["fullTx"][2:])
        out.append(dict(name="reader_full_segwit_serialization", kind="synthetic", group="reader",
                        why="Full SegWit serialization (marker 00 01): n_in reads as 0, then flag 01 as n_out=1...; "
                            "the reader must not return the real output 1.",
                        rawTx="0x" + full.hex(), outputIndex=1, expect="reject_any"))
    # 64-byte rawTx
    reader_vec("reader_rawtx_64_bytes", "Synthetic 64-byte transaction (k=0).", shape64(2, 0), 0, "length64")
    # one input / one output, and 0 inputs
    return out


# --------------------------------------------------------------------------------------------------------------------
def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    out_dir = sys.argv[1]
    check_only = "--check" in sys.argv[2:]
    failures, real = [], []
    for m in MANIFEST:
        try:
            v = fetch_real(m)
            real.append(v)
            print(f"ok   {m['name']:42} h={v['height']} idx={v['txIndex']} depth={v['depth']} "
                  f"in={v['nInputs']} out={v['nOutputs']} len={v['rawTxLength']}", file=sys.stderr)
        except (CheckFailed, ValueError, KeyError, IndexError, RuntimeError) as e:
            failures.append((m["name"], str(e)))
            print(f"FAIL {m['name']}: {e}", file=sys.stderr)
    if failures:
        sys.exit(f"{len(failures)} vector(s) failed verification; nothing written")

    derived = derived_vectors(real)
    synthetic = synthetic_vectors(real)

    sweep_hash = get(f"/block-height/{SWEEP_BLOCK}").strip()
    header, txids, levels = block_info(sweep_hash)
    sweep_bin = b"".join(bytes.fromhex(t) for t in txids)  # display order, 32 bytes each

    index = dict(
        real=[v["name"] for v in real],
        derived=[v["name"] for v in derived],
        synthetic=[v["name"] for v in synthetic],
        sweep=dict(height=SWEEP_BLOCK, blockHash="0x" + sweep_hash, blockHeader="0x" + header.hex(),
                   txCount=len(txids), file=f"blocks/{SWEEP_BLOCK}.txids.bin",
                   note="txids back to back, 32 bytes each, display order"),
    )

    with tempfile.TemporaryDirectory() as tmp:
        os.makedirs(os.path.join(tmp, "real"))
        os.makedirs(os.path.join(tmp, "blocks"))
        for v in real:
            with open(os.path.join(tmp, "real", v["name"] + ".json"), "w") as f:
                json.dump(v, f, indent=1)
                f.write("\n")
        for fname, obj in (("derived.json", dict(vectors=derived)), ("synthetic.json", dict(vectors=synthetic)),
                           ("index.json", index)):
            with open(os.path.join(tmp, fname), "w") as f:
                json.dump(obj, f, indent=1)
                f.write("\n")
        with open(os.path.join(tmp, "blocks", f"{SWEEP_BLOCK}.txids.bin"), "wb") as f:
            f.write(sweep_bin)
        if check_only:
            diff = []
            for root, _, files in os.walk(tmp):
                for fn in files:
                    rel = os.path.relpath(os.path.join(root, fn), tmp)
                    other = os.path.join(out_dir, rel)
                    if not os.path.exists(other) or open(other, "rb").read() != open(os.path.join(root, fn), "rb").read():
                        diff.append(rel)
            if diff:
                sys.exit("differs from committed vectors: " + ", ".join(sorted(diff)))
            print("committed vectors match the network", file=sys.stderr)
            return
        os.makedirs(out_dir, exist_ok=True)
        for item in ("real", "blocks", "derived.json", "synthetic.json", "index.json"):
            dst = os.path.join(out_dir, item)
            if os.path.isdir(dst):
                shutil.rmtree(dst)
            elif os.path.exists(dst):
                os.remove(dst)
            shutil.move(os.path.join(tmp, item), dst)
    print(f"wrote {len(real)} real, {len(derived)} derived, {len(synthetic)} synthetic vectors to {out_dir}",
          file=sys.stderr)


if __name__ == "__main__":
    main()
