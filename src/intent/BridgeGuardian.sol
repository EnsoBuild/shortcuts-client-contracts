// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.28;

import { Token, TokenType } from "../interfaces/IEnsoRouter.sol";
import { IIntentGuardian, Level, Obligation, Status } from "../interfaces/IIntentGuardian.sol";
import { IAcrossSpokePool } from "../interfaces/bridges/IAcrossSpokePool.sol";
import { IRelayDepository } from "../interfaces/bridges/IRelayDepository.sol";
import { ITokenMessengerV2 } from "../interfaces/bridges/ITokenMessengerV2.sol";
import { RelayOrders } from "./RelayOrders.sol";
import { ISignatureTransfer } from "@uniswap/permit2/src/interfaces/ISignatureTransfer.sol";
import { IERC20, SafeERC20 } from "openzeppelin-contracts/token/ERC20/utils/SafeERC20.sol";

/// @title BridgeGuardian
/// @notice A FORWARD guardian over CCTP, Across and Relay. It builds or checks each bridge call
///         against the obligation itself, so the destination, recipient, delivered asset and minimum
///         are the intent's, never the keeper's. Funds pass through within `accept` and nothing rests
///         here. Delivery then relies on the bridge alone: there is no bond and no settlement.
/// @dev Non-upgradeable, with no admin. One deployment per chain, configured at construction.
contract BridgeGuardian is IIntentGuardian {
    using SafeERC20 for IERC20;

    bytes32 public constant CCTP = keccak256("cctp");
    bytes32 public constant ACROSS = keccak256("across");
    bytes32 public constant RELAY = keccak256("relay");

    /// The Relay order version this guardian checks; any other is refused.
    bytes32 internal constant RELAY_ORDER_VERSION = keccak256("v1");
    /// Relay's solver, the one Relay's quotes name. Relay's Oracle credits a deposit to whichever
    /// solver signed its order, after a fill or a refund, and checks a refund only against the
    /// order's own minimum, which Relay's quotes leave at zero. A solver the keeper chose could
    /// refund nothing and take the deposit, so only Relay's own is accepted.
    address public constant RELAY_SOLVER = 0xf70da97812CB96acDF810712Aa562db8dfA3dbEF;
    /// The chain Relay's solver is credited on.
    bytes32 internal constant RELAY_SOLVER_CHAIN = keccak256("base");

    /// An Across deposit stays open to fills for at least this long.
    uint256 internal constant MIN_FILL_WINDOW = 30 minutes;

    /// Permit2, at its canonical address on every chain this guardian runs on.
    ISignatureTransfer public constant PERMIT2 = ISignatureTransfer(0x000000000022D473030F116dDEE9F6B43aC78BA3);

    /// The Permit2 witness of a subsidy: the Across deposit the fee pays for. The recipient and output
    /// are the 32-byte words Across takes (an EVM address left-padded).
    bytes32 public constant DEPOSIT_TYPEHASH = keccak256(
        "Deposit(address caller,bytes32 intentHash,address refund,bytes32 recipient,uint256 chainId,bytes32 output,uint256 minAmount,uint256 outputAmount,uint32 fillDeadline)"
    );
    string internal constant DEPOSIT_WITNESS =
        "Deposit witness)Deposit(address caller,bytes32 intentHash,address refund,bytes32 recipient,uint256 chainId,bytes32 output,uint256 minAmount,uint256 outputAmount,uint32 fillDeadline)TokenPermissions(address token,uint256 amount)";

    /// The Permit2 witness of a subsidy: the CCTP burn the fee pays for. The recipient is CCTP's
    /// 32-byte mint recipient.
    bytes32 public constant BURN_TYPEHASH = keccak256(
        "Burn(address caller,bytes32 intentHash,bytes32 recipient,uint256 chainId,uint256 minAmount,uint256 maxFee,uint32 minFinalityThreshold)"
    );
    string internal constant BURN_WITNESS =
        "Burn witness)Burn(address caller,bytes32 intentHash,bytes32 recipient,uint256 chainId,uint256 minAmount,uint256 maxFee,uint32 minFinalityThreshold)TokenPermissions(address token,uint256 amount)";

    /// A top-up for a handoff: `fee` of the input token, pulled from `payer` through Permit2 with
    /// `payer`'s signature over the bridge call it pays for (a Deposit for Across, a Burn for CCTP).
    /// The payer signs a floor for the handed amount, `minAmount`, not the amount itself: a deposit
    /// landing before the keeper's transaction adds to what is handed, and the signature still
    /// holds. The floor keeps the fee from topping up a balance shrunk before the run. A zero fee
    /// pays nothing, and the other fields are ignored.
    struct Subsidy {
        address payer;
        uint256 fee;
        uint256 minAmount;
        uint256 nonce;
        uint256 deadline;
        bytes signature;
    }

    /// A CCTP destination, by Enso chain id: its Circle domain and the native USDC delivered there,
    /// as the 32-byte word CCTP names it by (an EVM address left-padded, a Solana mint as is).
    struct CctpDestination {
        uint256 chainId;
        uint32 domain;
        bytes32 usdc;
    }

    struct Domain {
        uint32 domain;
        bytes32 usdc;
    }

    /// An Across destination, by Enso chain id, and Across's own id for the chain: the same for an
    /// EVM chain, its own number for one that isn't (Solana's is 34268394551451).
    struct AcrossChain {
        uint256 chainId;
        uint256 id;
    }

    /// A Relay chain, by Enso chain id: its Relay chain slug, and the extraData Relay's orders carry
    /// there: `abi.encode(fillContract)` on an EVM chain, empty on Solana, Bitcoin and Atlas.
    struct RelayChain {
        uint256 chainId;
        string slug;
        bytes extraData;
    }

    struct Relay {
        bytes32 slug;
        bytes32 extraData; // its keccak
    }

    /// CCTP on this chain; zero when CCTP isn't supported here.
    ITokenMessengerV2 public immutable tokenMessenger;
    address public immutable usdc;
    /// Across on this chain; zero when Across isn't supported here.
    IAcrossSpokePool public immutable spokePool;

    mapping(uint256 chainId => Domain destination) public cctpDestinations;
    /// Chains with an Across SpokePool, and Across's id for each. Across refunds an unfilled deposit
    /// only through the destination's SpokePool, so a deposit to any other chain could never be
    /// refunded. Zero: no Across destination.
    mapping(uint256 chainId => uint256 id) public acrossDestinations;
    /// Relay's Depository on this chain; zero when Relay isn't supported here.
    IRelayDepository public immutable relayDepository;
    /// Every Relay chain this guardian knows, this one included: the keccak of its slug and of its
    /// orders' extraData. A chain absent here (a zero slug) is no Relay destination.
    mapping(uint256 chainId => Relay chain) public relayChains;
    uint256 private s_accepted;

    /// `payer` topped up the bridge call of `receipt` with `fee` of its input token.
    event Subsidized(bytes32 indexed receipt, address indexed payer, uint256 fee);

    error UnsupportedToken();
    error UnsupportedMethod(bytes32 method);
    error MethodMismatch(bytes32 committed, bytes32 chosen);
    error UnsupportedDestination(uint256 chainId);
    error WrongDeliveredToken(bytes32 expected, bytes committed);
    error UnsupportedEncoding(); // a recipient or token a 32-byte bridge word can't hold
    error BelowMinimum(uint256 delivered, uint256 minAmount);
    error DeadlineTooLate(uint32 fillDeadline, uint64 deadline);
    error DeadlineTooEarly(uint32 fillDeadline);
    error RefundToCaller();
    error RefundNotOwner();
    error Unsupported();
    error ZeroAmount();
    error UnexpectedValue();
    error BelowSubsidy(uint256 amount, uint256 minAmount);
    error InvalidOrder();

    /// Zero addresses are valid: a zero messenger, spoke pool or depository means that bridge isn't
    /// on this chain. Relay needs this chain among `relayChains_`, for the order's input and refund.
    // forge-lint: disable-next-item(missing-zero-check)
    constructor(
        ITokenMessengerV2 tokenMessenger_,
        address usdc_,
        CctpDestination[] memory destinations,
        IAcrossSpokePool spokePool_,
        AcrossChain[] memory acrossDestinations_,
        IRelayDepository relayDepository_,
        RelayChain[] memory relayChains_
    ) {
        tokenMessenger = tokenMessenger_;
        usdc = usdc_;
        spokePool = spokePool_;
        relayDepository = relayDepository_;
        for (uint256 i; i < relayChains_.length; ++i) {
            RelayChain memory c = relayChains_[i];
            relayChains[c.chainId] = Relay({ slug: keccak256(bytes(c.slug)), extraData: keccak256(c.extraData) });
        }
        for (uint256 i; i < destinations.length; ++i) {
            CctpDestination memory d = destinations[i];
            cctpDestinations[d.chainId] = Domain({ domain: d.domain, usdc: d.usdc });
        }
        for (uint256 i; i < acrossDestinations_.length; ++i) {
            acrossDestinations[acrossDestinations_[i].chainId] = acrossDestinations_[i].id;
        }
    }

    function level() external pure returns (Level) {
        return Level.FORWARD;
    }

    /// @inheritdoc IIntentGuardian
    /// @param context abi.encode(uint256 value, bytes32 method, bytes params). `value` is the call
    ///        value the evaluator forwards, always 0 here. `method` must equal the obligation's when
    ///        it names one; params are the method's own (see _cctp, _across and _relay).
    function accept(
        bytes32 intentHash,
        address owner,
        address keeper,
        Token calldata token,
        uint256 amount,
        Obligation calldata obligation,
        bytes calldata context
    )
        external
        payable
        returns (bytes32 receipt)
    {
        // No method charges a messaging fee in native.
        if (msg.value > 0) {
            revert UnexpectedValue();
        }
        if (token.tokenType != TokenType.ERC20) {
            revert UnsupportedToken();
        }
        (address input,) = abi.decode(token.data, (address, uint256));
        (, bytes32 method, bytes memory params) = abi.decode(context, (uint256, bytes32, bytes));
        if (obligation.method != bytes32(0) && obligation.method != method) {
            revert MethodMismatch(obligation.method, method);
        }

        IERC20(input).safeTransferFrom(msg.sender, address(this), amount);
        Subsidy memory subsidy;
        if (method == CCTP) {
            subsidy = _cctp(intentHash, input, amount, obligation, params);
        } else if (method == ACROSS) {
            subsidy = _across(intentHash, owner, input, amount, obligation, params);
        } else if (method == RELAY) {
            _relay(owner, input, amount, obligation, context);
        } else {
            revert UnsupportedMethod(method);
        }
        // A handoff of nothing delivers nothing: it must not count as accepted. The method's own
        // refusals come first.
        if (amount == 0) {
            revert ZeroAmount();
        }

        // The receipt is the running count of this guardian: no slot is written per receipt.
        receipt = bytes32(++s_accepted);
        // The calls above go only to this token and the configured bridges.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Accepted(receipt, intentHash, msg.sender, owner, keeper, amount, obligation);
        if (subsidy.fee > 0) {
            // forge-lint: disable-next-line(reentrancy-events)
            emit Subsidized(receipt, subsidy.payer, subsidy.fee);
        }
    }

    /// @notice FORWARD has no settlement: delivery is the bridge's, and this guardian verifies no
    ///         proofs. Receipts stay PENDING.
    function settle(bytes32, Status, bytes calldata) external pure {
        revert Unsupported();
    }

    function status(bytes32 receipt) external view returns (Status) {
        return receipt != 0 && uint256(receipt) <= s_accepted ? Status.PENDING : Status.NONE;
    }

    /// CCTP burns the handed amount and mints it to the recipient on the destination, less at most
    /// `maxFee`. A subsidy adds its fee to the burn, paying Circle's fee on top of what was handed,
    /// so the recipient can receive the whole handed amount. Whatever of the fee Circle doesn't
    /// charge is minted to the recipient too. USDC has the same decimals on both sides, so the burn
    /// and `minAmount` share units.
    /// params: abi.encode(uint256 maxFee, uint32 minFinalityThreshold, Subsidy subsidy)
    function _cctp(
        bytes32 intentHash,
        address input,
        uint256 amount,
        Obligation calldata obligation,
        bytes memory params
    )
        private
        returns (Subsidy memory subsidy)
    {
        if (address(tokenMessenger) == address(0) || input != usdc) {
            revert UnsupportedToken();
        }
        Domain memory destination = cctpDestinations[obligation.chainId];
        if (destination.usdc == bytes32(0)) {
            revert UnsupportedDestination(obligation.chainId);
        }
        // CCTP only ever mints native USDC: the committed asset must be exactly that.
        if (_word(obligation.token) != destination.usdc) {
            revert WrongDeliveredToken(destination.usdc, obligation.token);
        }
        bytes32 recipient = _word(obligation.recipient);
        uint256 maxFee;
        uint32 minFinalityThreshold;
        (maxFee, minFinalityThreshold, subsidy) = abi.decode(params, (uint256, uint32, Subsidy));
        uint256 burned = amount + subsidy.fee;
        uint256 delivered = maxFee >= burned ? 0 : burned - maxFee;
        if (delivered < obligation.minAmount) {
            revert BelowMinimum(delivered, obligation.minAmount);
        }
        if (subsidy.fee > 0) {
            bytes32 witness = keccak256(
                abi.encode(
                    BURN_TYPEHASH,
                    msg.sender,
                    intentHash,
                    recipient,
                    obligation.chainId,
                    subsidy.minAmount,
                    maxFee,
                    minFinalityThreshold
                )
            );
            _subsidize(input, amount, subsidy, witness, BURN_WITNESS);
        }
        IERC20(input).forceApprove(address(tokenMessenger), burned);
        // Anyone may submit the attestation on the destination (destinationCaller = 0).
        tokenMessenger.depositForBurn(
            burned, destination.domain, recipient, input, bytes32(0), maxFee, minFinalityThreshold
        );
    }

    /// Across: a relayer delivers `outputAmount` of the committed asset on the destination; an
    /// unfilled deposit is refunded to the depositor on this chain after `fillDeadline`. That refund
    /// goes through the destination's SpokePool, so the destination must be one of
    /// `acrossDestinations`. Any token is accepted there: the committed asset fixes the output token,
    /// and a token no relayer fills expires into the refund. `minAmount` and `outputAmount` both
    /// count in the delivered token's units, so no decimals are needed here; the template scales its
    /// floor.
    /// The deposit names no exclusive relayer: any relayer may fill it from the first block.
    /// A subsidy adds its fee to the deposit's input, paying the relayer on top of what was handed,
    /// so the output can equal the handed amount.
    /// params: abi.encode(uint256 outputAmount, uint32 fillDeadline, Subsidy subsidy)
    function _across(
        bytes32 intentHash,
        address owner,
        address input,
        uint256 amount,
        Obligation calldata obligation,
        bytes memory params
    )
        private
        returns (Subsidy memory subsidy)
    {
        if (address(spokePool) == address(0)) {
            revert UnsupportedMethod(ACROSS);
        }
        uint256 destination = acrossDestinations[obligation.chainId];
        if (destination == 0) {
            revert UnsupportedDestination(obligation.chainId);
        }
        bytes32 recipient = _word(obligation.recipient);
        bytes32 output = _word(obligation.token);
        // The depositor receives Across's own refunds, and can sign a speed-up that lowers the output
        // and changes the recipient, so only the owner may be the depositor.
        _refundToOwner(owner, obligation);
        uint256 outputAmount;
        uint32 fillDeadline;
        (outputAmount, fillDeadline, subsidy) = abi.decode(params, (uint256, uint32, Subsidy));
        if (outputAmount < obligation.minAmount) {
            revert BelowMinimum(outputAmount, obligation.minAmount);
        }
        _window(fillDeadline, obligation.deadline);
        if (subsidy.fee > 0) {
            bytes32 witness = keccak256(
                abi.encode(
                    DEPOSIT_TYPEHASH,
                    msg.sender,
                    intentHash,
                    obligation.refund,
                    recipient,
                    obligation.chainId,
                    output,
                    subsidy.minAmount,
                    outputAmount,
                    fillDeadline
                )
            );
            _subsidize(input, amount, subsidy, witness, DEPOSIT_WITNESS);
        }
        uint256 deposited = amount + subsidy.fee;
        IERC20(input).forceApprove(address(spokePool), deposited);
        spokePool.deposit(
            _word(obligation.refund),
            recipient,
            _word(input),
            output,
            deposited,
            outputAmount,
            destination,
            bytes32(0),
            // forge-lint: disable-next-line(unsafe-typecast)
            uint32(block.timestamp),
            fillDeadline,
            0,
            ""
        );
    }

    /// Relay: Relay's solver delivers the order's output on the destination, and Relay's Oracle
    /// credits it from this deposit for a fill matching the order behind the deposit's id, or for a
    /// refund reaching that refund's minimum. The keeper brings the order from Relay's quote; the
    /// guardian recomputes its id here and checks every term that reaches the user against the
    /// obligation, so the keeper chooses only the salt, the expected amount and the refunds' minimums
    /// and deadlines. Relay's solver signs the order, so those are Relay's in practice. Relay's quotes
    /// leave refund minimums at zero: a refund's amount rests on Relay's solver, while a fill's is
    /// checked by the Oracle against the output minimum.
    ///   - version: "v1", the format this guardian hashes;
    ///   - solver: RELAY_SOLVER, credited on RELAY_SOLVER_CHAIN;
    ///   - inputs: exactly one, paying `amount` of the handed token on this chain;
    ///   - refunds: at least one, each either on this chain in the handed token to the owner, or on
    ///     the destination in the delivered token to the recipient, with that chain's extraData. A
    ///     refund to the intent address would arrive as a fresh deposit;
    ///   - output: exactly one payment on the destination, of the delivered token to the recipient,
    ///     with a minimum at least the obligation's, no calls, with the destination's extraData;
    ///   - output deadline: within the obligation's, and far enough out to be filled;
    ///   - fees: none.
    /// The input must equal the handed amount: a deposit landing before the keeper's transaction
    /// raises what is handed, and the keeper requotes. `minimumAmount` counts in the delivered token's
    /// units, so no decimals are needed here.
    /// params: abi.encode(RelayOrders.Order order)
    function _relay(
        address owner,
        address input,
        uint256 amount,
        Obligation calldata obligation,
        bytes calldata context
    )
        private
    {
        Relay memory local = relayChains[block.chainid];
        if (address(relayDepository) == address(0) || local.slug == bytes32(0)) {
            revert UnsupportedMethod(RELAY);
        }
        Relay memory destination = relayChains[obligation.chainId];
        if (destination.slug == bytes32(0) || obligation.chainId == block.chainid) {
            revert UnsupportedDestination(obligation.chainId);
        }
        // The Depository credits the depositor: the owner, as Across's.
        _refundToOwner(owner, obligation);

        RelayOrders.Order memory order = RelayOrders.decode(context);
        if (
            keccak256(bytes(order.version)) != RELAY_ORDER_VERSION || order.solver != RELAY_SOLVER
                || keccak256(bytes(order.solverChainId)) != RELAY_SOLVER_CHAIN || order.inputs.length != 1
                || order.fees.length != 0
        ) {
            revert InvalidOrder();
        }
        RelayOrders.Input memory paid = order.inputs[0];
        if (
            keccak256(bytes(paid.payment.chainId)) != local.slug || !_is(paid.payment.currency, input)
                || paid.payment.amount != amount || paid.refunds.length == 0
        ) {
            revert InvalidOrder();
        }
        for (uint256 i; i < paid.refunds.length; ++i) {
            RelayOrders.InputRefund memory r = paid.refunds[i];
            bytes32 slug = keccak256(bytes(r.chainId));
            bool valid = slug == local.slug
                ? _is(r.recipient, obligation.refund) && _is(r.currency, input)
                    && keccak256(r.extraData) == local.extraData
                : slug == destination.slug && keccak256(r.recipient) == keccak256(obligation.recipient)
                    && keccak256(r.currency) == keccak256(obligation.token)
                    && keccak256(r.extraData) == destination.extraData;
            if (!valid) {
                // forge-lint: disable-next-line(require-revert-in-loop)
                revert InvalidOrder();
            }
        }

        RelayOrders.Output memory output = order.output;
        if (
            keccak256(bytes(output.chainId)) != destination.slug || output.payments.length != 1
                || output.calls.length != 0 || keccak256(output.extraData) != destination.extraData
        ) {
            revert InvalidOrder();
        }
        RelayOrders.OutputPayment memory payment = output.payments[0];
        if (
            keccak256(payment.recipient) != keccak256(obligation.recipient)
                || keccak256(payment.currency) != keccak256(obligation.token)
        ) {
            revert InvalidOrder();
        }
        if (payment.minimumAmount < obligation.minAmount) {
            revert BelowMinimum(payment.minimumAmount, obligation.minAmount);
        }
        _window(output.deadline, obligation.deadline);

        IERC20(input).forceApprove(address(relayDepository), amount);
        relayDepository.depositErc20(obligation.refund, input, amount, RelayOrders.id(order));
    }

    /// The obligation's refund must be the owner: never zero, and never the caller, where a refund
    /// would arrive as a fresh deposit and trigger the rule again.
    function _refundToOwner(address owner, Obligation calldata obligation) private view {
        if (obligation.refund == address(0) || obligation.refund == msg.sender) {
            revert RefundToCaller();
        }
        if (obligation.refund != owner) {
            revert RefundNotOwner();
        }
    }

    /// A bridge deadline must fall within the obligation's, and leave the bridge time to fill: a
    /// deposit that expires at birth can't be filled, and the keeper would keep its fee for nothing.
    /// A validator's few seconds of timestamp drift are immaterial against the window.
    function _window(uint32 deadline, uint64 latest) private view {
        if (deadline > latest) {
            revert DeadlineTooLate(deadline, latest);
        }
        // forge-lint: disable-next-item(block-timestamp)
        if (deadline < block.timestamp + MIN_FILL_WINDOW) {
            revert DeadlineTooEarly(deadline);
        }
    }

    /// Whether an order's address field is exactly `account`'s raw 20 bytes.
    function _is(bytes memory value, address account) private pure returns (bool) {
        return keccak256(value) == keccak256(abi.encodePacked(account));
    }

    /// Pulls the subsidy's fee from its payer, once the handed amount is at least the signed floor.
    /// The witness binds the caller, so a copy of the signature can't be spent through another
    /// caller, and binds the bridge call, so the fee pays for that call alone. An unfilled Across
    /// deposit refunds the fee to the owner with the rest.
    function _subsidize(
        address input,
        uint256 amount,
        Subsidy memory subsidy,
        bytes32 witness,
        string memory witnessType
    )
        private
    {
        if (amount < subsidy.minAmount) {
            revert BelowSubsidy(amount, subsidy.minAmount);
        }
        PERMIT2.permitWitnessTransferFrom(
            ISignatureTransfer.PermitTransferFrom({
                permitted: ISignatureTransfer.TokenPermissions({ token: input, amount: subsidy.fee }),
                nonce: subsidy.nonce,
                deadline: subsidy.deadline
            }),
            ISignatureTransfer.SignatureTransferDetails({ to: address(this), requestedAmount: subsidy.fee }),
            subsidy.payer,
            witness,
            witnessType,
            subsidy.signature
        );
    }

    function _word(address account) private pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    /// A destination recipient or token as the 32-byte word CCTP and Across take: an EVM address's
    /// 20 bytes left-padded, or a 32-byte key (a Solana account) as is. Anything else those bridges
    /// can't deliver to.
    function _word(bytes calldata value) private pure returns (bytes32) {
        if (value.length == 20) {
            // casting is safe because the value is exactly 20 bytes, widened to 32
            // forge-lint: disable-next-line(unsafe-typecast)
            return bytes32(uint256(uint160(bytes20(value))));
        }
        if (value.length != 32) {
            revert UnsupportedEncoding();
        }
        // casting to 'bytes32' is safe because the value is exactly 32 bytes
        // forge-lint: disable-next-line(unsafe-typecast)
        return bytes32(value);
    }
}
