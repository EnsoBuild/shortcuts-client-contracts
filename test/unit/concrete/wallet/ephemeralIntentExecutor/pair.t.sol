// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.28;

import { Token, TokenType } from "../../../../../src/interfaces/IEnsoRouter.sol";
import {
    Asset,
    Codes,
    Constraints,
    Fee,
    Input,
    Intent,
    Predicate,
    Refund,
    Rule,
    Term
} from "../../../../../src/interfaces/IIntent.sol";
import { IntentEvaluator } from "../../../../../src/libraries/IntentEvaluator.sol";
import { MockERC20 } from "../../../../mocks/MockERC20.sol";
import { MockERC721 } from "../../../../mocks/MockERC721.sol";
import { EphemeralIntentExecutor_Unit_Concrete_Test } from "./EphemeralIntentExecutor.t.sol";

/// Redeems an ERC721 input by burning it.
contract BurningRouter {
    uint256 public calls;

    function routeSingle(Token calldata tokenIn, bytes calldata) external payable returns (bytes memory) {
        (address token, uint256 id) = abi.decode(tokenIn.data, (address, uint256));
        MockERC721(token).burn(id);
        ++calls;
        return "";
    }
}

/// Rules that need two inputs at once, like a deposit into a liquidity pool: the rule runs only
/// when both are present, and its route receives both.
contract EphemeralIntentExecutor_Pair_Test is EphemeralIntentExecutor_Unit_Concrete_Test {
    uint256 internal constant AMOUNT_A = 100 ether;
    uint256 internal constant AMOUNT_B = 50 ether;
    uint256 internal constant LP_FLOOR = 10 ether;
    uint256 internal constant FEE = 1 ether;

    MockERC20 internal s_tokenB;

    function setUp() public override {
        super.setUp();
        s_tokenB = new MockERC20("TokenB", "TB");
        vm.label(address(s_tokenB), "TokenB");
    }

    /// Assets: 0 tokenIn (A), 1 tokenB, 2 tokenOut (the LP token). One keeper-routed rule over both
    /// inputs, threshold 2, draining both; outcome: at least LP_FLOOR LP to the owner.
    ///   terms: 0 DELTA(LP, owner), 1 CONST floor
    function _pairConstraints() internal view returns (Constraints memory c) {
        c = _constraints(address(s_router));
        c.assets = new Asset[](3);
        c.assets[0] = _erc20(address(s_tokenIn));
        c.assets[1] = _erc20(address(s_tokenB));
        c.assets[2] = _erc20(address(s_tokenOut));
        c.terms = new Term[](2);
        c.terms[0] = _term(Codes.OP_DELTA, 2, Codes.OWNER, 0);
        c.terms[1] = _term(Codes.OP_CONST, 0, 0, LP_FLOOR);
        c.predicates = new Predicate[](1);
        c.predicates[0] = _pred(Codes.CMP_GTE, 0, 1);
        c.rules = new Rule[](1);
        c.rules[0] = _rule(_inputs(0, AMOUNT_A, 1, AMOUNT_B), _one(0), NONE, NONE, Codes.DRAIN);
        c.rules[0].threshold = 2;
    }

    function _fundB(bytes32 root, uint256 amount) internal {
        s_tokenB.mint(s_factory.getAddress(root), amount);
    }

    function test_BothPresent_RoutesBothTogether() external {
        Intent memory intent = _intent(_pairConstraints(), s_user, s_keeper);
        assertEq(IntentEvaluator.check(intent), IntentEvaluator.OK, "status");
        bytes32 root = _root(intent);
        address at = _fund(root, AMOUNT_A);
        _fundB(root, AMOUNT_B);
        s_router.addOut(address(s_tokenOut), LP_FLOOR, s_user);

        _run(s_keeper, root, _withRoute(_execution(intent), hex"c0ffee"));

        Token[] memory tokens = s_router.lastTokens();
        assertEq(tokens.length, 2, "one call with both inputs");
        assertEq(uint8(tokens[0].tokenType), uint8(TokenType.ERC20), "ERC20");
        assertEq(tokens[0].data, abi.encode(address(s_tokenIn), AMOUNT_A), "token A");
        assertEq(tokens[1].data, abi.encode(address(s_tokenB), AMOUNT_B), "token B");
        assertEq(s_tokenIn.balanceOf(at), 0, "A drained");
        assertEq(s_tokenB.balanceOf(at), 0, "B drained");
        assertEq(s_tokenOut.balanceOf(s_user), LP_FLOOR, "LP delivered");
        assertEq(s_tokenB.allowance(at, address(s_router)), 0, "approval revoked");
    }

    function test_OneMissing_DoesNotRun() external {
        Intent memory intent = _intent(_pairConstraints(), s_user, s_keeper);
        bytes32 root = _root(intent);
        address at = _fund(root, AMOUNT_A);
        _fundB(root, AMOUNT_B - 1); // below B's minimum: absent
        s_router.addOut(address(s_tokenOut), LP_FLOOR, s_user);

        vm.expectRevert(IntentEvaluator.NotExecutable.selector);
        _run(s_keeper, root, _withRoute(_execution(intent), hex"c0ffee"));
        assertEq(s_tokenIn.balanceOf(at), AMOUNT_A, "A waits for B");
    }

    function test_AfterDeadline_RefundsBothInputsWithoutAFee() external {
        Intent memory intent = _intent(_pairConstraints(), s_user, s_keeper);
        bytes32 root = _root(intent);
        address at = _fund(root, AMOUNT_A);
        _fundB(root, 1 ether); // never completed the pair
        vm.warp(intent.deadline + 1);

        _run(s_stranger, root, _execution(intent));

        assertEq(s_tokenIn.balanceOf(s_user), AMOUNT_A, "A back to the owner");
        assertEq(s_tokenB.balanceOf(s_user), 1 ether, "B back to the owner");
        assertEq(s_tokenIn.balanceOf(s_stranger) + s_tokenB.balanceOf(s_stranger), 0, "no refunds listed: no fee");
        assertEq(at.code.length, 0, "terminated");
    }

    function test_ThresholdOutOfRange_IsMalformed() external view {
        Constraints memory c = _pairConstraints();
        c.rules[0].threshold = 3;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "above inputs");
        c.rules[0].threshold = 0;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "zero with inputs");
    }

    function test_SameAssetTwiceInARule_IsMalformed() external view {
        Constraints memory c = _pairConstraints();
        c.rules[0].inputs[1].asset = 0;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "status");
    }

    /// Assets compare by the holding they read: one balance can't be listed twice under ERC20 and
    /// POSITION, with an id on a fungible token, or as native with a token or id.
    function test_OneHoldingListedTwice_IsMalformed() external {
        Constraints memory c = _pairConstraints();
        c.assets[1] = Asset({ kind: Codes.POSITION, chainId: block.chainid, token: address(s_tokenIn), id: 0 });
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "ERC20 and POSITION");
        c.assets[1] = Asset({ kind: Codes.ERC20, chainId: 0, token: address(s_tokenIn), id: 5 });
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "an ERC20 with an id");
        c.assets[0] = _native();
        c.assets[1] = Asset({ kind: Codes.NATIVE, chainId: block.chainid, token: address(1), id: 3 });
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "native twice");

        MockERC721 nft = new MockERC721("NFT", "NFT");
        c.assets[0] = Asset({ kind: Codes.ERC721, chainId: block.chainid, token: address(nft), id: 1 });
        c.assets[1] = Asset({ kind: Codes.ERC721, chainId: block.chainid, token: address(nft), id: 2 });
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.OK, "two ids of a collection");
    }

    /// Under ALL matching two rules may not consume the same asset; under FIRST only one runs.
    function test_SharedInputAcrossRules_OnlyUnderFirstMatch() external view {
        Constraints memory c = _pairConstraints();
        c.rules = new Rule[](2);
        c.rules[0] = _rule(_inputs(0, AMOUNT_A, 1, AMOUNT_B), _one(0), NONE, NONE, Codes.DRAIN);
        c.rules[0].threshold = 2;
        c.rules[1] = _rule(_input(0, AMOUNT_A), _one(0), NONE, NONE, Codes.DRAIN);
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "all");
        c.matching = Codes.MATCH_FIRST;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.OK, "first");
    }

    /// Either token alone, with a 1-token fee in whichever arrived: candidates A then B.
    ///   terms: 0 DELTA(LP, owner), 1 CONST floor, 2 CONST fee
    function _eitherConstraints() internal view returns (Constraints memory c) {
        c = _pairConstraints();
        c.terms = new Term[](3);
        c.terms[0] = _term(Codes.OP_DELTA, 2, Codes.OWNER, 0);
        c.terms[1] = _term(Codes.OP_CONST, 0, 0, LP_FLOOR);
        c.terms[2] = _term(Codes.OP_CONST, 0, 0, FEE);
        c.rules[0].threshold = 1;
        c.rules[0].fees = new Fee[](2);
        c.rules[0].fees[0] = Fee({ asset: 0, amount: 2 });
        c.rules[0].fees[1] = Fee({ asset: 1, amount: 2 });
    }

    function _runEither(Constraints memory c, uint256 a, uint256 b) internal returns (address at) {
        Intent memory intent = _intent(c, s_user, s_keeper);
        assertEq(IntentEvaluator.check(intent), IntentEvaluator.OK, "status");
        bytes32 root = _root(intent);
        at = s_factory.getAddress(root);
        if (a > 0) {
            _fund(root, a);
        }
        if (b > 0) {
            _fundB(root, b);
        }
        s_router.addOut(address(s_tokenOut), LP_FLOOR, s_user);
        _run(s_keeper, root, _withRoute(_execution(intent), hex"c0ffee"));
    }

    function test_Fee_PaidInTheFirstPresentCandidate() external {
        _runEither(_eitherConstraints(), AMOUNT_A, AMOUNT_B);
        assertEq(s_tokenIn.balanceOf(s_keeper), FEE, "fee in A, the first candidate");
        assertEq(s_tokenB.balanceOf(s_keeper), 0, "nothing in B");
        Token[] memory tokens = s_router.lastTokens();
        assertEq(tokens[0].data, abi.encode(address(s_tokenIn), AMOUNT_A - FEE), "A less the fee");
        assertEq(tokens[1].data, abi.encode(address(s_tokenB), AMOUNT_B), "all of B");
    }

    function test_Fee_FallsBackWhenTheFirstIsAbsent() external {
        address at = _runEither(_eitherConstraints(), 0, AMOUNT_B);
        assertEq(s_tokenB.balanceOf(s_keeper), FEE, "fee in B");
        assertEq(s_tokenIn.balanceOf(s_keeper), 0, "nothing in A");
        assertEq(s_tokenB.balanceOf(at), 0, "B drained");
        assertEq(s_tokenOut.balanceOf(s_user), LP_FLOOR, "delivered");
    }

    function test_Fee_NoCandidatePresent_KeeperGoesUnpaid() external {
        Constraints memory c = _eitherConstraints();
        c.rules[0].fees = _fee(0, 2); // only A is a candidate
        _runEither(c, 0, AMOUNT_B);
        assertEq(s_tokenB.balanceOf(s_keeper) + s_tokenIn.balanceOf(s_keeper), 0, "no fee");
        assertEq(s_tokenOut.balanceOf(s_user), LP_FLOOR, "still delivered");
    }

    function test_Fee_CandidateOutsideTheInputs_IsMalformed() external view {
        Constraints memory c = _eitherConstraints();
        c.rules[0].fees[1].asset = 2; // the LP token: not an input
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "status");
    }

    /// A rule without inputs runs no route and pays one fee candidate, from the holder. Without a
    /// record it could run again at once, so it needs one.
    function test_Fee_RuleWithoutInputs_TakesOneCandidate() external view {
        Constraints memory c = _eitherConstraints();
        c.rules[0].inputs = new Input[](0);
        c.rules[0].threshold = 0;
        c.rules[0].routing = Codes.ROUTE_NONE;
        c.lifetime.count = 3;
        c.rules[0].fees[1].asset = 2;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "two candidates");
        c.rules[0].fees = _fee(2, 2); // any asset, paid from the holder
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.OK, "one");
        c.lifetime.count = 0;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.CUSTODIAL, "no record");
    }

    /// A route runs as the router, never as the owner: a rule without inputs has nothing to route.
    function test_RouteWithoutInputs_IsMalformed() external view {
        Constraints memory c = _eitherConstraints();
        c.rules[0].inputs = new Input[](0);
        c.rules[0].threshold = 0;
        c.rules[0].fees = _fee(2, 2);
        c.lifetime.count = 3;
        c.rules[0].routing = Codes.ROUTE_KEEPER;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "keeper route");
        c.rules[0].routing = Codes.ROUTE_COMMITTED;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "committed route");
    }

    /// A one-shot rule that can run on part of its inputs must drain: otherwise a keeper could take
    /// the profitable input and strand the rest.
    function test_OncePartialThreshold_NeedsDrain() external view {
        Constraints memory c = _pairConstraints();
        c.lifetime.kind = Codes.ONCE;
        c.rules[0].threshold = 1;
        c.rules[0].consume = Codes.EXACT;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "exact");
        c.rules[0].consume = Codes.DRAIN;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.OK, "drain");
    }

    /// What a rule consumes is keyed on the asset's index: one token under two indices is refused,
    /// including chain 0 written for the leaf's own chain.
    function test_SameTokenUnderTwoIndices_IsMalformed() external view {
        Constraints memory c = _pairConstraints();
        Asset[] memory assets = new Asset[](4);
        for (uint256 i; i < 3; ++i) {
            assets[i] = c.assets[i];
        }
        assets[3] = Asset({ kind: Codes.ERC20, chainId: 0, token: address(s_tokenIn), id: 0 });
        c.assets = assets;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "chain 0 = here");
        c.assets[3].kind = Codes.ERC721;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.OK, "another kind");
    }

    /// A refund entry listed twice would pay its fee twice.
    function test_RefundListedTwice_IsMalformed() external view {
        Constraints memory c = _pairConstraints();
        c.refunds = new Refund[](2);
        c.refunds[0] = Refund({ asset: 0, fee: 1 });
        c.refunds[1] = Refund({ asset: 0, fee: 1 });
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "twice");
        c.refunds[1].asset = 1;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.OK, "two assets");
    }

    /// Outcomes are measured once, after every route: under ALL matching another route beside a
    /// keeper route could deliver what the keeper rule's floor measures.
    function test_KeeperRouteBesideAnotherRoute_OnlyUnderFirstMatch() external view {
        Constraints memory c = _pairConstraints();
        c.rules[0] = _rule(_input(0, AMOUNT_A), _one(0), NONE, NONE, Codes.DRAIN);
        c.rules = _append(c.rules, _rule(_input(1, AMOUNT_B), new uint16[](0), NONE, NONE, Codes.DRAIN));
        c.rules[1].routing = Codes.ROUTE_COMMITTED;
        c.rules[1].route = hex"c0ffee";
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.MALFORMED, "all");
        c.rules[1].routing = Codes.ROUTE_NONE;
        c.rules[1].route = "";
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.OK, "beside no route");
        c.rules[1].routing = Codes.ROUTE_COMMITTED;
        c.rules[1].route = hex"c0ffee";
        c.matching = Codes.MATCH_FIRST;
        assertEq(IntentEvaluator.check(_intent(c, s_user, s_keeper)), IntentEvaluator.OK, "first");
    }

    /// An ERC721 asset is the committed token, not the collection: another token of the collection
    /// held by the owner doesn't meet a floor on it.
    ///   terms: 0 BALANCE(nft #7, owner), 1 CONST 1
    function test_Erc721Balance_CountsTheCommittedToken() external {
        MockERC721 nft = new MockERC721("NFT", "NFT");
        nft.mint(s_user, 8);
        nft.mint(s_stranger, 7);
        Constraints memory c = _constraints(address(0));
        c.assets = new Asset[](2);
        c.assets[0] = _erc20(address(s_tokenIn));
        c.assets[1] = Asset({ kind: Codes.ERC721, chainId: block.chainid, token: address(nft), id: 7 });
        c.terms = new Term[](2);
        c.terms[0] = _term(Codes.OP_BALANCE, 1, Codes.OWNER, 0);
        c.terms[1] = _term(Codes.OP_CONST, 0, 0, 1);
        c.predicates = new Predicate[](1);
        c.predicates[0] = _pred(Codes.CMP_GTE, 0, 1);
        c.rules = new Rule[](1);
        c.rules[0] = _rule(_input(0, AMOUNT_A), _one(0), NONE, NONE, Codes.DRAIN);
        c.rules[0].routing = Codes.ROUTE_NONE;
        c.lifetime.count = 1;
        Intent memory intent = _intent(c, s_user, s_keeper);
        bytes32 root = _root(intent);
        _fund(root, AMOUNT_A);

        vm.expectRevert(abi.encodeWithSelector(IntentEvaluator.PredicateFailed.selector, uint16(0)));
        _run(s_keeper, root, _execution(intent));

        vm.prank(s_stranger);
        nft.transferFrom(s_stranger, s_user, 7);
        _run(s_keeper, root, _execution(intent));
    }

    /// A route that burns its ERC721 input, as a position redemption does, completes: the approval
    /// cleanup and the frame count a burned token as gone, without reading a reverting ownerOf.
    function test_RouteBurnsTheErc721Input() external {
        MockERC721 nft = new MockERC721("NFT", "NFT");
        BurningRouter router = new BurningRouter();
        Constraints memory c = _constraints(address(router));
        c.assets = new Asset[](1);
        c.assets[0] = Asset({ kind: Codes.ERC721, chainId: block.chainid, token: address(nft), id: 7 });
        c.rules = new Rule[](1);
        c.rules[0] = _rule(_input(0, 1), new uint16[](0), NONE, NONE, Codes.DRAIN);
        c.rules[0].routing = Codes.ROUTE_COMMITTED;
        c.rules[0].route = hex"c0ffee";
        Intent memory intent = _intent(c, s_user, s_keeper);
        assertEq(IntentEvaluator.check(intent), IntentEvaluator.OK, "status");
        bytes32 root = _root(intent);
        nft.mint(s_factory.getAddress(root), 7);

        _run(s_keeper, root, _execution(intent));
        assertEq(router.calls(), 1, "routed");
        vm.expectRevert();
        nft.ownerOf(7); // burned
    }

    function _append(Rule[] memory rules, Rule memory rule) internal pure returns (Rule[] memory out) {
        out = new Rule[](rules.length + 1);
        for (uint256 i; i < rules.length; ++i) {
            out[i] = rules[i];
        }
        out[rules.length] = rule;
    }
}
