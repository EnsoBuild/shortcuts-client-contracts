// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.28;

import { BridgeGuardian } from "../../../../../src/intent/BridgeGuardian.sol";
import { RelayOrders } from "../../../../../src/intent/RelayOrders.sol";
import { Token, TokenType } from "../../../../../src/interfaces/IEnsoRouter.sol";
import { Obligation } from "../../../../../src/interfaces/IIntentGuardian.sol";
import { IAcrossSpokePool } from "../../../../../src/interfaces/bridges/IAcrossSpokePool.sol";
import { IRelayDepository } from "../../../../../src/interfaces/bridges/IRelayDepository.sol";
import { ITokenMessengerV2 } from "../../../../../src/interfaces/bridges/ITokenMessengerV2.sol";
import { MockRelayDepository } from "../../../../mocks/MockBridges.sol";
import { MockERC20 } from "../../../../mocks/MockERC20.sol";
import { Test } from "forge-std/Test.sol";

/// The Relay method, run against an order from a live Relay quote (Base USDC to Arbitrum USDC,
/// 100 USDC, refundTo 0x1111…, recipient 0x2222…). The guardian must arrive at the quote's orderId.
contract BridgeGuardian_Relay_Unit_Concrete_Test is Test {
    uint256 internal constant BASE = 8453;
    uint256 internal constant ARBITRUM = 42_161;
    address internal constant USDC_BASE = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant USDC_ARBITRUM = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    /// Relay's fill contract on both chains (their erc20Router).
    address internal constant FILL = 0x0729E2a4716d9f7dD17858d5d504426D228697f7;
    address internal constant OWNER = 0x1111111111111111111111111111111111111111;
    address internal constant RECIPIENT = 0x2222222222222222222222222222222222222222;
    uint256 internal constant AMOUNT = 100e6;
    uint256 internal constant MINIMUM = 97_963_997;
    uint32 internal constant DEADLINE = 1_797_280_418;
    /// The quote's orderId.
    bytes32 internal constant ORDER_ID = 0x21db55588e4f4f1204e04affe9de5cf841e602414093edab0e8dab47c9b06680;

    address internal s_intent = makeAddr("Intent");
    address internal s_keeper = makeAddr("Keeper");
    MockERC20 internal s_usdc;
    MockRelayDepository internal s_depository;
    BridgeGuardian internal s_guardian;

    function setUp() public {
        vm.chainId(BASE);
        vm.warp(DEADLINE - 1 days);
        deployCodeTo("MockERC20.sol:MockERC20", abi.encode("USD Coin", "USDC"), USDC_BASE);
        s_usdc = MockERC20(USDC_BASE);
        s_depository = new MockRelayDepository();
        s_guardian = _guardian(IRelayDepository(address(s_depository)));

        s_usdc.mint(s_intent, AMOUNT + 1);
        vm.prank(s_intent);
        s_usdc.approve(address(s_guardian), type(uint256).max);
    }

    function _guardian(IRelayDepository depository) internal returns (BridgeGuardian) {
        BridgeGuardian.RelayChain[] memory chains = new BridgeGuardian.RelayChain[](2);
        chains[0] = BridgeGuardian.RelayChain({ chainId: BASE, slug: "base", fill: FILL });
        chains[1] = BridgeGuardian.RelayChain({ chainId: ARBITRUM, slug: "arbitrum", fill: FILL });
        return new BridgeGuardian(
            ITokenMessengerV2(address(0)),
            address(0),
            new BridgeGuardian.CctpDestination[](0),
            IAcrossSpokePool(address(0)),
            new uint256[](0),
            depository,
            chains
        );
    }

    /// The live quote's orderData, field for field.
    function _order() internal pure returns (RelayOrders.Order memory order) {
        order.version = "v1";
        order.solverChainId = "base";
        order.solver = 0xf70da97812CB96acDF810712Aa562db8dfA3dbEF;
        order.salt = 0xc594d97527fd9be97a50dd8ef61ffffa2fe5457c08149c145332ba3b0c3781b1;
        order.inputs = new RelayOrders.Input[](1);
        order.inputs[0].payment = RelayOrders.InputPayment({
            chainId: "base", currency: abi.encodePacked(USDC_BASE), amount: AMOUNT, weight: 1
        });
        order.inputs[0].refunds = new RelayOrders.InputRefund[](2);
        order.inputs[0].refunds[0] = _refund("base", OWNER, USDC_BASE);
        order.inputs[0].refunds[1] = _refund("arbitrum", RECIPIENT, USDC_ARBITRUM);
        order.output.chainId = "arbitrum";
        order.output.payments = new RelayOrders.OutputPayment[](1);
        order.output.payments[0] = RelayOrders.OutputPayment({
            recipient: abi.encodePacked(RECIPIENT),
            currency: abi.encodePacked(USDC_ARBITRUM),
            minimumAmount: MINIMUM,
            expectedAmount: 99_963_262
        });
        order.output.calls = new bytes[](0);
        order.output.deadline = DEADLINE;
        order.output.extraData = abi.encode(FILL);
        order.fees = new RelayOrders.Fee[](0);
    }

    function _refund(
        string memory chainId,
        address recipient,
        address currency
    )
        internal
        pure
        returns (RelayOrders.InputRefund memory)
    {
        return RelayOrders.InputRefund({
            chainId: chainId,
            recipient: abi.encodePacked(recipient),
            currency: abi.encodePacked(currency),
            minimumAmount: 0,
            deadline: DEADLINE,
            extraData: abi.encode(FILL)
        });
    }

    function _obligation() internal view returns (Obligation memory) {
        return Obligation({
            chainId: ARBITRUM,
            method: s_guardian.RELAY(),
            recipient: RECIPIENT,
            refund: OWNER,
            token: USDC_ARBITRUM,
            minAmount: MINIMUM,
            deadline: DEADLINE
        });
    }

    function _context(RelayOrders.Order memory order) internal view returns (bytes memory) {
        return abi.encode(uint256(0), s_guardian.RELAY(), abi.encode(order));
    }

    function _accept(Obligation memory o, RelayOrders.Order memory order, uint256 amount) internal returns (bytes32) {
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, amount) });
        bytes memory context = _context(order);
        vm.prank(s_intent);
        return s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, amount, o, context);
    }

    function _accept(RelayOrders.Order memory order) internal returns (bytes32) {
        return _accept(_obligation(), order, AMOUNT);
    }

    function _invalid(RelayOrders.Order memory order) internal {
        Obligation memory o = _obligation();
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(order);
        vm.expectRevert(BridgeGuardian.InvalidOrder.selector);
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }

    function test_Relay_OrderId_MatchesRelay() external pure {
        assertEq(RelayOrders.id(_order()), ORDER_ID, "the domainless EIP-712 hash of the order");
    }

    function test_Relay_DepositsTheLiveQuoteAgainstItsOrderId() external {
        _accept(_order());

        MockRelayDepository.Deposit memory d = s_depository.last();
        assertEq(d.id, ORDER_ID, "the quote's orderId");
        assertEq(d.depositor, OWNER, "credited to the owner");
        assertEq(d.token, USDC_BASE, "token");
        assertEq(d.amount, AMOUNT, "amount");
        assertEq(s_usdc.balanceOf(address(s_guardian)), 0, "nothing rests");
        assertEq(s_usdc.allowance(address(s_guardian), address(s_depository)), 0, "approval consumed");
    }

    /// The solver, salt, expected amount and refund minimums and deadlines reach no one's funds: the
    /// keeper may choose them, and the deposit pays the order they make.
    function test_Relay_KeeperFields() external {
        RelayOrders.Order memory order = _order();
        order.solverChainId = "arbitrum";
        order.solver = s_keeper;
        order.salt = 7;
        order.output.payments[0].expectedAmount = MINIMUM;
        order.inputs[0].refunds[0].minimumAmount = 1;
        order.inputs[0].refunds[1].deadline = DEADLINE - 1;
        _accept(order);
        assertEq(s_depository.last().id, RelayOrders.id(order), "the keeper's order");
        assertTrue(RelayOrders.id(order) != ORDER_ID, "a different order");
    }

    /// One refund suffices, on either side.
    function test_Relay_EitherRefundAlone() external {
        RelayOrders.Order memory origin = _order();
        origin.inputs[0].refunds = new RelayOrders.InputRefund[](1);
        origin.inputs[0].refunds[0] = _refund("base", OWNER, USDC_BASE);
        _accept(origin);

        s_usdc.mint(s_intent, AMOUNT);
        RelayOrders.Order memory destination = _order();
        destination.inputs[0].refunds = new RelayOrders.InputRefund[](1);
        destination.inputs[0].refunds[0] = _refund("arbitrum", RECIPIENT, USDC_ARBITRUM);
        _accept(destination);
    }

    function test_Relay_OtherVersion_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.version = "v2";
        _invalid(order);
    }

    function test_Relay_Fees_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.fees = new RelayOrders.Fee[](1);
        order.fees[0] = RelayOrders.Fee({
            recipientChainId: "base",
            recipient: abi.encodePacked(s_keeper),
            currencyChainId: "base",
            currency: abi.encodePacked(USDC_BASE),
            amount: 1
        });
        _invalid(order);
    }

    function test_Relay_TwoInputs_Reverts() external {
        RelayOrders.Order memory order = _order();
        RelayOrders.Input memory input = order.inputs[0];
        order.inputs = new RelayOrders.Input[](2);
        order.inputs[0] = input;
        order.inputs[1] = input;
        _invalid(order);
    }

    function test_Relay_PaymentOnAnotherChain_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.inputs[0].payment.chainId = "arbitrum";
        _invalid(order);
    }

    function test_Relay_PaymentInAnotherToken_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.inputs[0].payment.currency = abi.encodePacked(USDC_ARBITRUM);
        _invalid(order);
    }

    /// A deposit landing before the keeper's transaction raises the handed amount: the quote no
    /// longer pays for it, and the keeper requotes.
    function test_Relay_PaymentOtherThanHanded_Reverts() external {
        Obligation memory o = _obligation();
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT + 1) });
        bytes memory context = _context(_order());
        vm.expectRevert(BridgeGuardian.InvalidOrder.selector);
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT + 1, o, context);
    }

    function test_Relay_NoRefund_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.inputs[0].refunds = new RelayOrders.InputRefund[](0);
        _invalid(order);
    }

    function test_Relay_RefundToTheKeeper_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.inputs[0].refunds[0].recipient = abi.encodePacked(s_keeper);
        _invalid(order);

        order = _order();
        order.inputs[0].refunds[1].recipient = abi.encodePacked(s_keeper);
        _invalid(order);
    }

    /// The origin refund goes to the owner and the destination one to the recipient, never crossed.
    function test_Relay_RefundToTheOtherParty_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.inputs[0].refunds[0].recipient = abi.encodePacked(RECIPIENT);
        _invalid(order);

        order = _order();
        order.inputs[0].refunds[1].recipient = abi.encodePacked(OWNER);
        _invalid(order);
    }

    function test_Relay_RefundInAnotherToken_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.inputs[0].refunds[0].currency = abi.encodePacked(USDC_ARBITRUM);
        _invalid(order);

        order = _order();
        order.inputs[0].refunds[1].currency = abi.encodePacked(USDC_BASE);
        _invalid(order);
    }

    function test_Relay_RefundOnAThirdChain_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.inputs[0].refunds[1].chainId = "optimism";
        _invalid(order);
    }

    function test_Relay_RefundThroughAnotherContract_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.inputs[0].refunds[0].extraData = abi.encode(s_keeper);
        _invalid(order);
    }

    function test_Relay_OutputOnAnotherChain_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.output.chainId = "optimism";
        _invalid(order);
    }

    function test_Relay_TwoPayments_Reverts() external {
        RelayOrders.Order memory order = _order();
        RelayOrders.OutputPayment memory payment = order.output.payments[0];
        order.output.payments = new RelayOrders.OutputPayment[](2);
        order.output.payments[0] = payment;
        order.output.payments[1] = payment;
        _invalid(order);
    }

    function test_Relay_PaymentToTheKeeper_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.output.payments[0].recipient = abi.encodePacked(s_keeper);
        _invalid(order);
    }

    /// Addresses are exactly their 20 bytes: a padded word is another order.
    function test_Relay_PaddedRecipient_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.output.payments[0].recipient = abi.encode(RECIPIENT);
        _invalid(order);
    }

    function test_Relay_PaymentInAnotherToken_Destination_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.output.payments[0].currency = abi.encodePacked(USDC_BASE);
        _invalid(order);
    }

    function test_Relay_DestinationCalls_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.output.calls = new bytes[](1);
        order.output.calls[0] = hex"01";
        _invalid(order);
    }

    function test_Relay_FillThroughAnotherContract_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.output.extraData = abi.encode(s_keeper);
        _invalid(order);
    }

    function test_Relay_MinimumBelowTheFloor_Reverts() external {
        Obligation memory o = _obligation();
        o.minAmount = MINIMUM + 1;
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(_order());
        vm.expectRevert(abi.encodeWithSelector(BridgeGuardian.BelowMinimum.selector, MINIMUM, MINIMUM + 1));
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }

    function test_Relay_DeadlineAfterTheObligation_Reverts() external {
        Obligation memory o = _obligation();
        o.deadline = DEADLINE - 1;
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(_order());
        vm.expectRevert(abi.encodeWithSelector(BridgeGuardian.DeadlineTooLate.selector, DEADLINE, DEADLINE - 1));
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }

    function test_Relay_DeadlineTooEarly_Reverts() external {
        vm.warp(DEADLINE - 10 minutes);
        Obligation memory o = _obligation();
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(_order());
        vm.expectRevert(abi.encodeWithSelector(BridgeGuardian.DeadlineTooEarly.selector, DEADLINE));
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }

    function test_Relay_NotARelayDestination_Reverts() external {
        Obligation memory o = _obligation();
        o.chainId = 10;
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(_order());
        vm.expectRevert(abi.encodeWithSelector(BridgeGuardian.UnsupportedDestination.selector, 10));
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }

    function test_Relay_LocalChain_Reverts() external {
        Obligation memory o = _obligation();
        o.chainId = BASE;
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(_order());
        vm.expectRevert(abi.encodeWithSelector(BridgeGuardian.UnsupportedDestination.selector, BASE));
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }

    function test_Relay_NotOnThisChain_Reverts() external {
        BridgeGuardian guardian = _guardian(IRelayDepository(address(0)));
        Obligation memory o = _obligation();
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(_order());
        vm.startPrank(s_intent);
        s_usdc.approve(address(guardian), AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(BridgeGuardian.UnsupportedMethod.selector, s_guardian.RELAY()));
        guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
        vm.stopPrank();
    }

    function test_Relay_RefundToTheIntentAddress_Reverts() external {
        Obligation memory o = _obligation();
        o.refund = s_intent;
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(_order());
        vm.expectRevert(BridgeGuardian.RefundToCaller.selector);
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }

    function test_Relay_RefundNotTheOwner_Reverts() external {
        Obligation memory o = _obligation();
        o.refund = RECIPIENT;
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(_order());
        vm.expectRevert(BridgeGuardian.RefundNotOwner.selector);
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }
}
