# Hashlock oracle

This document specifies `HashlockOracle` (`src/integrations/oracles/hashlock/HashlockOracle.sol`) and the swaps built on it. It is normative for every implementation of the oracle and for every client that takes part in such a swap. The shared formats it uses are defined in `src/libs/MandateOutputEncodingLib.sol` and in `STRUCTURE.md` ("Common data and wire format"). `STRUCTURE.md` is the cross-implementation specification of the workspace that holds this repository and its Solana and Stellar counterparts; it is kept outside this repository and is not versioned with it. The parts of it this document relies on are quoted here (sections 3 and 11).

## 1. Purpose

The oracle makes hash-time-locked swaps between Bitcoin and a contract chain, and between any two contract chains, with no light client and no messaging oracle. Each leg is locked on its own chain under the same SHA-256 hashlock: an order of an input settler on a contract chain, or a P2WSH script on Bitcoin. The user always locks first, and the solver then locks the counter leg. The only thing that crosses chains is the 32-byte secret: revealing it on one chain lets the other party settle the other leg.

The oracle attests, on its own chain, that an order's output was filled when the secret behind the output's hashlock is revealed by the order's fill deadline, and that it was not filled when it was not. The input settler on the same chain reads those attestations as it reads any oracle's. The oracle holds no funds, calls no contract, has no owner and has no constructor arguments.

## 2. Roles and phases

- **User.** Makes the secret, locks first, and holds the long leg. The user is paid on the solver's leg.
- **Solver.** Is picked off-chain before the user locks, locks second, and holds the short leg. The solver is paid on the user's leg once the secret is public.
- **Relayer.** Optional. Submits transactions for a party that has no gas on a chain. A relayer handed the reveal batch receives the secret before it is included: it can publish it, delay the transaction or withhold it. The party that uses it trusts it to submit in time. With the two-argument `finalise(order, solveParams)` it cannot change who is paid.
- **Anyone.** `reveal`, `attestNotFilled`, the escrow's `finalise(order, solveParams)`, `refund` and `refundOnNonFill` are all permissionless.

A swap has two phases.

**Phase 1: locks.** The user opens an escrow order or pays the Bitcoin script. The solver validates that lock and then opens its own escrow order or pays its own Bitcoin script. No oracle call is made in phase 1.

**Phase 2: settlement.** Every oracle call belongs to phase 2. An escrow leg settles in one transaction, sent through any batcher such as Multicall3:

| Outcome | Calls, in order |
| --- | --- |
| Paid | `reveal(orderId, output, secret, order.fillDeadline)`, then `finalise(order, [SolveParams(order.fillDeadline, filler)])` |
| Not paid | `attestNotFilled(orderId, output, order.fillDeadline)`, then `refundOnNonFill(order, 0)` |

`SolveParams` is `(uint32 timestamp, bytes32 solver)`. `filler` is the second half of the output's context. A Bitcoin leg settles with its claim or its refund transaction.

The fill is attested for the order's `fillDeadline` and not for the time of the block. `finalise` must be given the exact timestamp the fill was attested for, and a transaction cannot know the time of the block it lands in, so a batch whose calldata is fixed before inclusion has to name a time it already knows. Any `T` with `revealedAt <= T <= fillDeadline` would be accepted; the deadline is the one value that works wherever the batch lands before it, and after it if the reveal was recorded in time.

A batch that reverts as a whole records nothing, but the secret in its calldata is public all the same (section 9). A client can let the `finalise` call fail without undoing the `reveal`, for example with Multicall3 `aggregate3` and `allowFailure` set for the `finalise` call only. A reveal recorded at or before the order's own `fillDeadline` then blocks `refundOnNonFill`, and `finalise` can be retried until `expires`; a reveal recorded after it blocks nothing. The `reveal` call stays mandatory: if it fails, for example as a first reveal after the deadline, the whole batch reverts. Once it succeeds the outer transaction succeeds whether or not `finalise` did, and a receipt does not show the per-call results: read the escrow's `orderStatus(orderId)` or its `Finalised` event to know whether the leg was paid.

## 3. Wire format

### Order and output

The order is a `StandardOrder` of `HooklessInputSettlerEscrow` (section 10) on the oracle's chain, with `inputOracle` the oracle and exactly one output. The output (`MandateOutput`) is:

| Field | Value |
| --- | --- |
| `oracle` | The oracle's address as a 32-byte identifier (12 zero bytes, then the address). Checked exactly. |
| `settler` | The same identifier. Checked exactly. |
| `chainId` | The oracle's chain (`block.chainid`). Checked. |
| `token`, `amount`, `recipient` | Not read by the oracle. They are part of the output's hash and of both attested payloads. By convention they describe the counter leg; the parties' clients agree and check them. They are not evidence that anything was paid. |
| `callbackData` | Empty. Checked: the oracle runs no callback. |
| `context` | Exactly 64 bytes: `hashlock[32] \|\| filler[32]`. No tag byte. Checked. |

An output that fails any check makes both `reveal` and `attestNotFilled` revert: such an order can only be refunded after `expires`.

### Secret and hashlock

