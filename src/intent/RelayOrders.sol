// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.28;

/// @title RelayOrders
/// @notice Relay settlement orders, version "v1". An order's id is the EIP-712 struct hash of the
///         order, with no domain: `getOrderId` over `ORDER_EIP712_TYPES` in Relay's settlement SDK
///         (the relay-protocol/settlement-sdk npm package). Chain ids are Relay's chain slugs ("base", "arbitrum"); EVM
/// addresses are their raw 20 bytes.
library RelayOrders {
    struct Order {
        string version;
        string solverChainId;
        address solver;
        uint256 salt;
        Input[] inputs;
        Output output;
        Fee[] fees;
    }

    struct Input {
        InputPayment payment;
        InputRefund[] refunds;
    }

    struct InputPayment {
        string chainId;
        bytes currency;
        uint256 amount;
        uint256 weight;
    }

    struct InputRefund {
        string chainId;
        bytes recipient;
        bytes currency;
        uint256 minimumAmount;
        uint32 deadline;
        bytes extraData;
    }

    struct Output {
        string chainId;
        OutputPayment[] payments;
        uint32 deadline;
        bytes[] calls;
        bytes extraData;
    }

    struct OutputPayment {
        bytes recipient;
        bytes currency;
        uint256 minimumAmount;
        uint256 expectedAmount;
    }

    struct Fee {
        string recipientChainId;
        bytes recipient;
        string currencyChainId;
        bytes currency;
        uint256 amount;
    }

    string internal constant FEE_TYPE =
        "Fee(string recipientChainId,bytes recipient,string currencyChainId,bytes currency,uint256 amount)";
    string internal constant INPUT_PAYMENT_TYPE =
        "InputPayment(string chainId,bytes currency,uint256 amount,uint256 weight)";
    string internal constant INPUT_REFUND_TYPE =
        "InputRefund(string chainId,bytes recipient,bytes currency,uint256 minimumAmount,uint32 deadline,bytes extraData)";
    string internal constant OUTPUT_PAYMENT_TYPE =
        "OutputPayment(bytes recipient,bytes currency,uint256 minimumAmount,uint256 expectedAmount)";

    // forge-lint: disable-start(encode-packed-collision)
    bytes32 internal constant ORDER_TYPEHASH = keccak256(
        abi.encodePacked(
            "Order(string version,string solverChainId,address solver,uint256 salt,Input[] inputs,Output output,Fee[] fees)",
            FEE_TYPE,
            "Input(InputPayment payment,InputRefund[] refunds)",
            INPUT_PAYMENT_TYPE,
            INPUT_REFUND_TYPE,
            "Output(string chainId,OutputPayment[] payments,uint32 deadline,bytes[] calls,bytes extraData)",
            OUTPUT_PAYMENT_TYPE
        )
    );
    // forge-lint: disable-end(encode-packed-collision)
    bytes32 internal constant INPUT_TYPEHASH = keccak256(
        // forge-lint: disable-next-line(encode-packed-collision)
        abi.encodePacked("Input(InputPayment payment,InputRefund[] refunds)", INPUT_PAYMENT_TYPE, INPUT_REFUND_TYPE)
    );
    bytes32 internal constant INPUT_PAYMENT_TYPEHASH = keccak256(bytes(INPUT_PAYMENT_TYPE));
    bytes32 internal constant INPUT_REFUND_TYPEHASH = keccak256(bytes(INPUT_REFUND_TYPE));
    bytes32 internal constant OUTPUT_TYPEHASH = keccak256(
        abi.encodePacked(
            "Output(string chainId,OutputPayment[] payments,uint32 deadline,bytes[] calls,bytes extraData)",
            OUTPUT_PAYMENT_TYPE
        )
    );
    bytes32 internal constant OUTPUT_PAYMENT_TYPEHASH = keccak256(bytes(OUTPUT_PAYMENT_TYPE));
    bytes32 internal constant FEE_TYPEHASH = keccak256(bytes(FEE_TYPE));

    /// The order in a guardian context, abi.encode(uint256 value, bytes32 method, bytes params) with
    /// params = abi.encode(Order). Decoded from calldata: the memory decoder of this nested struct is
    /// too deep for the stack once inlined.
    /// The context was decoded once already, so its params offset and length are in bounds.
    function decode(bytes calldata context) internal pure returns (Order memory) {
        uint256 offset = uint256(bytes32(context[64:96]));
        uint256 length = uint256(bytes32(context[offset:offset + 32]));
        return abi.decode(context[offset + 32:offset + 32 + length], (Order));
    }

    /// The order's id: what Relay's Depository is paid against, and what its Oracle checks a fill by.
    function id(Order memory order) internal pure returns (bytes32) {
        bytes32[] memory inputs = new bytes32[](order.inputs.length);
        for (uint256 i; i < inputs.length; ++i) {
            inputs[i] = _input(order.inputs[i]);
        }
        bytes32[] memory fees = new bytes32[](order.fees.length);
        for (uint256 i; i < fees.length; ++i) {
            fees[i] = _fee(order.fees[i]);
        }
        return keccak256(
            abi.encode(
                ORDER_TYPEHASH,
                keccak256(bytes(order.version)),
                keccak256(bytes(order.solverChainId)),
                order.solver,
                order.salt,
                keccak256(abi.encodePacked(inputs)),
                _output(order.output),
                keccak256(abi.encodePacked(fees))
            )
        );
    }

    function _input(Input memory input) private pure returns (bytes32) {
        InputPayment memory p = input.payment;
        bytes32 payment = keccak256(
            abi.encode(INPUT_PAYMENT_TYPEHASH, keccak256(bytes(p.chainId)), keccak256(p.currency), p.amount, p.weight)
        );
        bytes32[] memory refunds = new bytes32[](input.refunds.length);
        for (uint256 i; i < refunds.length; ++i) {
            InputRefund memory r = input.refunds[i];
            refunds[i] = keccak256(
                abi.encode(
                    INPUT_REFUND_TYPEHASH,
                    keccak256(bytes(r.chainId)),
                    keccak256(r.recipient),
                    keccak256(r.currency),
                    r.minimumAmount,
                    r.deadline,
                    keccak256(r.extraData)
                )
            );
        }
        return keccak256(abi.encode(INPUT_TYPEHASH, payment, keccak256(abi.encodePacked(refunds))));
    }

    function _output(Output memory output) private pure returns (bytes32) {
        bytes32[] memory payments = new bytes32[](output.payments.length);
        for (uint256 i; i < payments.length; ++i) {
            OutputPayment memory p = output.payments[i];
            payments[i] = keccak256(
                abi.encode(
                    OUTPUT_PAYMENT_TYPEHASH,
                    keccak256(p.recipient),
                    keccak256(p.currency),
                    p.minimumAmount,
                    p.expectedAmount
                )
            );
        }
        bytes32[] memory calls = new bytes32[](output.calls.length);
        for (uint256 i; i < calls.length; ++i) {
            calls[i] = keccak256(output.calls[i]);
        }
        return keccak256(
            abi.encode(
                OUTPUT_TYPEHASH,
                keccak256(bytes(output.chainId)),
                keccak256(abi.encodePacked(payments)),
                output.deadline,
                keccak256(abi.encodePacked(calls)),
                keccak256(output.extraData)
            )
        );
    }

    function _fee(Fee memory fee) private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                FEE_TYPEHASH,
                keccak256(bytes(fee.recipientChainId)),
                keccak256(fee.recipient),
                keccak256(bytes(fee.currencyChainId)),
                keccak256(fee.currency),
                fee.amount
            )
        );
    }
}
