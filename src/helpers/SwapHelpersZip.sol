// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { IERC20, SwapHelpers } from "./SwapHelpers.sol";
import { LibZip } from "solady/utils/LibZip.sol";

/**
 * @notice SwapHelpers that takes the aggregator calldata FastLZ-compressed (solady LibZip).
 *         For integrators that store the route calldata on-chain, where every byte costs storage gas.
 * @dev `pointers` index into the decompressed calldata, so amount insertion is unchanged.
 */
contract SwapHelpersZip is SwapHelpers {
    function swapWithLimitZip(
        address primary,
        address operator,
        IERC20 tokenIn,
        IERC20 tokenOut,
        uint256 amountIn,
        uint256 maxAmountOut,
        address receiver,
        address feeReceiver,
        bytes memory compressedData,
        uint256[] memory pointers
    )
        external
        payable
        returns (uint256)
    {
        return swapWithLimit(
            primary,
            operator,
            tokenIn,
            tokenOut,
            amountIn,
            maxAmountOut,
            receiver,
            feeReceiver,
            LibZip.flzDecompress(compressedData),
            pointers
        );
    }

    function swapZip(
        address primary,
        address operator,
        IERC20 tokenIn,
        IERC20 tokenOut,
        uint256 amountIn,
        address receiver,
        bytes memory compressedData,
        uint256[] memory pointers
    )
        external
        payable
        returns (uint256)
    {
        return swap(
            primary, operator, tokenIn, tokenOut, amountIn, receiver, LibZip.flzDecompress(compressedData), pointers
        );
    }

    function flzDecompress(bytes memory compressedData) external pure returns (bytes memory) {
        return LibZip.flzDecompress(compressedData);
    }
}