- `secret` is exactly 32 raw bytes.
- `hashlock = SHA-256(secret)`: one SHA-256 over the 32 bytes, the digest in the byte order SHA-256 produces. This is the same digest Bitcoin's `OP_SHA256` pushes.
- No byte reversal, no hex or text encoding, no Keccak, no double SHA-256.
- On EVM, `reveal` computes `sha256(abi.encodePacked(secret))` with `secret` a `bytes32`, which hashes those 32 bytes.

### Filler

`filler` is the party credited with the fill on the oracle's chain: the solver given to the input settler. On EVM it is `bytes32(uint256(uint160(payee)))` with `payee != address(0)`. The oracle does not check its form. The settler requires `solveParams[0].solver` to equal all 32 bytes (they are in the attested payload) and pays the address in the rightmost 20 bytes, or whoever purchased the order from it (section 9). On other chains the filler takes that chain's claimant form (section 11).

### Attestations

Both functions write under the key the input settler reads:

```text
_attestations[block.chainid][output.oracle][output.settler][keccak256(description)]
```

with `output.oracle == output.settler ==` the oracle. The settler checks it through `efficientRequireProven` with `(output.chainId, output.oracle, output.settler, payloadHash)`. Anyone can read it through `isProven(chainId, oracle, settler, payloadHash)`.

| Function | `description` | Fields |
| --- | --- | --- |
| `reveal` | `FillDescription` | `solver = filler` (from the context), `orderId` and `timestamp = fillDeadline` as given to the call, then the output's `CommonPayload` |
| `attestNotFilled` | `NotFilledDescription` | `orderId` and `fillDeadline` as given to the call, then the output's `CommonPayload` |

```text
FillDescription      = FILL_MAGIC[4] || filler[32] || orderId[32] || fillDeadline[4] || CommonPayload
NotFilledDescription = NOT_FILLED_MAGIC[4] || orderId[32] || fillDeadline[4] || CommonPayload
CommonPayload        = token[32] || amount[32] || recipient[32]
                    || u16(0) || u16(64) || hashlock[32] || filler[32]
```

`FILL_MAGIC` is `0xd1252dff` and `NOT_FILLED_MAGIC` is `0x830c1e1c`. The encodings are `hashFillDescription` and `hashNotFilledDescription` of `MandateOutputEncodingLib`; integers are big-endian.

### `revealedAt`

`revealedAt(orderId, outputHash)` is the time, in seconds of the oracle's chain, of the first successful reveal for that order and output, or 0. `outputHash` is `getMandateOutputHash(output)`: `keccak256(oracle[32] || settler[32] || chainId[32] || CommonPayload)`. It is written once and never changes.

### Events

| Event | Emitted |
| --- | --- |
| `SecretRevealed(bytes32 indexed orderId, bytes32 indexed hashlock, bytes32 secret)` | Once for each `(orderId, outputHash)`: by the first successful reveal, in the block whose time is `revealedAt`. |
| `OutputFilled(bytes32 indexed orderId, bytes32 solver, uint32 timestamp, MandateOutput output, uint256 finalAmount)` | Once for each fill attestation: the first time a fill is attested for that order, output and deadline. `solver` is the filler. `timestamp` is the deadline the fill is attested for, not the time of the reveal. `finalAmount` is `output.amount`. |
| `OutputNotFilled(bytes32 indexed orderId, MandateOutput output, uint32 fillDeadline)` | Once for each non-fill attestation: the first time a non-fill is attested for that order, output and deadline. |

`OutputFilled` and `OutputNotFilled` have the signatures the output settlers and `BitcoinOracle` emit. A call that attests nothing new succeeds and emits nothing.

These are attestation events. The order id and the deadline are named by the caller, so an event does not show that an order exists, that it was paid or that it was refunded. One output can have a fill attested for one deadline and a non-fill for an earlier one. Payout and refund status come from the escrow: its `orderStatus(orderId)` and its `Finalised` and `Refunded` events.

## 4. State rules

Let `now` be `block.timestamp`, `T` the deadline argument of a call, `r = revealedAt[orderId][outputHash]`, and `D` the order's own `fillDeadline`.

**`reveal(orderId, output, secret, T)`**

1. The output must pass the checks of section 3 (`WrongChain`, `WrongOutputSettler`, `WrongOutputOracle`, `CallbackNotSupported`, `ContextLength`).
2. `SHA-256(secret)` must equal the hashlock (`WrongSecret`).
3. If `r == 0` (first reveal): `0 < now <= T` is required (`FillDeadlinePassed`). The call stores `r = now` and emits `SecretRevealed`.
4. Otherwise: `r <= T` is required (`FillDeadlinePassed`).
5. The fill for `(filler, orderId, T, output)` is attested. If it was not attested before, `OutputFilled` is emitted.

**`attestNotFilled(orderId, output, T)`**

1. The output must pass the checks of section 3.
2. `now > T` is required (`FillDeadlineNotPassed`).
3. `r == 0` or `r > T` is required (`AlreadyFilled`).
4. The non-fill for `(orderId, T, output)` is attested. If it was not attested before, `OutputNotFilled` is emitted. Nothing else is stored: a first reveal can still happen afterwards, and it then has `r > T`.

**Consequences**

