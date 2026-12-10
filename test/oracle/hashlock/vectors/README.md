# Hashlock vectors

Test vectors for the Bitcoin leg of a `HashlockOracle` swap and for the oracle's outputs. `make_vectors.mjs` writes
them. It shares no code with the Solidity under test and imports none of it. `../HtlcVectors.t.sol` reads them.

- `htlc.json`: P2WSH hash-time-locks (`OP_IF OP_SIZE 32 OP_EQUALVERIFY OP_SHA256 <H> OP_EQUALVERIFY <Kc> OP_CHECKSIG
  OP_ELSE <B> OP_CHECKLOCKTIMEVERIFY OP_DROP <Kr> OP_CHECKSIG OP_ENDIF`).
  - `cases`: 13 heights from 1 to 499999999 (each push-size boundary), 6 secrets, the 4 combinations of 02/03 key
    prefixes. Each case has the script, its push of `B`, program, scriptPubKey, mainnet and testnet addresses, and a
    signed claim and refund with sighashes, txids and wtxids.
  - `negative`: 11 signed spends that must fail under standard (relay policy) flags; 10 also fail by consensus. Each records its txid and wtxid, the error of each interpreter,
    and the result under consensus flags only.
  - `verifiedWith`: the libraries, versions and flags that checked them.
- `oif.json`: 4 outputs of the oracle (`context = hashlock | filler`, no callback data) on chains 1, 137 and 10, with
  their inputs, `outputHash`, `fillDescriptionHash` and `notFilledDescriptionHash`, and the two magics re-derived from
  their strings. Encoded by `make_vectors.mjs` independently of the repository's libraries, with keccak-256 from
  `@noble/hashes`.

Txids and wtxids (`fundingTxid`, `claimTxid`, `claimWtxid`, `refundTxid`, `refundWtxid`, and `txid`, `wtxid` of
the negatives) are in the order explorers print them. Everything else is in the
order it is serialized or hashed.

## Regenerate

```sh
cd test/oracle/hashlock/vectors
npm ci --ignore-scripts
node make_vectors.mjs           # rewrites htlc.json and oif.json, byte for byte the same
node make_vectors.mjs --check   # exits 1 if the files differ from what it would write
```

Everything is fixed or derived from fixed strings. Signatures are RFC 6979, so a run reproduces every byte. The
generator refuses to write if any check below fails.

CI does not run the generator or the interpreters: they need the npm dependencies, one of which (bcoin) is pinned to
a GitHub tarball. CI checks the committed JSON through `HtlcVectors.t.sol`. The manual verification is
`npm ci --ignore-scripts && node make_vectors.mjs --check` in this directory.

## What built and what checked

- Built by `make_vectors.mjs` itself: script, minimal push, transaction serialization, BIP143 sighash (SIGHASH_ALL,
  script code = witness script), txid, bech32. Signatures by `@noble/curves` 2.5.0 (RFC 6979, low S, DER). Hashes by
  Node `crypto` (SHA-256), `@noble/hashes` 2.5.0 (RIPEMD-160, keccak-256).
- Executed by two script interpreters that share no code with the builder or with each other:
  - bcoin 2.2.0 (git `acdeb84767f3ceb82b4a75931fe353229c3bc7b5`, its own crypto library bcrypto on its JS backend):
    `Script.verify` with `STANDARD_VERIFY_FLAGS` (P2SH, STRICTENC, DERSIG, LOW_S, NULLDUMMY, MINIMALDATA,
    DISCOURAGE_UPGRADABLE_NOPS, CLEANSTACK, CHECKLOCKTIMEVERIFY, CHECKSEQUENCEVERIFY, WITNESS,
    DISCOURAGE_UPGRADABLE_WITNESS_PROGRAM, MINIMALIF, NULLFAIL, WITNESS_PUBKEYTYPE, CONST_SCRIPTCODE), and again with
    the flags a block applies (P2SH, DERSIG, CHECKLOCKTIMEVERIFY, CHECKSEQUENCEVERIFY, WITNESS, NULLDUMMY). Also
    `tx.isFinal`: each refund is not final at height `B` and is final at `B + 1`.
  - bitcore-lib 10.10.7 (ECDSA by elliptic): `Interpreter.verify` with the same standard flags but CLEANSTACK.
    bitcore-lib applies CLEANSTACK to the stack left by the empty scriptSig of a native witness spend, so it rejects
    every P2WSH spend with it. The one-item final witness stack is still enforced.
  - bcoin and bitcore-lib both reparse each transaction to the same bytes, txid and wtxid, and produce the same
    P2WSH address.
- Results: all 26 positive spends (claim and refund of each case) are valid in both. 11 policy-negative spends fail
  both interpreters under standard flags, of which 10 are also consensus-negative (fail bcoin under consensus flags).
  Each fails with the stated error:

  | negative | bcoin (standard) | bitcore-lib | bcoin (consensus) |
  | --- | --- | --- | --- |
  | 31-byte secret | EQUALVERIFY | SCRIPT_ERR_EQUALVERIFY | EQUALVERIFY |
  | 33-byte secret | EQUALVERIFY | SCRIPT_ERR_EQUALVERIFY | EQUALVERIFY |
  | wrong 32-byte secret | EQUALVERIFY | SCRIPT_ERR_EQUALVERIFY | EQUALVERIFY |
  | claim signed by the refund key | NULLFAIL | SCRIPT_ERR_SIG_NULLFAIL | EVAL_FALSE |
  | refund signed by the claim key | NULLFAIL | SCRIPT_ERR_SIG_NULLFAIL | EVAL_FALSE |
  | refund with nLockTime 500000000 (a time) against height B | UNSATISFIED_LOCKTIME | SCRIPT_ERR_UNSATISFIED_LOCKTIME | UNSATISFIED_LOCKTIME |
  | refund with nLockTime B - 1 | UNSATISFIED_LOCKTIME | SCRIPT_ERR_UNSATISFIED_LOCKTIME | UNSATISFIED_LOCKTIME |
  | refund with nSequence 0xffffffff | UNSATISFIED_LOCKTIME | SCRIPT_ERR_UNSATISFIED_LOCKTIME | UNSATISFIED_LOCKTIME |
  | refund with selector 01 | EQUALVERIFY | SCRIPT_ERR_EQUALVERIFY | EQUALVERIFY |
  | refund with selector 00 | MINIMALIF | SCRIPT_ERR_MINIMALIF | valid |
  | claim with an empty selector | UNSATISFIED_LOCKTIME | SCRIPT_ERR_UNSATISFIED_LOCKTIME | UNSATISFIED_LOCKTIME |

  A refund with selector `00` is only non-standard: MINIMALIF is policy for witness v0, so a miner can include it.
  It spends through the refund branch and its CLTV, so it gives the refund key nothing it does not have.

## What is not executed

- Forge executes no Bitcoin script. `HtlcVectors.t.sol` checks that its own `HtlcScript` builds the same script,
  push, program and scriptPubKey; reads the claim, refund and negative transactions (outpoint, sequence, locktime,
  witness, txid, and wtxid, which covers every witness byte including the signatures); and shows that the secret taken from each claim's witness opens the oracle. Script validity rests on the
  two interpreters above, at generation time.
- No node, mempool or block: no fee, dust or relay policy beyond the script flags, and finality only as bcoin's
  `tx.isFinal`. Funding transactions are made-up outpoints.
- The oracle side of `oif.json` (deployment at the vector's address and chain id, `reveal`, `attestNotFilled`,
  `isProven`) is executed by forge.
