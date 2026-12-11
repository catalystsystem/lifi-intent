// Generates htlc.json and oif.json next to this file, after verifying every spend with two Bitcoin script
// interpreters that share no code with the builder below: bcoin (bcrypto, JS backend) and bitcore-lib (elliptic).
//
//   npm ci --ignore-scripts          (once, in this directory)
//   node make_vectors.mjs            rewrites htlc.json and oif.json
//   node make_vectors.mjs --check    exits 1 if the files on disk differ from what would be written
//
// Everything is deterministic: secrets, keys, outpoints and amounts are fixed or derived from fixed strings, and
// signatures are RFC 6979. Nothing here imports the Solidity under test.
//
// Byte orders: txids (fundingTxid, claimTxid, refundTxid) are printed as explorers print them (reversed). Sighashes,
// hashes, scripts and transactions are as serialized / as hashed.

import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { secp256k1 } from "@noble/curves/secp256k1.js";
import { ripemd160 } from "@noble/hashes/legacy.js";
import { keccak_256 } from "@noble/hashes/sha3.js";

const DIR = dirname(fileURLToPath(import.meta.url));
const require = createRequire(import.meta.url);
// bcrypto (bcoin's crypto) ships a native binding that is not built with --ignore-scripts. Use its JS backend.
process.env.NODE_BACKEND = "js";
const bcoin = require("bcoin");
const bitcore = require("bitcore-lib");

// ------------------------------------------------------------------------------------------------------------------
// Primitives

const hex = (b) => Buffer.from(b).toString("hex");
const h0x = (b) => "0x" + hex(b);
const buf = (h) => Buffer.from(h.replace(/^0x/, ""), "hex");
const sha256 = (b) => createHash("sha256").update(b).digest();
const dsha = (b) => sha256(sha256(b));
const hash160 = (b) => Buffer.from(ripemd160(sha256(b)));
const keccak = (b) => Buffer.from(keccak_256(b));
const rev = (b) => Buffer.from(b).reverse();
const str = (s) => Buffer.from(s, "utf8");
const cat = (...xs) => Buffer.concat(xs.map((x) => Buffer.from(x)));

function u32le(n) {
  const b = Buffer.alloc(4);
  b.writeUInt32LE(n);
  return b;
}
function u64le(n) {
  const b = Buffer.alloc(8);
  b.writeBigUInt64LE(BigInt(n));
  return b;
}
function varint(n) {
  if (n < 0xfd) return Buffer.from([n]);
  if (n <= 0xffff) return cat([0xfd], [n & 0xff, n >> 8]);
  throw new Error("varint too large for these vectors");
}
const varbytes = (b) => cat(varint(b.length), b);
function be(n, bytes) {
  let v = BigInt(n);
  const out = Buffer.alloc(bytes);
  for (let i = bytes - 1; i >= 0; i--) {
    out[i] = Number(v & 0xffn);
    v >>= 8n;
  }
  if (v !== 0n) throw new Error("value does not fit");
  return out;
}

// ------------------------------------------------------------------------------------------------------------------
// Script

// Data push of a 1..75 byte item.
function push(data) {
  if (data.length < 1 || data.length > 75) throw new Error("push length");
  return cat([data.length], data);
}

// Minimal CScriptNum push of a positive number (BIP62 minimal push, MINIMALDATA).
function numberPush(n) {
  if (!Number.isInteger(n) || n < 1) throw new Error("positive integer expected");
  if (n <= 16) return Buffer.from([0x50 + n]);
  const bytes = [];
  for (let v = n; v > 0; v = Math.floor(v / 256)) bytes.push(v % 256);
  if (bytes[bytes.length - 1] & 0x80) bytes.push(0);
  return push(Buffer.from(bytes));
}

const OP = {
  IF: 0x63, ELSE: 0x67, ENDIF: 0x68, DROP: 0x75, EQUALVERIFY: 0x88, SIZE: 0x82, SHA256: 0xa8, CHECKSIG: 0xac,
  CLTV: 0xb1,
};

