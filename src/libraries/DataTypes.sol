// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

library ChainId {
    uint256 public constant ETHEREUM = 1;
    uint256 public constant OPTIMISM = 10;
    uint256 public constant BINANCE = 56;
    uint256 public constant GNOSIS = 100;
    uint256 public constant UNICHAIN = 130;
    uint256 public constant POLYGON = 137;
    uint256 public constant MONAD = 143;
    uint256 public constant SONIC = 146;
    uint256 public constant ZKSYNC = 324;
    uint256 public constant WORLD = 480;
    uint256 public constant HYPER = 999;
    uint256 public constant SEI = 1329;
    uint256 public constant SONEIUM = 1868;
    uint256 public constant TEMPO = 4217;
    uint256 public constant MEGAETH = 4326;
    uint256 public constant ROBINHOOD = 4663;
    uint256 public constant ARC = 5042;
    uint256 public constant BASE = 8453;
    uint256 public constant PLASMA = 9745;
    uint256 public constant ARBITRUM = 42_161;
    uint256 public constant ETHERLINK = 42_793;
    uint256 public constant AVALANCHE = 43_114;
    uint256 public constant INK = 57_073;
    uint256 public constant LINEA = 59_144;
    uint256 public constant BERACHAIN = 80_094;
    uint256 public constant PLUME = 98_866;
    uint256 public constant ELYSIUM = 99_901;
    uint256 public constant KATANA = 747_474;
    uint256 public constant SEPOLIA = 11_155_111;
    uint256 public constant ATLAS = 33_003;
    // Chains without a numeric id of their own: uint32(bytes4(keccak256(lowercase name))).
    uint256 public constant SOLANA = 1_861_167_595;
    uint256 public constant BITCOIN = 2_112_777_754;
}