- A repeated or copied reveal, for a deadline already attested, succeeds and changes nothing, so a reveal that someone else landed first does not make the `reveal` call fail. The batch can still fail at its other call, for example at `finalise` if the order was already settled.
- A reveal recorded in time (`r <= D`) can be attested for `D` at any later time, also after `D`. A settlement that failed can be retried.
- A first reveal after `D` cannot be attested for `D`. It can name a later `T`; that records `r > D` and attests a fill for `T`, which the settler rejects.
- Whoever submits a reveal, the filler in the context is credited.
- A reveal can be made before the order is opened. It is recorded under the order id the caller names.
- Deadlines named by a caller are inert for other deadlines. The settler rebuilds the non-fill from `D` only, and rejects a fill timestamp after `D`. It accepts a fill for any `T <= D`, and every such fill required `r <= T`.

**Soundness.** On one chain history:

- A fill the settler accepts has a timestamp `T` with `r <= T <= D`, so the secret was first revealed at or before `D`.
- A non-fill for `D` was attested at a time after `D` with no reveal at or before `D`. `r` is written once, and a later first reveal has `r > D`.
- So for one order and one output, an accepted fill and an accepted non-fill never both exist. The escrow also lets only one of `finalise`, `refund` and `refundOnNonFill` change the order's status.

This is a statement about the oracle's chain. It says nothing about the other leg, and nothing about whether a secret that was broadcast was recorded in time (section 9).

## 5. Flows

The user makes the secret in every pair. The user's leg is the long one, the solver's the short one. Diagrams: `diagrams/hashlock-btc-to-vm.d2`, `diagrams/hashlock-vm-to-btc.d2`, `diagrams/hashlock-vm-to-vm.d2`.

| Pair | User's leg (first, long) | Solver's leg (second, short) | Secret first public | Then |
| --- | --- | --- | --- | --- |
| BTC to VM | P2WSH: solver claims with the secret, user refunds after height `B` | Escrow order, `filler` = user | In the user's (or a relayer's) reveal on the VM chain | The solver claims the BTC |
| VM to BTC | Escrow order, `filler` = solver | P2WSH: user claims with the secret, solver refunds after height `B` | In the user's Bitcoin claim | The solver reveals and finalises on the VM chain |
| VM to VM | Escrow order on chain A, `filler` = solver | Escrow order on chain B, `filler` = user | In the user's reveal on B | The solver reveals and finalises on A |

Each escrow order uses its own chain's id, oracle and order id, so an attestation on one leg is never read by the other. The secret is meant to work on both legs.

### BTC to VM

