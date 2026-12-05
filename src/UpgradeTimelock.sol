// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IUpgradeTimelock} from "./interfaces/IUpgradeTimelock.sol";
import {QueuedUpgrade} from "./interfaces/Types.sol";

/// @title UpgradeTimelock
/// @notice The gate in front of a policy upgrade. A threshold of signers queues new policy code, and it can run only
/// after the delay, so owners see it coming and can unwrap first. Its only state is which policy the tokens ask: it
/// holds no funds and has no call into a vault or a token (invariant 9).
contract UpgradeTimelock is IUpgradeTimelock {
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant UPGRADE_TYPEHASH = keccak256("Upgrade(address newPolicy,uint256 nonce)");

    /// @notice A signer is listed twice, or the threshold cannot be met.
    error BadSigners();

    /// @inheritdoc IUpgradeTimelock
    address public policy;
    /// @inheritdoc IUpgradeTimelock
    uint256 public immutable threshold;
    /// @inheritdoc IUpgradeTimelock
    uint64 public immutable delay;
    /// @notice Used up by each queue, so a set of signatures queues once.
    uint256 public nonce;
    mapping(address => bool) public isSigner;
    address[] internal _signers;
    QueuedUpgrade internal _queued;

    /// @param policy_ The policy the tokens ask until the first upgrade.
    /// @param signers_ The upgrade signers, each with a separate key.
    /// @param threshold_ How many must sign: at least two, so one compromised signer cannot queue.
    /// @param delay_ Seconds an upgrade waits. Longer than the unwrap delay, so an owner can leave first.
    constructor(address policy_, address[] memory signers_, uint256 threshold_, uint64 delay_) {
        if (threshold_ < 2 || threshold_ > signers_.length) revert BadSigners();
        for (uint256 i; i < signers_.length; ++i) {
            if (signers_[i] == address(0) || isSigner[signers_[i]]) revert BadSigners();
            isSigner[signers_[i]] = true;
        }
        (policy, _signers, threshold, delay) = (policy_, signers_, threshold_, delay_);
    }

    /// @inheritdoc IUpgradeTimelock
    /// @dev Signatures are from distinct signers in ascending address order. A new queue replaces the old one and
    /// restarts the delay.
    function queue(address newPolicy, bytes[] calldata signatures) external {
        bytes32 digest = upgradeDigest(newPolicy);
        if (signatures.length < threshold) revert BelowThreshold();
        address last;
        for (uint256 i; i < signatures.length; ++i) {
            address s = _recover(digest, signatures[i]);
            if (!isSigner[s] || s <= last) revert BelowThreshold();
            last = s;
        }
        ++nonce;
        uint64 readyAt = uint64(block.timestamp) + delay;
        _queued = QueuedUpgrade(newPolicy, uint64(block.timestamp), readyAt, false);
        emit UpgradeQueued(newPolicy, readyAt);
    }

    /// @inheritdoc IUpgradeTimelock
    function execute() external {
        QueuedUpgrade storage q = _queued;
        if (q.newPolicy == address(0) || q.executed) revert NothingQueued();
        if (block.timestamp < q.readyAt) revert UpgradeNotReady();
        q.executed = true;
        policy = q.newPolicy;
        emit UpgradeExecuted(q.newPolicy);
    }

    /// @notice What the signers sign to queue `newPolicy` now.
    function upgradeDigest(address newPolicy) public view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(
                DOMAIN_TYPEHASH, keccak256("Boomerang UpgradeTimelock"), keccak256("1"), block.chainid, address(this)
            )
        );
        return
            keccak256(abi.encodePacked("\x19\x01", domain, keccak256(abi.encode(UPGRADE_TYPEHASH, newPolicy, nonce))));
    }

    /// @inheritdoc IUpgradeTimelock
    function queued() external view returns (QueuedUpgrade memory) {
        return _queued;
    }

    /// @inheritdoc IUpgradeTimelock
    function signers() external view returns (address[] memory) {
        return _signers;
    }

    function _recover(bytes32 digest, bytes calldata sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        // Upper-range s values are malleable copies of a valid signature: refuse them.
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) return address(0);
        return ecrecover(digest, uint8(sig[64]), r, s);
    }
}
