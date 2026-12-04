// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import { UniswapV4HelpersDeployer } from "../../../../script/UniswapV4HelpersDeployer.s.sol";
import { UniswapV4Helpers } from "../../../../src/helpers/UniswapV4Helpers.sol";
import { ChainId } from "../../../../src/libraries/DataTypes.sol";
import { Test } from "forge-std/Test.sol";

/// Stands in for a PositionManager: only the PoolManager it was built with is read.
contract MockPositionManager {
    address public poolManager;

    constructor(address _poolManager) {
        poolManager = _poolManager;
    }
}

/// ENSO-544: a helper per V4 deployment, the chain's official one or a listed fork's own.
contract UniswapV4HelpersDeployerTest is Test {
    address constant UNISWAP_POOL_MANAGER = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;
    address constant UNISWAP_POSITION_MANAGER = 0x1d1C51b9d07fD27d36412A2b66CC23D19Eb3E518;
    address constant ELYSPUMP_POOL_MANAGER = 0x5fb015a49f5b35073f9Ce01C2aDb287A75F89600;
    address constant ELYSPUMP_POSITION_MANAGER = 0x1f9b957071228a3190280e062Cc62a3f66b6a13A;

    UniswapV4HelpersDeployer deployer;

    function setUp() public {
        deployer = new UniswapV4HelpersDeployer();
        vm.chainId(ChainId.ELYSIUM);
    }

    /// A PositionManager at `at` built with `poolManager`.
    function _positionManager(address at, address poolManager) internal {
        vm.etch(at, address(new MockPositionManager(poolManager)).code);
        vm.store(at, 0, bytes32(uint256(uint160(poolManager))));
    }

    function test_DeploysForTheOfficialElysiumDeployment() public {
        _positionManager(UNISWAP_POSITION_MANAGER, UNISWAP_POOL_MANAGER);

        (UniswapV4Helpers helpers, address poolManager, address positionManager) = deployer.deploy("uniswap");

        assertEq(poolManager, UNISWAP_POOL_MANAGER);
        assertEq(positionManager, UNISWAP_POSITION_MANAGER);
        assertEq(address(helpers.poolManager()), UNISWAP_POOL_MANAGER);
        assertEq(address(helpers.positionManager()), UNISWAP_POSITION_MANAGER);
    }

    function test_DeploysForElysPumpOnItsOwnPoolManager() public {
        _positionManager(ELYSPUMP_POSITION_MANAGER, ELYSPUMP_POOL_MANAGER);

        (UniswapV4Helpers helpers,,) = deployer.deploy("elyspump");

        assertEq(address(helpers.poolManager()), ELYSPUMP_POOL_MANAGER);
        assertEq(address(helpers.positionManager()), ELYSPUMP_POSITION_MANAGER);
    }

    function test_RevertWhen_APositionManagerIsBoundToAnotherPoolManager() public {
        _positionManager(ELYSPUMP_POSITION_MANAGER, UNISWAP_POOL_MANAGER);

        vm.expectRevert("PositionManager is bound to another PoolManager");
        deployer.deploy("elyspump");
    }

    function test_RevertWhen_TheProtocolHasNoDeploymentOnTheChain() public {
        vm.expectRevert("No V4 deployment for this protocol on this chain");
        deployer.managers(ChainId.ETHEREUM, "elyspump");
        vm.expectRevert("No V4 deployment for this protocol on this chain");
        deployer.managers(ChainId.ELYSIUM, "boxa");
    }
}
