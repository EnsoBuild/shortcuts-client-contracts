# Intent Constraints — Auditor Notes

`notes/ephemeral-contract-audit-notes.md` and `notes/intent-v2-audit-notes.md`
are frozen and never amended. The v2 note describes the tree at commit
`1ace556`. This note covers every change since then:

- the constraint language, which replaces the v2 struct's `tokensIn` /
  `tokensOut` / `route` model;
- Merkle intent trees;
- bridge guardians and keeper-funded messaging fees;
- an intent lock shared by the factory and the router;
- usage counters and execution records;
- the deterministic deployers.

Read the three notes together for the full picture. Where this note and an older
one disagree, this note wins. §1 lists the places where the v2 note no longer
matches the code.

Scope:

- `src/interfaces/IIntent.sol`, `IEphemeralFactory.sol`, `IIntentLock.sol`,
  `IIntentRouter.sol`, `IIntentGuardian.sol`, `IIntentCounter.sol`,
  `IIntentOracle.sol`, `bridges/ITokenMessengerV2.sol`,
  `bridges/IAcrossSpokePool.sol`, `bridges/IRelayDepository.sol`
- `src/libraries/IntentEvaluator.sol`, `IntentHash.sol`, `IntentRecord.sol`
- `src/wallet/EphemeralIntentExecutor.sol`, `src/factory/EphemeralFactory.sol`
- `src/router/IntentRouter.sol`
- `src/intent/BridgeGuardian.sol`, `src/intent/RelayOrders.sol`,
  `src/intent/IntentCounter.sol`
- `script/IntentDeployment.sol`, `BridgeConfig.sol`, `EphemeralDeployer.s.sol`,
  `IntentDeployer.s.sol`, `IntentRouterDeployer.s.sol`,
  `IntentCounterDeployer.s.sol`, `BridgeGuardianDeployer.s.sol`,
  `IntentDeploymentsWriter.s.sol`

The ephemeral note's §1 severity model still governs the executor:

- **Brick zone.** A revert reachable from the constructor prologue or from
  `_refund`, for every caller, is a PERMANENT BRICK.
- **Liveness only.** A revert confined to the execute arm or the owner route arm
  only fails that one transaction.

`IntentRouter` holds no funds between transactions. It has no brick zone.

---

## 1. Corrections to the v2 note

1. **Header.** The current tree is `1ace556` plus everything in this note.
2. **§3 shared format.** `Intent` keeps `version`, `chainId`, `nonce`, `start`,
   `deadline`, `owner` and `keeper`, and adds `exclusive` and `constraints`.
   `tokensIn`, `tokensOut`, `recipient`, `route` and `keeperFee` are gone; §3
   below replaces them. `version` is now enforced.
3. **§2 owner arms.**
   - The owner route runs `routes[0]` over every rule input, at its live
     balance, through the leaf's router (or the caller's router when the leaf
     names none).
   - The owner refund arm returns the refund list, every rule input and the
     owner's sweep list.
   - The owner still never pays a fee.
   - The limitations in that section still hold, read against rule inputs
     instead of `tokensIn`.
4. **§4 executor and factory.**
   - `_run` and the `tokensOut` floor are gone.
   - The keeper gate now lives in the evaluator (§3.1).
   - `context()` returns `(execution, sender, domain)`.
   - The factory takes no constructor arguments.
   - `nonReentrant` is replaced by the shared intent lock (§4).
   - `executeIntent` and the executor's constructor are payable, for the
     keeper's messaging fees (§3.12).
5. **§5 IntentRouter.**
   - The router no longer deploys its own `EnsoShortcuts`. It pulls inputs into
     itself and approves an EnsoRouter for each route.
   - The router's constructor takes the chain's `EphemeralFactory`, whose lock
     it shares. `nonReentrant` is gone.
   - The nonce bitmap is replaced by per-`(owner, nonce)` execution records with
     lifetimes. `cancel` takes an array.
   - `executeIntent` is payable, for the keeper's messaging fees.
   - `refundFee` no longer exists.
   - The signature path (ECDSA, then ERC-1271) is unchanged.
6. **§6 deployment, §7 tests, §8 open items.** Superseded by §7, §10 and §11
   below.
7. **Design rationale.** The v2 note points to `notes/intent-router.md`, which
   describes the replaced format. This note is the reference for the current
   design.

---

## 2. Architecture

Each `Intent` covers one chain. The router executes one signed `Intent`. An
ephemeral tree may hold several leaves for the same chain, plus an optional
default leaf (`chainId 0`). The executor runs whichever leaf the caller proves
for the current chain, and the caller chooses which. A chain's leaves share the
address's counter key, the root; each leaf keeps its own execution record, keyed
by the executor and the leaf's id. So:

- a leaf's lifetime is its own: two `ONCE` leaves on one chain each run once;
- `MATCH_FIRST` order holds only within a leaf;
- two leaves consuming the same asset let the keeper choose which one takes it.

The tree, not any intent, holds `overrides`: the chains whose own leaf names
another owner, where the default leaf can't run (§4). The default leaf's tree
node commits to the list:
`IntentHash.cover(leaf, overrides) = keccak256(keccak256(abi.encode(leaf, keccak256(abi.encodePacked(overrides)))))`.
Every other leaf's node is its leaf hash. The double hash keeps the 64-byte
inner preimage from passing as an internal node.

The two contracts hold an intent's funds differently:

|                            | Ephemeral (`EphemeralFactory` + executor)         | `IntentRouter`                           |
| -------------------------- | ------------------------------------------------- | ---------------------------------------- |
| Authorization              | the address: CREATE2 over a Merkle root of leaves | the owner's EIP-712 signature            |
| Holder of funds            | the intent address itself                         | the owner's wallet, via approvals        |
| Leaf / digest              | `keccak256(keccak256(abi.encode(intent)))`        | `hashTypedData(IntentHash.hash(intent))` |
| Intent id (`Run.id`)       | `keccak256(0x1901 ‖ factory domain ‖ leaf)`       | the EIP-712 digest                       |
| Counter key (`Run.record`) | the root                                          | the digest                               |
| Execution record           | `EphemeralFactory.records[executor][id]`          | `IntentRouter.records[owner][nonce]`     |
| Non-OK status              | refund at once                                    | revert `Rejected(status)`                |

`IntentEvaluator` holds all constraint semantics. It is an external library, run
by `delegatecall`, so every approval, transfer and call is made as the calling
contract. Both contracts call `evaluate(intent, run)`. It takes the intent as
calldata and decodes it into memory once:

- the router passes its own calldata;
- the executor passes the copy it decoded from the factory's context.

The library receives the same ABI bytes either way. The `Run` struct supplies
what differs between them:

- `holder` is the intent address or the owner.
- `pull` is true for the router, which pulls inputs from the holder first.
- `records` is set for ephemeral records.
- `value` is the keeper's call value (§3.12).
- The caller supplies `router`, `routes` and `contexts`.

`evaluate` returns one of:

- `OK`.
- `MALFORMED`, `UNSUPPORTED` or `CUSTODIAL`: from the static check.
- `UNBOUNDED` (5): from the runtime custody test (§3.6).
- `EXHAUSTED`: from the ephemeral records.

Every non-OK status means nothing has moved. Liveness failures revert
(`NotKeeper`, `TooEarly`, `NotYet`, and anything execution raises).

`IntentHash.hash` is the EIP-712 struct hash. It reads the intent in place from
calldata and decodes nothing. `IntentHash.leaf` is internal, so proof
verification depends on no deployed library.

---

## 3. The constraint language

The format is in `IIntent.sol`. `Codes` values are part of the signed format.

### 3.1 Gates, in order

