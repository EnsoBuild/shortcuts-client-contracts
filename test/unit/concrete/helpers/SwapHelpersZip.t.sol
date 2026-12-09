// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { IERC20, SwapHelpers } from "../../../../src/helpers/SwapHelpers.sol";
import { SwapHelpersZip } from "../../../../src/helpers/SwapHelpersZip.sol";
import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { LibZip } from "solady/utils/LibZip.sol";

contract MockERC20 is ERC20 {
    string private _name;
    string private _symbol;

    constructor(string memory name_, string memory symbol_) {
        _name = name_;
        _symbol = symbol_;
    }

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockAggregator {
    uint256 public lastAmountIn;
    uint256 public outputAmount;

    function setOutputAmount(uint256 amount) external {
        outputAmount = amount;
    }

    function executeSwap(MockERC20 tokenIn, MockERC20 tokenOut, uint256 amountIn, address recipient) external {
        lastAmountIn = amountIn;
        require(tokenIn.transferFrom(msg.sender, address(this), amountIn), "transferFrom failed");
        tokenOut.mint(recipient, outputAmount);
    }

    function executeNativeIn(MockERC20 tokenOut, uint256 amountIn, address recipient) external payable {
        require(msg.value == amountIn, "bad value");
        lastAmountIn = amountIn;
        tokenOut.mint(recipient, outputAmount);
    }

    function executeNativeOut(MockERC20 tokenIn, uint256 amountIn, address payable recipient) external {
        lastAmountIn = amountIn;
        require(tokenIn.transferFrom(msg.sender, address(this), amountIn), "transferFrom failed");
        (bool ok,) = recipient.call{ value: outputAmount }("");
        require(ok, "eth send failed");
    }

    receive() external payable { }
}

contract SwapHelpersZipUnitTest is Test {
    IERC20 private constant ETH = IERC20(0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE);

    SwapHelpersZip private helpers;
    MockERC20 private tokenIn;
    MockERC20 private tokenOut;
    MockAggregator private aggregator;

    address private caller = makeAddr("caller");
    address private receiver = makeAddr("receiver");
    address private feeReceiver = makeAddr("feeReceiver");

    function setUp() public {
        helpers = new SwapHelpersZip();
        tokenIn = new MockERC20("TokenIn", "TIN");
        tokenOut = new MockERC20("TokenOut", "TOUT");
        aggregator = new MockAggregator();
    }

    function test_swapWithLimitZip_skimsSurplus() public {
        uint256 amountIn = 1000e18;
        uint256 maxAmountOut = 500e18;
        aggregator.setOutputAmount(550e18);

        bytes memory rawData =
            abi.encodeCall(MockAggregator.executeSwap, (tokenIn, tokenOut, amountIn, address(helpers)));
        bytes memory compressed = LibZip.flzCompress(rawData);

        tokenIn.mint(caller, amountIn);
        vm.startPrank(caller);
        tokenIn.approve(address(helpers), amountIn);
        uint256 out = helpers.swapWithLimitZip(
            address(aggregator),
            address(aggregator),
            IERC20(address(tokenIn)),
            IERC20(address(tokenOut)),
            amountIn,
            maxAmountOut,
            receiver,
            feeReceiver,
            compressed,
            new uint256[](0)
        );
        vm.stopPrank();

        assertEq(out, maxAmountOut);
        assertEq(tokenOut.balanceOf(receiver), maxAmountOut);
        assertEq(tokenOut.balanceOf(feeReceiver), 50e18);
        assertEq(aggregator.lastAmountIn(), amountIn);
    }

    function test_swapWithLimitZip_patchesPointersAfterDecompression() public {
        uint256 quotedAmountIn = 1000e18;
        uint256 actualAmountIn = 750e18;
        aggregator.setOutputAmount(400e18);

        bytes memory rawData =
            abi.encodeCall(MockAggregator.executeSwap, (tokenIn, tokenOut, quotedAmountIn, address(helpers)));
        bytes memory compressed = LibZip.flzCompress(rawData);

        // amountIn is the 3rd static arg (offset 64 bytes after selector)
        uint256[] memory pointers = new uint256[](1);
        pointers[0] = 64;

        tokenIn.mint(caller, actualAmountIn);
        vm.startPrank(caller);
        tokenIn.approve(address(helpers), actualAmountIn);
        uint256 out = helpers.swapWithLimitZip(
            address(aggregator),
            address(aggregator),
            IERC20(address(tokenIn)),
            IERC20(address(tokenOut)),
            actualAmountIn,
            450e18,
            receiver,
            feeReceiver,
            compressed,
            pointers
        );
        vm.stopPrank();

        assertEq(out, 400e18);
        assertEq(aggregator.lastAmountIn(), actualAmountIn);
        assertEq(tokenOut.balanceOf(receiver), 400e18);
        assertEq(tokenOut.balanceOf(feeReceiver), 0);
    }

    function test_swapZip_deliversFullOutput() public {
        uint256 amountIn = 500e18;
        aggregator.setOutputAmount(250e18);

        bytes memory rawData =
            abi.encodeCall(MockAggregator.executeSwap, (tokenIn, tokenOut, amountIn, address(helpers)));
        bytes memory compressed = LibZip.flzCompress(rawData);

        tokenIn.mint(caller, amountIn);
        vm.startPrank(caller);
        tokenIn.approve(address(helpers), amountIn);
        uint256 out = helpers.swapZip(
            address(aggregator),
            address(aggregator),
            IERC20(address(tokenIn)),
            IERC20(address(tokenOut)),
            amountIn,
            receiver,
            compressed,
            new uint256[](0)
        );
        vm.stopPrank();

        assertEq(out, 250e18);
        assertEq(tokenOut.balanceOf(receiver), 250e18);
    }

    function test_swapWithLimitZip_nativeIn() public {
        uint256 amountIn = 1 ether;
        aggregator.setOutputAmount(3000e6);

        bytes memory rawData = abi.encodeCall(MockAggregator.executeNativeIn, (tokenOut, amountIn, address(helpers)));
        bytes memory compressed = LibZip.flzCompress(rawData);

        vm.deal(caller, amountIn);
        vm.prank(caller);
        uint256 out = helpers.swapWithLimitZip{ value: amountIn }(
            address(aggregator),
            address(aggregator),
            ETH,
            IERC20(address(tokenOut)),
            amountIn,
            3000e6,
            receiver,
            feeReceiver,
            compressed,
            new uint256[](0)
        );

        assertEq(out, 3000e6);
        assertEq(tokenOut.balanceOf(receiver), 3000e6);
        assertEq(address(aggregator).balance, amountIn);
    }

    function test_swapWithLimitZip_nativeOutWithSurplus() public {
        uint256 amountIn = 3000e6;
        uint256 maxAmountOut = 1 ether;
        aggregator.setOutputAmount(1.1 ether);
        vm.deal(address(aggregator), 1.1 ether);

        bytes memory rawData =
            abi.encodeCall(MockAggregator.executeNativeOut, (tokenIn, amountIn, payable(address(helpers))));
        bytes memory compressed = LibZip.flzCompress(rawData);

        tokenIn.mint(caller, amountIn);
        vm.startPrank(caller);
        tokenIn.approve(address(helpers), amountIn);
        uint256 out = helpers.swapWithLimitZip(
            address(aggregator),
            address(aggregator),
            IERC20(address(tokenIn)),
            ETH,
            amountIn,
            maxAmountOut,
            receiver,
            feeReceiver,
            compressed,
            new uint256[](0)
        );
        vm.stopPrank();

        assertEq(out, maxAmountOut);
        assertEq(receiver.balance, maxAmountOut);
        assertEq(feeReceiver.balance, 0.1 ether);
    }

    function test_swapWithLimitZip_revertsOnBadNativeValue() public {
        bytes memory compressed = LibZip.flzCompress(hex"12345678");
        vm.deal(caller, 2 ether);
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(SwapHelpers.IncorrectValue.selector, 1 ether, 2 ether));
        helpers.swapWithLimitZip{ value: 2 ether }(
            address(aggregator),
            address(aggregator),
            ETH,
            IERC20(address(tokenOut)),
            1 ether,
            100,
            receiver,
            feeReceiver,
            compressed,
            new uint256[](0)
        );
    }

    function test_flzDecompress_roundTrip() public view {
        bytes memory sample = abi.encode(uint256(1), address(helpers), bytes32(uint256(42)), new uint256[](8));
        bytes memory compressed = LibZip.flzCompress(sample);
        assertEq(helpers.flzDecompress(compressed), sample);
        assertEq(helpers.flzDecompress(""), "");
    }

    function test_flzDecompress_matchesTypeScriptCodec() public view {
        bytes memory raw = abi.encode(
            uint256(1),
            address(0x287375BDA6389a89AB32427859a9fCe631A946A8),
            uint256(42),
            uint256(0),
            uint256(0),
            uint256(0),
            uint256(0)
        );
        bytes memory tsCompressed =
            hex"010000e014010001e0031d13287375bda6389a89ab32427859a9fce631a946a8e0031fe00a00002ae00a13e05f00040000000000";

        assertEq(LibZip.flzCompress(raw), tsCompressed);
        assertEq(helpers.flzDecompress(tsCompressed), raw);
    }
}
