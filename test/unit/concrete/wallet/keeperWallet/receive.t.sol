// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.28;

import { MockERC1155 } from "../../../../mocks/MockERC1155.sol";
import { KeeperWallet_Unit_Concrete_Test } from "./KeeperWallet.t.sol";

/// A keeper fee can be paid in an ERC1155, which transfers only to a contract that accepts it.
contract KeeperWallet_Receive_Unit_Concrete_Test is KeeperWallet_Unit_Concrete_Test {
    function test_AcceptsErc1155() external {
        MockERC1155 multi = new MockERC1155("");
        multi.mint(address(s_wallet), 1, 5);
        assertEq(multi.balanceOf(address(s_wallet), 1), 5, "single");

        uint256[] memory ids = new uint256[](2);
        ids[0] = 2;
        ids[1] = 3;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1;
        amounts[1] = 2;
        multi.mint(address(this), 2, 1);
        multi.mint(address(this), 3, 2);
        multi.safeBatchTransferFrom(address(this), address(s_wallet), ids, amounts, "");
        assertEq(multi.balanceOf(address(s_wallet), 3), 2, "batch");
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }
}
