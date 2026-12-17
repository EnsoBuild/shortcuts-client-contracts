// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.28;

import { Execution } from "../../../../../src/interfaces/IEphemeralFactory.sol";
import { Asset, Codes, Constraints, Intent, Refund, Rule } from "../../../../../src/interfaces/IIntent.sol";
import { IntentEvaluator } from "../../../../../src/libraries/IntentEvaluator.sol";
import { EphemeralIntentExecutor } from "../../../../../src/wallet/EphemeralIntentExecutor.sol";
import { MockERC1155 } from "../../../../mocks/MockERC1155.sol";
import { EphemeralIntentExecutor_Unit_Concrete_Test } from "./EphemeralIntentExecutor.t.sol";

contract EphemeralIntentExecutor_Refund_Test is EphemeralIntentExecutor_Unit_Concrete_Test {
    uint256 internal constant DEPOSIT = 100 ether;
    uint256 internal constant REFUND_FEE = 0.5 ether;

    function _swapIntent() internal view returns (Intent memory) {
        Constraints memory c = _swap(
            address(s_router), address(s_tokenIn), address(s_tokenOut), DEPOSIT, 2e18, 0, REFUND_FEE, Codes.DRAIN
        );
        return _intent(c, s_user, s_keeper);
    }

    /// The same intent for another chain: its leaf proves, but not here. Built fresh: assigning a
    /// memory struct aliases it.
    function _elsewhere() internal view returns (Intent memory other) {
        other = _swapIntent();
        other.chainId = block.chainid + 1;
    }

    /// A default leaf: chain 0, no rules, no inputs.
    function _defaultLeaf(address owner) internal view returns (Intent memory) {
        Intent memory leaf = _intent(_constraints(address(0)), owner, address(0));
        leaf.chainId = 0;
        return leaf;
    }

    function test_AfterDeadline_AnyoneRefundsForTheFee() external {
        Intent memory intent = _swapIntent();
        bytes32 root = _root(intent);
        address at = _fund(root, DEPOSIT);
        vm.warp(intent.deadline + 1);

        _run(s_stranger, root, _execution(intent));

        assertEq(s_tokenIn.balanceOf(s_stranger), REFUND_FEE, "refund fee");
        assertEq(s_tokenIn.balanceOf(s_user), DEPOSIT - REFUND_FEE, "rest to the owner");
        assertEq(s_tokenIn.balanceOf(at), 0, "empty");
    }

    function test_RefundOnlyChain_RefundsImmediately() external {
        Constraints memory c = _swap(
            address(s_router), address(s_tokenIn), address(s_tokenOut), DEPOSIT, 2e18, 0, REFUND_FEE, Codes.DRAIN
        );
        c.rules = new Rule[](0); // listed for mistaken deposits: nothing to execute
        Intent memory intent = _intent(c, s_user, s_keeper);
        bytes32 root = _root(intent);
        _fund(root, DEPOSIT);

        _run(s_stranger, root, _execution(intent));
        assertEq(s_tokenIn.balanceOf(s_user), DEPOSIT - REFUND_FEE, "returned at once, less the fee");
    }

    function test_DefaultLeaf_OwnerRecoversOnAnUncoveredChain() external {
        // The tree covers another chain only, plus the default leaf.
        Intent memory other = _elsewhere();
        Intent memory fallback_ = _defaultLeaf(s_user);
        (bytes32 root,, bytes32[] memory proof) = _pair(other, fallback_);
        address at = _fund(root, DEPOSIT);

        Execution memory e = _execution(fallback_);
        e.proof = proof;
        e.sweep = _sweepOf(address(s_tokenIn));
        _run(s_user, root, e);

        assertEq(s_tokenIn.balanceOf(s_user), DEPOSIT, "the owner's sweep, no fee");
        assertEq(s_tokenIn.balanceOf(at), 0, "empty");
    }

    function test_DefaultLeaf_RevertsForAnyoneButTheOwner() external {
        Intent memory other = _elsewhere();
        Intent memory fallback_ = _defaultLeaf(s_user);
        (bytes32 root,, bytes32[] memory proof) = _pair(other, fallback_);
        _fund(root, DEPOSIT);

        Execution memory e = _execution(fallback_);
        e.proof = proof;
        vm.expectRevert(EphemeralIntentExecutor.InvalidProof.selector);
        _run(s_stranger, root, e);
    }

    /// A chain whose own leaf names another owner is listed in the default leaf's overrides: the
    /// default leaf's owner can't refund it, while every other chain stays theirs.
    function test_DefaultLeaf_RevertsOnAnOverriddenChain() external {
        Intent memory other = _elsewhere();
        Intent memory fallback_ = _defaultLeaf(s_user);
        uint256[] memory overrides = new uint256[](2);
        overrides[0] = block.chainid + 1;
        overrides[1] = block.chainid;
        (bytes32 root,, bytes32[] memory proof) = _pair(other, fallback_, overrides);
        _fund(root, DEPOSIT);

        Execution memory e = _execution(fallback_);
        e.proof = proof;
        e.overrides = overrides;
        e.sweep = _sweepOf(address(s_tokenIn));
        vm.expectRevert(EphemeralIntentExecutor.Overridden.selector);
        _run(s_user, root, e);

        // Leaving the chain out of the list fails the proof: the list is committed.
        e.overrides = new uint256[](1);
        e.overrides[0] = block.chainid + 1;
        vm.expectRevert(EphemeralIntentExecutor.InvalidProof.selector);
        _run(s_user, root, e);

        (root,, proof) = _pair(other, fallback_, e.overrides);
        _fund(root, DEPOSIT);
        e.proof = proof;
        _run(s_user, root, e);
        assertEq(s_tokenIn.balanceOf(s_user), DEPOSIT, "not overridden here: the owner recovers it");
    }

    /// Only a default leaf's node commits to a list: one given with a chain leaf fails its proof.
    function test_OverridesWithAChainLeaf_FailTheProof() external {
        Intent memory intent = _swapIntent();
        bytes32 root = _root(intent);
        _fund(root, DEPOSIT);

        Execution memory e = _execution(intent);
        e.overrides = new uint256[](1);
        e.overrides[0] = block.chainid + 1;
        vm.expectRevert(EphemeralIntentExecutor.InvalidProof.selector);
        _run(s_user, root, e);
    }

    /// A refund fee in an ERC1155 is paid in kind; an ERC721 can't pay one.
    function test_Erc1155RefundFee_IsPaidInKind() external {
        MockERC1155 multi = new MockERC1155("");
        Intent memory intent = _swapIntent();
        Asset[] memory assets = new Asset[](3);
        assets[0] = intent.constraints.assets[0];
        assets[1] = intent.constraints.assets[1];
        assets[2] = Asset({ kind: Codes.ERC1155, chainId: block.chainid, token: address(multi), id: 4 });
        intent.constraints.assets = assets;
        Refund[] memory refunds = new Refund[](2);
        refunds[0] = intent.constraints.refunds[0];
        refunds[1] = Refund({ asset: 2, fee: 3 });
        intent.constraints.refunds = refunds;
        bytes32 root = _root(intent);
        address at = s_factory.getAddress(root);
        multi.mint(at, 4, 10);
        vm.warp(intent.deadline + 1);

        _run(s_stranger, root, _execution(intent));
        assertEq(multi.balanceOf(s_stranger, 4), 3, "fee in kind");
        assertEq(multi.balanceOf(s_user, 4), 7, "rest to the owner");

        intent.constraints.assets[2].kind = Codes.ERC721;
        assertEq(IntentEvaluator.check(intent), IntentEvaluator.MALFORMED, "an ERC721 fee");
    }

    function test_AnotherChainsLeaf_Reverts() external {
        Intent memory other = _elsewhere();
        Intent memory fallback_ = _defaultLeaf(s_user);
        (bytes32 root, bytes32[] memory proof,) = _pair(other, fallback_);
        _fund(root, DEPOSIT);

        Execution memory e = _execution(other);
        e.proof = proof;
        vm.expectRevert(EphemeralIntentExecutor.InvalidProof.selector);
        _run(s_keeper, root, e);
    }

    function test_BadProof_Reverts() external {
        Intent memory intent = _swapIntent();
        bytes32 root = _root(intent);
        _fund(root, DEPOSIT);

        Execution memory e = _execution(intent);
        e.proof = new bytes32[](1);
        e.proof[0] = keccak256("not a sibling");
        vm.expectRevert(EphemeralIntentExecutor.InvalidProof.selector);
        _run(s_keeper, root, e);
    }

    function test_TwoChainTree_ExecutesThisChainsLeaf() external {
        Intent memory here = _swapIntent();
        Intent memory other = _elsewhere();
        (bytes32 root, bytes32[] memory proof,) = _pair(here, other);
        _fund(root, DEPOSIT);
        s_router.addOut(address(s_tokenOut), 200 ether, s_user);

        Execution memory e = _withRoute(_execution(here), hex"c0ffee");
        e.proof = proof;
        _run(s_keeper, root, e);
        assertEq(s_tokenOut.balanceOf(s_user), 200 ether, "delivered");
    }
}