function witnessScript(hashlock, claimKey, refundKey, height) {
  if (hashlock.length !== 32 || claimKey.length !== 33 || refundKey.length !== 33) throw new Error("lengths");
  if (height < 1 || height >= 500_000_000) throw new Error("height out of range");
  return cat(
    [OP.IF, OP.SIZE], push(Buffer.from([32])), [OP.EQUALVERIFY],
    [OP.SHA256], push(hashlock), [OP.EQUALVERIFY], push(claimKey), [OP.CHECKSIG],
    [OP.ELSE], numberPush(height), [OP.CLTV, OP.DROP], push(refundKey), [OP.CHECKSIG],
    [OP.ENDIF],
  );
}

const p2wsh = (program) => cat([0x00], push(program));
const p2wpkh = (pubkey) => cat([0x00], push(hash160(pubkey)));

// BIP173 bech32, witness version 0.
const CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";
function polymod(values) {
  const G = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
  let chk = 1;
  for (const v of values) {
    const top = chk >>> 25;
    chk = ((chk & 0x1ffffff) << 5) ^ v;
    for (let i = 0; i < 5; i++) if ((top >>> i) & 1) chk ^= G[i];
  }
  return chk >>> 0;
}
function segwitV0Address(hrp, program) {
  const data = [0];
  let acc = 0;
  let bits = 0;
  for (const byte of program) {
    acc = (acc << 8) | byte;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      data.push((acc >>> bits) & 31);
    }
  }
  if (bits > 0) data.push((acc << (5 - bits)) & 31);
  const expand = [...hrp].map((c) => c.charCodeAt(0) >> 5).concat([0], [...hrp].map((c) => c.charCodeAt(0) & 31));
  const mod = polymod(expand.concat(data, [0, 0, 0, 0, 0, 0])) ^ 1;
  const checksum = [0, 1, 2, 3, 4, 5].map((i) => (mod >>> (5 * (5 - i))) & 31);
  return hrp + "1" + data.concat(checksum).map((d) => CHARSET[d]).join("");
}

// ------------------------------------------------------------------------------------------------------------------
// Transactions: one input, one output, version 2.

function serializeTx(tx, withWitness) {
  const input = cat(rev(buf(tx.prevTxid)), u32le(tx.vout), varbytes(Buffer.alloc(0)), u32le(tx.sequence));
  const output = cat(u64le(tx.outValue), varbytes(tx.outScript));
  const parts = [u32le(2)];
  if (withWitness) parts.push(Buffer.from([0x00, 0x01]));
  parts.push(varint(1), input, varint(1), output);
  if (withWitness) parts.push(varint(tx.witness.length), ...tx.witness.map(varbytes));
  parts.push(u32le(tx.locktime));
  return cat(...parts);
}

// BIP143 digest, SIGHASH_ALL.
function bip143(tx, scriptCode, amount) {
  const outpoint = cat(rev(buf(tx.prevTxid)), u32le(tx.vout));
  const preimage = cat(
    u32le(2),
    dsha(outpoint),
    dsha(u32le(tx.sequence)),
    outpoint,
    varbytes(scriptCode),
    u64le(amount),
    u32le(tx.sequence),
    dsha(cat(u64le(tx.outValue), varbytes(tx.outScript))),
    u32le(tx.locktime),
    u32le(1),
  );
  return dsha(preimage);
}

// RFC 6979, low S, DER, plus the SIGHASH_ALL byte.
const signAll = (digest, priv) =>
  cat(secp256k1.sign(digest, priv, { prehash: false, lowS: true, format: "der" }), [0x01]);

const FEE = 500;

// Builds and signs a spend of the HTLC output. `witnessFor(sig)` gives the witness stack.
function spend({ fund, ws, outScript, locktime, sequence, priv, witnessFor }) {
  const tx = {
    prevTxid: fund.txid, vout: fund.vout, sequence, outValue: fund.amount - FEE, outScript, locktime, witness: [],
  };
  const sighash = bip143(tx, ws, fund.amount);
  tx.witness = witnessFor(signAll(sighash, priv));
  const full = serializeTx(tx, true);
  return { tx, raw: full, sighash, txid: rev(dsha(serializeTx(tx, false))), wtxid: rev(dsha(full)) };
}

// ------------------------------------------------------------------------------------------------------------------
// Independent verification