1. The static `check`. It never reverts: every index is bounds-checked, and a
   failure returns a status. `version != 2` gives `UNSUPPORTED`.
2. The keeper gate. If `keeper != 0`, the caller must be the keeper, until
   `exclusive` (when it is non-zero) has passed. With `exclusive == 0`, the
   keeper is exclusive for the intent's whole life.
3. `start`.
4. The execution record (§3.9). For the router, this check runs before
   `evaluate`.
5. Execution.

The deadline is checked by the callers. Past the deadline, the ephemeral
executor refunds and the router reverts `Expired`.

### 3.2 Not executed by this version

The following are reported `UNSUPPORTED`:

- attestation of any kind: `ATTESTED` sources, and predicates with
  `enforce != ONCHAIN`;
- trace patterns, and `CMP_EMITS` / `CMP_NEVER`;
- ERC1155 inputs without a committed router.

The last one is refused because ERC1155 approval is collection-wide, and the
approval would go to a router the keeper chooses.

### 3.3 Rules, inputs and consumption

- **Inputs.** A rule lists `inputs` (asset, minimum, optional price source) and
  a `threshold`, k of n.
- **Present.** An input is present when the holder's pre-execution holding is at
  least its minimum, and is non-zero when the minimum is zero. ERC721 presence
  means the holder owns the committed token id.
- **ERC721 holdings.** Presence, `BALANCE`, `DELTA` and the frame count the
  committed token on an ERC721 asset: 1 when `ownerOf(id)` is the account,
  otherwise 0. `ownerOf` is read tolerantly, so a token that doesn't exist, such
  as one a route burned, counts 0 rather than reverting.
- **Unique entries.** Assets and refund entries are each listed once; a repeat
  gives `MALFORMED`. Assets compare by the holding they read: ERC20 and
  `POSITION` read one balance, an id counts only for ERC721 and ERC1155, native
  has neither token nor id, and chain 0 is the leaf's own. What a rule consumes
  is keyed on the asset's index, so one holding under two indices would enter
  two rules under `MATCH_ALL`, and a refund entry listed twice would pay its fee
  twice.
- **ERC721 refunds pay no fee.** A refund entry on an ERC721 asset with a
  non-zero fee is `MALFORMED`: one token can't pay a fee in kind and be returned
  as well.
- **Active.** A rule is active when its present inputs reach the threshold and
  its `when` guard holds. A rule with no inputs depends on its guard alone.
  - `MATCH_ALL` activates every qualifying rule.
  - `MATCH_FIRST` stops at the first one.
  - No active rule reverts `NotExecutable`.
- **Routes need inputs.** A rule with `routing != ROUTE_NONE` and no inputs is
  `MALFORMED`. A route runs as the router or the intent address, never as the
  owner, so it would have nothing to spend.
- **Asset overlap.** An asset appears at most once per rule. Under `MATCH_ALL`,
  it appears in at most one rule. So active rules never share an input asset,
  and per-asset state is unambiguous.
- **Outcome overlap.** Under `MATCH_ALL`, two rules may not name the same
  handoff, and their `then` comparisons may not read the same asset's `DELTA` or
  the same post-state view. Either gives `MALFORMED`. Otherwise one delivery
  could satisfy two rules. The key is the asset, not the account, so two rules
  that pay one asset to two accounts are also refused.
- **One handoff per asset in a rule.** Every handoff an active rule names runs,
  whatever its group, and each takes its input whole, so two distinct handoffs
  of one input asset in a rule give `MALFORMED`. One handoff named in two groups
  is fine.
- **One routed rule beside a keeper route.** Under `MATCH_ALL`, a leaf with a
  `ROUTE_KEEPER` rule has no other routed rule (`MALFORMED`). Outcomes are
  measured once, after every route, and a committed route's effects aren't known
  to `check`: it could deliver what the keeper rule's floor measures while the
  keeper's route keeps that rule's input. `MATCH_FIRST` runs one rule, so it may
  mix them.
- **Size.** `check` caps handoffs at 256, and assets plus views at 256.
- **Consumption.** `EXACT` consumes the input's minimum. `DRAIN` consumes the
  whole pre-execution holding.
- **Partial thresholds.** A `ONCE` intent whose threshold is below its input
  count must `DRAIN`. Otherwise a keeper could take the profitable input and
  strand the rest.

### 3.4 Terms and phases

Terms are an ordered list in which every operand comes before the term that uses
it, so evaluation needs no cycle detection. Arithmetic is `int256`:

- `MUL` is `a·b/1e18`, `DIV` is `a·1e18/b`, `MUL_BPS` is `a·value/10000`.
- Converting an unsigned value above `int256` max reverts `Overflow`.
- Overflow inside arithmetic panics.

Each term is in one of three phases:

- **Post-state:** `DELTA`, `POST_VIEW`, and any term built on one of them.
- **Scoped:** `CONSUMED_VALUE` and anything built on it. The value depends on
  the rule, so it is memoized per rule.
- **Pre-state:** everything else: `CONST`, `NOW`, `BALANCE`, `PRE_VIEW`,
  `SOURCE` (oracle or counter) and `CONSUMED`.

Phase rules:

- `DELTA` baselines are snapshotted before rule selection, so before fees.
- **Pre-state is frozen.** Right after rule selection, `_freeze` computes and
  memoizes, for each active rule:
  - the fee candidate that `_payFees` will pick;
  - each accepted handoff's `minAmount` and `deadline`;
  - each counter write's amount;
  - both sides of every `then` comparison.

  For a post-state term, it computes the term's pre-state operands. Terms are
  memoized at first evaluation, so without this step a pre-state term first read
  after the routes would read post-execution state. Every term an active rule
  references is therefore computed before anything moves, including terms in OR
  groups whose other members have already failed.

- **Order.** Fees, then routes, then the `then` comparisons and counter writes,
  then the handoffs, then the strict frame. Post-state terms are read after the
  routes and before the handoffs, so a floor sees what a route left for a
  guardian, and no predicate sees what a handoff takes.
- Reading a post-state term before the routes finish reverts `NotExecutable`.

### 3.5 Predicates

- `then` predicates are ORed by `group`; predicates in the same group are ANDed.
- `when` guards follow the same grouping. They may only use comparisons, on
  terms that are pre-state and don't depend on what the rules consume. So the
  set of active rules is fixed before the keeper acts.
- `CMP_ACCEPTED` holds whenever the execution completes: every handoff an active
  rule names runs after the comparisons, and a handoff its guardian refuses
  reverts the execution.
- `CMP_CONSUMED_WITHIN` names a `Consume`. The counter is written only for the
  lowest passing group, and the counter itself reverts `CapExceeded`.
- No passing group reverts `PredicateFailed(rule)`.

### 3.6 Routing and the custody test

| `routing`         | Bytes that run                     | Notes                               |
| ----------------- | ---------------------------------- | ----------------------------------- |
| `ROUTE_NONE`      | none; any keeper bytes are ignored | inputs go only to fees and handoffs |
| `ROUTE_COMMITTED` | `rule.route`                       | needs `constraints.router != 0`     |
| `ROUTE_KEEPER`    | `routes[r]` from the caller        | the custody test applies            |

A route calls `routeSingle` or `routeMulti` on the router, with each present
input at its consumed amount less any fee paid in that asset. Each input is
approved immediately before the call and revoked immediately after.

The custody test applies to `ROUTE_KEEPER` rules only. It runs in two halves:

- **Static (`_bounded`).** Every OR group of `then` must contain a lower bound
  (`GTE`, `GT` or `EQ`) with a post-state left side and a pre-state right side.
  Failing gives `CUSTODIAL`.
