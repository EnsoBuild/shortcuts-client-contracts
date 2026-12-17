// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.28;

import {
    Asset,
    Constraints,
    Consume,
    Fee,
    Handoff,
    Input,
    Intent,
    Lifetime,
    Param,
    Pattern,
    Predicate,
    Refund,
    Request,
    Rule,
    Source,
    Term,
    View
} from "../interfaces/IIntent.sol";

/// @title IntentHash
/// @notice Hashing for the version 2 Intent. `hash` is the EIP-712 struct hash an owner signs under a
///         router's domain. `leaf` is the commitment an ephemeral intent tree holds: nothing signs a
///         leaf, so it uses the far cheaper ABI hash of the same struct.
library IntentHash {
    string internal constant ASSET = "Asset(uint8 kind,uint256 chainId,address token,uint256 id)";
    string internal constant CONSUME = "Consume(uint16 source,bytes32 key,uint16 amount,uint256 cap,uint64 period)";
    string internal constant CONSTRAINTS = "Constraints(Lifetime lifetime,uint8 frame,uint8 matching,address router,"
        "address[] accounts,Asset[] assets,Source[] sources,View[] views,Pattern[] patterns,Refund[] refunds,"
        "Term[] terms,Handoff[] handoffs,Consume[] consumes,Predicate[] predicates,Rule[] rules)";
    string internal constant FEE = "Fee(uint16 asset,uint16 amount)";
    string internal constant HANDOFF = "Handoff(uint16 source,uint256 chainId,bytes32 method,bytes recipient,"
        "address refund,uint16 input,bytes token,uint16 minAmount,uint16 deadline,uint8 mode)";
    string internal constant INPUT = "Input(uint16 asset,uint256 minimum,uint16 price)";
    string internal constant INTENT = "Intent(uint16 version,uint256 chainId,uint256 nonce,uint64 start,"
        "uint64 deadline,address owner,address keeper,uint64 exclusive,Constraints constraints)";
    string internal constant LIFETIME = "Lifetime(uint8 kind,uint64 interval,uint32 count)";
    string internal constant PARAM = "Param(bytes32 name,uint8 kind,uint16 index)";
    string internal constant PATTERN =
        "Pattern(uint8 kind,address target,bytes32 sig,bytes32[] args,uint256 wildcards)";
    string internal constant PREDICATE =
        "Predicate(uint8 cmp,uint16 lhs,uint16 rhs,uint8 enforce,uint16 source,uint8 group)";
    string internal constant REFUND = "Refund(uint16 asset,uint256 fee)";
    string internal constant REQUEST = "Request(bytes32 api,string body,Param[] params)";
    string internal constant RULE = "Rule(Input[] inputs,uint8 threshold,uint16[] when,uint16[] then,"
        "Fee[] fees,uint8 consume,uint8 routing,bytes route,Request request)";
    string internal constant SOURCE = "Source(uint8 kind,address target,bytes config)";
    string internal constant TERM = "Term(uint8 op,uint16 a,uint16 b,uint256 value,bytes data)";
    string internal constant VIEW = "View(address target,bytes4 selector,bytes args,uint8 word)";

    // Referenced types follow the primary type in alphabetical order (EIP-712 encodeType).
    // Constant type strings, concatenated as encodeType defines: no collision is possible.
    // forge-lint: disable-start(encode-packed-collision)
    bytes32 internal constant INTENT_TYPEHASH = keccak256(
        abi.encodePacked(
            INTENT,
            ASSET,
            CONSTRAINTS,
            CONSUME,
            FEE,
            HANDOFF,
            INPUT,
            LIFETIME,
            PARAM,
            PATTERN,
            PREDICATE,
            REFUND,
            REQUEST,
            RULE,
            SOURCE,
            TERM,
            VIEW
        )
    );
    bytes32 internal constant CONSTRAINTS_TYPEHASH = keccak256(
        abi.encodePacked(
            CONSTRAINTS,
            ASSET,
            CONSUME,
            FEE,
            HANDOFF,
            INPUT,
            LIFETIME,
            PARAM,
            PATTERN,
            PREDICATE,
            REFUND,
            REQUEST,
            RULE,
            SOURCE,
            TERM,
            VIEW
        )
    );
    // forge-lint: disable-end(encode-packed-collision)
    bytes32 internal constant ASSET_TYPEHASH = keccak256(bytes(ASSET));
    bytes32 internal constant CONSUME_TYPEHASH = keccak256(bytes(CONSUME));
    bytes32 internal constant FEE_TYPEHASH = keccak256(bytes(FEE));
    bytes32 internal constant HANDOFF_TYPEHASH = keccak256(bytes(HANDOFF));
    bytes32 internal constant INPUT_TYPEHASH = keccak256(bytes(INPUT));
    bytes32 internal constant LIFETIME_TYPEHASH = keccak256(bytes(LIFETIME));
    bytes32 internal constant PARAM_TYPEHASH = keccak256(bytes(PARAM));
    bytes32 internal constant PATTERN_TYPEHASH = keccak256(bytes(PATTERN));
    bytes32 internal constant PREDICATE_TYPEHASH = keccak256(bytes(PREDICATE));
    bytes32 internal constant REFUND_TYPEHASH = keccak256(bytes(REFUND));
    // forge-lint: disable-next-line(encode-packed-collision)
    bytes32 internal constant REQUEST_TYPEHASH = keccak256(abi.encodePacked(REQUEST, PARAM));
    // forge-lint: disable-next-line(encode-packed-collision)
    bytes32 internal constant RULE_TYPEHASH = keccak256(abi.encodePacked(RULE, FEE, INPUT, PARAM, REQUEST));
    bytes32 internal constant SOURCE_TYPEHASH = keccak256(bytes(SOURCE));
    bytes32 internal constant TERM_TYPEHASH = keccak256(bytes(TERM));
    bytes32 internal constant VIEW_TYPEHASH = keccak256(bytes(VIEW));

    /// @notice EIP-712 hashStruct(intent), read in place from calldata: nothing is decoded.
    function hash(Intent calldata intent) public pure returns (bytes32) {
        return keccak256(
            abi.encode(
                INTENT_TYPEHASH,
                intent.version,
                intent.chainId,
                intent.nonce,
                intent.start,
                intent.deadline,
                intent.owner,
                intent.keeper,
                intent.exclusive,
                _constraints(intent.constraints)
            )
        );
    }

    /// @notice The Merkle leaf of an intent: its ABI hash, hashed again so no leaf can pass as an
    ///         internal node. Internal, so verifying a proof depends on no deployed library.
    function leaf(Intent memory intent) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(intent))));
    }

    /// @notice The tree node of a default leaf: its leaf with the chains it gives way on, those
    ///         whose own leaf names another owner. Hashed twice, as a leaf is: the inner preimage is
    ///         64 bytes, the size of an internal node's.
    function cover(bytes32 leaf_, uint256[] memory overrides) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(leaf_, keccak256(abi.encodePacked(overrides))))));
    }

    function _constraints(Constraints calldata c) private pure returns (bytes32) {
        // Two encodes: a single abi.encode of every field exceeds the stack.
        bytes memory head = abi.encode(
            CONSTRAINTS_TYPEHASH,
            _lifetime(c.lifetime),
            c.frame,
            c.matching,
            c.router,
            keccak256(abi.encodePacked(c.accounts)),
            _assets(c.assets),
            _sources(c.sources),
            _views(c.views)
        );
        bytes memory tail = abi.encode(
            _patterns(c.patterns),
            _refunds(c.refunds),
            _terms(c.terms),
            _handoffs(c.handoffs),
            _consumes(c.consumes),
            _predicates(c.predicates),
            _rules(c.rules)
        );
        return keccak256(bytes.concat(head, tail));
    }

    function _lifetime(Lifetime calldata l) private pure returns (bytes32) {
        return keccak256(abi.encode(LIFETIME_TYPEHASH, l.kind, l.interval, l.count));
    }

    function _assets(Asset[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            Asset calldata a = items[i];
            hashes[i] = keccak256(abi.encode(ASSET_TYPEHASH, a.kind, a.chainId, a.token, a.id));
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _sources(Source[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            Source calldata s = items[i];
            hashes[i] = keccak256(abi.encode(SOURCE_TYPEHASH, s.kind, s.target, keccak256(s.config)));
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _views(View[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            View calldata v = items[i];
            hashes[i] = keccak256(abi.encode(VIEW_TYPEHASH, v.target, v.selector, keccak256(v.args), v.word));
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _patterns(Pattern[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            Pattern calldata p = items[i];
            hashes[i] = keccak256(
                abi.encode(PATTERN_TYPEHASH, p.kind, p.target, p.sig, keccak256(abi.encodePacked(p.args)), p.wildcards)
            );
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _refunds(Refund[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            hashes[i] = keccak256(abi.encode(REFUND_TYPEHASH, items[i].asset, items[i].fee));
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _terms(Term[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            Term calldata t = items[i];
            hashes[i] = keccak256(abi.encode(TERM_TYPEHASH, t.op, t.a, t.b, t.value, keccak256(t.data)));
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _handoffs(Handoff[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            Handoff calldata h = items[i];
            hashes[i] = keccak256(
                abi.encode(
                    HANDOFF_TYPEHASH,
                    h.source,
                    h.chainId,
                    h.method,
                    keccak256(h.recipient),
                    h.refund,
                    h.input,
                    keccak256(h.token),
                    h.minAmount,
                    h.deadline,
                    h.mode
                )
            );
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _consumes(Consume[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            Consume calldata c = items[i];
            hashes[i] = keccak256(abi.encode(CONSUME_TYPEHASH, c.source, c.key, c.amount, c.cap, c.period));
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _predicates(Predicate[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            Predicate calldata p = items[i];
            hashes[i] = keccak256(abi.encode(PREDICATE_TYPEHASH, p.cmp, p.lhs, p.rhs, p.enforce, p.source, p.group));
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _rules(Rule[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            Rule calldata r = items[i];
            hashes[i] = keccak256(
                abi.encode(
                    RULE_TYPEHASH,
                    _inputs(r.inputs),
                    r.threshold,
                    keccak256(abi.encodePacked(r.when)),
                    keccak256(abi.encodePacked(r.then)),
                    _fees(r.fees),
                    r.consume,
                    r.routing,
                    keccak256(r.route),
                    _request(r.request)
                )
            );
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _fees(Fee[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            hashes[i] = keccak256(abi.encode(FEE_TYPEHASH, items[i].asset, items[i].amount));
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _inputs(Input[] calldata items) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](items.length);
        for (uint256 i; i < items.length; ++i) {
            Input calldata input = items[i];
            hashes[i] = keccak256(abi.encode(INPUT_TYPEHASH, input.asset, input.minimum, input.price));
        }
        return keccak256(abi.encodePacked(hashes));
    }

    function _request(Request calldata q) private pure returns (bytes32) {
        bytes32[] memory hashes = new bytes32[](q.params.length);
        for (uint256 i; i < q.params.length; ++i) {
            Param calldata p = q.params[i];
            hashes[i] = keccak256(abi.encode(PARAM_TYPEHASH, p.name, p.kind, p.index));
        }
        return
            keccak256(
                abi.encode(REQUEST_TYPEHASH, q.api, keccak256(bytes(q.body)), keccak256(abi.encodePacked(hashes)))
            );
    }
}