const BF = bcoin.Script.flags;
const BCOIN_STANDARD = BF.STANDARD_VERIFY_FLAGS;
// What a block checks today for a P2WSH spend (Bitcoin Core GetBlockScriptFlags, without taproot which does not
// apply to witness v0): P2SH, DERSIG, CHECKLOCKTIMEVERIFY, CHECKSEQUENCEVERIFY, WITNESS, NULLDUMMY.
const BCOIN_CONSENSUS = BF.VERIFY_P2SH | BF.VERIFY_DERSIG | BF.VERIFY_CHECKLOCKTIMEVERIFY |
  BF.VERIFY_CHECKSEQUENCEVERIFY | BF.VERIFY_WITNESS | BF.VERIFY_NULLDUMMY;

const BI = bitcore.Script.Interpreter;
// Without CLEANSTACK: bitcore-lib checks it on the stack left by the empty scriptSig of a native witness spend, which
// is always empty, so it rejects every P2WSH spend with SCRIPT_ERR_CLEANSTACK. For witness v0 the one-item final
// stack is enforced by the witness script evaluation itself, which bitcore does run. bcoin checks CLEANSTACK.
const BITCORE_FLAG_NAMES = [
  "P2SH", "STRICTENC", "DERSIG", "LOW_S", "NULLDUMMY", "MINIMALDATA", "DISCOURAGE_UPGRADABLE_NOPS",
  "CHECKLOCKTIMEVERIFY", "CHECKSEQUENCEVERIFY", "WITNESS", "DISCOURAGE_UPGRADABLE_WITNESS_PROGRAM", "MINIMALIF",
  "NULLFAIL", "WITNESS_PUBKEYTYPE", "CONST_SCRIPTCODE",
];
const BITCORE_STANDARD = BITCORE_FLAG_NAMES.reduce((f, n) => {
  if (BI["SCRIPT_VERIFY_" + n] === undefined) throw new Error("bitcore lacks flag " + n);
  return f | BI["SCRIPT_VERIFY_" + n];
}, 0);
const BCOIN_STANDARD_NAMES = Object.keys(BF).filter(
  (k) => k.startsWith("VERIFY_") && BF[k] !== 0 && (BCOIN_STANDARD & BF[k]) === BF[k],
).map((k) => k.slice(7));

// Returns "OK" or the interpreter's error code.
function runBcoin(raw, spk, amount, flags) {
  const tx = bcoin.TX.fromRaw(raw);
  const input = tx.inputs[0];
  try {
    bcoin.Script.verify(input.script, input.witness, bcoin.Script.fromRaw(spk), tx, 0, amount, flags);
    return "OK";
  } catch (e) {
    if (e.type !== "ScriptError") throw e;
    return e.code;
  }
}
function runBitcore(raw, spk, amount, flags) {
  const tx = new bitcore.Transaction(hex(raw));
  const interp = new BI();
  const witness = tx.inputs[0].getWitnesses();
  const ok = interp.verify(new bitcore.Script(), new bitcore.Script(Buffer.from(spk)), tx, 0, flags, witness, amount);
  return ok ? "OK" : interp.errstr;
}

// Checks that both interpreters give the expected verdict, under standardness and under consensus flags.
function verify(label, raw, spk, amount, expect) {
  const got = {
    bcoinStandard: runBcoin(raw, spk, amount, BCOIN_STANDARD),
    bitcoreStandard: runBitcore(raw, spk, amount, BITCORE_STANDARD),
    bcoinConsensus: runBcoin(raw, spk, amount, BCOIN_CONSENSUS),
  };
  for (const k of Object.keys(expect)) {
    if (got[k] !== expect[k]) throw new Error(`${label}: ${k} is ${got[k]}, expected ${expect[k]}`);
  }
  return got;
}

// bcoin's and bitcore's view of a transaction: it must parse back to the same bytes, txid and wtxid.
function crossCheckTx(label, raw, txid, wtxid) {
  const tx = bcoin.TX.fromRaw(raw);
  if (!tx.toRaw().equals(raw)) throw new Error(label + ": bcoin reserializes differently");
  if (tx.txid() !== hex(txid)) throw new Error(label + ": bcoin txid differs");
  if (tx.wtxid() !== hex(wtxid)) throw new Error(label + ": bcoin wtxid differs");
  const btx = new bitcore.Transaction(hex(raw));
  if (btx.id !== hex(txid)) throw new Error(label + ": bitcore txid differs");
  if (btx.witnessHash !== hex(wtxid)) throw new Error(label + ": bitcore wtxid differs");
  if (btx.toString() !== hex(raw)) throw new Error(label + ": bitcore reserializes differently");
  return tx;
}

