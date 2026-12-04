// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {KeyRole, PasskeyPublicKey, PendingChange} from "./Types.sol";

/// @title IKeyRegistry
/// @notice Who is who for each owner: agent keys, the passkey, the rule keys and the watchers. Holds no funds.
interface IKeyRegistry {
    /// @notice An owner registered their passkey and rule keys.
    event OwnerRegistered(address indexed owner, PasskeyPublicKey passkey, address[] ruleKeys);
    /// @notice An agent key was added for an owner.
    event AgentKeyAdded(address indexed owner, address indexed key);
    /// @notice An agent key was revoked.
    event AgentKeyRevoked(address indexed owner, address indexed key);
    /// @notice A watcher was appointed.
    event WatcherAppointed(address indexed owner, address indexed watcher);
    /// @notice A watcher was removed.
    event WatcherRemoved(address indexed owner, address indexed watcher);
    /// @notice A change that weakens protection was proposed and is waiting out its delay.
    event LooseningProposed(uint256 indexed id, address indexed owner, bytes32 changeHash, uint64 readyAt);
    /// @notice A pending change was executed after its delay.
    event LooseningExecuted(uint256 indexed id, address indexed owner);
    /// @notice A pending change was vetoed.
    event LooseningVetoed(uint256 indexed id, address indexed owner, address indexed by);
    /// @notice Replacement of a rule key was started by the passkey.
    event KeyReplacementProposed(
        uint256 indexed id, address indexed owner, address oldKey, address newKey, uint64 readyAt
    );
    /// @notice A rule key was replaced after its delay.
    event RuleKeyReplaced(address indexed owner, address oldKey, address newKey);

    /// @notice The owner is already registered.
    error AlreadyRegistered();
    /// @notice The owner is not registered.
    error NotRegistered();
    /// @notice The key is already an agent key of another owner.
    error KeyBelongsToAnotherOwner();
    /// @notice Too few distinct rule keys signed.
    error NoRuleQuorum();
    /// @notice The passkey signature is not valid for this owner and hash.
    error BadPasskeySignature();
    /// @notice The caller is not a rule key of this owner.
    error NotRuleKey();
    /// @notice The change's delay has not passed.
    error ChangeNotReady();
    /// @notice The change was vetoed.
    error ChangeVetoed();
    /// @notice The change was already executed.
    error ChangeAlreadyExecuted();
    /// @notice No pending change has this id.
    error UnknownChange();
    /// @notice The key is zero, repeated, or already holds another role for this owner.
    error InvalidKey();
    /// @notice The change does not match the proposed hash, or does not name the change's owner.
    error ChangeMismatch();
    /// @notice The change's delay has passed, so it can no longer be vetoed.
    error VetoPeriodOver();

    /// @notice Register the caller as an owner with a passkey and rule keys.
    /// @param passkey The owner's passkey public key. In this build, a secp256k1 key stands in (see `PasskeyPublicKey`).
    /// @param ruleKeys The owner's rule keys. Their count is `ruleKeyCount()`.
    function register(PasskeyPublicKey calldata passkey, address[] calldata ruleKeys) external;

    /// @notice Propose a new agent key for an owner. This weakens protection, so it waits out the delay like
    /// any loosening and takes effect on `execute`.
    /// @param ruleSignatures Rule key signatures over the addition.
    /// @return id The pending change's id.
    function addAgentKey(address owner, address key, bytes[] calldata ruleSignatures) external returns (uint256 id);

    /// @notice Revoke an agent key at once.
    /// @param owner The owner.
    /// @param key The agent key to revoke.
    /// @param ruleSignatures Rule key signatures over the revocation.
    function revokeAgentKey(address owner, address key, bytes[] calldata ruleSignatures) external;

    /// @notice Appoint a watcher for an owner.
    /// @param ruleSignatures Rule key signatures over the appointment.
    function appointWatcher(address owner, address watcher, bytes[] calldata ruleSignatures) external;

    /// @notice Remove a watcher.
    /// @param ruleSignatures Rule key signatures over the removal.
    function removeWatcher(address owner, address watcher, bytes[] calldata ruleSignatures) external;

    /// @notice Propose a change that weakens protection. It waits out the delay and is announced on-chain.
    /// @dev Every change is `abi.encode(target, data)`. On `execute` the registry calls `target` with `data`, and
    /// the first argument in `data` must be `owner`. A target trusts such calls because only the registry makes
    /// them, and only after the rule keys signed and the delay passed.
    /// @param owner The owner the change applies to.
    /// @param change The encoded change.
    /// @param ruleSignatures Rule key signatures over the change.
    /// @return id The pending change's id.
    function proposeLoosening(address owner, bytes calldata change, bytes[] calldata ruleSignatures)
        external
        returns (uint256 id);

    /// @notice Execute a pending change once its delay has passed.
    /// @param id The pending change's id.
    /// @param change The encoded change. Must match the proposed hash.
    function execute(uint256 id, bytes calldata change) external;

    /// @notice Veto a pending change before it is executed. Callable by a rule key of that owner.
    function veto(uint256 id) external;

    /// @notice Start replacing a lost rule key. Started by the passkey, then waits out a delay.
    /// @param passkeySignature The owner's passkey signature over the replacement.
    /// @return id The pending change's id.
    function replaceKey(address owner, address oldKey, address newKey, bytes calldata passkeySignature)
        external
        returns (uint256 id);

    /// @notice The role `key` holds for `owner`.
    function roleOf(address owner, address key) external view returns (KeyRole);

    /// @notice The owner an agent key belongs to, or zero. A key belongs to at most one owner.
    function ownerOfAgentKey(address key) external view returns (address);

    /// @notice True if `watcher` is an appointed watcher of `owner`.
    function isWatcher(address owner, address watcher) external view returns (bool);

    /// @notice True if enough distinct rule keys of `owner` signed `hash`.
    /// @dev The threshold is `ruleKeyThreshold()` of `ruleKeyCount()`. A key's signature counts once.
    function isRuleQuorum(address owner, bytes32 hash, bytes[] calldata signatures) external view returns (bool);

    /// @notice True if the owner's passkey signed `hash`.
    function verifyPasskey(address owner, bytes32 hash, bytes calldata signature) external view returns (bool);

    /// @notice The owner's passkey public key.
    function passkeyOf(address owner) external view returns (PasskeyPublicKey memory);

    /// @notice The owner's rule keys.
    function ruleKeysOf(address owner) external view returns (address[] memory);

    /// @notice A pending change by id.
    function pendingChange(uint256 id) external view returns (PendingChange memory);

    /// @notice The owner's next signature nonce. Every signed registry action uses one.
    function nonceOf(address owner) external view returns (uint256);

    /// @notice The EIP-712 hash rule keys (or, for a key replacement, the passkey) sign for `change` at the
    /// owner's current nonce.
    /// @dev Immediate actions use the same shape: `abi.encode(registry, abi.encodeWithSelector(sel, owner, ...))`.
    function changeDigest(address owner, bytes calldata change) external view returns (bytes32);

    /// @notice How many rule keys must sign a rule change. Two in this build.
    function ruleKeyThreshold() external view returns (uint256);

    /// @notice How many rule keys an owner has. Three in this build.
    function ruleKeyCount() external view returns (uint256);

    /// @notice Seconds a loosening waits before it can be executed.
    function looseningDelay() external view returns (uint64);

    /// @notice Seconds a key replacement waits before it can be executed.
    function keyReplacementDelay() external view returns (uint64);
}
