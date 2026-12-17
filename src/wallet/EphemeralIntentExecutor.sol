// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import { IEnsoRouter, Token, TokenType } from "../interfaces/IEnsoRouter.sol";
import { Execution, IEphemeralFactory } from "../interfaces/IEphemeralFactory.sol";
import { Asset, Codes, Constraints, Input, Intent, Refund } from "../interfaces/IIntent.sol";
import { IntentEvaluator, Run } from "../libraries/IntentEvaluator.sol";
import { IntentHash } from "../libraries/IntentHash.sol";
import { IERC1155 } from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { MerkleProof } from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

// Native leaves through the constructor's selfdestruct, and the caller's value through _returnValue.
// forge-lint: disable-next-item(locked-ether)
contract EphemeralIntentExecutor {
    using SafeERC20 for IERC20;

    error InvalidProof();
    error NoRouter();
    error Overridden();

    /// The entire lifecycle runs in the constructor: the contract never deposits runtime code, and
    /// a selfdestruct in the creating transaction deletes the account (EIP-6780), so the address
    /// stays reusable and the code-deposit cost is never paid.
    /// @param root Merkle root over the intent tree's leaves; the address commits to it alone
    /// @dev The call value is the caller's: messaging fees for the execute arm's handoffs, all spent
    ///      there. Every other arm hands it back before the refund, so it never reaches the owner.
    constructor(bytes32 root) payable {
        // Read once, before any external interaction: the factory's transient context is only
        // guaranteed for this construction.
        IEphemeralFactory factory = IEphemeralFactory(msg.sender);
        (bytes memory data, address caller, bytes32 domain) = factory.context();
        // The factory re-encodes nothing: this is the caller's own encoding, checked canonical.
        Execution memory e = abi.decode(data, (Execution));
        Intent memory intent = e.intent;

        // Hashing and proof verification can't revert and call no library, so they run before
        // branch selection without breaking the brick rules. A valid proof exists for every leaf of
        // the tree, so a bad one fails only its own caller's transaction.
        // A default leaf's node also commits to the chains it gives way on; a list given with any
        // other leaf fails its proof.
        bytes32 leaf = IntentHash.leaf(intent);
        bytes32 node = intent.chainId == 0 || e.overrides.length > 0 ? IntentHash.cover(leaf, e.overrides) : leaf;
        bool proven = MerkleProof.processProof(e.proof, node) == root;
        bool local = proven && intent.chainId == block.chainid;
        bool owned = caller == intent.owner;
        if (!local && !(proven && intent.chainId == 0 && owned)) {
            revert InvalidProof();
        }
        // The default leaf's owner is not the owner on a chain whose own leaf names another: that
        // chain's funds are its owner's alone.
        if (!local && _overridden(e.overrides)) {
            revert Overridden();
        }

        // A zero owner would burn native at the selfdestruct and strand every swept token.
        // Substitute the caller (never zero) rather than validate.
        address beneficiary = intent.owner == address(0) ? caller : intent.owner;

        // forge-lint: disable-next-item(block-timestamp)
        if (owned) {
            if (local && e.routes.length > 0 && e.routes[0].length > 0) {
                _ownerRoute(intent, e.router, e.routes[0]);
            } else {
                _refund(intent, e.sweep, caller, beneficiary, false);
            }
        } else if (intent.constraints.rules.length == 0 || block.timestamp > intent.deadline) {
            // Refund-only chains, and expired intents.
            _returnValue(caller);
            _refund(intent, e.sweep, caller, beneficiary, true);
        } else {
            // The intent's identity: distinct per factory deployment and chain, keyed by the leaf.
            _execute(factory, root, e, caller, beneficiary, keccak256(bytes.concat(hex"1901", domain, leaf)));
        }

        // Remaining native rides the account deletion.
        selfdestruct(payable(beneficiary));
    }

    /// The execute arm. Every revert here is liveness-only: the funds stay and the refund arms
    /// remain open.
    function _execute(
        IEphemeralFactory factory,
        bytes32 root,
        Execution memory e,
        address caller,
        address beneficiary,
        bytes32 intentHash
    )
        private
    {
        Intent memory intent = e.intent;
        Run memory run = Run({
            id: intentHash,
            record: root,
            holder: address(this),
            owner: beneficiary,
            pull: false,
            caller: caller,
            records: address(factory),
            router: e.router,
            routes: e.routes,
            contexts: e.contexts,
            value: msg.value
        });
        // Intents this version won't run (attestation, trace patterns, malformed structure, rules
        // that would leave the keeper's route unchecked, or a used-up record) come back with
        // nothing moved, and are refunded at once. The static refusals come before the keeper
        // gate, so their refund is open to anyone. A run-time refusal depends on what is at the
        // address, which a caller can steer with a deposit, so that refund pays no fee.
        uint8 status = IntentEvaluator.evaluate(intent, run);
        if (status != IntentEvaluator.OK) {
            _returnValue(caller);
            _refund(intent, e.sweep, caller, beneficiary, status != IntentEvaluator.UNBOUNDED);
            return;
        }
        // Tokens the caller lists in its sweep that are not rule inputs go back to the owner.
        for (uint256 i; i < e.sweep.length; ++i) {
            if (!_isInput(intent, e.sweep[i])) {
                _sweep(e.sweep[i], beneficiary);
            }
        }
    }

    /// Brick zone: every call here is tolerant. Fees best-effort, so permissionless refunds are
    /// self-incentivizing; the refund assets, every rule input and the caller's list go to the
    /// beneficiary.
    function _refund(Intent memory intent, Token[] memory sweep, address caller, address to, bool withFee) private {
        Constraints memory c = intent.constraints;
        Asset[] memory assets = c.assets;
        bool paid = withFee && caller != intent.owner && caller != address(0);
        for (uint256 i; i < c.refunds.length; ++i) {
            Refund memory refund = c.refunds[i];
            if (refund.asset >= assets.length) {
                continue; // malformed entry: skipped, never indexed
            }
            if (paid) {
                _tryPay(assets[refund.asset], caller, to, refund.fee);
            }
            _sweep(assets[refund.asset], to);
        }
        for (uint256 r; r < c.rules.length; ++r) {
            Input[] memory inputs = c.rules[r].inputs;
            for (uint256 j; j < inputs.length; ++j) {
                if (inputs[j].asset < assets.length) {
                    _sweep(assets[inputs[j].asset], to);
                }
            }
        }
        for (uint256 i; i < sweep.length; ++i) {
            _sweep(sweep[i], to);
        }
    }

    function _overridden(uint256[] memory chains) private view returns (bool) {
        for (uint256 i; i < chains.length; ++i) {
            if (chains[i] == block.chainid) {
                return true;
            }
        }
        return false;
    }

    function _isInput(Intent memory intent, Token memory token) private pure returns (bool) {
        if (token.data.length < 32) {
            return false;
        }
        // Tolerant address decoding intentionally keeps the low 160 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        address asset = token.tokenType == TokenType.Native ? address(0) : address(uint160(_word(token.data, 0)));
        Constraints memory c = intent.constraints;
        for (uint256 r; r < c.rules.length; ++r) {
            Input[] memory inputs = c.rules[r].inputs;
            for (uint256 j; j < inputs.length; ++j) {
                if (inputs[j].asset < c.assets.length && c.assets[inputs[j].asset].token == asset) {
                    return true;
                }
            }
        }
        return false;
    }

    /// The owner's route: every rule input at its live balance through the router, with the owner's
    /// bytes, unvalidated. The owner's own transaction; their call value is theirs and stays here.
    /// Each input is approved for exactly its balance and revoked after the call.
    // The loops run over the committed inputs, and any revert fails only the owner's own transaction.
    // forge-lint: disable-next-item(calls-loop)
    function _ownerRoute(Intent memory intent, address keeperRouter, bytes memory data) private {
        Constraints memory c = intent.constraints;
        address router = c.router != address(0) ? c.router : keeperRouter;
        if (router == address(0)) {
            revert NoRouter();
        }
        Token[] memory tokens = new Token[](c.assets.length);
        uint256 count = 0;
        uint256 value = 0;
        uint256 seen = 0;
        for (uint256 r; r < c.rules.length; ++r) {
            Input[] memory inputs = c.rules[r].inputs;
            for (uint256 j; j < inputs.length; ++j) {
                uint16 index = inputs[j].asset;
                if (seen & (uint256(1) << index) != 0) {
                    continue;
                }
                seen |= uint256(1) << index;
                Asset memory a = c.assets[index];
                uint8 kind = a.kind;
                if (kind == Codes.NATIVE) {
                    value = address(this).balance;
                    if (value > 0) {
                        tokens[count++] = Token({ tokenType: TokenType.Native, data: abi.encode(value) });
                    }
                } else if (kind == Codes.ERC721) {
                    if (_owns(a.token, a.id)) {
                        IERC721(a.token).approve(router, a.id);
                        tokens[count++] = Token({ tokenType: TokenType.ERC721, data: abi.encode(a.token, a.id) });
                    }
                } else if (kind == Codes.ERC1155) {
                    uint256 held = IERC1155(a.token).balanceOf(address(this), a.id);
                    if (held > 0) {
                        IERC1155(a.token).setApprovalForAll(router, true);
                        tokens[count++] = Token({ tokenType: TokenType.ERC1155, data: abi.encode(a.token, a.id, held) });
                    }
                } else {
                    uint256 held = IERC20(a.token).balanceOf(address(this));
                    if (held > 0) {
                        IERC20(a.token).forceApprove(router, held);
                        tokens[count++] = Token({ tokenType: TokenType.ERC20, data: abi.encode(a.token, held) });
                    }
                }
            }
        }
        assembly ("memory-safe") {
            mstore(tokens, count)
        }
        // The owner's own native, through the committed router or the one the owner names.
        // forge-lint: disable-next-line(unused-return, arbitrary-send-eth)
        IEnsoRouter(router).routeMulti{ value: value }(tokens, data);
        // Approvals live in the token and outlive the account, so none may remain. An ERC721 that
        // has moved or been burned can't be revoked and needs no revoke.
        for (uint256 i; i < count; ++i) {
            Token memory t = tokens[i];
            if (t.tokenType == TokenType.ERC20) {
                (address token,) = abi.decode(t.data, (address, uint256));
                IERC20(token).forceApprove(router, 0);
            } else if (t.tokenType == TokenType.ERC721) {
                (address token, uint256 id) = abi.decode(t.data, (address, uint256));
                if (_owns(token, id)) {
                    IERC721(token).approve(address(0), id);
                }
            } else if (t.tokenType == TokenType.ERC1155) {
                (address token,,) = abi.decode(t.data, (address, uint256, uint256));
                IERC1155(token).setApprovalForAll(router, false);
            }
        }
    }

    /// Best-effort return of the caller's call value: on failure it stays and rides the selfdestruct
    /// to the owner.
    function _returnValue(address caller) private {
        if (msg.value > 0) {
            // forge-lint: disable-next-line(arbitrary-send-eth)
            (bool success,) = caller.call{ value: msg.value }("");
            (success); // best-effort
        }
    }

    /// Best-effort fee in kind: skipped when held below the amount or a transfer fails. A token fee
    /// follows the refund it rewards: the rest goes to `owner` first and the fee is paid only when
    /// that transfer succeeded, so a refund the owner can't receive is never worth repeating.
    /// Native needs no such order: the rest rides the selfdestruct, which can't fail.
    function _tryPay(Asset memory a, address to, address owner, uint256 amount) private {
        if (amount == 0) {
            return;
        }
        if (a.kind == Codes.NATIVE) {
            if (address(this).balance >= amount) {
                // forge-lint: disable-next-line(arbitrary-send-eth, calls-loop)
                (bool success,) = to.call{ value: amount }("");
                (success); // best-effort
            }
        } else if (a.kind == Codes.ERC20 || a.kind == Codes.POSITION) {
            uint256 held = _tryBalance(a.token);
            if (held >= amount && (held == amount || _tryTransfer(a.token, owner, held - amount))) {
                _tryTransfer(a.token, to, amount);
            }
        } else if (a.kind == Codes.ERC1155) {
            uint256 held = _tryRead(a.token, abi.encodeCall(IERC1155.balanceOf, (address(this), a.id)));
            if (held >= amount && (held == amount || _tryTransfer(a.token, a.id, owner, held - amount))) {
                _tryTransfer(a.token, a.id, to, amount);
            }
        }
        // An ERC721 has no fee in kind: check refuses one.
    }

    /// Tolerant sweep of a named asset. Native is skipped; it rides the selfdestruct.
    function _sweep(Asset memory a, address to) private {
        uint8 kind = a.kind;
        if (kind == Codes.ERC20 || kind == Codes.POSITION) {
            _sweep(a.token, to);
        } else if (kind == Codes.ERC721) {
            // forge-lint: disable-next-item(calls-loop)
            (bool success,) = a.token.call(abi.encodeCall(IERC721.transferFrom, (address(this), to, a.id)));
            (success); // best-effort
        } else if (kind == Codes.ERC1155) {
            uint256 held = _tryRead(a.token, abi.encodeCall(IERC1155.balanceOf, (address(this), a.id)));
            if (held > 0) {
                _tryTransfer(a.token, a.id, to, held);
            }
        }
    }

    /// Best-effort full-balance sweep of a caller-listed token. Raw words, never abi.decode: the
    /// address- and contract-typed decoders revert on short data or dirty address words, and a
    /// revert here is a permanent brick.
    function _sweep(Token memory token, address to) private {
        TokenType tokenType = token.tokenType;
        if (tokenType == TokenType.Native) {
            return;
        }
        if (token.data.length < (tokenType == TokenType.ERC1155 ? 96 : 64)) {
            return; // tolerant skip: a require here would re-create the brick
        }
        // Tolerant address decoding intentionally keeps the low 160 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        address asset = address(uint160(_word(token.data, 0)));
        if (tokenType == TokenType.ERC20) {
            _sweep(asset, to);
        } else if (tokenType == TokenType.ERC721) {
            // forge-lint: disable-next-item(calls-loop)
            (bool success,) =
                asset.call(abi.encodeCall(IERC721.transferFrom, (address(this), to, _word(token.data, 1))));
            (success); // best-effort
        } else {
            uint256 tokenId = _word(token.data, 1);
            uint256 held = _tryRead(asset, abi.encodeCall(IERC1155.balanceOf, (address(this), tokenId)));
            if (held > 0) {
                _tryTransfer(asset, tokenId, to, held);
            }
        }
    }

    function _sweep(address token, address to) private {
        if (token == address(0)) {
            return;
        }
        uint256 held = _tryBalance(token);
        if (held == 0) {
            return;
        }
        _tryTransfer(token, to, held);
    }

    function _tryBalance(address token) private view returns (uint256) {
        return _tryRead(token, abi.encodeCall(IERC20.balanceOf, (address(this))));
    }

    /// Tolerant uint read: staticcall the probe, zero on failure or a short return.
    function _tryRead(address target, bytes memory probe) private view returns (uint256) {
        // forge-lint: disable-next-line(calls-loop)
        (bool success, bytes memory ret) = target.staticcall(probe);
        if (!success || ret.length < 32) {
            return 0;
        }
        return abi.decode(ret, (uint256));
    }

    /// transfer() tolerant of missing return data; false for false-returning tokens and for any
    /// non-canonical return shape. The length check must stay inside the boolean expression:
    /// _word is an unguarded mload relying on && short-circuit.
    function _tryTransfer(address token, address to, uint256 amount) private returns (bool success) {
        bytes memory ret;
        // forge-lint: disable-next-line(calls-loop)
        (success, ret) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        success = success && (ret.length == 0 || (ret.length >= 32 && _word(ret, 0) == 1));
    }

    /// ERC1155 safeTransferFrom, tolerant: false on any failure.
    function _tryTransfer(address token, uint256 id, address to, uint256 amount) private returns (bool success) {
        // forge-lint: disable-next-line(calls-loop)
        (success,) = token.call(abi.encodeCall(IERC1155.safeTransferFrom, (address(this), to, id, amount, "")));
    }

    /// Whether this contract holds the ERC721 `id`. False for a token that doesn't exist, such as one
    /// a route burned: ownerOf reverts for those.
    function _owns(address token, uint256 id) private view returns (bool) {
        return _tryRead(token, abi.encodeCall(IERC721.ownerOf, (id))) == uint256(uint160(address(this)));
    }

    function _word(bytes memory data, uint256 index) private pure returns (uint256 word) {
        assembly ("memory-safe") {
            word := mload(add(add(data, 0x20), shl(5, index)))
        }
    }
}