// ------------------------------------------------------------------------------------------------------------------
// Fixed inputs

// Private key number n is sha256("hashlock-htlc-vectors key n"). Takes the first with the wanted pubkey prefix.
function keyWithPrefix(prefix, skip) {
  for (let n = 0, found = 0; ; n++) {
    const priv = sha256(str("hashlock-htlc-vectors key " + n));
    const pub = Buffer.from(secp256k1.getPublicKey(priv, true));
    if (pub[0] === prefix && found++ === skip) return { priv, pub, n };
  }
}
function searchSecret(tag, pred) {
  for (let n = 0; ; n++) {
    const secret = sha256(str(`hashlock-htlc-vectors ${tag} ${n}`));
    if (pred(sha256(secret))) return secret;
  }
}

const SECRETS = [
  ["all zero", Buffer.alloc(32, 0)],
  ["all 0xff", Buffer.alloc(32, 0xff)],
  ["leading zero bytes", cat(Buffer.alloc(5, 0), sha256(str("hashlock-htlc-vectors leading")).subarray(0, 27))],
  ["digest ends with a byte with the high bit set", searchSecret("high-last", (d) => (d[31] & 0x80) !== 0)],
  ["digest starts with a zero byte", searchSecret("zero-first", (d) => d[0] === 0)],
  ["random-looking", sha256(str("hashlock-htlc-vectors random"))],
];

const K02a = keyWithPrefix(0x02, 0);
const K02b = keyWithPrefix(0x02, 1);
const K03a = keyWithPrefix(0x03, 0);
const K03b = keyWithPrefix(0x03, 1);
// [claim, refund]
const KEY_PAIRS = [[K02a, K03a], [K03b, K02b], [K02b, K02a], [K03a, K03b]];

const HEIGHTS = [1, 16, 17, 127, 128, 255, 256, 32767, 32768, 8388607, 8388608, 900000, 499999999];

function funding(tag, index) {
  return {
    txid: hex(sha256(str("hashlock-htlc-vectors funding " + tag))),
    vout: index % 3,
    amount: 50_000 + index * 12_345,
  };
}

// ------------------------------------------------------------------------------------------------------------------
// htlc.json

function buildHtlc(hashlock, claim, refund, height) {
  const ws = witnessScript(hashlock, claim.pub, refund.pub, height);
  const program = sha256(ws);
  const spk = p2wsh(program);
  // Cross-check the script, the program and the address with both libraries.
  const bws = bcoin.Script.fromRaw(ws);
  if (!bws.toRaw().equals(ws)) throw new Error("bcoin reparses the witness script differently");
  if (!bcoin.Script.fromProgram(0, program).toRaw().equals(spk)) throw new Error("bcoin p2wsh differs");
  const main = segwitV0Address("bc", program);
  const test = segwitV0Address("tb", program);
  if (bcoin.Address.fromWitnessScripthash(program).toString("main") !== main) throw new Error("bcoin address");
  if (bcoin.Address.fromWitnessScripthash(program).toString("testnet") !== test) throw new Error("bcoin address");
  const bitcoreAddress = bitcore.Address.payingTo(
    new bitcore.Script(ws), "livenet", bitcore.Address.PayToWitnessScriptHash,
  ).toString();
  if (bitcoreAddress !== main) throw new Error("bitcore address " + bitcoreAddress + " " + main);
  return { ws, program, spk, main, test };
}

function claimSpend(fund, h, claim, secret, ws, selector = Buffer.from([1]), signer = claim) {
  return spend({
    fund, ws, outScript: p2wpkh(claim.pub), locktime: 0, sequence: 0xfffffffd, priv: signer.priv,
    witnessFor: (sig) => [sig, secret, selector, ws],
  });
}
function refundSpend(
  fund, refund, height, ws, { locktime = height, sequence = 0xfffffffd, selector = Buffer.alloc(0), signer = refund } = {},
) {
  return spend({
    fund, ws, outScript: p2wpkh(refund.pub), locktime, sequence, priv: signer.priv,
    witnessFor: (sig) => [sig, selector, ws],
  });
}

