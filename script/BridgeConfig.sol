// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { BridgeGuardian } from "../src/intent/BridgeGuardian.sol";
import { ChainId } from "../src/libraries/DataTypes.sol";
import { IntentDeployment } from "./IntentDeployment.sol";

interface ICctpMessenger {
    function localMessageTransmitter() external view returns (address);
    function localMinter() external view returns (address);
}

interface ICctpTransmitter {
    function localDomain() external view returns (uint32);
}

interface ICctpMinter {
    function burnLimitsPerMessage(address token) external view returns (uint256);
}

interface IAcrossChain {
    function chainId() external view returns (uint256);
}

/// BridgeGuardian's per-chain configuration: the CCTP V2 domain table, the Across spoke pool and the
/// Across destination chains, and the Relay Depository and Relay chain table. The guardian has no
/// admin, so this is fixed into each deployment: a new CCTP, Across or Relay chain, or a new bridge
/// address, means a new guardian, and new leaves naming it.
/// Across needs no token or route list: the intent commits the delivered token and its minimum in
/// that token's units.
///
/// Addresses were checked on-chain before being written here (CCTP: the messenger's local domain
/// and a non-zero burn limit for the listed USDC; Across: the spoke pool's chainId and the 12-argument
/// bytes32 `deposit` in its implementation). `_checkLocal` checks the local ones again.
/// Sources: Circle's CCTP V2 contract and USDC address pages; the Across contracts npm package
/// (5.1.0), dist/broadcast/deployed-addresses.json.
abstract contract BridgeConfig is IntentDeployment {
    bytes32 internal constant GUARDIAN_SALT = "BridgeGuardian";

    /// CCTP V2 TokenMessengerV2: the same address on every CCTP V2 chain listed below.
    address internal constant TOKEN_MESSENGER = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;

    struct GuardianConfig {
        address tokenMessenger;
        address usdc;
        BridgeGuardian.CctpDestination[] destinations;
        address spokePool;
        BridgeGuardian.AcrossChain[] acrossDestinations;
        address relayDepository;
        BridgeGuardian.RelayChain[] relayChains;
    }

    /// Relay's Depository and EVM fill contract (erc20Router) at their usual address; Linea has its
    /// own. An EVM order's extraData is `abi.encode(fill)`; Solana's, Bitcoin's and Atlas's is empty.
    address internal constant RELAY_DEPOSITORY = 0x4cD00E387622C35bDDB9b4c962C136462338BC31;
    address internal constant RELAY_FILL = 0x0729E2a4716d9f7dD17858d5d504426D228697f7;
    address internal constant RELAY_DEPOSITORY_LINEA = 0x59916DA825D2D2eC1BF878D71c88826F6633ecca;
    address internal constant RELAY_FILL_LINEA = 0x6328ea02d28131e58B28E55c6258258A30d90E05;

    /// An Across chain: its chain id and its SpokePool.
    struct AcrossChain {
        uint256 chainId;
        address spokePool;
    }

    /// This chain's guardian configuration. Both bridges are zero where neither runs here.
    function _guardianConfig() internal view returns (GuardianConfig memory config) {
        (config.tokenMessenger, config.usdc, config.destinations) = _cctp();
        (config.spokePool, config.acrossDestinations) = _across();
        (config.relayDepository, config.relayChains) = _relay();
    }

    function _guardianCreationCode(GuardianConfig memory config) internal pure returns (bytes memory) {
        bytes memory args = abi.encode(
            config.tokenMessenger,
            config.usdc,
            config.destinations,
            config.spokePool,
            config.acrossDestinations,
            config.relayDepository,
            config.relayChains
        );
        return abi.encodePacked(type(BridgeGuardian).creationCode, args);
    }

    /// This chain's Relay Depository (zero when Relay isn't here), and every Relay chain, this one
    /// included: the guardian checks an order's input and refunds against this chain's entry.
    function _relay() internal view returns (address depository, BridgeGuardian.RelayChain[] memory chains) {
        chains = _relayChains();
        uint256 chainId = _chainId();
        for (uint256 i; i < chains.length; ++i) {
            if (chains[i].chainId == chainId) {
                depository = chainId == ChainId.LINEA ? RELAY_DEPOSITORY_LINEA : RELAY_DEPOSITORY;
                return (depository, chains);
            }
        }
        return (address(0), new BridgeGuardian.RelayChain[](0));
    }

    /// Relay chains among Enso's chains, plus Solana, Bitcoin and Atlas as destinations: Enso chain
    /// id, Relay's chain slug, and the extraData an order carries there. From Relay's chains API
    /// (`protocol.v2.chainId`, the `erc20Router`), and the orders of live quotes.
    function _relayChains() internal pure returns (BridgeGuardian.RelayChain[] memory c) {
        c = new BridgeGuardian.RelayChain[](28);
        c[0] = _r(ChainId.ETHEREUM, "ethereum");
        c[1] = _r(ChainId.OPTIMISM, "optimism");
        c[2] = _r(ChainId.BINANCE, "bnb");
        c[3] = _r(ChainId.GNOSIS, "gnosis");
        c[4] = _r(ChainId.UNICHAIN, "unichain");
        c[5] = _r(ChainId.POLYGON, "polygon");
        c[6] = _r(ChainId.MONAD, "monad");
        c[7] = _r(ChainId.SONIC, "sonic");
        c[8] = _r(ChainId.ZKSYNC, "zksync");
        c[9] = _r(ChainId.WORLD, "worldchain");
        c[10] = _r(ChainId.HYPER, "hyperevm");
        c[11] = _r(ChainId.SONEIUM, "soneium");
        c[12] = _r(ChainId.TEMPO, "tempo");
        c[13] = _r(ChainId.MEGAETH, "megaeth");
        c[14] = _r(ChainId.ROBINHOOD, "robinhood");
        c[15] = _r(ChainId.ARC, "arc");
        c[16] = _r(ChainId.BASE, "base");
        c[17] = _r(ChainId.PLASMA, "plasma");
        c[18] = _r(ChainId.ARBITRUM, "arbitrum");
        c[19] = _r(ChainId.AVALANCHE, "avalanche");
        c[20] = _r(ChainId.INK, "ink");
        c[21] = BridgeGuardian.RelayChain({
            chainId: ChainId.LINEA, slug: "linea", extraData: abi.encode(RELAY_FILL_LINEA)
        });
        c[22] = _r(ChainId.BERACHAIN, "berachain");
        c[23] = _r(ChainId.PLUME, "plume");
        c[24] = _r(ChainId.KATANA, "katana");
        c[25] = BridgeGuardian.RelayChain({ chainId: ChainId.SOLANA, slug: "solana", extraData: "" });
        c[26] = BridgeGuardian.RelayChain({ chainId: ChainId.BITCOIN, slug: "bitcoin", extraData: "" });
        c[27] = BridgeGuardian.RelayChain({ chainId: ChainId.ATLAS, slug: "atlas", extraData: "" });
    }

    /// This chain's CCTP messenger and USDC (zero when CCTP isn't here), and every other CCTP chain
    /// as a destination.
    function _cctp()
        internal
        view
        returns (address tokenMessenger, address usdc, BridgeGuardian.CctpDestination[] memory destinations)
    {
        BridgeGuardian.CctpDestination[] memory all = _cctpChains();
        uint256 chainId = _chainId();
        uint256 local = type(uint256).max;
        for (uint256 i; i < all.length; ++i) {
            if (all[i].chainId == chainId) {
                local = i;
            }
        }
        if (local == type(uint256).max) {
            return (address(0), address(0), new BridgeGuardian.CctpDestination[](0));
        }
        tokenMessenger = TOKEN_MESSENGER;
        usdc = address(uint160(uint256(all[local].usdc)));
        destinations = new BridgeGuardian.CctpDestination[](all.length - 1);
        uint256 n;
        for (uint256 i; i < all.length; ++i) {
            if (i != local) {
                destinations[n++] = all[i];
            }
        }
    }

    /// CCTP V2 chains among Enso's chains: chain id, Circle domain, native USDC.
    function _cctpChains() internal pure returns (BridgeGuardian.CctpDestination[] memory c) {
        c = new BridgeGuardian.CctpDestination[](17);
        c[0] = _d(ChainId.ETHEREUM, 0, 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
        c[1] = _d(ChainId.AVALANCHE, 1, 0xB97EF9Ef8734C71904D8002F8b6Bc66Dd9c48a6E);
        c[2] = _d(ChainId.OPTIMISM, 2, 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85);
        c[3] = _d(ChainId.ARBITRUM, 3, 0xaf88d065e77c8cC2239327C5EDb3A432268e5831);
        c[4] = _d(ChainId.BASE, 6, 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
        c[5] = _d(ChainId.POLYGON, 7, 0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359);
        c[6] = _d(ChainId.UNICHAIN, 10, 0x078D782b760474a361dDA0AF3839290b0EF57AD6);
        c[7] = _d(ChainId.LINEA, 11, 0x176211869cA2b568f2A7D4EE941E073a821EE1ff);
        c[8] = _d(ChainId.SONIC, 13, 0x29219dd400f2Bf60E5a23d13Be72B486D4038894);
        c[9] = _d(ChainId.WORLD, 14, 0x79A02482A880bCE3F13e09Da970dC34db4CD24d1);
        c[10] = _d(ChainId.MONAD, 15, 0x754704Bc059F8C67012fEd69BC8A327a5aafb603);
        c[11] = _d(ChainId.SEI, 16, 0xe15fC38F6D8c56aF07bbCBe3BAf5708A2Bf42392);
        c[12] = _d(ChainId.HYPER, 19, 0xb88339CB7199b77E23DB6E890353E22632Ba630f);
        c[13] = _d(ChainId.INK, 21, 0x2D270e6886d130D724215A266106e6832161EAEd);
        c[14] = _d(ChainId.PLUME, 22, 0x222365EF19F7947e5484218551B56bb3965Aa7aF);
        c[15] = _d(ChainId.ARC, 26, 0x3600000000000000000000000000000000000000);
        c[16] = _d(ChainId.PLASMA, 33, 0x2d661C89D812261039AF9764eceaAee884f5F67F);
    }

    /// This chain's Across SpokePool (zero when Across isn't here), and every other Across chain as a
    /// destination. Across's id for each is its EVM chain id.
    function _across() internal view returns (address spokePool, BridgeGuardian.AcrossChain[] memory destinations) {
        AcrossChain[] memory all = _acrossChains();
        uint256 chainId = _chainId();
        uint256 local = type(uint256).max;
        for (uint256 i; i < all.length; ++i) {
            if (all[i].chainId == chainId) {
                local = i;
            }
        }
        if (local == type(uint256).max) {
            return (address(0), new BridgeGuardian.AcrossChain[](0));
        }
        spokePool = all[local].spokePool;
        destinations = new BridgeGuardian.AcrossChain[](all.length - 1);
        uint256 n;
        for (uint256 i; i < all.length; ++i) {
            if (i != local) {
                destinations[n++] = BridgeGuardian.AcrossChain({ chainId: all[i].chainId, id: all[i].chainId });
            }
        }
    }

    /// Across chains among Enso's chains: chain id and SpokePool. Each is an Across destination (the
    /// Across API's available routes).
    function _acrossChains() internal pure returns (AcrossChain[] memory c) {
        c = new AcrossChain[](19);
        c[0] = AcrossChain(ChainId.ETHEREUM, 0x5c7BCd6E7De5423a257D81B442095A1a6ced35C5);
        c[1] = AcrossChain(ChainId.OPTIMISM, 0x6f26Bf09B1C792e3228e5467807a900A503c0281);
        c[2] = AcrossChain(ChainId.BINANCE, 0x4e8E101924eDE233C13e2D8622DC8aED2872d505);
        c[3] = AcrossChain(ChainId.UNICHAIN, 0x09aea4b2242abC8bb4BB78D537A67a245A7bEC64);
        c[4] = AcrossChain(ChainId.POLYGON, 0x9295ee1d8C5b022Be115A2AD3c30C72E34e7F096);
        c[5] = AcrossChain(ChainId.MONAD, 0xd2ecb3afe598b746F8123CaE365a598DA831A449);
        c[6] = AcrossChain(ChainId.WORLD, 0x09aea4b2242abC8bb4BB78D537A67a245A7bEC64);
        c[7] = AcrossChain(ChainId.HYPER, 0x35E63eA3eb0fb7A3bc543C71FB66412e1F6B0E04);
        c[8] = AcrossChain(ChainId.SONEIUM, 0x3baD7AD0728f9917d1Bf08af5782dCbD516cDd96);
        c[9] = AcrossChain(ChainId.TEMPO, 0x2d4710F04Da90184255782d3715224A6C776955D);
        c[10] = AcrossChain(ChainId.MEGAETH, 0x3Db06DA8F0a24A525f314eeC954fC5c6a973d40E);
        c[11] = AcrossChain(ChainId.ROBINHOOD, 0xD29C85F15DF544bA632C9E25829fd29d767d7978);
        c[12] = AcrossChain(ChainId.ARC, 0x9b4A302A548c7e313c2b74C461db7b84d3074A84);
        c[13] = AcrossChain(ChainId.BASE, 0x09aea4b2242abC8bb4BB78D537A67a245A7bEC64);
        c[14] = AcrossChain(ChainId.PLASMA, 0x50039fAEfebef707cFD94D6d462fE6D10B39207a);
        c[15] = AcrossChain(ChainId.ARBITRUM, 0xe35e9842fceaCA96570B734083f4a58e8F7C5f2A);
        c[16] = AcrossChain(ChainId.AVALANCHE, 0xFE9D541c92E4e90437C7152A00244886dE37a658);
        c[17] = AcrossChain(ChainId.INK, 0xeF684C38F94F48775959ECf2012D7E864ffb9dd4);
        c[18] = AcrossChain(ChainId.LINEA, 0x7E63A5f1a8F0B4d0934B2f2327DAED3F6bb2ee75);
    }

    /// The guardian can't be reconfigured, so the local addresses are checked against the chain itself.
    function _checkLocal(GuardianConfig memory config) internal view {
        uint256 chainId = _chainId();
        if (config.tokenMessenger != address(0)) {
            ICctpMessenger messenger = ICctpMessenger(config.tokenMessenger);
            uint32 domain = ICctpTransmitter(messenger.localMessageTransmitter()).localDomain();
            BridgeGuardian.CctpDestination[] memory all = _cctpChains();
            for (uint256 i; i < all.length; ++i) {
                if (all[i].chainId == chainId) {
                    require(all[i].domain == domain, "CCTP domain mismatch");
                }
            }
            require(ICctpMinter(messenger.localMinter()).burnLimitsPerMessage(config.usdc) != 0, "USDC not burnable");
        }
        if (config.spokePool != address(0)) {
            require(IAcrossChain(config.spokePool).chainId() == chainId, "spoke pool chain mismatch");
        }
        if (config.relayDepository != address(0)) {
            require(config.relayDepository.code.length != 0, "Relay depository not deployed");
            for (uint256 i; i < config.relayChains.length; ++i) {
                if (config.relayChains[i].chainId == chainId) {
                    address fill = abi.decode(config.relayChains[i].extraData, (address));
                    require(fill.code.length != 0, "Relay fill contract not deployed");
                }
            }
        }
    }

    function _r(uint256 chainId, string memory slug) private pure returns (BridgeGuardian.RelayChain memory) {
        return BridgeGuardian.RelayChain({ chainId: chainId, slug: slug, extraData: abi.encode(RELAY_FILL) });
    }

    function _word(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    function _d(
        uint256 chainId,
        uint32 domain,
        address usdc
    )
        private
        pure
        returns (BridgeGuardian.CctpDestination memory)
    {
        return BridgeGuardian.CctpDestination({ chainId: chainId, domain: domain, usdc: _word(usdc) });
    }
}