- **Runtime (`_positive`).** That right side must be positive. A `GT` bound may
  also be zero. A spend cap (a negative floor) bounds nothing. Comparisons whose
  right side is post-state are skipped, as the static half skips them. Failing
  gives `UNBOUNDED`.

A handoff is no bound here. A guardian binds what it delivers, not what the
route left it: Across checks only the output the keeper declares, so a route
could keep the input and hand over one unit. A rule that swaps and then bridges
states the swap's floor on the handed asset at the holder, such as
`DELTA(handed, HOLDER) ≥ MUL_BPS(CONSUMED(input), 9970)`. It is measured after
the route and before the handoff takes it, so it holds for any bridge.

The test is structural. It checks that a bound exists, not what the bound
measures.

Separately from the custody test, any accepted handoff whose frozen `minAmount`
is zero or below reverts `NotExecutable`.

### 3.7 Fees

- **Rule with inputs.** It pays its first fee candidate whose asset is a present
  input. A fee at or above what the rule consumes of that asset reverts.
- **Rule without inputs.** It has at most one candidate, paid from the holder.
- **No record.** When the lifetime keeps no record, the leaf can run again at
  once. A rule with a fee must then route its inputs or hand one of them off;
  otherwise `check` gives `CUSTODIAL`. This includes every rule with a fee and
  no inputs.
- **Skipped fees.** A non-positive fee is skipped, never inverted. If no
  candidate is present, the keeper goes unpaid.
- **Payee.** Fees go to `run.caller` and are paid before any route.
  `KeeperWallet` implements the ERC1155 receiver hooks, so an ERC1155 fee or
  refund fee paid to it with `safeTransferFrom` lands.

### 3.8 Handoffs and guardians

A `CMP_ACCEPTED` predicate on an active rule hands an asset to a guardian. The
guardian is `sources[h.source].target`, and its live `level()` must equal the
level committed in the source's config, or the call reverts `WrongLevel`.

**Amount handed over.** The handoff's `mode` says how much, whatever the frame:

- `HANDOFF_OUTPUT` (0), what the rule moved:
  - on a rule that runs no route, when the asset is one of its present inputs:
    what the rule consumes, less its fee in that asset;
  - otherwise, at an intent address, what this rule's own route left of the
    asset, measured over its route call: the balance after the call less the
    balance before it, where the before-balance excludes what the route is given
    of the asset. Another rule's holding, and any balance no route produced,
    stays at the address. A rule whose route leaves nothing hands over 0, which
    fails the guardian's minimum. The router holds no one's funds, so on the
    router path its whole balance counts as the route's output.
- `HANDOFF_BALANCE` (1): the executing contract's whole balance of the asset,
  which can include dust or other deposits of it, in the same bridge call.
- Any other value gives `MALFORMED`.

**Destinations.** A handoff names its destination by Enso's chain id: the
chain's native numeric id, or for a chain without one,
`uint32(bytes4(keccak256(its lowercase name)))` (Solana `1861167595`, Bitcoin
`2112777754`; Atlas has its own, `33003`). Its `recipient` and delivered `token`
are `bytes`, in the destination chain's raw encoding: an EVM address's 20 bytes,
a Solana key's 32, a Bitcoin SegWit or Taproot address's witness version byte
and program. The evaluator never reads them; each guardian checks them against
what its bridge takes. `input` is an index into `assets`, the source-chain asset
handed over. The delivered token is not an asset: nothing on the source chain
can measure a balance on the destination.

**Obligation.** It is built entirely from committed data:

- the destination chain, method (zero = any), recipient and refund address;
- the delivered token;
- `minAmount` and `deadline`, from the frozen terms, clamped at zero;
- a `deadline` above `uint64` max is clamped to that maximum.

**Call.**
`accept(intentHash, owner, keeper, token, amount, obligation, context)`, where
`owner` is `run.owner`, `keeper` is `run.caller`, and `context` is `contexts[i]`
from the keeper. The first word of the context is the handoff's messaging fee
(§3.12); the rest holds the method's own parameters.

**Native value sent with `accept`:** the amount when the input is native, plus
the handoff's fee share. Nothing else of the holder's native is forwarded.

### 3.9 Lifetimes and records

`IntentRecord` packs `window | count << 64` into one word.

| Lifetime                   | Behaviour                                                                                                  |
| -------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `ONCE`                     | runs once                                                                                                  |
| `STANDING` with `interval` | at most once per window; windows are anchored at `start`, so a late execution doesn't move the next window |
| `STANDING` with `count`    | at most `count` executions                                                                                 |
| `STANDING` with neither    | keeps no record (deposit addresses)                                                                        |

A window of `uint64.max` is terminal, meaning cancelled. The ephemeral verdict
is checked before execution and written after it, under the executing leaf's id
(`keccak256(0x1901 ‖ factory domain ‖ leaf)`), so leaves sharing an address keep
separate records. The router writes its record before evaluating, and any revert
undoes the write.

### 3.10 Counters, oracles, views

- **`IntentCounter`** keys usage by `msg.sender`, so each writer can only touch
  its own entries. The executor's address is unique to its root, and the router
  keys entries by digest.
  - Counter windows are `timestamp / period`, aligned to the epoch. Lifetime
    windows are anchored at `start`.
  - A `SOURCE` counter term reads the executing contract's own usage.
- **Oracles.** `IIntentOracle.read(intentId, base, quote, "")` returns a WAD
  price and an `asOf` time. An `asOf` in the future, or older than the source's
  `staleness`, reverts `Stale`.
- **Views.** A view `staticcall`s `selector ‖ args` and reads one 32-byte word.
  A failed call or short return data reverts `ViewFailed`.

### 3.11 Strict frame

With `FRAME_STRICT`, after execution:

- No named asset on this chain may have dropped at the holder by more than the
  active rules consume, plus the fees of rules without inputs. At an intent
  address, a `HANDOFF_BALANCE` handoff's asset may drop to zero: the handoff
  lists that change.
- No ERC20 approval granted during the run may remain.

Some limits apply:

- At an ephemeral holder, native is exempt.
- ERC721 frames count the committed token (§3.3).
- The pre-execution balances the frame compares against are read only under
  `FRAME_STRICT`.
- ERC721 and ERC1155 approvals are not re-checked here. They are revoked
  explicitly.

### 3.12 Messaging fees

Some delivery methods (CCIP, LayerZero, Ethereum → Arbitrum) charge a native fee
on top of the bridged amount. The keeper pays it as the call value of
`executeIntent`, on either carrier.

**Flow.**

1. `Run.value` carries `msg.value` into `evaluate`.
2. `_execute` writes it to the transient `RESERVED_SLOT` before the snapshot.
3. `_handoff` reads the fee as the first word of `contexts[i]`. A context
   shorter than 32 bytes means a fee of zero.
   - A fee above the reserve reverts `WrongValue`.
   - Otherwise the reserve drops by the fee, and `accept` is sent
     `(native input ? amount : 0) + fee`.
4. After the handoffs, a non-zero reserve reverts `WrongValue`. The shares must
   add up to `msg.value` exactly.
5. When `_positive` refuses (the run returns `UNBOUNDED`), the reserve is reset
   to zero. The executor then hands the value back to the caller.

**Separation.** `_balanceOf(NATIVE, address(this))` subtracts the reserve. The
keeper's unspent value is therefore never counted as the holder's native: not
for presence, consumption, deltas or the frame. A native input can share a
handoff with a fee. On the router path the holder is the owner, so only the
router's own native reads are affected.

**Guardians.** A guardian returns unused fee value, and any later refund of it
by the method, to `keeper`, never to `msg.sender`. The caller may be an intent
address, whose native is the owner's.