Agreed off-chain before the user pays: the solver, the BTC amount, the VM order (inputs, `fillDeadline`, `expires`, the user's payee address), the hashlock, the solver's claim key `Kc`, the user's refund key `Kr` and the refund height `B`.

1. Phase 1. The user makes the secret and pays the P2WSH script.
2. Phase 1. The solver checks the Bitcoin lock (section 8), waits for the confirmations it requires, reserves that lock for this one counter leg, and opens the escrow order: `order.user` is the solver, the inputs are the tokens, the context names the user as filler.
3. Phase 2. The user checks the escrow order and, before its disclosure cutoff, submits reveal and finalise, itself or through a relayer. The user is paid the tokens.
4. Phase 2. The solver reads the secret from the reveal (`SecretRevealed`, the calldata, or the mempool) and spends the claim branch before the user can refund.

| Failure | What happens |
| --- | --- |
| The solver never locks | The user does not reveal. The user broadcasts the refund when the tip reaches `B`, for inclusion from block `B + 1`. |
| The user never reveals | After `fillDeadline` anyone attests the non-fill and refunds the escrow to the solver (or `refund` after `expires`). The user broadcasts the BTC refund when the tip reaches `B`, for inclusion from block `B + 1`. |
| The user reveals late | A first reveal after `fillDeadline` cannot be attested for it, and the secret is public. The solver refunds the escrow on the non-fill and can still claim the BTC until the user's refund confirms. The user loses the BTC. |
| The solver claims late | The user's refund can be included from block `B + 1`. Whichever spend confirms first wins. If the refund wins, the user keeps the BTC and the tokens. |

### VM to BTC

Agreed off-chain before the user opens: the solver, the VM order (inputs, `fillDeadline`, `expires`, the solver's payee address), the BTC amount, the hashlock, the user's claim key `Kc`, the solver's refund key `Kr` and `B`.

1. Phase 1. The user makes the secret and opens the escrow order: `order.user` is the user, the context names the solver as filler.
2. Phase 1. The solver checks the order (section 8), waits for the opening to be final, reserves that order for this one counter leg, and pays the P2WSH script.
3. Phase 2. The user checks the Bitcoin lock and, before its disclosure cutoff, broadcasts the claim. The secret is in its witness.
4. Phase 2. The solver reads the secret from the Bitcoin mempool or chain and submits reveal and finalise on the VM chain before `fillDeadline`.

| Failure | What happens |
| --- | --- |
| The solver never locks | The user does not claim. After `fillDeadline` anyone attests the non-fill and refunds the user. |
| The user never claims | The solver broadcasts its prepared refund when the tip reaches `B`, for inclusion from block `B + 1`, and watches it to confirmation: the claim branch never expires. After `fillDeadline` the user is refunded on the non-fill. |
| The user claims late | Near `B` the claim races the solver's refund. If the refund confirms first, the solver keeps the BTC and knows the secret, and can take the tokens if it reveals by `fillDeadline`. The user loses the tokens. |
| The solver reveals late | A first reveal after `fillDeadline` cannot be attested for it. The user is refunded on the non-fill and keeps the BTC it claimed. The solver loses both. |

### VM to VM

Agreed off-chain before the user opens: the solver, both orders (inputs, `fillDeadline`, `expires`, the payee addresses) and the hashlock.

1. Phase 1. The user makes the secret and opens the order on A: `order.user` is the user, the filler is the solver.
2. Phase 1. The solver checks it, waits for finality on A, reserves it for this one counter leg, and opens the order on B: `order.user` is the solver, the filler is the user.
3. Phase 2. The user checks the order on B and, before its disclosure cutoff, submits reveal and finalise on B, itself or through a relayer.
4. Phase 2. The solver reads the secret from B and submits reveal and finalise on A before A's `fillDeadline`.

| Failure | What happens |
| --- | --- |
| The solver never locks | The user does not reveal. After A's `fillDeadline` the user is refunded on the non-fill. |
| The user never reveals | After B's `fillDeadline` the solver is refunded on the non-fill; after A's, the user. |
| The user reveals late on B | The secret is public and B cannot be attested for its deadline. The solver is refunded on B and can reveal on A until A's `fillDeadline`. The user loses its tokens on A. |
| The solver reveals late on A | A cannot be attested for its deadline. The user is refunded on A and keeps what it took on B. The solver loses both. |

## 6. Deadlines

On an escrow leg:

- `fillDeadline` is the last second at which a first reveal counts. `open` requires `now < fillDeadline <= expires`.
- `refundOnNonFill` is available once `now > fillDeadline`, with a non-fill attested for `fillDeadline`.
- `expires` is a backstop. Once `now > expires`, `refund` is available to anyone and pays `order.user`, whether or not a fill is attested. `finalise` has no expiry check. After `expires` the first of `finalise` and `refund` to succeed wins; a call that reverts leaves the order `Deposited`.
- With `expires == fillDeadline`, a timely reveal that is not finalised by `fillDeadline` races the refund from the next second.

Each party that reveals on an escrow leg needs two budgets. Both are the integrator's choice and none is fixed by the contracts:

1. **Disclosure cutoff.** A time safely before `fillDeadline` after which the party does not first disclose the secret anywhere: not on chain, not to a relayer, not to an RPC. The gap covers inclusion under congestion, fee increases, a relayer that fails, and clock differences.
2. **Settlement interval.** From `fillDeadline` to `expires`, sized for retrying a settlement whose reveal was recorded in time: failed transactions, fee spikes and the chain's finality. With reveal and finalise in one transaction this interval is only for recovery.

Between the legs, the long leg must outlast the short one by the time the second party needs to see the secret, wait for the finality it requires, and settle its leg with retries:

| Pair | Ordering |
| --- | --- |
| BTC to VM | The latest reveal on the VM chain is at `fillDeadline`. From then the solver needs time to see it, sign, and confirm its claim with fee bumps before block `B + 1` can be mined. Budget against fast Bitcoin blocks, which bring `B` sooner. |
| VM to BTC | The user's claim must confirm before the solver's refund, which can be included from block `B + 1`. The solver broadcasts its prepared refund when the tip reaches `B`. Until the refund confirms, a claim can still confirm, so the user's claim has no fixed last height. The VM `fillDeadline` is a risk budget: it should leave the solver time to reveal after a claim that confirms as late as the refund is expected to confirm, with its reorg margin. Budget against slow Bitcoin blocks, which bring `B + 1` later. |
| VM to VM | B's `fillDeadline`, plus the time to see the reveal, the finality the solver requires on B, the time to land the reveal on A with retries, and clock differences between the chains, must come before A's `fillDeadline`. |

On Bitcoin:

- `B` is a block height, not a timestamp. Converting between them depends on block intervals, which vary; no fixed number of blocks is safe for a given time.
- A refund with `nLockTime = B` is first valid in block `B + 1`.
- The claim branch never expires. Until a refund confirms, a claim can still win. The party that holds `Kr` signs the refund in advance, broadcasts it when the tip reaches `B` (its locktime then makes it eligible for inclusion in the next block), and budgets through its confirmation and its reorg margin.
- Each party recomputes its remaining margin against the live tips of both chains before every action that discloses the secret or commits funds, and stops if it is not enough.

## 7. Bitcoin script

Both directions use one native SegWit v0 P2WSH script. `Kc` is the key that claims with the secret, `Kr` the key that refunds after `B`.

```text
OP_IF
    OP_SIZE <32> OP_EQUALVERIFY
    OP_SHA256 <hashlock> OP_EQUALVERIFY
    <Kc> OP_CHECKSIG
OP_ELSE
    <B> OP_CHECKLOCKTIMEVERIFY OP_DROP
    <Kr> OP_CHECKSIG
OP_ENDIF
```

Witness script bytes, hex, spaces for reading only:

```text
63 82 01 20 88 a8 20 {hashlock:32} 88 21 {Kc:33} ac 67 {B} b1 75 21 {Kr:33} ac 68
```

| Bytes | Meaning |
| --- | --- |
| `63` | `OP_IF` |
| `82 01 20 88` | `OP_SIZE`, push the number 32, `OP_EQUALVERIFY`: the secret is exactly 32 bytes |
| `a8 20 {hashlock} 88` | `OP_SHA256`, push 32 bytes, `OP_EQUALVERIFY` |
| `21 {Kc} ac` | push 33 bytes, `OP_CHECKSIG` |
| `67` | `OP_ELSE` |
| `{B} b1 75` | push `B`, `OP_CHECKLOCKTIMEVERIFY`, `OP_DROP` |
| `21 {Kr} ac` | push 33 bytes, `OP_CHECKSIG` |
| `68` | `OP_ENDIF` |

The size check stops a claim with a secret of another length, which `reveal` (a `bytes32`) could not carry. `hashlock` is the same 32 bytes as in the context.

**Keys.** `Kc` and `Kr` are compressed SEC public keys: 33 bytes, first byte `02` or `03`. Uncompressed keys are not used; SegWit v0 policy rejects them.

**Height.** `1 <= B < 500000000`, an absolute block height. Values from 500,000,000 are timestamps to `OP_CHECKLOCKTIMEVERIFY` and are not used.

**Number encoding.** `B` is pushed in the shortest form:

- 1 to 16: the single opcode `OP_1` to `OP_16` (`51` to `60`).
- 17 and above: the little-endian bytes of `B` without trailing zero bytes; if the last byte has its top bit (`80`) set, a `00` byte is appended so the number stays positive; the whole is prefixed with its length (1 to 4).

| `B` | Bytes |
| --- | --- |
| 16 | `60` |
| 17 | `01 11` |
| 127 | `01 7f` |
| 128 | `02 80 00` |
| 255 | `02 ff 00` |
| 256 | `02 00 01` |
| 900000 | `03 a0 bb 0d` |

The other pushes are fixed: `01 20` pushes the number 32, `20` pushes the 32-byte hashlock, `21` pushes a 33-byte key.

**Output.** The funding output's `scriptPubKey` is `00 20 || SHA-256(witnessScript)`: version 0 and a 32-byte program, the single SHA-256 of the raw script bytes without a length prefix. The address is the Bech32 encoding (BIP 173) of the network's prefix, witness version 0 and the 32-byte program. The `scriptSig` of a spend is empty.

**Claim witness**, first item to last: `[signature(Kc), secret, 01, witnessScript]`. The `01` selects the `OP_IF` branch.

**Refund witness**, first item to last: `[signature(Kr), <empty>, witnessScript]`. The empty item selects the `OP_ELSE` branch. Consensus takes any true or false value as the selector; relay policy for P2WSH (minimal `OP_IF`) accepts only `01` and empty, so use exactly those. A refund witness with `00` in place of the empty item is valid by consensus (MINIMALIF is relay policy for witness v0), so a miner can include it; it still runs the refund branch under the timelock, so it gives the refund key nothing extra.

**Transaction fields.**

- Version 2.
- The HTLC input's `nSequence` is `0xfffffffd`. The refund needs a value below `0xffffffff`, which enables `nLockTime`. In a version 2 transaction BIP 68 reads the sequence as a relative lock unless bit 31 (the disable flag) is set; `0xfffffffd` has bit 31 set, so it imposes none, and it signals BIP 125 replaceability for fee bumps.
- Claim: `nLockTime = 0`.
- Refund: `nLockTime = B`. It is valid from block `B + 1`.

**Signature.** BIP 143 digest with `SIGHASH_ALL`, `scriptCode` the witness script serialized with its CompactSize length, and the exact value in sats of the spent output. DER encoding with low S, followed by the sighash byte `01`. `SIGHASH_ALL` commits to the outputs, so a rebroadcast cannot redirect the payout.

**Vectors.** `test/oracle/hashlock/vectors/htlc.json` holds scripts, programs, addresses and signed claim and refund transactions, including the heights above. `test/oracle/hashlock/vectors/oif.json` holds the context, output hash, fill and non-fill payload hashes and the attestation tuple, encoded without the repository's libraries. The vectors are generated by `test/oracle/hashlock/vectors/make_vectors.mjs`. `oif.json` uses EVM-form identifiers only (oracle, settler and filler as zero-extended addresses, and an order id that is not derived from an order); each port adds its own fixtures, derived from a native order, with its native identifier encodings.

## 8. Client checks

Most of these checks are not enforced on chain. The ones that are (the origin chain, the deadline order at `open`, the output's shape at `reveal`) only revert after the fact. A revert cannot make a broadcast secret private again, so every check is made before the action it protects.

**The secret (user)**

- Generate 32 bytes with a cryptographic random number generator in the user's own client, for this swap only. Never reuse a secret or a hashlock.
- Do not send the secret to the solver, a quote server or a remote RPC. Simulating a reveal through an RPC (`eth_call`, `eth_estimateGas`) discloses it.
- The secret is public from its first broadcast, also in a transaction that reverts, is dropped or lands late.

**An escrow lock you rely on** (the solver before locking its leg; the user before disclosing)

- Recompute the order id from the full order for the actual settler: it commits to the chain id and the settler's address. Use the settler's `orderIdentifier(order)` or the same encoding offline.
- The settler is the agreed `HooklessInputSettlerEscrow` deployment, with the agreed `owner()` (`address(0)` for no fee and no admin).
- `orderStatus(orderId)` is `Deposited` and the opening is final to your policy. Do not rely on an event from an order server or an indexer.
- `originChainId` is this chain. `inputOracle` is the `HashlockOracle` deployment on this chain.
- Exactly one output, which passes every check of section 3: `oracle` and `settler` the oracle's identifier, `chainId` this chain, empty `callbackData`, a 64-byte context with the agreed hashlock and filler. `token`, `amount` and `recipient` are as agreed.
- The filler is the agreed payee in the exact 32-byte form: `bytes32(uint256(uint160(payee)))`, `payee != address(0)`. The settlement must name all 32 bytes exactly, and payment goes to the rightmost 20: a left-aligned address pays a different address, and zero rightmost bytes cannot be finalised.
- The payee can receive every input token: not blocked by the token, able to accept native value if an input is native.
- The inputs (tokens, amounts) and `order.user` are as agreed. Fee-on-transfer tokens are not supported by the escrow.
- `fillDeadline` and `expires` are as agreed, leave the settlement interval of section 6, are ordered against the other leg as in section 6, and leave enough time against the chain's current time.

**A Bitcoin lock you rely on** (the solver before locking its leg; the user before disclosing)

- Rebuild the witness script from the agreed hashlock, `Kc`, `Kr` and `B` with the encoding of section 7, and its `scriptPubKey`. Do not rely on an address string.
- The funding outpoint is unspent, pays exactly the agreed sats to that `scriptPubKey`, on the agreed network, with the confirmations your policy requires.
- Your own key is in your branch (`Kc` if you claim, `Kr` if you refund) and you can sign a P2WSH spend of this script.
- The funding transaction is not a coinbase transaction, or its output is already mature. A coinbase output cannot be spent until 100 blocks after its block. A lock that is not yet mature is rejected: a claim of it discloses the secret while it cannot be mined.
- Enough blocks remain before `B` against the live tip.

**Before funding a counter leg (solver)**

- Make a durable, atomic reservation of the first leg before funding, keyed by `(network, txid, vout)` for a Bitcoin lock or `(chain, escrow, orderId)` for an escrow order. One first leg backs at most one counter leg: two accepted quotes, concurrent workers or a retry after an ambiguous broadcast must not fund a second one.
- On a retry, find the counter leg already funded for that reservation and reuse it.

**Before disclosing (user)**

- The counter leg is still locked: the escrow order is `Deposited`, or the UTXO is unspent.
- The time to your disclosure cutoff is enough, against the live clock or tip of every chain involved.
- Prefer one transaction that reveals and settles. A relayer receives the secret before inclusion: hand the batch over before the cutoff, only to relayers trusted to submit it in time, and use the two-argument `finalise`, whose payee the relayer cannot change.

**Watching (both)**

- The party that settles second watches for the secret: `SecretRevealed` is indexed by `orderId` and `hashlock`; the Bitcoin claim carries it in its witness. It may appear in a mempool first.
- An event does not show that an order exists or was settled. Read `orderStatus` and the escrow's `Finalised` and `Refunded` events.
- The holder of `Kr` broadcasts its prepared refund when the tip reaches `B`, for inclusion in block `B + 1`, and watches it to confirmation.
- Keep the signed Bitcoin transactions and a way to raise their fee until they are final.

## 9. Loss cases

| Case | Who can lose | What happens | What bounds it |
| --- | --- | --- | --- |
| The secret is public from its first broadcast | The party that discloses | A mempool, a dropped or reverted transaction, a reveal that lands after the deadline, a relayer, or an RPC simulation exposes it. The counterparty can settle its leg; the discloser's own settlement can still fail. | The disclosure cutoff and the checks before disclosing. Nothing on chain. |
| A first reveal after `fillDeadline` | The party that discloses | It cannot be attested for the deadline; `attestNotFilled` for the deadline succeeds and the depositor is refunded, while the counterparty uses the secret on the other leg. | The disclosure cutoff. |
| A timely reveal is not finalised before `expires` | The filler | After `expires`, `refund` and `finalise` race; a refund pays `order.user` although the fill is attested. | Reveal and finalise in one transaction that does not undo the reveal if `finalise` fails; the settlement interval; `expires > fillDeadline`. |
| A purchase on the hookless escrow | The filler loses at most the purchase fee; the payer of the purchase bears the rest | While `now < expires` and the order is `Deposited`, anyone can buy the order from the filler, before or after the reveal. The caller pays the inputs and names the new order owner (`purchaser`), which need not be the caller. The filler is paid the inputs at once, less the purchase fee, and the nominated purchaser becomes the order owner. The fee is at most 1% of each input; the escrow's `owner()` schedules it and anyone can apply it 7 days later with `applyPurchaseFee`; with no owner it is 0. A purchaser that cannot receive a token blocks `finalise` (unless it signs a `finaliseWithSignature` to another destination) until `refund` after `expires`, which pays `order.user`. | An escrow with no owner removes the fee; purchases stay possible. Relayers use `finalise(order, solveParams)`, which resolves the owner when it runs. |
| `finaliseWithSignature` | None beyond the signer's choice | With the order owner's signature, anyone can finalise to another destination with a callback. | Only the order owner can sign. |
| More than one output | The filler | `finalise` needs a fill of every output; a non-fill of any output refunds the whole order. A second output the depositor never fills lets it refund after the secret is public. | The client check: exactly one output. |
| A reused hashlock | The user | One disclosure settles every lock that uses the hashlock, including one in another swap. | A fresh secret for each swap. |
| One first leg backs two counter legs | The solver | Two accepted quotes, concurrent workers or a retry after an ambiguous broadcast fund a second counter leg against the same first leg. The user's one disclosure can settle both counter legs; the solver collects the first leg once. | The solver's durable, atomic reservation of each first leg before funding, and reuse of the existing counter leg on retry. Nothing on chain. |
| An immature coinbase funding output | The party that relies on the Bitcoin lock | A coinbase output cannot be spent until 100 blocks after its block. A claim can then not be mined in time, while broadcasting it already discloses the secret. | The client check: a non-coinbase funding output, or a mature one with the claim margin intact. |
| A reorg of the chain where the secret is revealed | The party that disclosed | The reveal and the settlement can be undone while the secret stays public; included again after `fillDeadline`, the reveal no longer counts. | The disclosure cutoff leaves room; settle early. |
| A reorg of a lock after the other party acted on it | The party that acted | A lock that a party relied on can disappear after it locked or disclosed. | Each party waits for the finality it requires before its next action. |
| A reorg of a Bitcoin claim or refund | Either Bitcoin party | A claim can be replaced by a refund, or the reverse, near `B`. | Confirmations, margins against `B`, rebroadcast of the signed spend. |
| A relayer withholds or delays | The party that relies on it | The relayer receives the secret before inclusion: it can publish it, or hold the reveal past the deadline while the secret reaches the counterparty. With the two-argument `finalise` it cannot change who is paid. | Hand over the secret before the cutoff; use several relayers or submit yourself. |
| The token or the receiver rejects the payment | The filler, or `order.user` on refund | `finalise` reverts while the transfer fails (a blocked address, a paused token, a contract that rejects native value). A recorded reveal still blocks `refundOnNonFill`; after `expires` `refund` can win. A refund that cannot be paid leaves the order open. | The client check that the payee can receive the tokens; the settlement interval. |
| An encoding mismatch | The party that funds or discloses | A wrong hash (Keccak, double SHA-256, reversed bytes, hex text), another secret length, a context that is not 64 bytes, non-empty `callbackData`, a wrong oracle, settler or chain, or a filler in another form makes the legs incompatible: one can settle and the other cannot. An output that fails the oracle's checks can be neither revealed nor attested as not filled, and is refunded after `expires` only. | Rebuild every commitment from the agreed values before locking or disclosing; the vectors. |
| The user does not reveal | The solver | The user holds an option until its cutoff: it can let the swap lapse. The solver's leg is locked until the deadline, or until `B` on Bitcoin. | Priced into the quote; short solver deadlines. Nothing on chain. |
| The solver does not settle its leg in time | The solver | A late reveal on the user's leg, or a Bitcoin claim after the user's refund, leaves the user with both assets. | The solver's monitoring and margins. |

## 10. Scope and compatibility

**Supported input settler: `HooklessInputSettlerEscrow`.** It lets anyone finalise to the order owner and refunds on a proven non-fill.

- `finalise` reads the fill timestamp through `_purchaseGetOrderOwner`, which compares the largest `SolveParams.timestamp` with the purchase's `lastOrderTimestamp`. The hookless escrow's unsigned `purchaseOrder` leaves `lastOrderTimestamp` at 0, so every purchase counts whatever the timestamp. Apart from the check against `fillDeadline` in `_validateFills`, the "filled by" timestamp this oracle attests decides nothing on this settler.
- `refund` and `refundOnNonFill` are those of `InputSettlerEscrow`. `finalise` has no expiry check.
- For a swap with no admin power at any point, deploy the escrow with `initialOwner = address(0)`. Its owner is then zero, no purchase fee can be set, and purchases take none. The oracle has no owner in any deployment.

**Not supported.**

- The standard settlers (`InputSettlerEscrow`, `InputSettlerCompact`). Their signed purchase sets `lastOrderTimestamp` to the purchase time less the signed `timeToBuy` (zero only if `timeToBuy` reaches back to time 0), and `finalise` compares it with the fill timestamp. With a fill attested for the deadline, a purchase made after the secret was revealed can count as made in time, which changes who is paid. Their `finalise` also requires the order owner as caller.
- `HooklessInputSettlerCompact`. It has no `refundOnNonFill`: the settler does not read a non-fill, and the allocator decides what to do with one. The Compact rejects a claim at or after `expires` (`ValidityLib.later`), so after `expires` a fill attested in time can never be settled. The leftmost 12 bytes of the order owner are read as a lock tag, which conflicts with a filler of another form.

**Compatibility.** The oracle reuses `BaseInputOracle`, `MandateOutputEncodingLib` and `OutputVerificationLib` unchanged. Its attestations are standard `FillDescription` and `NotFilledDescription` payloads under the standard key, so an exporting proof adapter could carry them, but no flow here needs one.

## 11. Ports

A Solana or Soroban implementation of the oracle must keep these identical:

- SHA-256 of exactly 32 raw secret bytes; a 32-byte secret.
- The output: oracle and settler are the local oracle, `chainId` the local chain, empty `callbackData`, a 64-byte context `hashlock[32] || filler[32]` with no tag.
- The payloads and their hashes: `FillDescription` with `solver = filler` and `timestamp` the named deadline, `NotFilledDescription` with the named deadline, as in section 3.
- The deadline rule of section 4: a first reveal needs `0 < now <= T` and records `now` once; a fill for `T` is attested if and only if the recorded time is at most `T`; a non-fill for `T` if and only if `now > T` and there is no recorded time at or before `T`. Repeats succeed without effect.
- The deadline rule needs a chain clock in seconds that never decreases on one chain history: EVM `block.timestamp`, the Solana `Clock` sysvar's `unix_timestamp`, Soroban `env.ledger().timestamp()`. Each port states why its source has that property, converts it to seconds with checked arithmetic, rejects a negative value, and narrows it to `u32` only after comparing it with a `u32` deadline.
- One canonical reveal record per `(orderId, outputHash)`, owned and validated by the oracle (on Solana an account at a fixed program-derived address owned by the oracle program). It must not be closed, replaced or recreated while an order that depends on it can still settle, and must never read as missing then.
- The fill and non-fill attestations must also stay readable until the order has settled. `finalise` has no expiry check, so `expires` alone is not grounds to delete them.
- On Stellar the reveal record and the attestations are persistent entries, never temporary ones. An archived entry is never read as missing, as for the Stellar settler's fill records. It is restored before or by the transaction that reads it: that transaction must list the entry for restoration and pay for it, or it fails. A reveal that fails this way has still made the secret public, so the client simulates against an endpoint it trusts (the simulation carries the secret) and restores first when in doubt.
- The Bitcoin script of section 7, which does not depend on the contract chain.

Native to each platform:

- **Identifiers** follow `STRUCTURE.md`, quoted: "Identifiers are 32 bytes. EVM addresses are left-padded with 12 zero bytes; Solana public keys retain their 32 raw bytes. Stellar tokens, settlers, and oracles use raw 32-byte contract IDs." Chain ids and amounts are 32 bytes and timestamps and deadlines 4 bytes, big-endian. The chain id is the one the local input settler takes for its own chain: on Solana and Stellar an assigned OIF chain id set at deployment, not a value read from the platform.
- **The filler** is the local claimant in that chain's form: a zero-extended EVM address, a raw 32-byte Solana public key, or on Stellar the origin claimant commitment, quoted from `STRUCTURE.md`: "Stellar origin claimants use `keccak256("OIF.Stellar.Address.v1" || Address.to_xdr())`, where XDR is the canonical Soroban `ScVal::Address`, including the G/C type; the native claimant supplied to Stellar calls must match that commitment." A Stellar recipient's raw key in that slot binds the wrong identifier.
- **Fixtures.** `oif.json` covers EVM identifiers only. Each port adds fixtures for its own order id, oracle identifier and filler (on Stellar: the account or contract address, the exact XDR preimage and the commitment), produced independently.
- **The order id** is the input settler's own; the oracle carries it unchanged.
- **Phase 2 on Solana** is two instructions in one transaction: reveal, then finalise (or attest the non-fill, then refund).
- **Phase 2 on Soroban** allows one top-level contract invocation per transaction, so the two calls are composed by a contract: a combined entry in the escrow (reveal and finalise; attest the non-fill and refund), or a batcher contract that calls the oracle and then the escrow.

The Solana and Stellar implementations are not part of this repository.

## 12. Comparison with `BitcoinOracle`

`BitcoinOracle` (same branch) proves a Bitcoin payment to an ordinary address against a light client. It can run on the input chain itself (direct mode) or on another chain, sending its attestations through a bridge oracle. The table compares its direct mode.

| | `BitcoinOracle` (direct mode) | `HashlockOracle` |
| --- | --- | --- |
| On the contract chain | A light client (`BtcPrism` or Citrea's) kept current by a header relayer; a collateral token for bonds | Nothing but the oracle and the escrow |
| Bitcoin side | An exact payment to a script named in the output, claimed in advance and proven with confirmations | A P2WSH lock to an agreed script, claimed or refunded by its parties |
| Wallet | Paying an address is enough; a relayer proves the payment | Funding is a payment to an address; claiming or refunding needs a wallet that can sign a script-path spend of this script |
| Contract chain pairs | Bitcoin only | Bitcoin, and any two contract chains with no messaging oracle |
| Bitcoin reorgs | Bounded by the confirmations the output requires, checked by the oracle when the payment is proven; a later reorg does not revoke the attestation | Each party chooses its own confirmations; nothing on chain checks them |
| Option to walk away | The payer can decline to pay after the claim; a `bf` claim then keeps the solver's tokens locked until `expires` | The user can decline to reveal until its cutoff; the solver's leg stays locked until its deadline |
| Liveness | A relayer must prove the payment while the light client still serves the block | Each party must see the secret and settle its own leg in time, and the holder of `Kr` must refund |
| Trust in a third party | The light client and its header supply | A relayer handed the reveal batch sees the secret first and is trusted to submit it in time; otherwise none |
