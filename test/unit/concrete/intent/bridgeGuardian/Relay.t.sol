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

    /// Non-EVM destinations, by Enso's hashed-name ids. Their orders carry empty extraData there.
    uint256 internal constant SOLANA = 1_861_167_595;
    uint256 internal constant BITCOIN = 2_112_777_754;
    /// Live quote: 100 Base USDC to Solana USDC. Keys are their base58 strings decoded.
    bytes32 internal constant SOLANA_RECIPIENT = 0x7e8c088760bfde1dddcf32c17f209b8242ee52aaf131facd88d0ea2c6d0b06f2;
    bytes32 internal constant SOLANA_USDC = 0xc6fa7af3bedbad3a3d65f36aabc97431b1bbe4c2d2f6e0e47ca60203452f5d61;
    bytes32 internal constant SOLANA_ORDER_ID = 0xc1d142cabba250656f62ea868c1c0ccc27f1ef5ed82f0e929c903b543408e06e;
    /// Live quote: 100 Base USDC to BTC. A SegWit address is its witness version byte and program.
    bytes internal constant BITCOIN_RECIPIENT = hex"00ab0d3ac7f5ade2f9dbfc024cd2e7164d68c1abae";
    /// Relay's BTC currency, bc1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqmql8k8, decoded the same way: 20 zero bytes.
    bytes internal constant BTC = hex"0000000000000000000000000000000000000000";
    bytes32 internal constant BITCOIN_ORDER_ID = 0x4934180612ee779a6c5bd25dbfdc4f4ccfbbc8d3b9efe9bac884c71fd4e912a6;
    /// Atlas, by its own id. Live quote: 100 Base USDC to Atlas USDT, whose currency Relay names
    /// "1" and hashes as 16 bytes; the recipient is a 20-byte address.
    uint256 internal constant ATLAS = 33_003;
    bytes internal constant ATLAS_USDT = hex"00000000000000000000000000000001";
    bytes32 internal constant ATLAS_ORDER_ID = 0xe5f8ebc7baa4018e2283f7517759cbf66a54242e3ab1458b459827906b5d0bf7;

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
        BridgeGuardian.RelayChain[] memory chains = new BridgeGuardian.RelayChain[](5);
        chains[0] = BridgeGuardian.RelayChain({ chainId: BASE, slug: "base", extraData: abi.encode(FILL) });
        chains[1] = BridgeGuardian.RelayChain({ chainId: ARBITRUM, slug: "arbitrum", extraData: abi.encode(FILL) });
        chains[2] = BridgeGuardian.RelayChain({ chainId: SOLANA, slug: "solana", extraData: "" });
        chains[3] = BridgeGuardian.RelayChain({ chainId: BITCOIN, slug: "bitcoin", extraData: "" });
        chains[4] = BridgeGuardian.RelayChain({ chainId: ATLAS, slug: "atlas", extraData: "" });
        return new BridgeGuardian(
            ITokenMessengerV2(address(0)),
            address(0),
            new BridgeGuardian.CctpDestination[](0),
            IAcrossSpokePool(address(0)),
            new BridgeGuardian.AcrossChain[](0),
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
            recipient: abi.encodePacked(RECIPIENT),
            refund: OWNER,
            token: abi.encodePacked(USDC_ARBITRUM),
            minAmount: MINIMUM,
            deadline: DEADLINE
        });
    }

    /// A live non-EVM quote's orderData: Base USDC in, refunds on Base and on the destination, one
    /// payment out, all with the destination's empty extraData there.
    function _nonEvm(
        string memory slug,
        uint256 salt,
        bytes memory recipient,
        bytes memory currency,
        uint256 minimum,
        uint256 expected,
        uint32 deadline
    )
        internal
        pure
        returns (RelayOrders.Order memory order)
    {
        order.version = "v1";
        order.solverChainId = "base";
        order.solver = 0xf70da97812CB96acDF810712Aa562db8dfA3dbEF;
        order.salt = salt;
        order.inputs = new RelayOrders.Input[](1);
        order.inputs[0].payment = RelayOrders.InputPayment({
            chainId: "base", currency: abi.encodePacked(USDC_BASE), amount: AMOUNT, weight: 1
        });
        order.inputs[0].refunds = new RelayOrders.InputRefund[](2);
        order.inputs[0].refunds[0] = _refund("base", OWNER, USDC_BASE);
        order.inputs[0].refunds[0].deadline = deadline;
        order.inputs[0].refunds[1] = RelayOrders.InputRefund({
            chainId: slug, recipient: recipient, currency: currency, minimumAmount: 0, deadline: deadline, extraData: ""
        });
        order.output.chainId = slug;
        order.output.payments = new RelayOrders.OutputPayment[](1);
        order.output.payments[0] = RelayOrders.OutputPayment({
            recipient: recipient, currency: currency, minimumAmount: minimum, expectedAmount: expected
        });
        order.output.calls = new bytes[](0);
        order.output.deadline = deadline;
        order.output.extraData = "";
        order.fees = new RelayOrders.Fee[](0);
    }

    function _nonEvmObligation(uint256 chainId, RelayOrders.Order memory order) internal returns (Obligation memory) {
        vm.warp(order.output.deadline - 1 days);
        RelayOrders.OutputPayment memory payment = order.output.payments[0];
        return Obligation({
            chainId: chainId,
            method: s_guardian.RELAY(),
            recipient: payment.recipient,
            refund: OWNER,
            token: payment.currency,
            minAmount: payment.minimumAmount,
            deadline: order.output.deadline
        });
    }

    function _acceptNonEvm(uint256 chainId, RelayOrders.Order memory order, bytes32 orderId) internal {
        assertEq(RelayOrders.id(order), orderId, "the quote's orderId");
        _accept(_nonEvmObligation(chainId, order), order, AMOUNT);
        assertEq(s_depository.last().id, orderId, "deposited against it");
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

    /// A live Solana quote: the recipient and USDC are 32-byte keys, compared as committed.
    function test_Relay_Solana_LiveQuote() external {
        RelayOrders.Order memory order = _nonEvm(
            "solana",
            0x2bc38267fb83f7c550e2bbb722d169825227f12ad24b62f2dd99df261c8ef0a7,
            abi.encodePacked(SOLANA_RECIPIENT),
            abi.encodePacked(SOLANA_USDC),
            97_950_791,
            99_949_786,
            1_797_886_122
        );
        _acceptNonEvm(SOLANA, order, SOLANA_ORDER_ID);
    }

    /// A live Bitcoin quote: a P2WPKH recipient, and BTC named as Relay names it.
    function test_Relay_Bitcoin_LiveQuote() external {
        RelayOrders.Order memory order = _nonEvm(
            "bitcoin",
            0xd0fb2c731809112147fb38e641781600527574f75ce2226363c5807197788d54,
            BITCOIN_RECIPIENT,
            BTC,
            210_454,
            214_749,
            1_797_888_194
        );
        _acceptNonEvm(BITCOIN, order, BITCOIN_ORDER_ID);
    }

    /// A live Atlas quote: an EVM-style recipient, and USDT as Relay hashes its currency "1".
    function test_Relay_Atlas_LiveQuote() external {
        RelayOrders.Order memory order = _nonEvm(
            "atlas",
            0xd059804d31e87308f91724024459fbfa43b392eba54178e04427cf23a3df521a,
            abi.encodePacked(RECIPIENT),
            ATLAS_USDT,
            9_781_034_883,
            9_980_647_840,
            1_798_054_928
        );
        _acceptNonEvm(ATLAS, order, ATLAS_ORDER_ID);
    }

    /// Atlas USDT committed any other way than Relay's 16 bytes is not the quoted currency.
    function test_Relay_Atlas_OtherTokenEncoding_Reverts() external {
        RelayOrders.Order memory order = _nonEvm(
            "atlas",
            0xd059804d31e87308f91724024459fbfa43b392eba54178e04427cf23a3df521a,
            abi.encodePacked(RECIPIENT),
            ATLAS_USDT,
            9_781_034_883,
            9_980_647_840,
            1_798_054_928
        );
        Obligation memory o = _nonEvmObligation(ATLAS, order);
        o.token = abi.encodePacked(uint256(1));
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(order);
        vm.expectRevert(BridgeGuardian.InvalidOrder.selector);
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }

    /// A non-EVM destination's extraData is its own: an EVM fill contract there is refused.
    function test_Relay_Solana_FillExtraData_Reverts() external {
        RelayOrders.Order memory order = _nonEvm(
            "solana",
            0x2bc38267fb83f7c550e2bbb722d169825227f12ad24b62f2dd99df261c8ef0a7,
            abi.encodePacked(SOLANA_RECIPIENT),
            abi.encodePacked(SOLANA_USDC),
            97_950_791,
            99_949_786,
            1_797_886_122
        );
        order.output.extraData = abi.encode(FILL);
        Obligation memory o = _nonEvmObligation(SOLANA, order);
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(order);
        vm.expectRevert(BridgeGuardian.InvalidOrder.selector);
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }

    /// Bytes compare exactly: a committed recipient padded to 32 bytes is another recipient.
    function test_Relay_PaddedCommittedRecipient_Reverts() external {
        Obligation memory o = _obligation();
        o.recipient = abi.encode(RECIPIENT);
        Token memory token = Token({ tokenType: TokenType.ERC20, data: abi.encode(USDC_BASE, AMOUNT) });
        bytes memory context = _context(_order());
        vm.expectRevert(BridgeGuardian.InvalidOrder.selector);
        vm.prank(s_intent);
        s_guardian.accept(keccak256("intent"), OWNER, s_keeper, token, AMOUNT, o, context);
    }

    /// The salt, expected amount and refund minimums and deadlines are left to the order: the
    /// deposit pays the order they make.
    function test_Relay_KeeperFields() external {
        RelayOrders.Order memory order = _order();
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

    /// A solver the keeper chose could refund nothing and be credited the deposit.
    function test_Relay_OtherSolver_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.solver = s_keeper;
        _invalid(order);
    }

    function test_Relay_SolverOnAnotherChain_Reverts() external {
        RelayOrders.Order memory order = _order();
        order.solverChainId = "arbitrum";
        _invalid(order);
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