**Encoding.** The fee rides in the context rather than a separate `values`
array. This costs fewer evaluator bytes and leaves `Execution` and the router's
`executeIntent` arguments unchanged.

**Native-token chains.** On chains whose native coin is also an ERC-20 at an
address (Celo, Polygon's `0x…1010`, Arc's USDC), the keeper's value also shows
as the holder's token balance, which the reserve doesn't cover. Keepers send no
value there. With no value sent, a USDC handoff on Arc forwards none.

---

## 4. Ephemeral executor and factory

The executor's whole lifecycle runs in its constructor, which ends in
`selfdestruct`. The address is reusable, and its record survives.

### Factory

- **`executeIntent(root, execution)`.**
  - It is payable and permissionless.
  - It enters the shared intent lock (below) and exits it at the end.
  - It checks that the top-level ABI head offset is `0x40`, else it reverts
    `NonCanonicalEncoding`.
  - It stores the caller's own calldata encoding of `Execution`, plus
    `msg.sender`, in transient storage in 32-byte chunks.
  - It then creates the executor with CREATE2, forwarding `callvalue()`. The
    init code is the executor's creation code plus `abi.encode(root)`, with
    salt 0.
  - A constructor revert is bubbled up.
- **`context()`** returns that data plus the factory's EIP-712 domain separator.
- **`record(id, …)`** writes only the calling executor's own entries, one per
  leaf id; `verdict(executor, id, …)` reads one.

**Shared intent lock.** The factory implements `IIntentLock` (`enter`, `exit`,
`Locked`). The router holds the factory as its `lock`. The transient slot is
`keccak256("enso.intent.lock")`, and it holds the holder's address.

- **Entering.** `executeIntent` enters with the factory itself as holder. The
  router calls `enter()`, which enters with `msg.sender` as holder.
- **Taken.** Entering while the slot is set reverts `Locked`.
- **Releasing.** `exit()` and the factory's own exit clear the slot only when
  the caller is the holder. A route can't release a lock it doesn't hold.
- **Permissionless.** Anyone can enter. A lock taken in a transaction blocks
  only that transaction, so the only one it can grief is the caller's own.
- **Effect.** One intent executes at a time in a transaction, across both
  carriers. A route can't run another intent, ephemeral or router, inside its
  own.

### Constructor

The constructor is payable; its value is the keeper's messaging-fee money
(§3.12).

**Prologue (brick zone).** The constructor:

- reads `context()` and decodes `Execution`;
- hashes the leaf, takes its tree node (for the default leaf, or whenever
  `Execution.overrides` is non-empty, `IntentHash.cover` with that list) and
  processes the proof against the node;
- picks a branch.

None of this calls a library. A bad encoding or a bad proof only fails that
caller.

**Branches:**

| Caller | Condition                                                                                              | Action                                                                                                                                                                              |
| ------ | ------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| any    | proof invalid, or a leaf for another chain, or the default leaf (`chainId 0`) for anyone but the owner | revert `InvalidProof`                                                                                                                                                               |
| owner  | the default leaf on a chain `Execution.overrides` lists                                                | revert `Overridden`                                                                                                                                                                 |
| owner  | this chain's leaf and non-empty `routes[0]`                                                            | `_ownerRoute` (the executor's own): liveness, the owner's own transaction                                                                                                           |
| owner  | otherwise (including the default leaf)                                                                 | `_refund`, no fee                                                                                                                                                                   |
| other  | no rules, or past `deadline`                                                                           | `_returnValue`, then `_refund`, fee to the caller                                                                                                                                   |
| other  | otherwise                                                                                              | `evaluate`; on a non-OK status `_returnValue`, then `_refund` (fee to the caller except on `UNBOUNDED`); on OK, sweep each caller-listed asset that isn't a rule input to the owner |

- **Beneficiary.** It is the owner. A zero owner is replaced by the caller and
  never matches the caller, so the owner arms stay unreachable.
- **Native.** It rides the `selfdestruct` to the beneficiary.
- **Returning the call value.** `_returnValue` sends `msg.value` back to the
  caller, tolerantly. If that send fails, the value rides the `selfdestruct` to
  the beneficiary.
- **Refund (brick zone, tolerant).** The refund:
  1. pays each `refunds` entry's fee in kind, best-effort, unless the caller is
     the owner or the status is `UNBOUNDED`;
  2. sweeps that entry's asset;
  3. sweeps every rule input, fee-free;
  4. sweeps the caller's list.

  All transfers are raw calls that tolerate failure. Malformed indices are
  skipped. For a token entry, `_tryPay` sends `held − fee` to the owner first
  and pays the fee only when that transfer succeeded, or when nothing is left
  beyond the fee. An owner a token blocks therefore never pays out a fee on
  every call. ERC1155 follows the same order, paid in kind on the entry's id.
  Native needs no such order: the rest rides the `selfdestruct`.

- **Owner route.** `_ownerRoute` reads ERC721 ownership tolerantly, so a token
  the owner's route burns needs no revoke and doesn't revert.
- **Default leaf.** It makes deposits recoverable by the owner on any chain the
  tree doesn't cover. A tree without one leaves such deposits unrecoverable
  (§9.2). The tree's `overrides` lists the chains whose own leaf names another
  owner; there the default leaf reverts `Overridden`, so the main owner can't
  take funds that belong to that chain's owner. Those chains are refunded
  through their own leaf. The list is committed in the default leaf's node, so a
  caller can't shorten it; a list given with a chain leaf changes its node and
  fails the proof.

---

## 5. IntentRouter

The constructor takes the chain's `EphemeralFactory`, stored as an immutable.

`executeIntent(intent, signature, router, routes, contexts)` is payable. It runs
these steps:

1. `lock.enter()`: the shared intent lock, held by the factory (§4).
2. Keeper gate, `chainId == block.chainid`, then `start` and `deadline`.
3. Signature over the EIP-712 digest under `IntentRouter`/`2`: ECDSA first (EOAs
   and EIP-7702 accounts), then ERC-1271. The intent stays in calldata
   throughout: the router keeps no memory copy of it.
4. A `STANDING` intent with neither interval nor count is rejected `MALFORMED`
   if any rule has inputs or fees. Otherwise a keeper could repeat it in one
   block until the allowance runs out.
5. The record is written (`Exhausted`, `NotYet`).
6. `evaluate` runs with `holder = owner`, `pull = true` and `value = msg.value`.
   A non-OK status reverts `Rejected(status)`.
7. `lock.exit()`.
8. Any native balance left goes back to `msg.sender`.

Tokens move only from the owner:

- fees, which are `transferFrom` straight to the keeper;
- input pulls into the router, for exactly the consumed amount less the fee;
- direct handoff pulls.

During the transaction the router holds the pulled inputs and approves the
EnsoRouter for exactly those amounts.

- **Router choice.** The EnsoRouter is the committed `constraints.router`, or
  the keeper's `router` argument when none is committed.
- **Handoff after a route.** It takes the router's own balance, so the route
  must deliver back to `IntentRouter`.
- **Native.** Native inputs and native fees revert `UnsupportedAsset`. Native
  outcomes are supported.
- **Shared records.** Intents an owner signs with the same nonce share a record,
  so they form one cancellation group. `cancel(nonces)` marks each one terminal,
  including nonces that haven't been used yet.

---

## 6. Guardians

**Interface.**

- `accept(intentHash, owner, keeper, token, amount, obligation, context)`,
  payable. It takes the asset from the caller against the obligation and returns
  a receipt.
- `Accepted(receipt indexed, intentHash indexed, caller indexed, owner, keeper, amount, obligation)`.
- `level()` is FORWARD, BONDED or FRONTED. Only FORWARD exists.
- Anyone may call `accept`. A record counts only when `caller` is the intent
  address or the router of `intentHash`.
