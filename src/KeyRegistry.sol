// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IKeyRegistry} from "./interfaces/IKeyRegistry.sol";
import {KeyRole, PasskeyPublicKey, PendingChange} from "./interfaces/Types.sol";

/// @title KeyRegistry
/// @notice Who is who for each owner: agent keys, the passkey, the rule keys and the watchers. Holds no funds.
/// @dev Every signed action is described by a change, `abi.encode(target, data)`, and signed as an EIP-712
/// `RuleChange(owner, nonce, keccak256(change))`. The owner's nonce is used up on each signed action, so a
/// signature works once. Changes to the registry itself use `target = address(this)` and `data` encoded with the
/// selector of the function that asks for them.
contract KeyRegistry is IKeyRegistry {
    /// @notice n: how many rule keys must sign a rule change.
    uint256 public constant RULE_KEY_THRESHOLD = 2;
    /// @notice m: how many rule keys each owner has.
    uint256 public constant RULE_KEY_COUNT = 3;

    /// @dev secp256k1 order / 2. Signatures with a higher `s` are refused.
    uint256 internal constant HALF_N = 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;

    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant CHANGE_TYPEHASH = keccak256("RuleChange(address owner,uint256 nonce,bytes32 change)");

    /// @inheritdoc IKeyRegistry
    uint64 public immutable looseningDelay;
    /// @inheritdoc IKeyRegistry
    uint64 public immutable keyReplacementDelay;

    /// @inheritdoc IKeyRegistry
    mapping(address key => address owner) public ownerOfAgentKey;
    /// @inheritdoc IKeyRegistry
    mapping(address owner => mapping(address watcher => bool)) public isWatcher;
    /// @inheritdoc IKeyRegistry
    mapping(address owner => uint256) public nonceOf;

    mapping(address owner => PasskeyPublicKey) internal _passkeys;
    mapping(address owner => address[]) internal _ruleKeys;
    mapping(uint256 id => PendingChange) internal _pending;
    /// @dev For a key replacement, the rule key being replaced. It may not veto its own replacement.
    mapping(uint256 id => address) internal _replacedKey;
    uint256 internal _nextId = 1;

    constructor(uint64 looseningDelay_, uint64 keyReplacementDelay_) {
        looseningDelay = looseningDelay_;
        keyReplacementDelay = keyReplacementDelay_;
    }

    // ---------------------------------------------------------------- setup

    /// @inheritdoc IKeyRegistry
    function register(PasskeyPublicKey calldata passkey, address[] calldata ruleKeys) external {
        if (_ruleKeys[msg.sender].length != 0) revert AlreadyRegistered();
        if (ruleKeys.length != RULE_KEY_COUNT || (passkey.x == 0 && passkey.y == 0)) revert InvalidKey();
        for (uint256 i; i < ruleKeys.length; ++i) {
            if (ruleKeys[i] == address(0)) revert InvalidKey();
            for (uint256 j; j < i; ++j) {
                if (ruleKeys[i] == ruleKeys[j]) revert InvalidKey();
            }
        }
        _passkeys[msg.sender] = passkey;
        _ruleKeys[msg.sender] = ruleKeys;
        emit OwnerRegistered(msg.sender, passkey, ruleKeys);
    }

    // ---------------------------------------------------------------- agent keys and watchers

    /// @inheritdoc IKeyRegistry
    function addAgentKey(address owner, address key, bytes[] calldata ruleSignatures) external returns (uint256 id) {
        _requireRegistered(owner);
        _requireFreeAgentKey(owner, key);
        bytes memory change = _selfChange(abi.encodeWithSelector(this.addAgentKey.selector, owner, key));
        _useRuleQuorum(owner, change, ruleSignatures);
        id = _propose(owner, change, looseningDelay);
    }

    /// @inheritdoc IKeyRegistry
    function revokeAgentKey(address owner, address key, bytes[] calldata ruleSignatures) external {
        _requireRegistered(owner);
        if (ownerOfAgentKey[key] != owner) revert InvalidKey();
        _useRuleQuorum(
            owner, _selfChange(abi.encodeWithSelector(this.revokeAgentKey.selector, owner, key)), ruleSignatures
        );
        delete ownerOfAgentKey[key];
        emit AgentKeyRevoked(owner, key);
    }

    /// @inheritdoc IKeyRegistry
    function appointWatcher(address owner, address watcher, bytes[] calldata ruleSignatures) external {
        _requireRegistered(owner);
        if (watcher == address(0) || roleOf(owner, watcher) != KeyRole.None) revert InvalidKey();
        _useRuleQuorum(
            owner, _selfChange(abi.encodeWithSelector(this.appointWatcher.selector, owner, watcher)), ruleSignatures
        );
        isWatcher[owner][watcher] = true;
        emit WatcherAppointed(owner, watcher);
    }

    /// @inheritdoc IKeyRegistry
    function removeWatcher(address owner, address watcher, bytes[] calldata ruleSignatures) external {
        _requireRegistered(owner);
        if (!isWatcher[owner][watcher]) revert InvalidKey();
        _useRuleQuorum(
            owner, _selfChange(abi.encodeWithSelector(this.removeWatcher.selector, owner, watcher)), ruleSignatures
        );
        delete isWatcher[owner][watcher];
        emit WatcherRemoved(owner, watcher);
    }

    // ---------------------------------------------------------------- delayed changes

    /// @inheritdoc IKeyRegistry
    function proposeLoosening(address owner, bytes calldata change, bytes[] calldata ruleSignatures)
        external
        returns (uint256 id)
    {
        _requireRegistered(owner);
        (address target, bytes memory data) = abi.decode(change, (address, bytes));
        // The registry's own loosenings go through addAgentKey and replaceKey, which check the keys first.
        if (target == address(0) || target == address(this)) revert ChangeMismatch();
        if (data.length < 36 || _firstWord(data) != uint256(uint160(owner))) revert ChangeMismatch();
        _useRuleQuorum(owner, change, ruleSignatures);
        id = _propose(owner, change, looseningDelay);
    }

    /// @inheritdoc IKeyRegistry
    function replaceKey(address owner, address oldKey, address newKey, bytes calldata passkeySignature)
        external
        returns (uint256 id)
    {
        _requireRegistered(owner);
        if (!_isRuleKey(owner, oldKey) || newKey == address(0) || roleOf(owner, newKey) != KeyRole.None) {
            revert InvalidKey();
        }
        bytes memory change = _selfChange(abi.encodeWithSelector(this.replaceKey.selector, owner, oldKey, newKey));
        if (!verifyPasskey(owner, _digest(owner, change), passkeySignature)) revert BadPasskeySignature();
        ++nonceOf[owner];
        id = _propose(owner, change, keyReplacementDelay);
        _replacedKey[id] = oldKey;
        emit KeyReplacementProposed(id, owner, oldKey, newKey, _pending[id].readyAt);
    }

    /// @inheritdoc IKeyRegistry
    function execute(uint256 id, bytes calldata change) external {
        PendingChange storage p = _pending[id];
        if (p.owner == address(0)) revert UnknownChange();
        if (p.vetoed) revert ChangeVetoed();
        if (p.executed) revert ChangeAlreadyExecuted();
        if (block.timestamp < p.readyAt) revert ChangeNotReady();
        if (keccak256(change) != p.changeHash) revert ChangeMismatch();
        p.executed = true;

        address owner = p.owner;
        (address target, bytes memory data) = abi.decode(change, (address, bytes));
        if (target == address(this)) {
            _applySelf(owner, data);
        } else {
            (bool ok, bytes memory ret) = target.call(data);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        emit LooseningExecuted(id, owner);
    }

    /// @inheritdoc IKeyRegistry
    function veto(uint256 id) external {
        PendingChange storage p = _pending[id];
        if (p.owner == address(0)) revert UnknownChange();
        if (p.vetoed) revert ChangeVetoed();
        if (p.executed) revert ChangeAlreadyExecuted();
        if (block.timestamp >= p.readyAt) revert VetoPeriodOver();
        if (!_isRuleKey(p.owner, msg.sender) || msg.sender == _replacedKey[id]) revert NotRuleKey();
        p.vetoed = true;
        emit LooseningVetoed(id, p.owner, msg.sender);
    }

    // ---------------------------------------------------------------- reads

    /// @inheritdoc IKeyRegistry
    function roleOf(address owner, address key) public view returns (KeyRole) {
        if (key == address(0)) return KeyRole.None;
        if (ownerOfAgentKey[key] == owner) return KeyRole.Agent;
        if (_isRuleKey(owner, key)) return KeyRole.RuleKey;
        if (isWatcher[owner][key]) return KeyRole.Watcher;
        return KeyRole.None;
    }

    /// @inheritdoc IKeyRegistry
    function isRuleQuorum(address owner, bytes32 hash, bytes[] calldata signatures) public view returns (bool) {
        address[] storage keys = _ruleKeys[owner];
        uint256 seen; // bit i set once rule key i has been counted
        uint256 count;
        for (uint256 i; i < signatures.length; ++i) {
            address signer = _recover(hash, signatures[i]);
            if (signer == address(0)) continue;
            for (uint256 k; k < keys.length; ++k) {
                // forge-lint: disable-next-line(incorrect-shift)
                if (keys[k] == signer && seen & (1 << k) == 0) {
                    // forge-lint: disable-next-line(incorrect-shift)
                    seen |= 1 << k;
                    ++count;
                    break;
                }
            }
        }
        return keys.length != 0 && count >= RULE_KEY_THRESHOLD;
    }

    /// @inheritdoc IKeyRegistry
    /// @dev `signature` is `abi.encodePacked(r, s, v)` from the passkey stand-in.
    function verifyPasskey(address owner, bytes32 hash, bytes calldata signature) public view returns (bool) {
        // ponytail: second-key fallback (#22). The "passkey" is an ordinary secp256k1 key whose public key sits in
        // PasskeyPublicKey, so the interface already fits a real P-256 passkey. To switch, verify P-256 here
        // (EIP-7951 precompile on an Osaka chain) and unwrap the WebAuthn data around the hash (#9).
        PasskeyPublicKey storage key = _passkeys[owner];
        address passkeyAddress = address(uint160(uint256(keccak256(abi.encodePacked(key.x, key.y)))));
        address signer = _recover(hash, signature);
        return signer != address(0) && signer == passkeyAddress;
    }

    /// @inheritdoc IKeyRegistry
    function changeDigest(address owner, bytes calldata change) external view returns (bytes32) {
        return _digest(owner, change);
    }

    /// @inheritdoc IKeyRegistry
    function passkeyOf(address owner) external view returns (PasskeyPublicKey memory) {
        return _passkeys[owner];
    }

    /// @inheritdoc IKeyRegistry
    function ruleKeysOf(address owner) external view returns (address[] memory) {
        return _ruleKeys[owner];
    }

    /// @inheritdoc IKeyRegistry
    function pendingChange(uint256 id) external view returns (PendingChange memory) {
        return _pending[id];
    }

    /// @inheritdoc IKeyRegistry
    function ruleKeyThreshold() external pure returns (uint256) {
        return RULE_KEY_THRESHOLD;
    }

    /// @inheritdoc IKeyRegistry
    function ruleKeyCount() external pure returns (uint256) {
        return RULE_KEY_COUNT;
    }

    // ---------------------------------------------------------------- internals

    function _requireRegistered(address owner) internal view {
        if (_ruleKeys[owner].length == 0) revert NotRegistered();
    }

    /// @dev An agent key belongs to one owner and holds no other role for it, so an agent can never sign as a rule
    /// key (invariant 7).
    function _requireFreeAgentKey(address owner, address key) internal view {
        address current = ownerOfAgentKey[key];
        if (current != address(0) && current != owner) revert KeyBelongsToAnotherOwner();
        if (key == address(0) || roleOf(owner, key) != KeyRole.None) revert InvalidKey();
    }

    function _isRuleKey(address owner, address key) internal view returns (bool) {
        address[] storage keys = _ruleKeys[owner];
        for (uint256 i; i < keys.length; ++i) {
            if (keys[i] == key) return true;
        }
        return false;
    }

    function _useRuleQuorum(address owner, bytes memory change, bytes[] calldata signatures) internal {
        if (!isRuleQuorum(owner, _digest(owner, change), signatures)) revert NoRuleQuorum();
        ++nonceOf[owner];
    }

    function _propose(address owner, bytes memory change, uint64 delay) internal returns (uint256 id) {
        id = _nextId++;
        bytes32 changeHash = keccak256(change);
        uint64 readyAt = uint64(block.timestamp) + delay;
        _pending[id] = PendingChange(owner, changeHash, uint64(block.timestamp), readyAt, false, false);
        emit LooseningProposed(id, owner, changeHash, readyAt);
    }

    /// @dev Applies a change whose target is the registry: an agent key addition or a rule key replacement. The
    /// keys are checked again, as they may have changed during the delay.
    function _applySelf(address owner, bytes memory data) internal {
        // forge-lint: disable-next-line(unsafe-typecast)
        bytes4 selector = bytes4(data); // the first four bytes are the selector by construction
        if (selector == this.addAgentKey.selector) {
            (, address key) = abi.decode(_args(data), (address, address));
            _requireFreeAgentKey(owner, key);
            ownerOfAgentKey[key] = owner;
            emit AgentKeyAdded(owner, key);
        } else {
            // _propose is only reached with these two selectors.
            (, address oldKey, address newKey) = abi.decode(_args(data), (address, address, address));
            if (roleOf(owner, newKey) != KeyRole.None) revert InvalidKey();
            address[] storage keys = _ruleKeys[owner];
            for (uint256 i; i < keys.length; ++i) {
                if (keys[i] == oldKey) {
                    keys[i] = newKey;
                    emit RuleKeyReplaced(owner, oldKey, newKey);
                    return;
                }
            }
            revert InvalidKey();
        }
    }

    function _digest(address owner, bytes memory change) internal view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(
                DOMAIN_TYPEHASH, keccak256("Boomerang KeyRegistry"), keccak256("1"), block.chainid, address(this)
            )
        );
        bytes32 structHash = keccak256(abi.encode(CHANGE_TYPEHASH, owner, nonceOf[owner], keccak256(change)));
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _selfChange(bytes memory data) internal view returns (bytes memory) {
        return abi.encode(address(this), data);
    }

    function _recover(bytes32 hash, bytes calldata sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if (uint256(s) > HALF_N) return address(0);
        return ecrecover(hash, v, r, s);
    }

    /// @dev The first argument word after the 4-byte selector.
    function _firstWord(bytes memory data) internal pure returns (uint256 word) {
        assembly ("memory-safe") {
            word := mload(add(data, 36))
        }
    }

    /// @dev `data` without its selector. Reuses the same memory: the selector bytes are overwritten.
    function _args(bytes memory data) internal pure returns (bytes memory args) {
        assembly ("memory-safe") {
            args := add(data, 4)
            mstore(args, sub(mload(data), 4))
        }
    }
}
