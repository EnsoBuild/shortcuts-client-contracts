// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.28;

import { IEnsoRouter, Token, TokenType } from "../interfaces/IEnsoRouter.sol";
import { IEphemeralFactory } from "../interfaces/IEphemeralFactory.sol";
import {
    Asset,
    Codes,
    Constraints,
    Consume,
    Fee,
    Handoff,
    Input,
    Intent,
    Predicate,
    Refund,
    Rule,
    Source,
    Term,
    View
} from "../interfaces/IIntent.sol";
import { IIntentCounter } from "../interfaces/IIntentCounter.sol";
import { IIntentGuardian, Level, Obligation } from "../interfaces/IIntentGuardian.sol";
import { IIntentOracle } from "../interfaces/IIntentOracle.sol";
import { IntentRecord } from "./IntentRecord.sol";
import { IERC1155 } from "openzeppelin-contracts/token/ERC1155/IERC1155.sol";
import { IERC20, SafeERC20 } from "openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC721 } from "openzeppelin-contracts/token/ERC721/IERC721.sol";

/// How the calling contract holds the intent's funds.
struct Run {
    bytes32 id; // intentHash: the EIP-712 digest under the executing contract's domain
    bytes32 record; // counter key: the tree root (ephemeral) or the digest (router)
    address holder; // whose balances the intent constrains: the intent address, or the owner
    address owner; // account 1
    bool pull; // router: inputs are pulled from the holder into this contract before use
    address caller; // the executing keeper, paid the rule fees
    address records; // the ephemeral factory holding this executor's record; address(0) = caller keeps it
    address router; // keeper's router, used only when the constraints name none
    bytes[] routes; // keeper bytes per rule, used only by ROUTE_KEEPER rules
    bytes[] contexts; // keeper context per handoff; its first word is the handoff's share of `value`
    uint256 value; // the keeper's call value: messaging fees, all forwarded to guardians
}