- `owner` is authenticated only when the caller is the IntentRouter. An intent
  address's owner is a field of a leaf anyone can build. A guardian that acts on
  the owner's account must accept calls from the IntentRouter alone.

**`BridgeGuardian`** is FORWARD over CCTP V2, Across and Relay.

- **Structure.** It is non-upgradeable, has no admin, and its per-chain
  configuration is fixed at construction. Nothing rests in it.
- **Call value.** It charges no native fee and reverts `UnexpectedValue` for any
  call value.
- **Context.** `abi.encode(uint256 value, bytes32 method, bytes params)`.
  `value` is always 0 here and is ignored. A committed method must match;
  otherwise the keeper chooses.
- **Receipts.** A receipt is the running count of acceptances, so `accept`
  writes no slot per receipt. `status` answers `PENDING` for 1 to the count and
  `NONE` otherwise. A receipt is unique per guardian only.
- **Zero amounts.** `amount == 0` reverts `ZeroAmount`, after the method's own
  checks.
- **Destination tables.** Each method's destinations are keyed by Enso chain id
  and hold what that bridge needs to reach the chain, EVM or not. CCTP and
  Across take a recipient and token as a 32-byte word: a 20-byte value is
  left-padded, a 32-byte one taken as is, and any other length reverts
  `UnsupportedEncoding`. Relay compares the committed bytes with the order's
  exactly.
- **CCTP.**
  - Params are `(uint256 maxFee, uint32 minFinalityThreshold, Subsidy subsidy)`.
  - The input must be the local USDC.
  - The destination must be in the table, which holds its Circle domain and its
    native USDC as a 32-byte word (an EVM address padded, a Solana mint as is).
    The delivered token's word must equal it (`WrongDeliveredToken`). The
    recipient's word is the mint recipient; on Solana CCTP mints to a token
    account, so the template commits that account, not the wallet.
  - The burn is the handed amount plus any subsidy fee. The burn less `maxFee`
    must be at least `minAmount`. USDC has the same decimals on both sides, so
    the burn and the floor share units.
  - `destinationCaller` is 0, so anyone may relay the attestation.
  - CCTP has no refund path and no depositor-signed amendment, so the CCTP leg
    has no counterpart to Across's refund checks.
- **Across.**
  - The destination must be in `acrossDestinations`, the chains with an Across
    SpokePool, set at construction (`UnsupportedDestination`). Across refunds an
    unfilled deposit through the destination's SpokePool, so a deposit to a
    chain without one could never be refunded. The local chain is not listed.
    The table maps Enso's chain id to Across's own, which the deposit names: the
    same for an EVM chain, its own number for one that isn't (Solana's is
    `34268394551451`).
  - There is no token list. The obligation commits the delivered token, and any
    token is deposited to a listed destination. A token no relayer serves
    expires and refunds the depositor, the owner.
  - Params are `(uint256 outputAmount, uint32 fillDeadline, Subsidy subsidy)`.
  - The depositor (who receives Across refunds) is `obligation.refund`. It must
    be non-zero and must not be the caller (`RefundToCaller`), because a refund
    to the intent address would trigger the rule again.
  - The depositor must be the owner passed to `accept` (`RefundNotOwner`). The
    SpokePool's `speedUpDeposit` lets the depositor sign a lower output and a
    new recipient, which relayers may fill against, so whoever holds the
    depositor role controls the delivery.
  - `minAmount` and `outputAmount` both count in the delivered token's units,
    and `outputAmount` must be at least `minAmount` (`BelowMinimum`). A template
    bridging across a decimals gap scales its floor with a term. The guardian
    holds no decimals: the output token is on another chain, so an unscaled
    floor and a scaled one look the same to it. The SDK lint
    `handoff-floor-units` checks the scale off-chain, from decimals read on each
    chain, when a template is loaded. The guardian also can't cap the output at
    the deposit: an output the deposit can't cover goes unfilled and refunds the
    owner after `fillDeadline`, a delay the keeper can cause but no loss.
  - `fillDeadline` must not be after the obligation's deadline
    (`DeadlineTooLate`), and must be at least 30 minutes ahead
    (`DeadlineTooEarly`).
  - Every deposit names no exclusive relayer and no exclusivity, so any relayer
    may fill it from the first block.
  - **The band.** The keeper chooses `outputAmount` at or above the floor. The
    deposit's value above the output goes to whichever relayer fills it. A
    keeper that also relays competes for it with every other relayer.
- **Relay.**
  - A Relay deposit commits on-chain only to `(depositor, token, amount, id)`.
    The id is the domainless EIP-712 struct hash of a Relay settlement order
    (version `"v1"`, `RelayOrders.ORDER_TYPEHASH`). Relay's Oracle credits the
    deposit to the solver that signed that order, after a fill matching it or
    after a refund reaching that refund's `minimumAmount`. The keeper's params
    are the order from Relay's quote, `abi.encode(RelayOrders.Order)`; the
    guardian checks it against the obligation, recomputes its id, and deposits
    `amount` with `depositErc20(obligation.refund, input, amount, id)`.
  - `relayChains` maps a chain id to the keccak of its Relay chain slug and of
    the `extraData` Relay's orders carry there: `abi.encode(fillContract)` on an
    EVM chain, empty on Solana, Bitcoin and Atlas. A zero slug means unlisted.
    The local chain must be listed, and the depository set, or the method
    reverts `UnsupportedMethod`. The destination must be listed and must not be
    the local chain (`UnsupportedDestination`).
  - The depositor is `obligation.refund`, held to the owner as for Across
    (`RefundToCaller`, `RefundNotOwner`).
  - The order must have (`InvalidOrder` otherwise):
    - version `"v1"`, and no fees;
    - solver `RELAY_SOLVER` (`0xf70d…dbef`, the solver Relay's quotes name) on
      solver chain `"base"`, both constants. Relay's quotes leave refund
      minimums at zero, so a solver the keeper chose could pay a refund of
      nothing and be credited the deposit. Relay rotating or adding a solver
      makes its handoffs revert until the guardian is redeployed; deposits stay
      at the intent address;
    - exactly one input, paying the local slug, the handed token and exactly the
      handed amount;
    - at least one refund, each either on the local chain to `obligation.refund`
      in the handed token, or on the destination to `obligation.recipient` in
      the delivered token, with that chain's `extraData`. Relay's quotes list
      both;
    - an output on the destination slug with exactly one payment, to
      `obligation.recipient` in `obligation.token`, no calls, with the
      destination's `extraData`.
  - Local addresses in an order must be exactly their 20 bytes, and the
    destination's recipient and currency exactly the committed bytes; a padded
    word is another order and is refused. Relay names a Solana account or mint
    by its 32-byte key, and a Bitcoin address, and BTC itself, by the witness
    version byte and program, so a template commits those bytes. On Atlas a
    recipient is a 20-byte address, and Relay names USDT `"1"` but hashes it as
    16 bytes, the number as a big-endian `uint128`. Relay also accepts legacy
    Bitcoin addresses (P2PKH, P2SH), whose encoding in an order we haven't
    reproduced; a template shouldn't commit one.
  - The payment's `minimumAmount` must be at least the obligation's
    (`BelowMinimum`), in the delivered token's units. The output deadline
    follows Across's `fillDeadline` rules (`DeadlineTooLate`,
    `DeadlineTooEarly`). Relay quotes a deadline about a week out, so a Relay
    handoff needs an obligation deadline at least that far.
  - The guardian leaves `salt`, `expectedAmount`, and the refunds'
    `minimumAmount` and `deadline` to the order. Relay's solver signs the order,
    so these are Relay's own: the keeper can't change one without changing the
    id the signature covers.
  - The input must equal the handed amount, so a deposit landing before the
    keeper's transaction voids the quote and the keeper requotes. A Relay
    handoff takes no subsidy, and only ERC-20 inputs.
  - Trust: delivery rests on Relay's Oracle and Allocator, as Across's rests on
    its relayers and dispute window and CCTP's on Circle's attestation. The
    Oracle checks a fill against the output's minimum, but a refund only against
    the refund's own, which is zero: refunds rest on Relay's solver paying them
    in full.
  - The order is decoded from the calldata context (`RelayOrders.decode`), not
    from the memory copy of params: the memory decoder of the nested struct is
    too deep for the stack once inlined. `accept` has already decoded the
    context, so its params offset and length are in bounds.
