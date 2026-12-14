// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.28;

import { Execution } from "../../../../../src/interfaces/IEphemeralFactory.sol";
import {
    Asset,
    Codes,
    Constraints,
    Handoff,
    Intent,
    Predicate,
    Rule,
    Source,
    Term,
    View
} from "../../../../../src/interfaces/IIntent.sol";
import { Level, Obligation } from "../../../../../src/interfaces/IIntentGuardian.sol";
import { IntentEvaluator } from "../../../../../src/libraries/IntentEvaluator.sol";
import { MockGuardian } from "../../../../mocks/MockGuardian.sol";
import { EphemeralIntentExecutor_Unit_Concrete_Test } from "./EphemeralIntentExecutor.t.sol";
import { IERC20 } from "openzeppelin-contracts/token/ERC20/IERC20.sol";

contract EphemeralIntentExecutor_Handoff_Test is EphemeralIntentExecutor_Unit_Concrete_Test {
    uint256 internal constant DEPOSIT = 100 ether;
    uint256 internal constant FEE = 1 ether;
    uint256 internal constant DESTINATION = 42_161;

    MockGuardian internal s_guardian;

    function setUp() public override {
        super.setUp();
        s_guardian = new MockGuardian(Level.FORWARD);
        vm.label(address(s_guardian), "Guardian");
    }

    function _bridgeIntent() internal view returns (Intent memory) {
        Constraints memory c = _bridge(
            address(s_guardian), uint8(Level.FORWARD), address(s_tokenIn), DESTINATION, s_user, s_user, 10 ether, FEE
        );
        return _intent(c, s_user, s_keeper);
    }

    function test_HandsTheWholeBalanceLessTheFee() external {
        Intent memory intent = _bridgeIntent();
        bytes32 root = _root(intent);
        address at = _fund(root, DEPOSIT);

        _run(s_keeper, root, _execution(intent));

        assertEq(s_tokenIn.balanceOf(s_keeper), FEE, "fee first");
        assertEq(s_guardian.lastAmount(), DEPOSIT - FEE, "the rest to the guardian");
        assertEq(s_tokenIn.balanceOf(address(s_guardian)), DEPOSIT - FEE, "pulled");
        assertEq(s_tokenIn.balanceOf(at), 0, "drained");
        assertEq(s_tokenIn.allowance(at, address(s_guardian)), 0, "approval revoked");

        Obligation memory o = s_guardian.lastObligation();
        assertEq(o.chainId, DESTINATION, "destination");
        assertEq(o.method, keccak256("cctp"), "method");
        assertEq(o.recipient, abi.encodePacked(s_user), "recipient");
        assertEq(o.refund, s_user, "refund");
        assertEq(o.token, abi.encodePacked(address(s_tokenIn)), "delivered token");
        assertEq(o.minAmount, DEPOSIT - FEE, "minimum = consumed - fee");
        assertEq(o.deadline, block.timestamp + 6 hours, "deadline = now + window");
        assertTrue(s_guardian.lastIntentHash() != bytes32(0), "intent hash passed");
    }

    function test_PassesTheKeepersContext() external {
        Intent memory intent = _bridgeIntent();
        bytes32 root = _root(intent);
        _fund(root, DEPOSIT);

        Execution memory e = _execution(intent);
        e.contexts = new bytes[](1);
        e.contexts[0] = abi.encode(uint256(0), uint256(7), uint32(1000));
        _run(s_keeper, root, e);
        assertEq(s_guardian.lastContext(), abi.encode(uint256(0), uint256(7), uint32(1000)), "context");
        assertEq(s_guardian.lastOwner(), s_user, "owner");
        assertEq(s_guardian.lastKeeper(), s_keeper, "keeper");
    }

    function test_WrongLevel_Reverts() external {
        Intent memory intent = _bridgeIntent();
        bytes32 root = _root(intent);
        _fund(root, DEPOSIT);
        s_guardian.setLevel(Level.BONDED);

        vm.expectRevert(abi.encodeWithSelector(IntentEvaluator.WrongLevel.selector, uint16(0)));
        _run(s_keeper, root, _execution(intent));
    }

    /// The keeper's call value goes to the guardian as the context's first word says; the owner's
    /// native at the address stays.
    function test_ForwardsTheKeepersCallValueForMessagingFees() external {
        Intent memory intent = _bridgeIntent();
        bytes32 root = _root(intent);
        address at = _fund(root, DEPOSIT);
        vm.deal(at, 1 ether); // the owner's

        Execution memory e = _withFee(_execution(intent), 0.01 ether);
        vm.prank(s_keeper);
        s_factory.executeIntent{ value: 0.01 ether }(root, e);

        assertEq(s_guardian.lastValue(), 0.01 ether, "the keeper's value forwarded");
        assertEq(s_user.balance, 1 ether, "the owner's native untouched");
    }

    function test_OwnersNative_IsNeverForwarded() external {
        Intent memory intent = _bridgeIntent();
        bytes32 root = _root(intent);
        address at = _fund(root, DEPOSIT);
        vm.deal(at, 1 ether);

        vm.expectRevert(IntentEvaluator.WrongValue.selector);
        _run(s_keeper, root, _withFee(_execution(intent), 0.01 ether));
    }

    function test_UnspentCallValue_Reverts() external {
        Intent memory intent = _bridgeIntent();
        bytes32 root = _root(intent);
        _fund(root, DEPOSIT);
        vm.deal(s_keeper, 1 ether);

        Execution memory e = _withFee(_execution(intent), 0.01 ether);
        vm.prank(s_keeper);
        vm.expectRevert(IntentEvaluator.WrongValue.selector);
        s_factory.executeIntent{ value: 0.02 ether }(root, e);
    }

    /// A refused intent hands the keeper's call value back before the refund.
    function test_Refund_ReturnsTheCallValue() external {
        Intent memory intent = _bridgeIntent();
        intent.deadline = uint64(block.timestamp - 1);
        bytes32 root = _root(intent);
        _fund(root, DEPOSIT);
        vm.deal(s_keeper, 1 ether);

        vm.prank(s_keeper);
        s_factory.executeIntent{ value: 0.01 ether }(root, _execution(intent));
        assertEq(s_keeper.balance, 1 ether, "returned");
        assertEq(s_user.balance, 0, "none to the owner");
    }

    function _withFee(Execution memory e, uint256 fee) internal pure returns (Execution memory) {
        e.contexts = new bytes[](1);
        e.contexts[0] = abi.encode(fee);
        return e;
    }

    function test_Exact_HandsOnlyTheMinimum() external {
        Intent memory intent = _bridgeIntent();
        intent.constraints.rules[0].consume = Codes.EXACT;
        bytes32 root = _root(intent);
        address at = _fund(root, DEPOSIT);

        _run(s_keeper, root, _execution(intent));
        assertEq(s_guardian.lastAmount(), 10 ether - FEE, "the minimum, less the fee");
        assertEq(s_tokenIn.balanceOf(at), DEPOSIT - 10 ether, "the rest stays");
    }

    /// After a keeper route, the handoff's minimum reads a view the route moves: it is fixed before
    /// the route runs. The rule's bound is a floor on what the route left at the holder.
    /// Assets: 0 tokenIn, 1 tokenOut here, 2 tokenOut there.
    ///   terms: 0 CONST 200, 1 PRE_VIEW(stranger's tokenOut), 2 SUB(0, 1), 3 NOW, 4 CONST window, 5 ADD(3, 4),
    ///          6 DELTA(tokenOut, holder)
    ///   predicates: 0 ACCEPTED(0), 1 GTE(6, 0)
    function test_Minimum_IsFixedBeforeTheRoute() external {
        Constraints memory c = _constraints(address(s_router));
        c.assets = new Asset[](3);
        c.assets[0] = _erc20(address(s_tokenIn));
        c.assets[1] = _erc20(address(s_tokenOut));
        c.assets[2] = Asset({ kind: Codes.ERC20, chainId: DESTINATION, token: address(s_tokenOut), id: 0 });
        c.sources = new Source[](1);
        c.sources[0] =
            Source({ kind: Codes.GUARDIAN, target: address(s_guardian), config: abi.encode(uint8(Level.FORWARD)) });
        c.views = new View[](1);
        c.views[0] = View({
            target: address(s_tokenOut), selector: IERC20.balanceOf.selector, args: abi.encode(s_stranger), word: 0
        });
        c.terms = new Term[](7);
        c.terms[0] = _term(Codes.OP_CONST, 0, 0, 200 ether);
        c.terms[1] = _term(Codes.OP_PRE_VIEW, 0, 0, 0);
        c.terms[2] = _term(Codes.OP_SUB, 0, 1, 0);
        c.terms[3] = _term(Codes.OP_NOW, 0, 0, 0);
        c.terms[4] = _term(Codes.OP_CONST, 0, 0, 6 hours);
        c.terms[5] = _term(Codes.OP_ADD, 3, 4, 0);
        c.terms[6] = _term(Codes.OP_DELTA, 1, Codes.HOLDER, 0);
        c.handoffs = new Handoff[](1);
        c.handoffs[0] = Handoff({
            source: 0,
            chainId: DESTINATION,
            method: keccak256("cctp"),
            recipient: abi.encodePacked(s_user),
            refund: s_user,
            input: 1,
            token: abi.encodePacked(address(s_tokenOut)),
            minAmount: 2,
            deadline: 5,
            mode: Codes.HANDOFF_OUTPUT
        });
        c.predicates = new Predicate[](2);
        c.predicates[0] = _pred(Codes.CMP_ACCEPTED, 0, 0);
        c.predicates[1] = _pred(Codes.CMP_GTE, 6, 0);
        c.rules = new Rule[](1);
        c.rules[0] = _rule(_input(0, DEPOSIT), _two(0, 1), NONE, NONE, Codes.DRAIN);
        Intent memory intent = _intent(c, s_user, s_keeper);
        bytes32 root = _root(intent);
        address holder = _fund(root, DEPOSIT);
        s_router.addOut(address(s_tokenOut), 200 ether, holder);
        s_router.addOut(address(s_tokenOut), 150 ether, s_stranger);

        _run(s_keeper, root, _withRoute(_execution(intent), hex"c0ffee"));
        assertEq(s_guardian.lastAmount(), 200 ether, "the route's output handed over");
        assertEq(s_guardian.lastObligation().minAmount, 200 ether, "200 less the stranger's pre-state holding");
    }

    /// A keeper-routed rule bounded only by its handoff is custodial: the guardian binds what it
    /// delivers, not what the route left it.
    function test_KeeperRoute_BoundedOnlyByTheHandoff_IsCustodial() external {
        Intent memory intent = _swapThenBridge(0);
        assertEq(IntentEvaluator.check(intent), IntentEvaluator.CUSTODIAL, "no floor on the route");
    }

    /// The floor on what the route left is measured before the handoff takes it: a route that keeps
    /// the output fails the floor, whatever the bridge would make of the rest.
    function test_KeeperRoute_FloorIsMeasuredBeforeTheHandoff() external {
        Intent memory intent = _swapThenBridge(190 ether);
        bytes32 root = _root(intent);
        address holder = _fund(root, DEPOSIT);

        s_router.addOut(address(s_tokenOut), 1, holder); // keeps the swap's output, hands one unit on
        vm.expectRevert(abi.encodeWithSelector(IntentEvaluator.PredicateFailed.selector, uint16(0)));
        _run(s_keeper, root, _withRoute(_execution(intent), hex"c0ffee"));
    }

    function test_KeeperRoute_FloorMet_HandsTheRouteOutput() external {
        Intent memory intent = _swapThenBridge(190 ether);
        bytes32 root = _root(intent);
        address holder = _fund(root, DEPOSIT);

        s_router.addOut(address(s_tokenOut), 200 ether, holder);
        _run(s_keeper, root, _withRoute(_execution(intent), hex"c0ffee"));
        assertEq(s_guardian.lastAmount(), 200 ether, "the whole route output handed over");
        assertEq(s_tokenOut.balanceOf(holder), 0, "drained");
    }

    /// A route's OUTPUT handoff takes what its own route left, never what another active rule consumes
    /// of the same token: here a second rule hands over tokenOut already held at the address.
    function test_KeeperRoute_LeavesAnotherRulesHolding() external {
        Intent memory intent = _swapThenBridge(190 ether);
        Constraints memory c = intent.constraints;
        Term[] memory terms = new Term[](7);
        for (uint256 i; i < 6; ++i) {
            terms[i] = c.terms[i];
        }
        terms[6] = _term(Codes.OP_CONSUMED, 1, 0, 0);
        c.terms = terms;
        Handoff[] memory handoffs = new Handoff[](2);
        handoffs[0] = c.handoffs[0];
        handoffs[1] = c.handoffs[0];
        handoffs[1].recipient = abi.encodePacked(s_stranger);
        handoffs[1].minAmount = 6;
        c.handoffs = handoffs;
        Predicate[] memory predicates = new Predicate[](3);
        predicates[0] = c.predicates[0];
        predicates[1] = c.predicates[1];
        predicates[2] = _pred(Codes.CMP_ACCEPTED, 1, 0);
        c.predicates = predicates;
        Rule[] memory rules = new Rule[](2);
        rules[0] = c.rules[0];
        rules[1] = _rule(_input(1, 1 ether), _one(2), NONE, NONE, Codes.DRAIN);
        rules[1].routing = Codes.ROUTE_NONE;
        c.rules = rules;
        assertEq(IntentEvaluator.check(intent), IntentEvaluator.OK, "status");

        bytes32 root = _root(intent);
        address holder = _fund(root, DEPOSIT);
        s_tokenOut.mint(holder, 30 ether); // the second rule's input
        s_router.addOut(address(s_tokenOut), 200 ether, holder);

        _run(s_keeper, root, _withRoute(_execution(intent), hex"c0ffee"));
        assertEq(s_tokenOut.balanceOf(address(s_guardian)), 230 ether, "both handed");
        assertEq(s_guardian.lastAmount(), 30 ether, "the second rule hands its own holding");
        assertEq(s_guardian.lastObligation().recipient, abi.encodePacked(s_stranger), "to its own recipient");
    }

    /// Every handoff of an active rule runs, whatever its group, and takes its input whole: a rule
    /// may hand an asset to one handoff only, though it may name that handoff in several groups.
    function test_TwoHandoffsOfOneAsset_IsMalformed() external view {
        Intent memory intent = _bridgeIntent();
        Constraints memory c = intent.constraints;
        Handoff[] memory handoffs = new Handoff[](2);
        handoffs[0] = c.handoffs[0];
        handoffs[1] = c.handoffs[0];
        handoffs[1].method = keccak256("across");
        c.handoffs = handoffs;
        Predicate[] memory predicates = new Predicate[](2);
        predicates[0] = c.predicates[0];
        predicates[1] = _pred(Codes.CMP_ACCEPTED, 1, 0);
        predicates[1].group = 1;
        c.predicates = predicates;
        c.rules[0].then = _two(0, 1);
        assertEq(IntentEvaluator.check(intent), IntentEvaluator.MALFORMED, "two handoffs of one asset");

        c.predicates[1].lhs = 0;
        assertEq(IntentEvaluator.check(intent), IntentEvaluator.OK, "one handoff in two groups");
    }

    /// A keeper-routed swap of tokenIn into tokenOut, handed to the guardian for any method. With a
    /// positive `floor`, the rule also bounds what the route left at the holder.
    ///   terms: 0 CONST 1, 1 NOW, 2 CONST window, 3 ADD(1, 2), 4 DELTA(tokenOut, holder), 5 CONST floor
    ///   predicates: 0 ACCEPTED(0), 1 GTE(4, 5)
    function _swapThenBridge(uint256 floor) internal view returns (Intent memory) {
        Constraints memory c = _constraints(address(s_router));
        c.assets = new Asset[](3);
        c.assets[0] = _erc20(address(s_tokenIn));
        c.assets[1] = _erc20(address(s_tokenOut));
        c.assets[2] = Asset({ kind: Codes.ERC20, chainId: DESTINATION, token: address(s_tokenOut), id: 0 });
        c.sources = new Source[](1);
        c.sources[0] =
            Source({ kind: Codes.GUARDIAN, target: address(s_guardian), config: abi.encode(uint8(Level.FORWARD)) });
        c.terms = new Term[](6);
        c.terms[0] = _term(Codes.OP_CONST, 0, 0, 1);
        c.terms[1] = _term(Codes.OP_NOW, 0, 0, 0);
        c.terms[2] = _term(Codes.OP_CONST, 0, 0, 6 hours);
        c.terms[3] = _term(Codes.OP_ADD, 1, 2, 0);
        c.terms[4] = _term(Codes.OP_DELTA, 1, Codes.HOLDER, 0);
        c.terms[5] = _term(Codes.OP_CONST, 0, 0, floor);
        c.handoffs = new Handoff[](1);
        c.handoffs[0] = Handoff({
            source: 0,
            chainId: DESTINATION,
            method: bytes32(0),
            recipient: abi.encodePacked(s_user),
            refund: s_user,
            input: 1,
            token: abi.encodePacked(address(s_tokenOut)),
            minAmount: 0,
            deadline: 3,
            mode: Codes.HANDOFF_OUTPUT
        });
        c.predicates = new Predicate[](floor > 0 ? 2 : 1);
        c.predicates[0] = _pred(Codes.CMP_ACCEPTED, 0, 0);
        if (floor > 0) {
            c.predicates[1] = _pred(Codes.CMP_GTE, 4, 5);
        }
        c.rules = new Rule[](1);
        c.rules[0] = _rule(_input(0, DEPOSIT), floor > 0 ? _two(0, 1) : _one(0), NONE, NONE, Codes.DRAIN);
        return _intent(c, s_user, s_keeper);
    }
}
