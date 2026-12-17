// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { ERC721 } from "openzeppelin-contracts/token/ERC721/ERC721.sol";

contract MockERC721 is ERC721 {
    constructor(string memory name, string memory symbol) ERC721(name, symbol) { }

    function mint(address to, uint256 tokenId) public {
        _mint(to, tokenId);
    }

    /// Burns as a redemption does: the holder or an approved spender.
    function burn(uint256 tokenId) public {
        _update(address(0), tokenId, msg.sender);
    }
}