- **Subsidies.** A subsidy `(payer, fee, minAmount, nonce, deadline, signature)`
  lets someone other than the owner pay the bridge's fee (the Across relayer, or
  Circle's fast-transfer fee), so a template can set the floor to the consumed
  amount and still be delivered (1:1 delivery).
  - A zero fee pays nothing and the other fields are ignored.
  - Otherwise the handed amount must be at least `minAmount` (`BelowSubsidy`),
    and the guardian pulls `fee` of the input token from `payer` through
    Permit2's `permitWitnessTransferFrom`, at the canonical Permit2 address, and
    deposits or burns `amount + fee`.
  - The payer signs a floor, not the amount: a rule that drains hands over the
    whole balance at execution, so a deposit landing before the keeper's
    transaction, even one unit, would otherwise void the signature. A larger
    amount costs the payer nothing, since the fee is fixed and the signed
    `outputAmount` or `maxFee` bounds the bridge call. The floor stops the owner
    shrinking the balance before the run, through an owner refund and a token
    re-deposited to keep the rule executable, and taking the fee: an unfillable
    Across deposit refunds it to the owner, and CCTP mints what Circle doesn't
    charge to the recipient. Across's `outputAmount` stays fixed, so a keeper
    delivering 1:1 against a `CONSUMED` floor sets it a little above the balance
    it signs for.
  - The witness is the bridge call, with `caller = msg.sender`. The recipient
    and output are the 32-byte words the bridge takes, and `chainId` is Enso's:
    - Across:
      `Deposit(caller, intentHash, refund, recipient, chainId, output, minAmount, outputAmount, fillDeadline)`.
    - CCTP:
      `Burn(caller, intentHash, recipient, chainId, minAmount, maxFee, minFinalityThreshold)`.
      The delivered token is fixed by `chainId`.
  - `accept` is permissionless and its `intentHash` is the caller's claim, so
    the binding to `msg.sender` is what stops a copied signature being spent
    through another caller. The other fields tie the fee to this one call.
    Permit2 supplies the nonce and expiry.
  - The fee is pulled after the handed amount, and only after the method's
    checks have passed.
  - Whatever of the fee the bridge doesn't take goes to the user: Across refunds
    an unfilled deposit, fee included, to the depositor (the owner); CCTP mints
    the burn less the fee Circle actually charges to the recipient. The payer's
    leftover is lost to the user, which is the fail-safe direction.
  - `Subsidized(receipt, payer, fee)` follows `Accepted`.
- **Settlement.** `settle` reverts and receipts stay `PENDING`. FORWARD means
  delivery is the bridge's responsibility alone.

---

## 7. Deployment

`IntentDeployment` is the base for every deployer:

- It deploys through the canonical CREATE2 deployer (`0x4e59…956c`), calling it
  directly with `salt ‖ initCode`. On OP-stack forks, forge's salted `new`
  deploys from the sender instead.
- Deployment is skipped when code already exists at the predicted address. The
  script then requires code at that address.
- zkSync is refused, and so is any chain without the CREATE2 deployer.
- Forge deploys the linked libraries (`IntentEvaluator`, `IntentHash`) through
  the same deployer with salt 0. `_requireLinked` checks that each library's
  predicted address appears in the creation code and has code.

Addresses:

| Contract           | Salt                 | Address                                                              |
| ------------------ | -------------------- | -------------------------------------------------------------------- |
| `EphemeralFactory` | `"EphemeralFactory"` | the same on every chain                                              |
| `IntentRouter`     | `"IntentRouter"`     | the same on every chain                                              |
| `IntentCounter`    | `"IntentCounter"`    | the same on every chain                                              |
| `BridgeGuardian`   | `"BridgeGuardian"`   | per chain: the constructor arguments are this chain's `BridgeConfig` |

The router's init code includes the factory's predicted address, so the router's
address depends on the factory's. `IntentRouterDeployer` requires the factory to
be deployed first.

