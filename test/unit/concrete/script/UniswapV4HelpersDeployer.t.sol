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

/// ENSO-544: a helper per V4 deployment, the official one by default or a fork's own by override.
contract UniswapV4HelpersDeployerTest is Test {
    address constant OFFICIAL_POOL_MANAGER = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;
    address constant OFFICIAL_POSITION_MANAGER = 0x1d1C51b9d07fD27d36412A2b66CC23D19Eb3E518;
    address constant FORK_POOL_MANAGER = 0x5fb015a49f5b35073f9Ce01C2aDb287A75F89600;

    UniswapV4HelpersDeployer deployer;

    function setUp() public {
        deployer = new UniswapV4HelpersDeployer();
        vm.chainId(ChainId.ELYSIUM);
    }

    function test_DeploysForTheOfficialElysiumDeploymentByDefault() public {
        vm.etch(OFFICIAL_POSITION_MANAGER, address(new MockPositionManager(OFFICIAL_POOL_MANAGER)).code);
        vm.store(OFFICIAL_POSITION_MANAGER, 0, bytes32(uint256(uint160(OFFICIAL_POOL_MANAGER))));

        (UniswapV4Helpers helpers, address poolManager, address positionManager) =
            deployer.deploy(address(0), address(0));

        assertEq(poolManager, OFFICIAL_POOL_MANAGER);
        assertEq(positionManager, OFFICIAL_POSITION_MANAGER);
        assertEq(address(helpers.poolManager()), OFFICIAL_POOL_MANAGER);
        assertEq(address(helpers.positionManager()), OFFICIAL_POSITION_MANAGER);
    }

    function test_DeploysForAForkOnItsOwnPoolManager() public {
        address forkPositionManager = address(new MockPositionManager(FORK_POOL_MANAGER));

        (UniswapV4Helpers helpers,,) = deployer.deploy(FORK_POOL_MANAGER, forkPositionManager);

        assertEq(address(helpers.poolManager()), FORK_POOL_MANAGER);
        assertEq(address(helpers.positionManager()), forkPositionManager);
    }

    function test_RevertWhen_APositionManagerIsBoundToAnotherPoolManager() public {
        address forkPositionManager = address(new MockPositionManager(OFFICIAL_POOL_MANAGER));

        vm.expectRevert("PositionManager is bound to another PoolManager");
        deployer.deploy(FORK_POOL_MANAGER, forkPositionManager);
    }

    function test_RevertWhen_OnlyOneOverrideIsSet() public {
        vm.expectRevert("Set both POOL_MANAGER and POSITION_MANAGER, or neither");
        deployer.deploy(FORK_POOL_MANAGER, address(0));
    }
}
