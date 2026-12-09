// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { SwapHelpersZip } from "../src/helpers/SwapHelpersZip.sol";
import { Script } from "forge-std/Script.sol";

contract SwapHelpersZipDeployer is Script {
    function run() public returns (SwapHelpersZip swapHelpersZip) {
        vm.startBroadcast();

        swapHelpersZip = new SwapHelpersZip{ salt: "SwapHelpersZip" }();

        vm.stopBroadcast();
    }
}