`BridgeConfig` holds the CCTP table (domain and native USDC), the Across chains
(chain id and SpokePool; Across's id for each is its chain id) and the Relay
chains (chain id, slug and extraData, from Relay's chains API and live quotes),
which also list Solana, Bitcoin and Atlas as destinations. Neither Across nor
Relay needs a token list. Each guardian takes every other listed chain as a
destination of its method; Relay's table includes the local chain, which its
orders name too. A new destination means a new guardian. Before deploying,
`_checkLocal` checks on-chain:

- the messenger's local domain;
- a non-zero burn limit for USDC;
- the SpokePool's `chainId`;
- code at the Relay Depository and at the local fill contract its extraData
  names.

After deploying, the deployer reads every CCTP, Across and Relay destination
back from the guardian.

`IntentDeploymentsWriter` forks every `rpc_endpoints` entry. It lists each chain
where the factory is deployed, and writes `deployments.json` into the intent
SDK, including each guardian's CCTP destinations. The SDK's `verifyDeployment`
reads them back from the guardian. The scripts read the chain id through the
`getChainId` cheatcode, never `block.chainid`: with `via_ir` the optimizer may
reuse a `chainid()` read from before a fork switch.

Because CREATE2 commits to the init code, code at a predicted address is this
build's code. The executor's creation code also fixes every intent address,
because the address is derived from the executor's init code. Any change to the
executor or the evaluator changes these addresses, so it must land before
anything is funded.

---

## 8. Decisions on record (not findings)

- **Static refusals refund at once, open to anyone, fee paid.** `MALFORMED`,
  `UNSUPPORTED` and `CUSTODIAL` come before the keeper gate. Such a leaf can
  never run, so its funds go back immediately.
- **`EXHAUSTED` refunds with fee.** It comes after the keeper gate, so only an
  eligible caller triggers it. After a `ONCE` executes, a later deposit is
  refunded rather than stranded.
- **`UNBOUNDED` refunds without the fee.** The refusal depends on what is at the
  address, which a caller can steer with a deposit.
- **The owner is an authority**, as in the v2 note's §2: they can refund or
  re-route at any block, and the keeper's only commitment point is inclusion.
  Owner routes are unvalidated.
- **`ROUTE_NONE` ignores keeper bytes.** Such rules move funds only to fees and
  committed handoffs.
- **The template chooses how much a handoff takes** (§3.8): what the rule moved
  (`HANDOFF_OUTPUT`) or the whole balance (`HANDOFF_BALANCE`). The frame never
  decides it, and the keeper never does. Under `HANDOFF_OUTPUT` a balance of the
  handed asset that no active rule consumes stays at an intent address, for its
  own rule, a refund, or the deadline. The router's whole balance counts as its
  route's output, since the router holds no one's funds.
- **The keeper's messaging-fee value never reaches the owner.** It is either
  forwarded to guardians in full or returned to the caller (§3.12).
- **Every term an active rule references must be computable before execution**
  (§3.4). A reverting view or a division by zero in any group of an active rule
  fails the execution. This is liveness only.
- **Counter windows are aligned to the epoch; lifetime windows to `start`.**
- **`record()`'s return value is unused.** The verdict is read earlier in the
  same call. Only the executor can write its own entry. A root executes at most
  once per transaction: the lock prevents a nested execution, and the executor's
  address keeps its nonce until the end of the transaction (EIP-6780), so a
  second, sequential `CREATE2` of the same root collides and reverts.
- **`DRAIN` on the router path pulls the owner's whole wallet balance** of the
  asset and never reads the allowance. A short allowance reverts the pull, which
  is liveness only. The owner signs the `DRAIN` code.
- **A zero `keeper` means anyone may execute.** The outcome bounds are then the
  owner's only protection. The SDK lints `keeper-zero`.
- **No split above a bridge limit.** `DRAIN` hands the whole holding in one
  bridge call. A holding above CCTP's per-message burn limit never executes; the
  owner refunds or routes it.
- **One fee per execution.** An `EXACT` rule pays its fee on every run, so a
  deposit consumed in several runs pays several fees.
- **An Across output above the deposit is accepted.** The guardian holds no
  decimals, so it can't cap the output. No relayer fills such a deposit, and
  Across refunds the owner after `fillDeadline`: a delay the keeper can cause,
  no loss.
- **`MATCH_ALL` couples its rules.** Every active rule runs in one execution, so
  one that can't (a guardian refusing its context, a reverting read) reverts the
  others too. A small deposit of another rule's input activates that rule.
- **The owner controls its address on every chain.** Owner arms, refunds and the
  Across depositor use the leaf's owner on its own chain. A smart-account owner
  missing on a chain needs a per-chain owner there (the SDK's `owners`). The SDK
  lists each such chain in the tree's `overrides`, so the default leaf never
  gives the main owner that chain's deposits.
- **A committed route needs no outcome bound.** The owner signed its bytes. The
  keeper still chooses the block.
- **Stray tokens wait.** With no active rule the keeper can't execute, so a
  token that is no rule's input waits for the owner's refund, a later qualifying
  deposit, or the deadline refund.
- **Across slow fills.** Deposits name no exclusivity, so anyone may request a
  slow fill, which pays the deposit's input less the LP fee whatever the output.
  A subsidized deposit's input is the handed amount plus the fee, so a slow fill
  still delivers the handed amount while the fee covers the LP fee.
- **A subsidy signs a floor on the handed amount.** Deposits arriving before the
  keeper's transaction leave the signature valid. Across's `outputAmount` is
  still fixed, so deposits that push the `CONSUMED` floor past it fail the run
  (`BelowMinimum`) until the keeper requotes. Liveness only.
- **Same-transaction `SELFDESTRUCT`.** An address is reused because its executor
  is created and destroyed in one transaction (EIP-6780). A fork that removed
  that exemption would leave each address able to run once; there is no guard
  for it.

---

## 9. Where we want attention

1. **Brick-zone gas.** The prologue decodes and hashes the whole leaf, and
   `_refund` walks the refund list and every rule's inputs. An intent large
   enough to exceed the block gas limit on those paths could never be refunded.
   Nothing on-chain bounds its size.
2. **Uncovered chains.** Without a default leaf, a deposit on a chain the tree
   doesn't cover reverts `InvalidProof` for everyone, owner included. The SDK
   requires a template's `default` leaf; a tree built by other means may lack
   one.
3. **The custody test is structural.** It accepts any post-state lower bound
   with a positive pre-state floor. That includes bounds on a third party's
   balance, or on a view the keeper's route can move. What the bound measures is
   the SDK lint's job. Review whether the test lets a keeper route through with
   a bound that protects nothing.
4. **Inflows a route triggers.** A `DELTA` outcome bound is the account's net
   change over the execution, so it can't tell who paid. A keeper route can
   trigger a payment the account is already owed, on either carrier: completing
   a pending CCTP mint or an Across fill to the account, or any payout owed to
   it. The lock (§4) removes the case of running another intent inside the
   route. Under the router, a `DELTA` bound reads the owner's whole account. The
   mitigation is an SDK lint rejecting a `DELTA`/`POST_VIEW` bound on an account
   an outside party can credit (§11).
5. **Steering a refund.** A caller who can move a pre-state input to the floor
   (a `PRE_VIEW` of a pool, a spot oracle) can make the runtime custody test
   fail. The result is `UNBOUNDED`, which pays no fee but still refunds: the
   owner's cost is a fresh deposit. The same holds for a deposit that makes a
   keeper-routed rule's bound non-positive.
6. **The freeze step and memoization.**
   - `_freeze` must compute exactly what later steps read: the fee candidate it
     primes must be the one `_payFees` picks.
   - Scoped memos must stay per rule.
   - No post-state term may be cached before the post phase.
7. **Approvals.**
   - ERC20: `forceApprove` the exact amount, then revoke.
   - ERC721: approve the one token id, and revoke only if it is still held.
   - ERC1155: approval for all only with a committed router.
   - The frame's ERC20 approval check.
   - Whether any route shape can leave an approval in place that outlives the
     holder.
8. **The messaging-fee reserve.** The keeper's value must never be spent as the
   owner's, and the owner's must never be returned as the keeper's. Check every
   native read in the evaluator, the executor's `_returnValue` ordering, and the
   reset on the `UNBOUNDED` path.
9. **Context first word.** Every guardian receives contexts whose first word the
   evaluator has already read as the fee. A guardian that decodes the context
   differently would misread its parameters.
10. **Lock ownership.** The holder model assumes no route can make the factory
    or the router call `exit()` on its behalf.
11. **Factory transient context.** The chunked `tstore`/`tload`, the
    canonical-offset check, and handing the executor the caller's raw encoding
    to decode.
12. **EIP-712.** The type strings, the alphabetical order of referenced types,
    and nested arrays of structs and bytes. `hash.t.sol` pins a digest and a
    leaf produced by viem for an intent that populates every field.
13. **`IntentRecord` arithmetic.** Window anchoring, the terminal check order,
    and that `start ≤ now` is enforced before `block.timestamp - start`.
14. **`BridgeGuardian` parameters the keeper controls.** CCTP `maxFee` and
    finality; Across `outputAmount` and `fillDeadline`; the subsidy on either;
    the whole Relay order. None should let the keeper deliver below `minAmount`,
    change the recipient, or redirect a refund. A subsidy should never let
    anyone spend a payer's fee on a bridge call the payer didn't sign for. For
    Relay: that `RelayOrders.id` is Relay's `getOrderId` for every order the
    guardian accepts (type strings, referenced-type order, arrays of structs and
    of bytes), and that no order field the guardian leaves to the keeper changes
    who is paid or how much.
15. **Lint suppressions.** Each `forge-lint` disable states its reason. The
    evaluator disables `calls-loop` and `require-revert-in-loop` library-wide:
    every loop runs over committed lists, and any revert aborts the whole
    execution. Check that each reason holds.

---

## 10. Tests

Unit tests:

- **`test/unit/concrete/wallet/ephemeralIntentExecutor/`:**
  - `route.t.sol`: keeper and committed routes, floor, `EXACT`, the exclusivity
    handover, address reuse.
  - `constrained.t.sol`: every `UNSUPPORTED`, `CUSTODIAL` and `UNBOUNDED`
    refusal, statically and at runtime; a routed rule without inputs; a
    post-state comparison beside a bound.
  - `pair.t.sol`: thresholds, matching, fee candidates, one token under two
    indices, one holding listed twice under different encodings and a refund
    entry listed twice (`MALFORMED`), a keeper route beside a committed route
    (`MALFORMED` under `MATCH_ALL` only), an ERC721 floor on the committed token
    id, and a route that burns its ERC721 input.
  - `terms.t.sol`: oracle value floor, staleness, post-view floor, counters, and
    a pre-state view fixed before a committed route.
  - `handoff.t.sol`: amount, context, level, `EXACT`, a handoff minimum fixed
    before a keeper route, a keeper route bounded only by its handoff
    (`CUSTODIAL`), its floor measured before the handoff (a route keeping the
    output reverts `PredicateFailed`), a keeper route that leaves another rule's
    holding in place, two handoffs of one asset (`MALFORMED`), and messaging
    fees: the fee forwarded from the context word, the owner's native never
    forwarded, unspent value reverting, and the value returned to the caller on
    refund.
  - `lifetime.t.sol`: once, scheduled, counted, unrecorded standing, and two
    leaves on one chain keeping separate records.
  - `owner.t.sol`: owner refund and route; a zero owner gets no owner arms.
  - `refund.t.sol`: deadline refunds, refund-only chains, the default leaf and
    its `Overridden` chains, a shortened list or a list given with a chain leaf
    (`InvalidProof`), an ERC1155 refund fee paid in kind and an ERC721 refund
    fee (`MALFORMED`), proofs, two-chain trees.
- **`test/unit/concrete/wallet/keeperWallet/receive.t.sol`:** `KeeperWallet`
  accepts single and batch ERC1155 transfers.
- **`test/unit/fuzz/wallet/ephemeralIntentExecutor/refundNeverReverts.t.sol`:**
  the refund arm never reverts for fuzzed inputs and sweep lists, and a bad
  proof only ever reverts `InvalidProof`.
- **`test/unit/concrete/factory/ephemeralFactory/`:** domain, init code,
  canonical encoding, empty context outside a construction, reentry, only the
  lock's holder releasing it, records keyed by writer and leaf, address
  derivation.
- **`test/unit/concrete/router/intentRouter/`:** `EXACT` and `DRAIN` pulls,
  lifetimes, the standing-unbounded rejection (inputs or fees), attestation and
  custody refusals, signatures, window and chain, keeper exclusivity, handoff
  with fee value, unspent call value reverting, a route that executes an intent
  address reverting `Locked`, cancel, and the golden-vector `hash`.
- **`test/unit/concrete/intent/bridgeGuardian/`:** every CCTP and Across check
  against mocks, including any token being deposited to a listed Across
  destination, an unlisted or local Across destination refused (also with method
  zero, where the keeper picks the bridge), a floor in the delivered token's
  units across a decimals gap, `DeadlineTooEarly`, `RefundNotOwner`, no
  exclusive relayer, `ZeroAmount`, `UnexpectedValue`, the `Accepted` fields and
  receipts counting up. Subsidies run against Permit2 etched at its canonical
  address. For Across: a 1:1 deposit topped up by the fee, a signature for
  another caller or another deposit (`InvalidSigner`), a replayed nonce, handed
  amounts at and above the signed floor, one below it (`BelowSubsidy`), and a
  lowered floor (`InvalidSigner`). For CCTP: a burn topped up to cover `maxFee`,
  a fee short of it (`BelowMinimum`), a signature for another caller, a higher
  `maxFee` or another recipient (`InvalidSigner`), and the same floor checks.
  `test/utils/Subsidies.sol` signs them. `Relay.t.sol` runs an order from a live
  Relay quote: `RelayOrders.id` equals the quote's `orderId`, the guardian
  deposits against it with the owner as depositor, and the fields left to the
  order (salt, expected amount, refund minimums and deadlines) are accepted.
  Each other field changed alone is refused: another version, another solver or
  solver chain, fees, two inputs, the payment's chain, token or amount (a
  deposit landing first), no refund, a refund to the keeper, crossed between
  owner and recipient, in another token, on a third chain or through another
  contract, the output's chain, two payments, a payment to the keeper, a padded
  recipient, another delivered token, destination calls, another fill contract;
  then the floor, both deadline checks, an unlisted or local destination, a
  chain without Relay, and the owner refund checks. Live Solana, Bitcoin and
  Atlas quotes recompute to their `orderId`s from the committed bytes and are
  deposited; an EVM fill contract in a Solana order, a committed recipient
  padded to 32 bytes, and Atlas USDT committed as a 32-byte word, are refused.
  For non-EVM CCTP and Across: a burn to a Solana key with its domain, a deposit
  naming Across's Solana id, and a recipient longer than 32 bytes
  (`UnsupportedEncoding`). Also `uda.t.sol`, a deposit-address template end to
  end (USDC via CCTP, USDT via Across, both in one execution, and a subsidized
  1:1 Across leg whose payer signs for the intent address and the intent's id,
  run as signed and with a unit of dust landing first). On that template it also
  covers two rules naming one handoff or comparing one balance change
  (`MALFORMED`), a handoff minimum of zero, and the refund order against an
  owner the token blocks (`MockBlockingERC20`, a token with a blocklist as USDC
  and USDT have). A keeper swap then runs through the guardian to Across: the
  whole route output is deposited, a route that keeps the output and hands one
  unit reverts on the swap floor though its declared output meets the
  guardian's, and the handoff alone is no bound (`CUSTODIAL`). With the handed
  asset already at the address, an `OUTPUT` handoff takes only the route's
  output and the rest stays, under either frame; a direct rule for that asset,
  listed first, hands its own; a `BALANCE` handoff takes the held asset too,
  under either frame; and an unknown mode is `MALFORMED`.

Forge runs each top-level test call as its own transaction here, so transient
storage doesn't persist between calls in a test. The lock test runs its sequence
inside one call.

Fork tests:

- **`test/fork/intent/BridgeGuardian.t.sol`** deploys the guardian with its own
  deployer on Base and Ethereum forks. It runs `accept` against the live
  TokenMessengerV2 and SpokePools, and asserts the emitted `DepositForBurn` /
  `FundsDeposited`, the burn or escrow, and that nothing is left in the
  guardian. A subsidized USDT deposit on Ethereum and a subsidized fast CCTP
  burn on Base run through the live Permit2. This covers the source chain only.

Off-chain, the intent SDK's suite runs the deployed `IntentEvaluator.check`
against the SDK's port, and compares `IntentRouter.hash` and
`EphemeralFactory.getAddress` with the SDK's own derivations. It also signs a
subsidy for each method with the SDK's typed data and has `BridgeGuardian`
accept it through Permit2. It checks `relayOrderId` against a live quote's
`orderId`, and has `BridgeGuardian` deposit a Relay order against the SDK's id.

---

## 11. Open items

- **SDK controls behind §9.1, 9.3 and 9.4:** a bound on leaf size, lint rules on
  what custody bounds measure, and a lint rejecting `DELTA`/`POST_VIEW` bounds
  on accounts an outside party can credit.
- **SDK interface.** The SDK must follow the current `Accepted` ABI and topic,
  the context's leading value word, the CCTP and Across params with their
  subsidy, the Relay order, handoff minimums in the delivered token's units, and
  the router and factory addresses.
- **Relay fork test.** No fork test runs a deposit into the live Relay
  Depository yet, and no order is checked against a fill on a destination.
- **Relay order format.** Relay's SDK already defines a second order format
  (`ORDER_V2_EIP712_TYPES`); the guardian accepts `"v1"` only. Quotes come from
  `POST /quote/v2` until it is retired on 2027-02-23; `/quote/v3` needs an API
  key and returns the order with `includeProtocolData`.
- **Tempo.** Deployment there is untested: anvil cannot estimate gas on a fork.
  Dry-run against the live RPC first.
- **Codecs.** The backend and alpha-scanners codecs must move to this format
  before anything is funded or signed.