const OK = { bcoinStandard: "OK", bitcoreStandard: "OK", bcoinConsensus: "OK" };

const cases = HEIGHTS.map((height, i) => {
  const [secretName, secret] = SECRETS[i % SECRETS.length];
  const [claim, refund] = KEY_PAIRS[i % KEY_PAIRS.length];
  const hashlock = sha256(secret);
  const { ws, program, spk, main, test } = buildHtlc(hashlock, claim, refund, height);
  const fund = funding("case " + i, i);

  const c = claimSpend(fund, hashlock, claim, secret, ws);
  const r = refundSpend(fund, refund, height, ws);
  verify(`case ${i} claim`, c.raw, spk, fund.amount, OK);
  verify(`case ${i} refund`, r.raw, spk, fund.amount, OK);
  crossCheckTx(`case ${i} claim`, c.raw, c.txid, c.wtxid);
  const rtx = crossCheckTx(`case ${i} refund`, r.raw, r.txid, r.wtxid);
  // nLockTime = B: the refund is not final in block B and is final in block B + 1.
  if (rtx.isFinal(height, 0) || !rtx.isFinal(height + 1, 0)) throw new Error(`case ${i}: refund finality`);
  if (!bcoin.TX.fromRaw(c.raw).isFinal(1, 0)) throw new Error(`case ${i}: claim finality`);

  return {
    name: `height ${height}, secret ${secretName}, keys ${hex([claim.pub[0]])}/${hex([refund.pub[0]])}`,
    secret: h0x(secret),
    hashlock: h0x(hashlock),
    claimKey: h0x(claim.pub),
    refundKey: h0x(refund.pub),
    height,
    heightPush: h0x(numberPush(height)),
    witnessScript: h0x(ws),
    witnessProgram: h0x(program),
    scriptPubKey: h0x(spk),
    addressMainnet: main,
    addressTestnet: test,
    fundingTxid: "0x" + fund.txid,
    vout: fund.vout,
    amountSats: fund.amount,
    claimTx: h0x(c.raw),
    claimSighash: h0x(c.sighash),
    claimTxid: h0x(c.txid),
    claimWtxid: h0x(c.wtxid),
    refundTx: h0x(r.raw),
    refundSighash: h0x(r.sighash),
    refundTxid: h0x(r.txid),
    refundWtxid: h0x(r.wtxid),
    refundFirstBlock: height + 1,
  };
});

// Negative spends. Each signature is valid for its transaction, so only the stated check fails. The expected
// errors are written by hand: bcoin's code, bitcore's errstr, and bcoin's code under consensus flags only.
const NEG_HEIGHT = 900000;
const [, NEG_SECRET] = SECRETS[5];
const [NEG_CLAIM, NEG_REFUND] = KEY_PAIRS[0];

function negative(name, description, { preimage, witness, expect }) {
  const hashlock = sha256(preimage);
  const { ws, spk } = buildHtlc(hashlock, NEG_CLAIM, NEG_REFUND, NEG_HEIGHT);
  const fund = funding("negative " + name, 7);
  const s = witness({ fund, ws, hashlock });
  const got = verify("negative " + name, s.raw, spk, fund.amount, expect);
  crossCheckTx("negative " + name, s.raw, s.txid, s.wtxid);
  return {
    name,
    description,
    preimage: h0x(preimage),
    hashlock: h0x(hashlock),
    claimKey: h0x(NEG_CLAIM.pub),
    refundKey: h0x(NEG_REFUND.pub),
    height: NEG_HEIGHT,
    witnessScript: h0x(ws),
    scriptPubKey: h0x(spk),
    fundingTxid: "0x" + fund.txid,
    vout: fund.vout,
    amountSats: fund.amount,
    tx: h0x(s.raw),
    sighash: h0x(s.sighash),
    txid: h0x(s.txid),
    wtxid: h0x(s.wtxid),
    standardError: got.bcoinStandard,
    bitcoreError: got.bitcoreStandard,
    consensusResult: got.bcoinConsensus,
  };
}

