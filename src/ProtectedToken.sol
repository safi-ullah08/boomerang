// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IProtectedToken} from "./interfaces/IProtectedToken.sol";
import {IVault} from "./interfaces/IVault.sol";
import {IKeyRegistry} from "./interfaces/IKeyRegistry.sol";
import {IPolicy} from "./interfaces/IPolicy.sol";
import {
    Action,
    ActionKind,
    Decision,
    HeldPayment,
    PaymentStatus,
    PasskeyApproval,
    PaymentTerms,
    PendingUnwrap,
    UnwrapApproval
} from "./interfaces/Types.sol";

/// @title ProtectedToken
/// @notice The ledger for one asset (bETH, bUSDC). Records who holds what, and whether each amount is settled
/// (spendable) or held (received, still cancellable by the sender's side). The real asset stays in the vault.
/// @dev Pull settlement: a held payment counts as settled once its hold ends, with no transaction. Each account keeps
/// an explicit settled balance plus the ids of the held payments it received; the ones whose hold has ended count
/// towards `balanceOf` and are folded into the explicit balance the next time the account spends.
contract ProtectedToken is IProtectedToken {
    /// @notice The function belongs to a later issue and is not built yet.
    error NotBuilt();

    /// @dev Gas for reading the asset's symbol and decimals. Capped so an address that burns all the gas it is given
    /// (a precompile, a hostile token) cannot make vault creation run out.
    uint256 internal constant METADATA_GAS = 100_000;

    /// @inheritdoc IProtectedToken
    address public immutable asset;
    /// @inheritdoc IProtectedToken
    address public immutable vault;
    /// @notice Who is who: agent keys and watchers.
    IKeyRegistry public immutable registry;
    /// @notice Decides every payment and counts it against the budget.
    // ponytail: #21 puts the upgradable policy behind this address
    IPolicy public immutable policy;
    /// @inheritdoc IProtectedToken
    uint8 public immutable decimals;

    /// @inheritdoc IProtectedToken
    string public name;
    /// @inheritdoc IProtectedToken
    string public symbol;
    /// @inheritdoc IProtectedToken
    uint256 public totalSupply;

    /// @dev The last payment id used. Ids start at 1.
    uint256 internal _lastId;
    mapping(uint256 id => HeldPayment) internal _payments;
    /// @dev Settled balance, not counting held payments whose hold has ended since the account last spent.
    mapping(address account => uint256) internal _settled;
    /// @dev Held payments the account received and has not yet folded into `_settled`.
    // ponytail: bounded by the held payments an account received since it last spent. A sender who spams one
    // receiver with many small held payments grows it (each one costs that sender a payment and budget); batch
    // cancel (#8) will revisit the structure.
    mapping(address account => uint256[]) internal _incoming;

    // ---------------------------------------------------------------- passkey approvals (shared by #7 and #9)

    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant PASSKEY_APPROVAL_TYPEHASH = keccak256(
        "PasskeyApproval(address owner,address token,address recipient,uint256 amount,uint256 nonce,uint64 deadline)"
    );
    bytes32 internal constant UNWRAP_APPROVAL_TYPEHASH =
        keccak256("UnwrapApproval(address owner,address token,uint256 amount,uint256 nonce,uint64 deadline)");

    /// @dev Passkey approval nonces, per owner. One nonce space for payments and unwraps.
    mapping(address owner => mapping(uint256 nonce => bool)) internal _nonceUsed;

    // ---------------------------------------------------------------- passkey-approved payments (#9)

    /// @dev Payments made with a passkey approval. Only the sender's owner can cancel them, not a watcher.
    // ponytail: kept beside `HeldPayment` instead of in it so the shared struct stays as #8 expects; fold it in later.
    mapping(uint256 id => bool) internal _passkeyApproved;

    /// @param asset_ The asset: zero for native ETH, otherwise an ERC-20.
    /// @param vault_ The vault that holds the asset.
    /// @param registry_ The key registry.
    /// @param policy_ The policy.
    constructor(address asset_, address vault_, address registry_, address policy_) {
        asset = asset_;
        vault = vault_;
        registry = IKeyRegistry(registry_);
        policy = IPolicy(policy_);
        string memory sym = asset_ == address(0) ? "ETH" : _symbolOf(asset_);
        name = string.concat("Boomerang ", sym);
        symbol = string.concat("b", sym);
        decimals = asset_ == address(0) ? 18 : _decimalsOf(asset_);
    }

    // ---------------------------------------------------------------- wrap

    /// @inheritdoc IProtectedToken
    function wrap(uint256 amount) external payable returns (uint256 minted) {
        minted = IVault(vault).mint{value: msg.value}(msg.sender, amount);
        _mint(msg.sender, minted);
        emit Wrapped(msg.sender, minted);
    }

    // ---------------------------------------------------------------- pay

    /// @inheritdoc IProtectedToken
    function pay(address to, uint256 amount) external returns (uint256 id) {
        return _pay(to, amount, false);
    }

    /// @inheritdoc IProtectedToken
    function transfer(address to, uint256 amount) external returns (bool) {
        _pay(to, amount, false);
        return true;
    }

    /// @inheritdoc IProtectedToken
    /// @dev The approval names the owner the caller acts for, this token, `to`, `amount`, `nonce` and `deadline`.
    /// The policy still decides: over the budget it settles to a trusted address and holds to a stranger.
    function payApproved(address to, uint256 amount, uint256 nonce, uint64 deadline, bytes calldata passkeySig)
        external
        returns (uint256 id)
    {
        address owner = registry.ownerOfAgentKey(msg.sender);
        if (owner == address(0)) owner = msg.sender;
        bytes32 digest = _hashTyped(
            keccak256(abi.encode(PASSKEY_APPROVAL_TYPEHASH, owner, address(this), to, amount, nonce, deadline))
        );
        _usePasskey(owner, digest, nonce, deadline, passkeySig);
        id = _pay(to, amount, true);
        _passkeyApproved[id] = true;
    }

    // ---------------------------------------------------------------- cancel

    /// @inheritdoc IProtectedToken
    function cancel(uint256 id) external {
        HeldPayment storage p = _payments[id];
        address sender = p.sender;
        if (sender == address(0)) revert UnknownPayment();
        if (p.cancelled) revert AlreadyCancelled();
        if (block.timestamp >= p.endsAt) revert HoldEnded();
        // ponytail: no passkey check on the owner's own cancel yet; passkeys come in #9.
        // A payment the owner approved with the passkey is exempt from the watcher: only the owner can cancel it.
        if (msg.sender != sender && (_passkeyApproved[id] || !registry.isWatcher(sender, msg.sender))) {
            revert NotOwnerOrWatcher();
        }
        p.cancelled = true;
        // The money comes back; the budget does not. The policy counted it in `spend` and is never told.
        _settled[sender] += p.amount;
        emit PaymentCancelled(id, sender, p.receiver, p.amount, msg.sender);
    }

    /// @inheritdoc IProtectedToken
    function cancelSince(address, uint64) external pure {
        revert NotBuilt(); // ponytail: #8
    }

    /// @inheritdoc IProtectedToken
    function cancelTo(address, address) external pure {
        revert NotBuilt(); // ponytail: #8
    }

    // ---------------------------------------------------------------- swaps

    /// @inheritdoc IProtectedToken
    function swap(address, uint256) external pure returns (uint256) {
        revert NotBuilt(); // ponytail: #11
    }

    /// @inheritdoc IProtectedToken
    function burnForSwap(address, uint256) external pure {
        revert NotBuilt(); // ponytail: #11
    }

    /// @inheritdoc IProtectedToken
    /// @dev Called by the vault's `receiveFor`, after the asset arrived. Credited as settled.
    // ponytail: #11 decides how a held payment carries its hold through a swap; until then the output is settled.
    function mintForSwap(address owner, uint256 amount) external {
        if (msg.sender != vault) revert IVault.NotVault();
        _mint(owner, amount);
    }

    // ---------------------------------------------------------------- unwrap

    /// @inheritdoc IProtectedToken
    function requestUnwrap(uint256, uint256, uint64, bytes calldata) external pure {
        revert NotBuilt(); // ponytail: #7
    }

    /// @inheritdoc IProtectedToken
    function finishUnwrap() external pure {
        revert NotBuilt(); // ponytail: #7
    }

    /// @inheritdoc IProtectedToken
    function cancelUnwrap(address) external pure {
        revert NotBuilt(); // ponytail: #7
    }

    // ---------------------------------------------------------------- no approvals (invariant 14)

    /// @inheritdoc IProtectedToken
    function approve(address, uint256) external pure returns (bool) {
        revert ApprovalsDisabled();
    }

    /// @inheritdoc IProtectedToken
    function permit(address, address, uint256, uint256, uint8, bytes32, bytes32) external pure {
        revert ApprovalsDisabled();
    }

    // ---------------------------------------------------------------- views

    /// @inheritdoc IProtectedToken
    function balanceOf(address account) external view returns (uint256 settled) {
        settled = _settled[account];
        uint256[] storage ids = _incoming[account];
        for (uint256 i; i < ids.length; ++i) {
            HeldPayment storage p = _payments[ids[i]];
            if (!p.cancelled && block.timestamp >= p.endsAt) settled += p.amount;
        }
    }

    /// @inheritdoc IProtectedToken
    function heldBalanceOf(address account) external view returns (uint256 held) {
        uint256[] storage ids = _incoming[account];
        for (uint256 i; i < ids.length; ++i) {
            HeldPayment storage p = _payments[ids[i]];
            if (!p.cancelled && block.timestamp < p.endsAt) held += p.amount;
        }
    }

    /// @inheritdoc IProtectedToken
    function paymentOf(uint256 id) external view returns (HeldPayment memory) {
        return _payments[id];
    }

    /// @inheritdoc IProtectedToken
    function statusOf(uint256 id) external view returns (PaymentStatus) {
        HeldPayment storage p = _payments[id];
        if (p.sender == address(0)) return PaymentStatus.None;
        if (p.cancelled) return PaymentStatus.Cancelled;
        return block.timestamp < p.endsAt ? PaymentStatus.Held : PaymentStatus.Settled;
    }

    /// @inheritdoc IProtectedToken
    function pendingUnwrapOf(address) external pure returns (PendingUnwrap memory) {
        // ponytail: #7. Nothing can be pending until unwrap exists.
    }

    /// @inheritdoc IProtectedToken
    function isNonceUsed(address owner, uint256 nonce) external view returns (bool) {
        return _nonceUsed[owner][nonce];
    }

    /// @notice The EIP-712 hash the owner's passkey signs to approve one payment.
    function passkeyApprovalDigest(PasskeyApproval calldata a) public view returns (bytes32) {
        return _hashTyped(
            keccak256(
                abi.encode(PASSKEY_APPROVAL_TYPEHASH, a.owner, a.token, a.recipient, a.amount, a.nonce, a.deadline)
            )
        );
    }

    /// @notice The EIP-712 hash the owner's passkey signs to approve one unwrap.
    function unwrapApprovalDigest(UnwrapApproval calldata a) public view returns (bytes32) {
        return
            _hashTyped(keccak256(abi.encode(UNWRAP_APPROVAL_TYPEHASH, a.owner, a.token, a.amount, a.nonce, a.deadline)));
    }

    // ---------------------------------------------------------------- internals

    /// @dev One payment from the owner the caller acts for. An agent key spends its owner's settled balance; any
    /// other caller spends its own. The policy decides and counts it against the budget.
    function _pay(address to, uint256 amount, bool passkeyApproved) internal returns (uint256 id) {
        address owner = registry.ownerOfAgentKey(msg.sender);
        if (owner == address(0)) owner = msg.sender;

        _fold(owner);
        if (_settled[owner] < amount) revert InsufficientSettled();

        Decision decision = policy.spend(
            Action({
                kind: ActionKind.Pay,
                key: msg.sender,
                owner: owner,
                recipient: to,
                asset: asset,
                amount: amount,
                assetOut: address(0),
                passkeyApproved: passkeyApproved
            })
        );
        if (decision == Decision.Reject) revert Rejected();

        _settled[owner] -= amount;
        id = ++_lastId;
        // The terms are fixed here: a later rule change or policy upgrade does not touch a running hold.
        uint64 holdLength = decision == Decision.Hold ? policy.holdLengthOf(owner) : 0;
        uint64 endsAt = uint64(block.timestamp) + holdLength;
        _payments[id] = HeldPayment({
            sender: owner,
            receiver: to,
            amount: amount,
            sentAt: uint64(block.timestamp),
            endsAt: endsAt,
            terms: PaymentTerms({holdLength: holdLength, policy: address(policy)}),
            swappedOnce: false,
            cancelled: false
        });

        if (decision == Decision.Settle) {
            _settled[to] += amount;
            emit Transfer(owner, to, amount);
            emit PaymentSettled(id, owner, to, amount);
        } else {
            _incoming[to].push(id);
            emit PaymentHeld(id, owner, to, amount, endsAt);
        }
    }

    /// @dev Folds the account's ended holds into its explicit settled balance and drops cancelled payments. Changes
    /// nothing anyone can observe: `balanceOf` already counted those amounts.
    function _fold(address account) internal {
        uint256[] storage ids = _incoming[account];
        uint256 i;
        while (i < ids.length) {
            HeldPayment storage p = _payments[ids[i]];
            if (p.cancelled || block.timestamp >= p.endsAt) {
                if (!p.cancelled) _settled[account] += p.amount;
                ids[i] = ids[ids.length - 1];
                ids.pop();
            } else {
                ++i;
            }
        }
    }

    function _mint(address to, uint256 amount) internal {
        _settled[to] += amount;
        totalSupply += amount;
        emit Transfer(address(0), to, amount);
    }

    /// @dev The asset's `symbol()`, or "TOKEN" if it has none that decodes as a string.
    function _symbolOf(address token) internal view returns (string memory) {
        (bool ok, bytes memory data) = token.staticcall{gas: METADATA_GAS}(abi.encodeWithSignature("symbol()"));
        if (ok && data.length >= 64) {
            (uint256 offset, uint256 len) = abi.decode(data, (uint256, uint256));
            if (offset == 32 && len <= 32 && data.length >= 64 + len) return abi.decode(data, (string));
        }
        return "TOKEN";
    }

    /// @dev The asset's `decimals()`, or 18 if it has none.
    function _decimalsOf(address token) internal view returns (uint8) {
        (bool ok, bytes memory data) = token.staticcall{gas: METADATA_GAS}(abi.encodeWithSignature("decimals()"));
        if (ok && data.length >= 32) {
            uint256 d = abi.decode(data, (uint256));
            // forge-lint: disable-next-line(unsafe-typecast)
            if (d <= type(uint8).max) return uint8(d);
        }
        return 18;
    }

    /// @dev Spends one passkey approval: fails once `deadline` has passed, if `nonce` was used, or if `digest` was
    /// not signed by `owner`'s passkey. The approval must name this token; callers build `digest` with it.
    function _usePasskey(address owner, bytes32 digest, uint256 nonce, uint64 deadline, bytes calldata sig) internal {
        if (block.timestamp > deadline) revert ApprovalExpired();
        if (_nonceUsed[owner][nonce]) revert ApprovalUsed();
        if (!registry.verifyPasskey(owner, digest, sig)) revert BadApproval();
        _nonceUsed[owner][nonce] = true;
    }

    /// @dev EIP-712 hash under this token's own domain, so an approval for one token or chain is void on another.
    function _hashTyped(bytes32 structHash) internal view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(
                DOMAIN_TYPEHASH, keccak256("Boomerang ProtectedToken"), keccak256("1"), block.chainid, address(this)
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }
}
