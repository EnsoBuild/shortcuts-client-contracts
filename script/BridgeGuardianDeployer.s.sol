// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { BridgeGuardian } from "../src/intent/BridgeGuardian.sol";
import { BridgeConfig } from "./BridgeConfig.sol";

/// Salted CREATE2 with this chain's configuration from BridgeConfig. The address differs per chain;
/// each chain's leaf names its own guardian.
contract BridgeGuardianDeployer is BridgeConfig {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    function run() public returns (BridgeGuardian guardian) {
        _requireSupported();
        GuardianConfig memory config = _guardianConfig();
        require(
            config.tokenMessenger != address(0) || config.spokePool != address(0)
                || config.relayDepository != address(0),
            "no bridge on this chain"
        );
        // Subsidies are pulled through Permit2 at its canonical address (BridgeGuardian.PERMIT2).
        require(PERMIT2.code.length != 0, "Permit2 is not deployed");
        _checkLocal(config);

        guardian = BridgeGuardian(_deploy(GUARDIAN_SALT, _guardianCreationCode(config)));
        require(address(guardian.tokenMessenger()) == config.tokenMessenger, "tokenMessenger mismatch");
        require(guardian.usdc() == config.usdc, "usdc mismatch");
        require(address(guardian.spokePool()) == config.spokePool, "spokePool mismatch");
        for (uint256 i; i < config.destinations.length; ++i) {
            BridgeGuardian.CctpDestination memory d = config.destinations[i];
            (uint32 domain, bytes32 usdc) = guardian.cctpDestinations(d.chainId);
            require(domain == d.domain && usdc == d.usdc, "destination mismatch");
        }
        for (uint256 i; i < config.acrossDestinations.length; ++i) {
            BridgeGuardian.AcrossChain memory a = config.acrossDestinations[i];
            require(guardian.acrossDestinations(a.chainId) == a.id, "across destination mismatch");
        }
        require(address(guardian.relayDepository()) == config.relayDepository, "relayDepository mismatch");
        for (uint256 i; i < config.relayChains.length; ++i) {
            BridgeGuardian.RelayChain memory c = config.relayChains[i];
            (bytes32 slug, bytes32 extraData) = guardian.relayChains(c.chainId);
            require(slug == keccak256(bytes(c.slug)) && extraData == keccak256(c.extraData), "relay chain mismatch");
        }
    }
}