const s31 = NEG_SECRET.subarray(0, 31);
const s33 = cat(NEG_SECRET, [0x42]);
const negatives = [
  negative("secret 31 bytes", "Claim with a 31-byte preimage of the script's hashlock. Only OP_SIZE rejects it.", {
    preimage: s31,
    witness: ({ fund, ws, hashlock }) => claimSpend(fund, hashlock, NEG_CLAIM, s31, ws),
    expect: { bcoinStandard: "EQUALVERIFY", bitcoreStandard: "SCRIPT_ERR_EQUALVERIFY", bcoinConsensus: "EQUALVERIFY" },
  }),
  negative("secret 33 bytes", "Claim with a 33-byte preimage of the script's hashlock. Only OP_SIZE rejects it.", {
    preimage: s33,
    witness: ({ fund, ws, hashlock }) => claimSpend(fund, hashlock, NEG_CLAIM, s33, ws),
    expect: { bcoinStandard: "EQUALVERIFY", bitcoreStandard: "SCRIPT_ERR_EQUALVERIFY", bcoinConsensus: "EQUALVERIFY" },
  }),
  negative("wrong secret", "Claim with a 32-byte value that is not the preimage.", {
    preimage: NEG_SECRET,
    witness: ({ fund, ws, hashlock }) => claimSpend(fund, hashlock, NEG_CLAIM, SECRETS[0][1], ws),
    expect: { bcoinStandard: "EQUALVERIFY", bitcoreStandard: "SCRIPT_ERR_EQUALVERIFY", bcoinConsensus: "EQUALVERIFY" },
  }),
  negative("claim signed by refund key", "Claim branch with the right secret, signed by the refund key.", {
    preimage: NEG_SECRET,
    witness: ({ fund, ws, hashlock }) => claimSpend(fund, hashlock, NEG_CLAIM, NEG_SECRET, ws, Buffer.from([1]), NEG_REFUND),
    expect: { bcoinStandard: "NULLFAIL", bitcoreStandard: "SCRIPT_ERR_SIG_NULLFAIL", bcoinConsensus: "EVAL_FALSE" },
  }),
  negative("refund signed by claim key", "Refund branch with nLockTime = B, signed by the claim key.", {
    preimage: NEG_SECRET,
    witness: ({ fund, ws }) => refundSpend(fund, NEG_REFUND, NEG_HEIGHT, ws, { signer: NEG_CLAIM }),
    expect: { bcoinStandard: "NULLFAIL", bitcoreStandard: "SCRIPT_ERR_SIG_NULLFAIL", bcoinConsensus: "EVAL_FALSE" },
  }),
  negative(
    "refund locktime is a time",
    "Refund with nLockTime = 500000000, a timestamp, against the script's block height B: CLTV fails on the type " +
      "mismatch although the number is larger than B.",
    {
      preimage: NEG_SECRET,
      witness: ({ fund, ws }) => refundSpend(fund, NEG_REFUND, NEG_HEIGHT, ws, { locktime: 500_000_000 }),
      expect: {
        bcoinStandard: "UNSATISFIED_LOCKTIME", bitcoreStandard: "SCRIPT_ERR_UNSATISFIED_LOCKTIME",
        bcoinConsensus: "UNSATISFIED_LOCKTIME",
      },
    },
  ),
  negative("refund locktime B-1", "Refund with nLockTime = B - 1.", {
    preimage: NEG_SECRET,
    witness: ({ fund, ws }) => refundSpend(fund, NEG_REFUND, NEG_HEIGHT, ws, { locktime: NEG_HEIGHT - 1 }),
    expect: {
      bcoinStandard: "UNSATISFIED_LOCKTIME", bitcoreStandard: "SCRIPT_ERR_UNSATISFIED_LOCKTIME",
      bcoinConsensus: "UNSATISFIED_LOCKTIME",
    },
  }),
  negative("refund final sequence", "Refund with nLockTime = B and nSequence 0xffffffff: CLTV fails on a final input.", {
    preimage: NEG_SECRET,
    witness: ({ fund, ws }) => refundSpend(fund, NEG_REFUND, NEG_HEIGHT, ws, { sequence: 0xffffffff }),
    expect: {
      bcoinStandard: "UNSATISFIED_LOCKTIME", bitcoreStandard: "SCRIPT_ERR_UNSATISFIED_LOCKTIME",
      bcoinConsensus: "UNSATISFIED_LOCKTIME",
    },
  }),
  negative("refund selector 01", "Refund witness [sig, 01, script]: the claim branch runs and OP_SIZE of the signature is not 32.", {
    preimage: NEG_SECRET,
    witness: ({ fund, ws }) => refundSpend(fund, NEG_REFUND, NEG_HEIGHT, ws, { selector: Buffer.from([1]) }),
    expect: { bcoinStandard: "EQUALVERIFY", bitcoreStandard: "SCRIPT_ERR_EQUALVERIFY", bcoinConsensus: "EQUALVERIFY" },
  }),
  negative(
    "refund selector 00",
    "Refund witness [sig, 00, script]: a non-minimal false. MINIMALIF rejects it, which for witness v0 is policy " +
      "only: under consensus flags the refund branch runs and the spend is valid.",
    {
      preimage: NEG_SECRET,
      witness: ({ fund, ws }) => refundSpend(fund, NEG_REFUND, NEG_HEIGHT, ws, { selector: Buffer.from([0]) }),
      expect: { bcoinStandard: "MINIMALIF", bitcoreStandard: "SCRIPT_ERR_MINIMALIF", bcoinConsensus: "OK" },
    },
  ),
  negative("claim empty selector", "Claim witness [sig, secret, <empty>, script] with nLockTime 0: the refund branch runs and CLTV fails.", {
    preimage: NEG_SECRET,
    witness: ({ fund, ws, hashlock }) => claimSpend(fund, hashlock, NEG_CLAIM, NEG_SECRET, ws, Buffer.alloc(0)),
    expect: {
      bcoinStandard: "UNSATISFIED_LOCKTIME", bitcoreStandard: "SCRIPT_ERR_UNSATISFIED_LOCKTIME",
      bcoinConsensus: "UNSATISFIED_LOCKTIME",
    },
  }),
];