/// @title IntentEvaluator
/// @notice Evaluates version 2 constraints. Linked into EphemeralIntentExecutor and IntentRouter and
///         run by delegatecall, so every approval, transfer and call is made as the calling contract.
/// @dev This version executes no attestation: intents with attested predicates or sources, or trace
///      patterns, are reported UNSUPPORTED. Rules that leave the keeper's route unchecked are
///      reported CUSTODIAL. Callers refuse both.
// Evaluating constraints is loops of external reads and calls over committed lists, and any revert
// aborts the whole execution with nothing partially applied.
// forge-lint: disable-next-item(calls-loop, require-revert-in-loop)
library IntentEvaluator {
    using SafeERC20 for IERC20;

    uint8 internal constant OK = 0;
    uint8 internal constant MALFORMED = 1;
    uint8 internal constant UNSUPPORTED = 2;
    uint8 internal constant CUSTODIAL = 3;
    uint8 internal constant EXHAUSTED = 4; // used up or cancelled (ephemeral records)
    uint8 internal constant UNBOUNDED = 5; // a keeper-routed rule's bound isn't positive at this pre-state

    error NotKeeper();
    error TooEarly();
    error NotYet();
    error NotExecutable();
    error NoRouter();
    error Overflow();
    error DivisionByZero();
    error Stale(uint16 source);
    error ViewFailed(uint16 view_);
    error WrongLevel(uint16 handoff);
    error PredicateFailed(uint16 rule);
    error FrameViolation(uint16 asset);
    error ApprovalLeft(address token, address spender);
    error UnsupportedAsset(uint16 asset);
    error WrongValue(); // the handoffs' context values don't add up to the keeper's call value

    /// Transient: the keeper's call value not yet forwarded. It sits in the calling contract's
    /// native balance but is never the holder's, so native reads of the calling contract leave it out.
    bytes32 private constant RESERVED_SLOT = keccak256("enso.intent.evaluator.reserved");

    struct State {
        uint256[] held; // per asset: pre-state holding, read for rule inputs only
        bool[] present; // per asset: a present input of an active rule
        uint256[] consumed; // per asset: what active rules consume; includes a rule fee paid in it
        bool[] active; // per rule
        bool[] post; // per term: depends on post-state
        bool[] scoped; // per term: depends on CONSUMED_VALUE
        int256[] memo;
        bool[] known;
        int256[][] scopedMemo; // per active rule
        bool[][] scopedKnown;
        uint256[] deltaPre; // per term: pre balance for DELTA terms
        bool postPhase;
        bool[] accepted; // per handoff
        uint256[] framePre; // per asset: holder balance before execution, read under the strict frame
        uint256[][] output; // per routed rule, per asset it hands off: what its route left
        uint256[] fees; // per rule: fee paid
        uint16[] feeAsset; // per rule: the candidate paid; Codes.NONE when none
        address router;
        address[] grantedToken;
        address[] grantedSpender;
        uint256 granted;
    }

    // ---------------------------------------------------------------------------------------------
    // Static check
    // ---------------------------------------------------------------------------------------------

    /// @notice Static validation. Never reverts: every index is bounds-checked, so a malformed
    ///         committed intent reports MALFORMED instead of bricking a refund decision.
    function check(Intent memory intent) public pure returns (uint8) {
        if (intent.version != Codes.VERSION) {
            return UNSUPPORTED;
        }
        Constraints memory c = intent.constraints;
        if (c.lifetime.kind > Codes.STANDING || c.frame > Codes.FRAME_STRICT || c.matching > Codes.MATCH_FIRST) {
            return MALFORMED;
        }
        if (c.patterns.length > 0) {
            return UNSUPPORTED; // trace facts are attestation-only
        }
        for (uint256 i; i < c.sources.length; ++i) {
            Source memory s = c.sources[i];
            if (s.kind == Codes.ATTESTED) {
                return UNSUPPORTED;
            }
            if (
                s.kind > Codes.ATTESTED
                    || ((s.kind == Codes.ORACLE || s.kind == Codes.GUARDIAN) && s.config.length < 32)
            ) {
                return MALFORMED;
            }
        }
        if (c.assets.length + c.views.length > 256 || c.handoffs.length > 256) {
            return MALFORMED; // asset, view and handoff sets are tracked as bitmasks
        }
        for (uint256 i; i < c.refunds.length; ++i) {
            Refund memory refund = c.refunds[i];
            if (refund.asset >= c.assets.length) {
                return MALFORMED;
            }
            // One token can't pay a fee in kind and be returned as well.
            if (c.assets[refund.asset].kind == Codes.ERC721 && refund.fee > 0) {
                return MALFORMED;
            }
        }
        if (!_unique(c, intent.chainId)) {
            return MALFORMED;
        }
        (uint256[] memory post, bool[] memory consumed, uint8 termStatus) = _checkTerms(c);
        if (termStatus != OK) {
            return termStatus;
        }
        uint8 status = _checkPredicates(c);
        if (status != OK) {
            return status;
        }
        status = _checkHandoffs(c, post);
        if (status != OK) {
            return status;
        }
        if (intent.chainId == 0 && c.rules.length > 0) {
            return MALFORMED; // a default leaf only refunds
        }
        return _checkRules(c, post, consumed);
    }

    /// Assets are of a known kind, and assets and refund entries are each listed once. What a rule
    /// consumes is keyed on the asset's index, so one token under two indices would enter two rules
    /// under ALL matching, and a refund entry listed twice would pay its fee twice. Assets compare by
    /// the holding they read: ERC20 and POSITION read one balance, an id counts only for ERC721 and
    /// ERC1155, and native has neither token nor id. Asset chain 0 is the leaf's own chain.
    function _unique(Constraints memory c, uint256 chainId) private pure returns (bool) {
        for (uint256 i; i < c.assets.length; ++i) {
            Asset memory a = c.assets[i];
            if (a.kind > Codes.POSITION) {
                return false;
            }
            for (uint256 j; j < i; ++j) {
                if (_holding(c.assets[j], chainId) == _holding(a, chainId)) {
                    return false;
                }
            }
        }
        for (uint256 i; i < c.refunds.length; ++i) {
            for (uint256 j; j < i; ++j) {
                if (c.refunds[i].asset == c.refunds[j].asset) {
                    return false;
                }
            }
        }
        return true;
    }

    /// What an asset reads, as a key: two assets with one key read the same holding.
    function _holding(Asset memory a, uint256 chainId) private pure returns (bytes32) {
        uint8 kind = a.kind == Codes.POSITION ? Codes.ERC20 : a.kind;
        address token = kind == Codes.NATIVE ? address(0) : a.token;
        uint256 id = kind == Codes.ERC721 || kind == Codes.ERC1155 ? a.id : 0;
        return keccak256(abi.encode(kind, a.chainId == 0 ? chainId : a.chainId, token, id));
    }

    /// A rule's inputs: valid assets and price sources, and a threshold within them.
    function _checkInputs(Constraints memory c, Rule memory rule) private pure returns (uint8) {
        uint256 n = rule.inputs.length;
        if (rule.threshold > n || (n > 0 && rule.threshold == 0)) {
            return MALFORMED;
        }
        for (uint256 j; j < n; ++j) {
            uint16 asset = rule.inputs[j].asset;
            uint16 price = rule.inputs[j].price;
            if (asset >= c.assets.length) {
                return MALFORMED;
            }
            if (price != Codes.NONE && (price >= c.sources.length || c.sources[price].kind != Codes.ORACLE)) {
                return MALFORMED;
            }
            if (c.assets[asset].kind == Codes.ERC1155 && c.router == address(0)) {
                return UNSUPPORTED; // collection-wide approval to a keeper-chosen router
            }
        }
        return OK;
    }

    /// @return post Per term: the post-state it depends on, as a set. Assets whose DELTA it reads
    ///         count from bit 0, views it reads after execution from bit 255 down; zero is pre-state
    /// @return consumed Per term: depends on what the active rules consume
    function _checkTerms(Constraints memory c)
        private
        pure
        returns (uint256[] memory post, bool[] memory consumed, uint8)
    {
        uint256 accountCount = c.accounts.length + 2;
        post = new uint256[](c.terms.length);
        consumed = new bool[](c.terms.length);
        for (uint256 i; i < c.terms.length; ++i) {
            Term memory t = c.terms[i];
            uint8 op = t.op;
            if (op == Codes.OP_BALANCE || op == Codes.OP_DELTA) {
                if (t.a >= c.assets.length || t.b >= accountCount) {
                    return (post, consumed, MALFORMED);
                }
                if (op == Codes.OP_DELTA) {
                    post[i] = uint256(1) << t.a;
                }
            } else if (op == Codes.OP_PRE_VIEW || op == Codes.OP_POST_VIEW) {
                if (t.a >= c.views.length) {
                    return (post, consumed, MALFORMED);
                }
                if (op == Codes.OP_POST_VIEW) {
                    post[i] = (uint256(1) << 255) >> t.a;
                }
            } else if (op == Codes.OP_SOURCE) {
                if (t.a >= c.sources.length) {
                    return (post, consumed, MALFORMED);
                }
                uint8 kind = c.sources[t.a].kind;
                if (kind == Codes.ORACLE) {
                    if (t.b >= c.assets.length || t.value >= c.assets.length) {
                        return (post, consumed, MALFORMED);
                    }
                } else if (kind != Codes.COUNTER || t.data.length != 32) {
                    return (post, consumed, MALFORMED);
                }
            } else if (op == Codes.OP_CONSUMED || op == Codes.OP_CONSUMED_VALUE) {
                if (t.a >= c.assets.length) {
                    return (post, consumed, MALFORMED);
                }
                consumed[i] = true;
            } else if (op >= Codes.OP_ADD && op <= Codes.OP_MUL_BPS) {
                // Operands come first, so evaluation needs no cycle detection.
                bool binary = op != Codes.OP_MUL_BPS;
                if (t.a >= i || (binary && t.b >= i)) {
                    return (post, consumed, MALFORMED);
                }
                post[i] = post[t.a] | (binary ? post[t.b] : 0);
                consumed[i] = consumed[t.a] || (binary && consumed[t.b]);
            } else if (op > Codes.OP_MUL_BPS) {
                return (post, consumed, MALFORMED);
            }
        }
        return (post, consumed, OK);
    }

    function _checkPredicates(Constraints memory c) private pure returns (uint8) {
        for (uint256 i; i < c.predicates.length; ++i) {
            Predicate memory p = c.predicates[i];
            if (p.enforce != Codes.ONCHAIN) {
                return p.enforce > Codes.BOTH ? MALFORMED : UNSUPPORTED;
            }
            if (p.cmp == Codes.CMP_EMITS || p.cmp == Codes.CMP_NEVER) {
                return UNSUPPORTED;
            }
            if (p.cmp <= Codes.CMP_EQ) {
                if (p.lhs >= c.terms.length || p.rhs >= c.terms.length) {
                    return MALFORMED;
                }
            } else if (p.cmp == Codes.CMP_ACCEPTED) {
                if (p.lhs >= c.handoffs.length) {
                    return MALFORMED;
                }
            } else if (p.cmp == Codes.CMP_CONSUMED_WITHIN) {
                if (p.lhs >= c.consumes.length) {
                    return MALFORMED;
                }
            } else {
                return MALFORMED;
            }
        }
        for (uint256 i; i < c.consumes.length; ++i) {
            Consume memory k = c.consumes[i];
            if (k.source >= c.sources.length || c.sources[k.source].kind != Codes.COUNTER || k.amount >= c.terms.length)
            {
                return MALFORMED;
            }
        }
        return OK;
    }

    function _checkHandoffs(Constraints memory c, uint256[] memory post) private pure returns (uint8) {
        for (uint256 i; i < c.handoffs.length; ++i) {
            Handoff memory h = c.handoffs[i];
            if (h.source >= c.sources.length || c.sources[h.source].kind != Codes.GUARDIAN) {
                return MALFORMED;
            }
            if (h.input >= c.assets.length || h.asset >= c.assets.length) {
                return MALFORMED;
            }
            if (h.minAmount >= c.terms.length || h.deadline >= c.terms.length || h.mode > Codes.HANDOFF_BALANCE) {
                return MALFORMED;
            }
            // Handoff terms are needed before accept runs: pre-state only.
            if (post[h.minAmount] | post[h.deadline] != 0) {
                return MALFORMED;
            }
        }
        return OK;
    }

    function _checkRules(
        Constraints memory c,
        uint256[] memory post,
        bool[] memory consumed
    )
        private
        pure
        returns (uint8)
    {
        uint256 covered = 0;
        uint256 handed = 0;
        uint256 measured = 0;
        // Routed rules: 256 for each keeper route, 1 for each committed one.
        uint256 routed = 0;
        for (uint256 r; r < c.rules.length; ++r) {
            Rule memory rule = c.rules[r];
            if (rule.consume > Codes.DRAIN) {
                return MALFORMED;
            }
            if (rule.routing != Codes.ROUTE_NONE) {
                routed += rule.routing == Codes.ROUTE_KEEPER ? 256 : 1;
            }
            uint8 status = _checkInputs(c, rule);
            if (status != OK) {
                return status;
            }
            uint256 mine = 0;
            for (uint256 j; j < rule.inputs.length; ++j) {
                uint256 bit = uint256(1) << rule.inputs[j].asset;
                // An asset appears once per rule, and under ALL matching in only one rule, so what
                // each rule consumes is unambiguous.
                if (mine & bit != 0 || (c.matching == Codes.MATCH_ALL && covered & bit != 0)) {
                    return MALFORMED;
                }
                mine |= bit;
            }
            covered |= mine;
            // A route runs as the router, never as the owner: without inputs it has nothing to spend.
            if (rule.routing != Codes.ROUTE_NONE && mine == 0) {
                return MALFORMED;
            }
            if (c.lifetime.kind == Codes.ONCE && rule.threshold < rule.inputs.length && rule.consume != Codes.DRAIN) {
                return MALFORMED; // a keeper could take the profitable input and strand the rest
            }
            // A rule with inputs pays in one of them, so the fee is always inside what it consumes;
            // a rule without inputs has a single candidate, paid from the holder.
            if (rule.inputs.length == 0 && rule.fees.length > 1) {
                return MALFORMED;
            }
            for (uint256 j; j < rule.fees.length; ++j) {
                Fee memory fee = rule.fees[j];
                if (fee.amount >= c.terms.length || fee.asset >= c.assets.length || post[fee.amount] != 0) {
                    return MALFORMED;
                }
                if (rule.inputs.length > 0 && mine & (uint256(1) << fee.asset) == 0) {
                    return MALFORMED;
                }
            }
            // The mode is stated, never inferred from empty fields: a committed rule carries its bytes
            // and a router to run them, and nothing else carries bytes at all.
            if (rule.routing > Codes.ROUTE_KEEPER) {
                return MALFORMED;
            }
            if ((rule.routing == Codes.ROUTE_COMMITTED) != (rule.route.length > 0)) {
                return MALFORMED;
            }
            if (rule.routing == Codes.ROUTE_COMMITTED && c.router == address(0)) {
                return MALFORMED; // committed shortcut data is specific to a router
            }
            for (uint256 j; j < rule.when.length; ++j) {
                if (rule.when[j] >= c.predicates.length) {
                    return MALFORMED;
                }
                Predicate memory p = c.predicates[rule.when[j]];
                // Guards read pre-state only, so the active rules are fixed before the keeper acts,
                // and never what the rules consume, which depends on which rules are active.
                if (p.cmp > Codes.CMP_EQ || post[p.lhs] | post[p.rhs] != 0 || consumed[p.lhs] || consumed[p.rhs]) {
                    return MALFORMED;
                }
            }
            uint256 hands = 0;
            uint256 reads = 0;
            uint256 moved = 0;
            // A handoff is accepted once per execution, and post-state is measured once, after every
            // route. Under ALL matching a second rule that names the same handoff, or compares the
            // same balance change or view, would pass on what the first rule delivered.
            for (uint256 j; j < rule.then.length; ++j) {
                if (rule.then[j] >= c.predicates.length) {
                    return MALFORMED;
                }
                Predicate memory p = c.predicates[rule.then[j]];
                if (p.cmp == Codes.CMP_ACCEPTED) {
                    uint256 bit = uint256(1) << p.lhs;
                    if (handed & bit != 0) {
                        return MALFORMED;
                    }
                    // Every handoff of an active rule runs, whatever its group, and each takes its
                    // input whole: two handoffs of one asset would hand it over twice.
                    if (hands & bit == 0) {
                        uint256 input = uint256(1) << c.handoffs[p.lhs].input;
                        if (moved & input != 0) {
                            return MALFORMED;
                        }
                        moved |= input;
                    }
                    hands |= bit;
                } else if (p.cmp <= Codes.CMP_EQ) {
                    uint256 mask = post[p.lhs] | post[p.rhs];
                    if (measured & mask != 0) {
                        return MALFORMED;
                    }
                    reads |= mask;
                }
            }
            if (c.matching == Codes.MATCH_ALL) {
                handed |= hands;
                measured |= reads;
            }
            // Without a record the leaf can run again at once, so a fee must leave with one of the
            // rule's inputs: through a route, or through a handoff of that input.
            if (
                rule.fees.length > 0 && moved & mine == 0 && rule.routing == Codes.ROUTE_NONE
                    && !IntentRecord.needed(c.lifetime)
            ) {
                return CUSTODIAL;
            }
            // Only a keeper route is the keeper's discretion; a rule with no route can only pay its
            // fee and hand off, both built from committed data.
            if (rule.routing == Codes.ROUTE_KEEPER && !_bounded(c, rule, post)) {
                return CUSTODIAL;
            }
        }
        // Outcomes are measured once, after every route. Under ALL matching another route could
        // deliver what a keeper rule's floor measures, and the keeper's route keep that rule's input.
        if (c.matching == Codes.MATCH_ALL && routed > 256) {
            return MALFORMED;
        }
        return OK;
    }

    /// Every OR group of a keeper-routed rule's outcome holds at least one candidate bound: a lower
    /// bound on post-state against a pre-state value. The value's sign is checked at execution. A
    /// handoff is no bound here: a guardian binds what it delivers, not what the route left it, so
    /// the rule states that with a floor (comparisons run after the routes, before the handoffs).
    function _bounded(Constraints memory c, Rule memory rule, uint256[] memory post) private pure returns (bool) {
        uint256 seen = 0;
        uint256 bounded = 0;
        for (uint256 j; j < rule.then.length; ++j) {
            Predicate memory p = c.predicates[rule.then[j]];
            uint256 bit = uint256(1) << p.group;
            seen |= bit;
            if (
                (p.cmp == Codes.CMP_GTE || p.cmp == Codes.CMP_GT || p.cmp == Codes.CMP_EQ) && post[p.lhs] != 0
                    && post[p.rhs] == 0
            ) {
                bounded |= bit;
            }
        }
        return seen != 0 && seen == bounded;
    }

    // ---------------------------------------------------------------------------------------------
    // Execution
    // ---------------------------------------------------------------------------------------------

    /// @notice Check, gate and execute in one call, so the intent crosses into the library once.
    /// @return status OK when executed. Any other status means nothing changed: MALFORMED,
    ///         UNSUPPORTED or CUSTODIAL (statically), UNBOUNDED (at the pre-state, when a
    ///         keeper-routed rule's bound isn't positive), or EXHAUSTED. Liveness failures revert:
    ///         NotKeeper, TooEarly, NotYet, and anything execution itself raises.
    /// @dev The static check runs before the keeper gate, so a refused intent's refund is open to
    ///      anyone; the runtime custody test runs after it. The intent is read from calldata and
    ///      decoded into memory once, here.
    function evaluate(Intent calldata signed, Run memory run) public returns (uint8 status) {
        Intent memory intent = signed;
        status = check(intent);
        if (status != OK) {
            return status;
        }
        // forge-lint: disable-next-item(block-timestamp)
        if (
            intent.keeper != address(0) && run.caller != intent.keeper
                && (intent.exclusive == 0 || block.timestamp < intent.exclusive)
        ) {
            revert NotKeeper();
        }
        // forge-lint: disable-next-item(block-timestamp)
        if (block.timestamp < intent.start) {
            revert TooEarly();
        }
        bool recorded = run.records != address(0) && IntentRecord.needed(intent.constraints.lifetime);
        if (recorded) {
            uint8 verdict = IEphemeralFactory(run.records)
                .verdict(address(this), run.id, intent.constraints.lifetime, intent.start);
            if (verdict == IntentRecord.EXHAUSTED) {
                return EXHAUSTED;
            }
            if (verdict == IntentRecord.WAIT) {
                revert NotYet();
            }
        }
        if (!_execute(intent, run)) {
            return UNBOUNDED;
        }
        if (recorded) {
            // ALLOWED: the verdict above is from this call, only this executor writes its record, and
            // the factory is not reentrant.
            // forge-lint: disable-next-line(unused-return)
            IEphemeralFactory(run.records).record(run.id, intent.constraints.lifetime, intent.start);
        }
    }

    /// @return executed False when, at the pre-state, some keeper-routed rule has no positive outcome
    ///         bound: nothing was changed, and the caller reports the intent UNBOUNDED
    function _execute(Intent memory intent, Run memory run) private returns (bool executed) {
        Constraints memory c = intent.constraints;
        State memory s = _state(c);
        s.router = c.router != address(0) ? c.router : run.router;

        _reserve(run.value);
        _snapshot(c, run, s);
        _selectRules(c, run, s);
        _freeze(c, run, s);
        if (!_positive(c, run, s)) {
            _reserve(0);
            return false;
        }
        _payFees(c, run, s);
        _routes(c, run, s);
        // Outcomes are measured after the routes and before the handoffs, so a floor sees what a
        // route left for a guardian, whatever the guardian then makes of it.
        s.postPhase = true;
        _outcomes(c, run, s);
        _handoffs(c, run, s);
        // Every wei the keeper sent went to a guardian: none is left for the holder to keep.
        if (_reserved() != 0) {
            revert WrongValue();
        }
        if (c.frame == Codes.FRAME_STRICT) {
            _frame(c, run, s);
        }
        return true;
    }

    function _state(Constraints memory c) private pure returns (State memory s) {
        uint256 n = c.assets.length;
        uint256 terms = c.terms.length;
        s.held = new uint256[](n);
        s.present = new bool[](n);
        s.consumed = new uint256[](n);
        s.active = new bool[](c.rules.length);
        s.post = new bool[](terms);
        s.scoped = new bool[](terms);
        s.memo = new int256[](terms);
        s.known = new bool[](terms);
        s.scopedMemo = new int256[][](c.rules.length);
        s.scopedKnown = new bool[][](c.rules.length);
        s.deltaPre = new uint256[](terms);
        s.accepted = new bool[](c.handoffs.length);
        s.framePre = new uint256[](c.assets.length);
        s.output = new uint256[][](c.rules.length);
        s.fees = new uint256[](c.rules.length);
        s.feeAsset = new uint16[](c.rules.length);
        uint256 maxGrants = n + c.handoffs.length;
        s.grantedToken = new address[](maxGrants);
        s.grantedSpender = new address[](maxGrants);
        for (uint256 i; i < terms; ++i) {
            Term memory t = c.terms[i];
            uint8 op = t.op;
            if (op == Codes.OP_DELTA || op == Codes.OP_POST_VIEW) {
                s.post[i] = true;
            } else if (op == Codes.OP_CONSUMED_VALUE) {
                s.scoped[i] = true;
            } else if (op >= Codes.OP_ADD && op <= Codes.OP_MUL_BPS) {
                bool binary = op != Codes.OP_MUL_BPS;
                s.post[i] = s.post[t.a] || (binary && s.post[t.b]);
                s.scoped[i] = s.scoped[t.a] || (binary && s.scoped[t.b]);
            }
        }
    }

    /// Pre-state: rule input holdings, DELTA baselines, and the frame's baselines.
    function _snapshot(Constraints memory c, Run memory run, State memory s) private view {
        uint256 read = 0;
        for (uint256 r; r < c.rules.length; ++r) {
            Input[] memory inputs = c.rules[r].inputs;
            for (uint256 j; j < inputs.length; ++j) {
                uint16 asset = inputs[j].asset;
                if (read & (uint256(1) << asset) == 0) {
                    read |= uint256(1) << asset;
                    // Cached for DRAIN, which consumes exactly this pre-state holding.
                    s.held[asset] = _balanceOf(c.assets[asset], run.holder);
                }
            }
        }
        for (uint256 i; i < c.terms.length; ++i) {
            Term memory t = c.terms[i];
            if (t.op == Codes.OP_DELTA) {
                s.deltaPre[i] = _balanceOf(c.assets[t.a], _account(c, run, t.b));
            }
        }
        if (c.frame == Codes.FRAME_STRICT) {
            for (uint256 i; i < c.assets.length; ++i) {
                if (_local(c.assets[i])) {
                    s.framePre[i] = _balanceOf(c.assets[i], run.holder);
                }
            }
        }
    }

    function _selectRules(Constraints memory c, Run memory run, State memory s) private view {
        bool any = false;
        for (uint256 r; r < c.rules.length; ++r) {
            Rule memory rule = c.rules[r];
            uint256 present = 0;
            for (uint256 j; j < rule.inputs.length; ++j) {
                if (_present(rule.inputs[j], s)) {
                    ++present;
                }
            }
            // The threshold first, then the guard; a rule without inputs rests on its guard alone.
            if (present >= rule.threshold && (rule.when.length == 0 || _groups(c, run, s, rule.when, r))) {
                s.active[r] = true;
                any = true;
                if (c.matching == Codes.MATCH_FIRST) {
                    break;
                }
            }
        }
        if (!any) {
            revert NotExecutable();
        }
        // Active rules consume their present inputs: all of the holding under DRAIN, exactly the
        // minimum under EXACT. Active rules never share an input asset (disjoint under ALL, one
        // rule under FIRST), so per-asset state is unambiguous.
        for (uint256 r; r < c.rules.length; ++r) {
            if (!s.active[r]) {
                continue;
            }
            s.scopedMemo[r] = new int256[](c.terms.length);
            s.scopedKnown[r] = new bool[](c.terms.length);
            Rule memory rule = c.rules[r];
            for (uint256 j; j < rule.inputs.length; ++j) {
                Input memory input = rule.inputs[j];
                if (_present(input, s)) {
                    s.present[input.asset] = true;
                    s.consumed[input.asset] = rule.consume == Codes.DRAIN ? s.held[input.asset] : input.minimum;
                }
            }
        }
    }

    /// Below the minimum an input counts as absent; with no minimum, any holding counts.
    function _present(Input memory input, State memory s) private pure returns (bool) {
        uint256 held = s.held[input.asset];
        return held >= input.minimum && (input.minimum > 0 || held > 0);
    }

    /// Fixes every pre-state value the active rules use before anything moves: the fee each pays,
    /// its handoffs' minimums and deadlines, its counter amounts and the pre-state sides of its
    /// outcome comparisons. Terms are memoized at their first evaluation, so a pre-state term first
    /// read after the routes would read post-execution state instead.
    function _freeze(Constraints memory c, Run memory run, State memory s) private view {
        for (uint256 r; r < c.rules.length; ++r) {
            if (!s.active[r]) {
                continue;
            }
            Rule memory rule = c.rules[r];
            // The candidate _payFees will evaluate.
            for (uint256 j; j < rule.fees.length; ++j) {
                if (rule.inputs.length == 0 || s.present[rule.fees[j].asset]) {
                    _prime(c, run, s, rule.fees[j].amount, r);
                    break;
                }
            }
            for (uint256 j; j < rule.then.length; ++j) {
                Predicate memory p = c.predicates[rule.then[j]];
                if (p.cmp == Codes.CMP_ACCEPTED) {
                    _prime(c, run, s, c.handoffs[p.lhs].minAmount, r);
                    _prime(c, run, s, c.handoffs[p.lhs].deadline, r);
                } else if (p.cmp == Codes.CMP_CONSUMED_WITHIN) {
                    _prime(c, run, s, c.consumes[p.lhs].amount, r);
                } else {
                    _prime(c, run, s, p.lhs, r);
                    _prime(c, run, s, p.rhs, r);
                }
            }
        }
    }

    /// Evaluates the pre-state part of term `index`: all of it when it reads no post-state,
    /// otherwise each operand that doesn't.
    function _prime(Constraints memory c, Run memory run, State memory s, uint16 index, uint256 r) private view {
        if (!s.post[index]) {
            _eval(c, run, s, index, r);
            return;
        }
        Term memory t = c.terms[index];
        if (t.op >= Codes.OP_ADD && t.op <= Codes.OP_MUL_BPS) {
            _prime(c, run, s, t.a, r);
            if (t.op != Codes.OP_MUL_BPS) {
                _prime(c, run, s, t.b, r);
            }
        }
    }

    /// Runtime half of the custody test: every OR group of a keeper-routed active rule's outcome
    /// needs a bound whose pre-state value is positive (non-negative for a strict bound). A spend
    /// cap (a negative floor) bounds nothing the keeper delivers.
    function _positive(Constraints memory c, Run memory run, State memory s) private view returns (bool) {
        for (uint256 r; r < c.rules.length; ++r) {
            if (!s.active[r] || c.rules[r].routing != Codes.ROUTE_KEEPER) {
                continue;
            }
            Rule memory rule = c.rules[r];
            uint256 seen = 0;
            uint256 bounded = 0;
            for (uint256 j; j < rule.then.length; ++j) {
                Predicate memory p = c.predicates[rule.then[j]];
                uint256 bit = uint256(1) << p.group;
                seen |= bit;
                if (
                    (p.cmp == Codes.CMP_GTE || p.cmp == Codes.CMP_EQ || p.cmp == Codes.CMP_GT) && s.post[p.lhs]
                        && !s.post[p.rhs]
                ) {
                    int256 floor = _eval(c, run, s, p.rhs, r);
                    if (floor > 0 || (p.cmp == Codes.CMP_GT && floor == 0)) {
                        bounded |= bit;
                    }
                }
            }
            if (seen == 0 || seen != bounded) {
                return false;
            }
        }
        return true;
    }

    /// Each active rule pays its first candidate whose asset is a present input, or its single
    /// candidate when it has no inputs. With no candidate present, the keeper goes unpaid.
    function _payFees(Constraints memory c, Run memory run, State memory s) private {
        for (uint256 r; r < c.rules.length; ++r) {
            s.feeAsset[r] = Codes.NONE;
            Rule memory rule = c.rules[r];
            if (!s.active[r]) {
                continue;
            }
            for (uint256 j; j < rule.fees.length; ++j) {
                Fee memory candidate = rule.fees[j];
                if (rule.inputs.length > 0 && !s.present[candidate.asset]) {
                    continue;
                }
                int256 fee = _eval(c, run, s, candidate.amount, r);
                if (fee > 0 && run.caller != address(0)) {
                    // a non-positive fee is skipped, never inverted
                    // casting to 'uint256' is safe because fee > 0
                    // forge-lint: disable-next-line(unsafe-typecast)
                    uint256 amount = uint256(fee);
                    if (rule.inputs.length > 0 && amount >= s.consumed[candidate.asset]) {
                        revert NotExecutable(); // the fee would be all the rule moves
                    }
                    s.feeAsset[r] = candidate.asset;
                    s.fees[r] = amount;
                    _move(c.assets[candidate.asset], run.pull ? run.holder : address(this), run.caller, amount);
                }
                break;
            }
        }
    }

    function _routes(Constraints memory c, Run memory run, State memory s) private {
        for (uint256 r; r < c.rules.length; ++r) {
            if (!s.active[r]) {
                continue;
            }
            bytes memory data = _ruleData(c.rules[r], run, r);
            if (data.length == 0) {
                continue; // handoff-only rule: the inputs go straight to its handoffs
            }
            (Token[] memory tokens, uint256 value) = _ruleTokens(c, run, s, r);
            if (tokens.length == 0) {
                continue;
            }
            address router = s.router;
            if (router == address(0)) {
                revert NoRouter();
            }
            // At an intent address, what the route leaves of each asset the rule hands off: its
            // balance change over the route call, plus what the route was given of it.
            uint256[] memory base = run.pull ? new uint256[](0) : _measure(c, s, r, new uint256[](0));
            for (uint256 i; i < tokens.length; ++i) {
                if (tokens[i].tokenType != TokenType.Native) {
                    _grantToken(tokens[i], router, s);
                }
            }
            // Route return data is unused: outcomes are measured on balances and views.
            if (tokens.length == 1) {
                // forge-lint: disable-next-line(unused-return)
                IEnsoRouter(router).routeSingle{ value: value }(tokens[0], data);
            } else {
                // forge-lint: disable-next-line(unused-return)
                IEnsoRouter(router).routeMulti{ value: value }(tokens, data);
            }
            for (uint256 i; i < tokens.length; ++i) {
                if (tokens[i].tokenType != TokenType.Native) {
                    _revokeToken(tokens[i], router);
                }
            }
            if (!run.pull) {
                s.output[r] = _measure(c, s, r, base);
            }
        }
    }

    /// Per asset the rule hands off, the holder's balance above a floor. Before the route, with no
    /// base, the floor is what the route is given of the asset; after it, the floor is that base, so
    /// the result is what the route left.
    function _measure(
        Constraints memory c,
        State memory s,
        uint256 r,
        uint256[] memory base
    )
        private
        view
        returns (uint256[] memory out)
    {
        Rule memory rule = c.rules[r];
        out = new uint256[](c.assets.length);
        for (uint256 j; j < rule.then.length; ++j) {
            Predicate memory p = c.predicates[rule.then[j]];
            if (p.cmp != Codes.CMP_ACCEPTED) {
                continue;
            }
            uint16 asset = c.handoffs[p.lhs].input;
            uint256 balance = _balanceOf(c.assets[asset], address(this));
            uint256 floor =
                base.length > 0 ? base[asset] : s.present[asset] && _isRuleInput(rule, asset) ? _moved(s, r, asset) : 0;
            out[asset] = balance > floor ? balance - floor : 0;
        }
    }

    /// What rule `r` moves of an asset: what it consumes, less its fee in the same asset.
    function _moved(State memory s, uint256 r, uint16 asset) private pure returns (uint256 amount) {
        amount = s.consumed[asset];
        if (s.feeAsset[r] == asset) {
            amount = amount > s.fees[r] ? amount - s.fees[r] : 0;
        }
    }

    /// The rule's present inputs with the amounts the route spends: what the rule consumes, less
    /// the rule fee paid in the same asset. A router pulls them from the holder first.
    function _ruleTokens(
        Constraints memory c,
        Run memory run,
        State memory s,
        uint256 r
    )
        private
        returns (Token[] memory tokens, uint256 value)
    {
        Rule memory rule = c.rules[r];
        tokens = new Token[](rule.inputs.length);
        uint256 count = 0;
        for (uint256 j; j < rule.inputs.length; ++j) {
            uint16 assetIndex = rule.inputs[j].asset;
            if (!s.present[assetIndex]) {
                continue;
            }
            Asset memory a = c.assets[assetIndex];
            uint256 amount = _moved(s, r, assetIndex);
            if (amount == 0) {
                continue;
            }
            if (run.pull) {
                _move(a, run.holder, address(this), amount);
            }
            if (a.kind == Codes.NATIVE) {
                value = amount;
            }
            tokens[count++] = _token(a, amount);
        }
        assembly ("memory-safe") {
            mstore(tokens, count)
        }
    }

    function _handoffs(Constraints memory c, Run memory run, State memory s) private {
        for (uint256 r; r < c.rules.length; ++r) {
            if (!s.active[r]) {
                continue;
            }
            Rule memory rule = c.rules[r];
            for (uint256 j; j < rule.then.length; ++j) {
                Predicate memory p = c.predicates[rule.then[j]];
                if (p.cmp != Codes.CMP_ACCEPTED || s.accepted[p.lhs]) {
                    continue;
                }
                _handoff(c, run, s, p.lhs, r);
            }
        }
    }

    function _handoff(Constraints memory c, Run memory run, State memory s, uint16 index, uint256 r) private {
        Handoff memory h = c.handoffs[index];
        Source memory source = c.sources[h.source];
        IIntentGuardian guardian = IIntentGuardian(source.target);
        if (uint8(guardian.level()) != abi.decode(source.config, (uint8))) {
            revert WrongLevel(index);
        }
        Asset memory input = c.assets[h.input];
        // OUTPUT hands over what the rule moved: what a rule without a route consumes, less its fee;
        // otherwise what this rule's own route left of the asset at an intent address, measured
        // over its route call, so another rule's holding is never taken. The router holds no one's
        // funds, so its whole balance is the route's output. BALANCE hands over the executing
        // contract's whole balance of the asset.
        (bool direct, uint256 amount) = _directAmount(c, run, s, h.input, r);
        if (direct && run.pull && amount > 0) {
            _move(input, run.holder, address(this), amount);
        }
        if (!direct || h.mode == Codes.HANDOFF_BALANCE) {
            if (h.mode == Codes.HANDOFF_OUTPUT && !run.pull) {
                amount = s.output[r].length > 0 ? s.output[r][h.input] : 0;
            } else {
                amount = _balanceOf(input, address(this));
            }
        }
        Obligation memory obligation = Obligation({
            chainId: h.chainId,
            method: h.method,
            recipient: h.recipient,
            refund: h.refund,
            token: c.assets[h.asset].token,
            minAmount: _nonNegative(_eval(c, run, s, h.minAmount, r)),
            deadline: _deadline(_nonNegative(_eval(c, run, s, h.deadline, r)))
        });
        if (obligation.minAmount == 0) {
            revert NotExecutable(); // the guardian would be bound to deliver nothing
        }
        // Call value is a native input's handed amount plus the keeper's messaging fee for this
        // handoff, the context's first word, drawn from what the keeper sent. The holder's other
        // native is never forwarded.
        bytes memory context = index < run.contexts.length ? run.contexts[index] : bytes("");
        uint256 fee = 0;
        if (context.length >= 32) {
            assembly ("memory-safe") {
                fee := mload(add(context, 0x20))
            }
        }
        uint256 reserved = _reserved();
        if (fee > reserved) {
            revert WrongValue();
        }
        _reserve(reserved - fee);
        uint256 value = (input.kind == Codes.NATIVE ? amount : 0) + fee;
        Token memory token = _token(input, amount);
        if (input.kind != Codes.NATIVE) {
            _grantToken(token, address(guardian), s);
        }
        // The receipt is the guardian's own record (its Accepted event); acceptance is tracked here.
        // forge-lint: disable-start(unused-return)
        guardian.accept{ value: value }(run.id, run.owner, run.caller, token, amount, obligation, context);
        // forge-lint: disable-end(unused-return)
        if (input.kind != Codes.NATIVE) {
            _revokeToken(token, address(guardian));
        }
        s.accepted[index] = true;
    }

    /// Whether the handoff's asset is a present input of a rule that runs no route, and if so the
    /// amount the rule hands over: what it consumes, less its fee in the same asset.
    function _directAmount(
        Constraints memory c,
        Run memory run,
        State memory s,
        uint16 assetIndex,
        uint256 r
    )
        private
        pure
        returns (bool direct, uint256 amount)
    {
        Rule memory rule = c.rules[r];
        direct = _ruleData(rule, run, r).length == 0 && s.present[assetIndex] && _isRuleInput(rule, assetIndex);
        if (direct) {
            amount = _moved(s, r, assetIndex);
        }
    }

    /// The bytes a rule runs: its own when committed, the keeper's only under ROUTE_KEEPER, and none
    /// under ROUTE_NONE, whatever the keeper sends.
    function _ruleData(Rule memory rule, Run memory run, uint256 r) private pure returns (bytes memory) {
        if (rule.routing == Codes.ROUTE_COMMITTED) {
            return rule.route;
        }
        if (rule.routing == Codes.ROUTE_KEEPER && r < run.routes.length) {
            return run.routes[r];
        }
        return "";
    }

    function _outcomes(Constraints memory c, Run memory run, State memory s) private {
        for (uint256 r; r < c.rules.length; ++r) {
            if (!s.active[r]) {
                continue;
            }
            Rule memory rule = c.rules[r];
            if (rule.then.length == 0) {
                continue;
            }
            // The lowest group whose comparisons and handoffs hold; its counter writes then apply.
            uint256 seen = 0;
            uint256 failed = 0;
            for (uint256 j; j < rule.then.length; ++j) {
                Predicate memory p = c.predicates[rule.then[j]];
                uint256 bit = uint256(1) << p.group;
                seen |= bit;
                if (p.cmp == Codes.CMP_CONSUMED_WITHIN || failed & bit != 0) {
                    continue;
                }
                // Every handoff of an active rule runs next, and one its guardian refuses reverts the
                // execution: an ACCEPTED holds whenever the execution completes.
                bool ok = p.cmp == Codes.CMP_ACCEPTED || _compare(c, run, s, p, r);
                if (!ok) {
                    failed |= bit;
                }
            }
            uint256 passing = seen & ~failed;
            if (passing == 0) {
                // casting to 'uint16' only labels the error; nothing reads it on-chain
                // forge-lint: disable-next-line(unsafe-typecast)
                revert PredicateFailed(uint16(r));
            }
            uint256 chosen = passing & (~passing + 1); // lowest set bit
            for (uint256 j; j < rule.then.length; ++j) {
                Predicate memory p = c.predicates[rule.then[j]];
                if (p.cmp == Codes.CMP_CONSUMED_WITHIN && (uint256(1) << p.group) == chosen) {
                    _consume(c, run, s, p.lhs, r);
                }
            }
        }
    }

    function _consume(Constraints memory c, Run memory run, State memory s, uint16 index, uint256 r) private {
        Consume memory k = c.consumes[index];
        uint256 amount = _nonNegative(_eval(c, run, s, k.amount, r));
        // Reverts with CapExceeded when the window's cap would be passed; the usage isn't needed.
        // forge-lint: disable-next-line(unused-return)
        IIntentCounter(c.sources[k.source].target).consume(run.record, k.key, amount, k.cap, k.period);
    }

    /// Strict frame over the holder's named assets on this chain: nothing decreases beyond what the
    /// active rules consume and pay, and no approval granted during execution remains.
    function _frame(Constraints memory c, Run memory run, State memory s) private view {
        uint256[] memory permitted = new uint256[](c.assets.length);
        for (uint256 r; r < c.rules.length; ++r) {
            if (!s.active[r]) {
                continue;
            }
            Rule memory rule = c.rules[r];
            for (uint256 j; j < rule.inputs.length; ++j) {
                uint16 asset = rule.inputs[j].asset;
                permitted[asset] += s.consumed[asset];
            }
            // A fee in an input asset is already inside what the rule consumes.
            if (s.feeAsset[r] != Codes.NONE && rule.inputs.length == 0) {
                permitted[s.feeAsset[r]] += s.fees[r];
            }
            // A BALANCE handoff at an intent address may take all of its asset: a listed change.
            if (!run.pull) {
                for (uint256 j; j < rule.then.length; ++j) {
                    Predicate memory p = c.predicates[rule.then[j]];
                    if (p.cmp == Codes.CMP_ACCEPTED && c.handoffs[p.lhs].mode == Codes.HANDOFF_BALANCE) {
                        uint16 asset = c.handoffs[p.lhs].input;
                        permitted[asset] = s.framePre[asset];
                    }
                }
            }
        }
        for (uint256 i; i < c.assets.length; ++i) {
            Asset memory a = c.assets[i];
            if (!_local(a) || (a.kind == Codes.NATIVE && !run.pull)) {
                // Native at an ephemeral holder also carries the keeper's messaging-fee money.
                continue;
            }
            uint256 balance = _balanceOf(a, run.holder);
            if (balance + permitted[i] < s.framePre[i]) {
                // casting to 'uint16' is safe because check() caps assets at 256
                // forge-lint: disable-next-line(unsafe-typecast)
                revert FrameViolation(uint16(i));
            }
        }
        for (uint256 i; i < s.granted; ++i) {
            address token = s.grantedToken[i];
            if (token != address(0) && IERC20(token).allowance(address(this), s.grantedSpender[i]) != 0) {
                revert ApprovalLeft(token, s.grantedSpender[i]);
            }
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Terms
    // ---------------------------------------------------------------------------------------------

    function _groups(
        Constraints memory c,
        Run memory run,
        State memory s,
        uint16[] memory list,
        uint256 r
    )
        private
        view
        returns (bool)
    {
        uint256 seen = 0;
        uint256 failed = 0;
        for (uint256 j; j < list.length; ++j) {
            Predicate memory p = c.predicates[list[j]];
            uint256 bit = uint256(1) << p.group;
            seen |= bit;
            if (failed & bit == 0 && !_compare(c, run, s, p, r)) {
                failed |= bit;
            }
        }
        return seen & ~failed != 0;
    }

    function _compare(
        Constraints memory c,
        Run memory run,
        State memory s,
        Predicate memory p,
        uint256 r
    )
        private
        view
        returns (bool)
    {
        return _cmp(p.cmp, _eval(c, run, s, p.lhs, r), _eval(c, run, s, p.rhs, r));
    }

    function _cmp(uint8 cmp, int256 lhs, int256 rhs) private pure returns (bool) {
        if (cmp == Codes.CMP_GTE) {
            return lhs >= rhs;
        } else if (cmp == Codes.CMP_GT) {
            return lhs > rhs;
        } else if (cmp == Codes.CMP_LTE) {
            return lhs <= rhs;
        } else if (cmp == Codes.CMP_LT) {
            return lhs < rhs;
        }
        return lhs == rhs;
    }

    /// Evaluate term `index` in rule `r`'s scope, memoized. Operands always precede their term.
    function _eval(
        Constraints memory c,
        Run memory run,
        State memory s,
        uint16 index,
        uint256 r
    )
        private
        view
        returns (int256 value)
    {
        bool scoped = s.scoped[index];
        if (scoped ? s.scopedKnown[r][index] : s.known[index]) {
            return scoped ? s.scopedMemo[r][index] : s.memo[index];
        }
        // Post-state terms are only final once execution is done; never cache them early.
        if (s.post[index] && !s.postPhase) {
            revert NotExecutable();
        }
        Term memory t = c.terms[index];
        uint8 op = t.op;
        if (op == Codes.OP_CONST) {
            value = _signed(t.value);
        } else if (op == Codes.OP_NOW) {
            value = _signed(block.timestamp);
        } else if (op == Codes.OP_BALANCE) {
            value = _signed(_balanceOf(c.assets[t.a], _account(c, run, t.b)));
        } else if (op == Codes.OP_DELTA) {
            value = _signed(_balanceOf(c.assets[t.a], _account(c, run, t.b))) - _signed(s.deltaPre[index]);
        } else if (op == Codes.OP_PRE_VIEW || op == Codes.OP_POST_VIEW) {
            value = _signed(_view(c.views[t.a], t.a));
        } else if (op == Codes.OP_SOURCE) {
            value = _signed(_source(c, run, t));
        } else if (op == Codes.OP_CONSUMED) {
            value = _signed(s.consumed[t.a]);
        } else if (op == Codes.OP_CONSUMED_VALUE) {
            value = _signed(_consumedValue(c, run, s, t.a, r));
        } else {
            int256 a = _eval(c, run, s, t.a, r);
            if (op == Codes.OP_MUL_BPS) {
                value = a * _signed(t.value) / 10_000;
            } else {
                int256 b = _eval(c, run, s, t.b, r);
                if (op == Codes.OP_ADD) {
                    value = a + b;
                } else if (op == Codes.OP_SUB) {
                    value = a - b;
                } else if (op == Codes.OP_MUL) {
                    value = a * b / 1e18;
                } else {
                    if (b == 0) {
                        revert DivisionByZero();
                    }
                    value = a * 1e18 / b;
                }
            }
        }
        if (scoped) {
            s.scopedMemo[r][index] = value;
            s.scopedKnown[r][index] = true;
        } else {
            s.memo[index] = value;
            s.known[index] = true;
        }
    }

    function _consumedValue(
        Constraints memory c,
        Run memory run,
        State memory s,
        uint16 quote,
        uint256 r
    )
        private
        view
        returns (uint256 sum)
    {
        Rule memory rule = c.rules[r];
        for (uint256 j; j < rule.inputs.length; ++j) {
            Input memory input = rule.inputs[j];
            uint256 amount = s.consumed[input.asset];
            if (amount == 0) {
                continue;
            }
            if (input.price == Codes.NONE) {
                revert NotExecutable(); // CONSUMED_VALUE needs a price for every input it sums
            }
            uint256 rate = _oracle(c, run, input.price, c.assets[input.asset].token, c.assets[quote].token);
            sum += amount * rate / 1e18;
        }
    }

    function _source(Constraints memory c, Run memory run, Term memory t) private view returns (uint256) {
        Source memory source = c.sources[t.a];
        if (source.kind == Codes.ORACLE) {
            return _oracle(c, run, t.a, c.assets[t.b].token, c.assets[t.value].token);
        }
        // COUNTER: usage so far, as written by this contract. check() requires 32 bytes of key; the
        // period is committed, and one that doesn't fit uint64 names no Consume's period.
        // forge-lint: disable-next-line(unsafe-typecast)
        return IIntentCounter(source.target).used(address(this), run.record, bytes32(t.data), uint64(t.value));
    }

    function _oracle(
        Constraints memory c,
        Run memory run,
        uint16 index,
        address base,
        address quote
    )
        private
        view
        returns (uint256 value)
    {
        Source memory source = c.sources[index];
        uint64 asOf;
        (value, asOf) = IIntentOracle(source.target).read(run.id, base, quote, "");
        uint32 staleness = abi.decode(source.config, (uint32));
        // forge-lint: disable-next-line(block-timestamp)
        if (asOf > block.timestamp || block.timestamp - asOf > staleness) {
            revert Stale(index);
        }
    }

    function _view(View memory v, uint16 index) private view returns (uint256 word) {
        (bool ok, bytes memory ret) = v.target.staticcall(bytes.concat(v.selector, v.args));
        uint256 offset = uint256(v.word) * 32;
        if (!ok || ret.length < offset + 32) {
            revert ViewFailed(index);
        }
        assembly ("memory-safe") {
            word := mload(add(add(ret, 0x20), offset))
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Assets
    // ---------------------------------------------------------------------------------------------

    function _account(Constraints memory c, Run memory run, uint16 index) private pure returns (address) {
        if (index == Codes.HOLDER) {
            return run.holder;
        }
        if (index == Codes.OWNER) {
            return run.owner;
        }
        return c.accounts[index - 2];
    }

    function _local(Asset memory a) private view returns (bool) {
        return a.chainId == block.chainid || a.chainId == 0;
    }

    /// Holdings for input presence, terms and the frame: ERC721 counts the committed id, every
    /// other kind its balance.
    function _balanceOf(Asset memory a, address account) private view returns (uint256) {
        uint8 kind = a.kind;
        if (kind == Codes.NATIVE) {
            return account == address(this) ? account.balance - _reserved() : account.balance;
        } else if (kind == Codes.ERC721) {
            // The committed token, not the collection: 1 when `account` holds it.
            return _ownerOf(a.token, a.id) == account ? 1 : 0;
        }
        // ERC1155's balanceOf(account, id), or ERC20's balanceOf(account); a failed or short read
        // reverts with what the token returned.
        bool multi = kind == Codes.ERC1155;
        bytes4 selector = multi ? IERC1155.balanceOf.selector : IERC20.balanceOf.selector;
        address token = a.token;
        uint256 id = a.id;
        uint256 held;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 4), account)
            mstore(add(ptr, 36), id)
            let success := staticcall(gas(), token, ptr, add(36, mul(multi, 32)), 0, 32)
            if iszero(and(success, gt(returndatasize(), 31))) {
                returndatacopy(ptr, 0, returndatasize())
                revert(ptr, returndatasize())
            }
            held := mload(0)
        }
        return held;
    }

    /// The ERC721 token's owner; zero for a token that doesn't exist, such as one a route burned,
    /// for which ownerOf reverts.
    function _ownerOf(address token, uint256 id) private view returns (address owner) {
        bytes4 selector = IERC721.ownerOf.selector;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 4), id)
            let success := staticcall(gas(), token, ptr, 36, 0, 32)
            if and(success, gt(returndatasize(), 31)) {
                owner := and(mload(0), 0xffffffffffffffffffffffffffffffffffffffff)
            }
        }
    }

    function _reserve(uint256 amount) private {
        bytes32 slot = RESERVED_SLOT;
        assembly ("memory-safe") {
            tstore(slot, amount)
        }
    }

    function _reserved() private view returns (uint256 amount) {
        bytes32 slot = RESERVED_SLOT;
        assembly ("memory-safe") {
            amount := tload(slot)
        }
    }

    function _token(Asset memory a, uint256 amount) private pure returns (Token memory) {
        uint8 kind = a.kind;
        if (kind == Codes.NATIVE) {
            return Token({ tokenType: TokenType.Native, data: abi.encode(amount) });
        } else if (kind == Codes.ERC721) {
            return Token({ tokenType: TokenType.ERC721, data: abi.encode(a.token, a.id) });
        } else if (kind == Codes.ERC1155) {
            return Token({ tokenType: TokenType.ERC1155, data: abi.encode(a.token, a.id, amount) });
        }
        return Token({ tokenType: TokenType.ERC20, data: abi.encode(a.token, amount) });
    }

    /// Moves an asset from this contract, or from a wallet that approved it, to `to`.
    function _move(Asset memory a, address from, address to, uint256 amount) private {
        uint8 kind = a.kind;
        bool own = from == address(this);
        if (kind == Codes.NATIVE) {
            if (!own) {
                revert UnsupportedAsset(0); // nothing native can be pulled from a wallet
            }
            (bool ok,) = to.call{ value: amount }("");
            if (!ok) {
                revert NotExecutable();
            }
        } else if (kind == Codes.ERC721) {
            IERC721(a.token).transferFrom(from, to, a.id);
        } else if (kind == Codes.ERC1155) {
            IERC1155(a.token).safeTransferFrom(from, to, a.id, amount, "");
        } else if (own) {
            IERC20(a.token).safeTransfer(to, amount);
        } else {
            IERC20(a.token).safeTransferFrom(from, to, amount);
        }
    }

    function _grantToken(Token memory token, address spender, State memory s) private {
        TokenType kind = token.tokenType;
        if (kind == TokenType.ERC20) {
            (address erc20, uint256 amount) = abi.decode(token.data, (address, uint256));
            IERC20(erc20).forceApprove(spender, amount);
            if (s.granted < s.grantedToken.length) {
                s.grantedToken[s.granted] = erc20;
                s.grantedSpender[s.granted] = spender;
                ++s.granted;
            }
        } else if (kind == TokenType.ERC721) {
            (address erc721, uint256 id) = abi.decode(token.data, (address, uint256));
            IERC721(erc721).approve(spender, id);
        } else if (kind == TokenType.ERC1155) {
            (address erc1155,,) = abi.decode(token.data, (address, uint256, uint256));
            IERC1155(erc1155).setApprovalForAll(spender, true);
        }
    }

    /// Revoke after the call. Approvals live in the token and outlive the account, so none may
    /// remain; an ERC721 that has moved or been burned can't be revoked and needs no revoke.
    function _revokeToken(Token memory token, address spender) private {
        TokenType kind = token.tokenType;
        if (kind == TokenType.ERC20) {
            (address erc20,) = abi.decode(token.data, (address, uint256));
            IERC20(erc20).forceApprove(spender, 0);
        } else if (kind == TokenType.ERC721) {
            (address erc721, uint256 id) = abi.decode(token.data, (address, uint256));
            if (_ownerOf(erc721, id) == address(this)) {
                IERC721(erc721).approve(address(0), id);
            }
        } else if (kind == TokenType.ERC1155) {
            (address erc1155,,) = abi.decode(token.data, (address, uint256, uint256));
            IERC1155(erc1155).setApprovalForAll(spender, false);
        }
    }

    function _isRuleInput(Rule memory rule, uint16 assetIndex) private pure returns (bool) {
        for (uint256 j; j < rule.inputs.length; ++j) {
            if (rule.inputs[j].asset == assetIndex) {
                return true;
            }
        }
        return false;
    }

    function _signed(uint256 value) private pure returns (int256) {
        // forge-lint: disable-next-line(unsafe-typecast)
        if (value > uint256(type(int256).max)) {
            revert Overflow();
        }
        // casting to 'int256' is safe because of the bound above
        // forge-lint: disable-next-line(unsafe-typecast)
        return int256(value);
    }

    function _nonNegative(int256 value) private pure returns (uint256) {
        // casting to 'uint256' is safe because value > 0
        // forge-lint: disable-next-line(unsafe-typecast)
        return value > 0 ? uint256(value) : 0;
    }

    /// A deadline beyond uint64 means no practical deadline: clamped, never truncated.
    function _deadline(uint256 value) private pure returns (uint64) {
        // casting to 'uint64' is safe because of the clamp
        // forge-lint: disable-next-line(unsafe-typecast)
        return value > type(uint64).max ? type(uint64).max : uint64(value);
    }
}