const bcoinPkg = require("bcoin/package.json");
const bitcorePkg = require("bitcore-lib/package.json");
const noblePkg = JSON.parse(readFileSync(join(DIR, "node_modules/@noble/curves/package.json"), "utf8"));
const verifiedWith = {
  builtWith: `this script (serialization, BIP143, bech32) with @noble/curves ${noblePkg.version} for RFC 6979 low-S ECDSA`,
  interpreters: [
    {
      name: `bcoin ${bcoinPkg.version} (git acdeb84767f3ceb82b4a75931fe353229c3bc7b5, bcrypto JS backend)`,
      call: "Script.verify(input, witness, scriptPubKey, tx, 0, amount, flags)",
      standardFlags: BCOIN_STANDARD_NAMES,
      consensusFlags: ["P2SH", "DERSIG", "CHECKLOCKTIMEVERIFY", "CHECKSEQUENCEVERIFY", "WITNESS", "NULLDUMMY"],
      also: "tx.isFinal: each refund is not final at height B and final at B + 1; each claim is final",
    },
    {
      name: `bitcore-lib ${bitcorePkg.version}`,
      call: "Interpreter.verify(empty scriptSig, scriptPubKey, tx, 0, flags, witness, amount)",
      standardFlags: BITCORE_FLAG_NAMES,
      note: "CLEANSTACK left out: bitcore-lib applies it to the scriptSig stack of a native witness spend and " +
        "rejects every P2WSH spend with it. The one-item final witness stack is still checked.",
    },
  ],
  result: `${cases.length * 2} positive spends (claim and refund of every case) pass both interpreters under standard ` +
    `flags and bcoin under consensus flags. ${negatives.length} policy-negative spends fail both interpreters under ` +
    `standard flags, of which ${negatives.filter((n) => n.consensusResult !== "OK").length} are also ` +
    `consensus-negative (fail bcoin under consensus flags), each with the error it states. Generation aborts otherwise.`,
};

const htlc = { verifiedWith, cases, negative: negatives };

// ------------------------------------------------------------------------------------------------------------------
// oif.json

const FILL_MAGIC_STRING = "OIF.Fill";
const NOT_FILLED_MAGIC_STRING = "OIF.NotFilled";
const FILL_MAGIC = keccak(str(FILL_MAGIC_STRING)).subarray(0, 4);
const NOT_FILLED_MAGIC = keccak(str(NOT_FILLED_MAGIC_STRING)).subarray(0, 4);

const addr32 = (a) => cat(Buffer.alloc(12), buf(a));
const ORACLE = addr32(hex(keccak(str("hashlock-oif-vectors oracle")).subarray(12)));

function common(o) {
  return cat(
    o.token, be(o.amount, 32), o.recipient, be(o.callbackData.length, 2), o.callbackData, be(o.context.length, 2),
    o.context,
  );
}

function oifCase(i, { chainId, token, amount, recipient, fillDeadline }) {
  const secret = sha256(str("hashlock-oif-vectors secret " + i));
  const hashlock = sha256(secret);
  const filler = addr32(hex(keccak(str("hashlock-oif-vectors filler " + i)).subarray(12)));
  const orderId = keccak(str("hashlock-oif-vectors order " + i));
  const o = { oracle: ORACLE, settler: ORACLE, chainId, token, amount, recipient, callbackData: Buffer.alloc(0) };
  o.context = cat(hashlock, filler);
  const outputHash = keccak(cat(o.oracle, o.settler, be(chainId, 32), common(o)));
  const fill = keccak(cat(FILL_MAGIC, filler, orderId, be(fillDeadline, 4), common(o)));
  const notFilled = keccak(cat(NOT_FILLED_MAGIC, orderId, be(fillDeadline, 4), common(o)));
  return {
    oracle: h0x(o.oracle),
    settler: h0x(o.settler),
    chainId,
    token: h0x(token),
    amount: amount.toString(),
    recipient: h0x(recipient),
    callbackData: "0x",
    secret: h0x(secret),
    hashlock: h0x(hashlock),
    filler: h0x(filler),
    orderId: h0x(orderId),
    fillDeadline,
    context: h0x(o.context),
    outputHash: h0x(outputHash),
    fillDescriptionHash: h0x(fill),
    notFilledDescriptionHash: h0x(notFilled),
  };
}

const oif = {
  description: "Outputs of a HashlockOracle and their hashes, encoded by make_vectors.mjs independently of the " +
    "repository's libraries, with keccak-256 from @noble/hashes.",
  fillMagicString: FILL_MAGIC_STRING,
  fillMagic: h0x(FILL_MAGIC),
  notFilledMagicString: NOT_FILLED_MAGIC_STRING,
  notFilledMagic: h0x(NOT_FILLED_MAGIC),
  cases: [
    oifCase(0, {
      chainId: 1,
      token: Buffer.alloc(32),
      amount: 1_000_000_000_000_000_000n,
      recipient: addr32("d8da6bf26964af9d7eed9e03e53415d37aa96045"),
      fillDeadline: 1_767_225_600,
    }),
    oifCase(1, {
      chainId: 137,
      token: addr32("3c499c542cef5e3811e1192ce70d8cc03d5c3359"),
      amount: 250_000_000n,
      recipient: sha256(str("hashlock-oif-vectors recipient 1")),
      fillDeadline: 4_294_967_295,
    }),
    oifCase(2, {
      chainId: 1,
      token: sha256(str("hashlock-oif-vectors token 2")),
      amount: (1n << 256n) - 1n,
      recipient: Buffer.alloc(32, 0xff),
      fillDeadline: 1,
    }),
    oifCase(3, {
      chainId: 10,
      token: addr32("0b2c639c533813f4aa9d7837caf62653d097ff85"),
      amount: 0n,
      recipient: addr32("0000000000000000000000000000000000000001"),
      fillDeadline: 1_800_000_000,
    }),
  ],
};

// ------------------------------------------------------------------------------------------------------------------
// Output

const files = {
  "htlc.json": JSON.stringify(htlc, null, 2) + "\n",
  "oif.json": JSON.stringify(oif, null, 2) + "\n",
};

if (process.argv.includes("--check")) {
  let ok = true;
  for (const [name, content] of Object.entries(files)) {
    let disk = "";
    try {
      disk = readFileSync(join(DIR, name), "utf8");
    } catch {}
    if (disk !== content) {
      console.error(`${name} differs from what make_vectors.mjs generates`);
      ok = false;
    }
  }
  if (!ok) process.exit(1);
  console.log("htlc.json and oif.json are up to date");
} else {
  for (const [name, content] of Object.entries(files)) writeFileSync(join(DIR, name), content);
  console.log(`wrote htlc.json (${cases.length} cases, ${negatives.length} negative) and oif.json (${oif.cases.length} cases)`);
}
