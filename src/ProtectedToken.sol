// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IProtectedToken} from "./interfaces/IProtectedToken.sol";
import {IVault} from "./interfaces/IVault.sol";
import {IVaultFactory} from "./interfaces/IVaultFactory.sol";
import {IKeyRegistry} from "./interfaces/IKeyRegistry.sol";
import {IPolicy} from "./interfaces/IPolicy.sol";
import {IUpgradeTimelock} from "./interfaces/IUpgradeTimelock.sol";
import {
    Action,
    ActionKind,
    Decision,
    HeldPayment,
    KeyRole,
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
    /// @dev Gas for reading the asset's symbol and decimals. Capped so an address that burns all the gas it is given
    /// (a precompile, a hostile token) cannot make vault creation run out.
    uint256 internal constant METADATA_GAS = 100_000;

    /// @inheritdoc IProtectedToken
    address public immutable asset;
    /// @inheritdoc IProtectedToken
    address public immutable vault;
    /// @notice Who is who: agent keys and watchers.
    IKeyRegistry public immutable registry;
    /// @notice Where the policy is looked up: the UpgradeTimelock in a deployment, so an upgrade changes which policy
    /// every token asks and nothing else. A policy that is never upgraded is its own source.
    address public immutable policySource;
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

    // ---------------------------------------------------------------- unwrap state (#7)

    /// @dev At most one pending unwrap per account. Its amount stays in `_settled` but is set aside: `_pay` cannot
    /// spend it. An amount of zero means none is pending.
    mapping(address account => PendingUnwrap) internal _unwraps;

    // ---------------------------------------------------------------- passkey-approved payments (#9)

    /// @dev Payments made with a passkey approval. Only the sender's owner can cancel them, not a watcher.
    // ponytail: kept beside `HeldPayment` instead of in it so the shared struct stays as #8 expects; fold it in later.
    mapping(uint256 id => bool) internal _passkeyApproved;

    // ---------------------------------------------------------------- batch cancel (#8)

    /// @dev One `cancelSince` or `cancelTo` call. It covers the sender's payments with an id up to `lastId`, sent at
    /// or after `since`, to `receiver` (or anyone if zero), and still inside their hold at `at`.
    struct Marker {
        uint64 since;
        uint64 at;
        uint256 lastId;
        address receiver;
        bool byWatcher;
    }

    // ponytail: every read of a payment checks all its sender's markers, so the list grows with batch-cancel calls
    // (not payments). Drop markers older than the longest hold if that ever shows up in gas.
    mapping(address sender => Marker[]) internal _markers;
    /// @dev Held payments a wallet sent, oldest first. Entries before `_outHead` are resolved: ended, or cancelled and
    /// refunded.
    mapping(address sender => uint256[]) internal _outgoing;
    mapping(address sender => uint256) internal _outHead;
    /// @dev The refund scan after new markers: where it resumes (zero when no pass is running), how many markers the
    /// running pass checks against, and how many markers a finished pass has fully applied.
    mapping(address sender => uint256) internal _scanFrom;
    mapping(address sender => uint256) internal _passMarkers;
    mapping(address sender => uint256) internal _markersApplied;

    /// @dev Steps of the refund scan each spend does on its own. `sweep` does more on request.
    uint256 internal constant AUTO_SWEEP = 25;

    /// @param asset_ The asset: zero for native ETH, otherwise an ERC-20.
    /// @param vault_ The vault that holds the asset.
    /// @param registry_ The key registry.
    /// @param policySource_ The UpgradeTimelock, or a policy that is never upgraded.
    constructor(address asset_, address vault_, address registry_, address policySource_) {
        asset = asset_;
        vault = vault_;
        registry = IKeyRegistry(registry_);
        policySource = policySource_;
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

    /// @notice Decides every payment and counts it against the budget: the policy the source names now.
    function policy() public view returns (IPolicy) {
        return IPolicy(IUpgradeTimelock(policySource).policy());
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
        if (_isCancelled(id)) revert AlreadyCancelled();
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
    /// @dev Records one marker: the cost is the same for a thousand payments as for one. See SPEC "Cancelling many
    /// payments at once".
    function cancelSince(address sender, uint64 since) external {
        _mark(sender, since, address(0));
        emit CancelledSince(sender, since, msg.sender);
    }

    /// @inheritdoc IProtectedToken
    function cancelTo(address sender, address receiver) external {
        _mark(sender, 0, receiver);
        emit CancelledTo(sender, receiver, msg.sender);
    }

    /// @inheritdoc IProtectedToken
    function sweep(address sender, uint256 maxSteps) external {
        _sweep(sender, maxSteps);
    }

    // ---------------------------------------------------------------- swaps

    /// @inheritdoc IProtectedToken
    /// @dev Only the settled balance can be swapped: a held balance is not settled, so it fails here (the one swap of
    /// a held balance into a stablecoin is not built). The input is burned before the vault is called, and the
    /// vault reverts the whole call unless the other vault received at least its minimum for this owner.
    // ponytail: a registered owner swapping from its own account needs the passkey, which this does not take yet;
    // the agent key (or a plain holder) swaps. Add a passkey variant like `payApproved` when the demo needs it.
    function swap(address toAsset, uint256 amount) external returns (uint256 amountOut) {
        address owner = registry.ownerOfAgentKey(msg.sender);
        if (owner == address(0)) owner = msg.sender;

        _fold(owner);
        if (_settled[owner] < amount + _unwraps[owner].amount) revert InsufficientSettled();
        IPolicy currentPolicy = policy();
        Decision decision = currentPolicy.spend(
            Action({
                kind: ActionKind.Swap,
                key: msg.sender,
                owner: owner,
                recipient: address(0),
                asset: asset,
                amount: amount,
                assetOut: toAsset,
                passkeyApproved: false
            })
        );
        if (decision != Decision.Settle) revert Rejected(); // no swap right, pair not approved, or over budget

        _settled[owner] -= amount;
        totalSupply -= amount;
        emit Transfer(owner, address(0), amount);

        IVaultFactory factory = IVaultFactory(IVault(vault).factory());
        // ponytail: one swap adapter, the factory's first.
        amountOut = IVault(vault).swapOut(factory.adapters(0), factory.vaultOf(toAsset), owner, amount);
        emit Swapped(owner, toAsset, amount, amountOut);
    }

    /// @inheritdoc IProtectedToken
    /// @dev Called by the vault's `receiveFor`, after the asset arrived. Credited as settled: only settled balances
    /// are swapped.
    function mintForSwap(address owner, uint256 amount) external {
        if (msg.sender != vault) revert IVault.NotVault();
        _mint(owner, amount);
    }

    // ---------------------------------------------------------------- unwrap

    /// @inheritdoc IProtectedToken
    /// @dev The caller unwraps its own settled balance, under its own rules. A registered owner (one with rule keys)
    /// needs its passkey; a plain holder, such as a seller, has no passkey and `passkeySig` is ignored. The policy
    /// rejects an agent key and a registered owner without the passkey (invariant 8). Unwraps are not counted
    /// against any budget, so the policy is only asked, with `check`.
    function requestUnwrap(uint256 amount, uint256 nonce, uint64 deadline, bytes calldata passkeySig) external {
        if (_unwraps[msg.sender].amount != 0) revert UnwrapPending();
        _fold(msg.sender);
        if (_settled[msg.sender] < amount) revert InsufficientSettled();

        bool passkeyApproved = registry.ruleKeysOf(msg.sender).length != 0;
        if (passkeyApproved) {
            // ponytail: external self-call because the shared digest helper takes calldata; make it take memory (or
            // add an internal variant) if the extra call's gas ever matters.
            bytes32 digest =
                this.unwrapApprovalDigest(UnwrapApproval(msg.sender, address(this), amount, nonce, deadline));
            _usePasskey(msg.sender, digest, nonce, deadline, passkeySig);
        }
        IPolicy currentPolicy = policy();
        Decision decision = currentPolicy.check(
            Action({
                kind: ActionKind.Unwrap,
                key: msg.sender,
                owner: msg.sender,
                recipient: address(0),
                asset: asset,
                amount: amount,
                assetOut: address(0),
                passkeyApproved: passkeyApproved
            })
        );
        if (decision != Decision.Settle) revert Rejected();

        uint64 readyAt = uint64(block.timestamp) + currentPolicy.unwrapDelay();
        _unwraps[msg.sender] = PendingUnwrap({amount: amount, readyAt: readyAt});
        emit UnwrapRequested(msg.sender, amount, readyAt);
    }

    /// @inheritdoc IProtectedToken
    function finishUnwrap() external {
        PendingUnwrap memory u = _unwraps[msg.sender];
        if (u.amount == 0) revert NoUnwrapPending();
        if (block.timestamp < u.readyAt) revert UnwrapNotReady();
        delete _unwraps[msg.sender];
        // The set-aside amount never left `_settled`, so it is still there to burn.
        _settled[msg.sender] -= u.amount;
        totalSupply -= u.amount;
        emit Transfer(msg.sender, address(0), u.amount);
        emit UnwrapFinished(msg.sender, u.amount);
        IVault(vault).burn(msg.sender, u.amount);
    }

    /// @inheritdoc IProtectedToken
    function cancelUnwrap(address account) external {
        uint256 amount = _unwraps[account].amount;
        if (amount == 0) revert NoUnwrapPending();
        KeyRole role = registry.roleOf(account, msg.sender);
        if (role != KeyRole.RuleKey && role != KeyRole.Watcher) revert NotRuleKeyOrWatcher();
        delete _unwraps[account];
        emit UnwrapCancelled(account, amount, msg.sender);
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
            if (block.timestamp >= p.endsAt && !_isCancelled(ids[i])) settled += p.amount;
        }
        // Batch-cancelled payments this wallet sent come back at once, before the sweep makes them spendable.
        ids = _outgoing[account];
        for (uint256 i = _outHead[account]; i < ids.length; ++i) {
            HeldPayment storage p = _payments[ids[i]];
            if (!p.cancelled && _isCancelled(ids[i])) settled += p.amount;
        }
        // An amount set aside for a pending unwrap cannot move, so a wallet must not show it as spendable.
        settled -= _unwraps[account].amount;
    }

    /// @inheritdoc IProtectedToken
    function heldBalanceOf(address account) external view returns (uint256 held) {
        uint256[] storage ids = _incoming[account];
        for (uint256 i; i < ids.length; ++i) {
            HeldPayment storage p = _payments[ids[i]];
            if (block.timestamp < p.endsAt && !_isCancelled(ids[i])) held += p.amount;
        }
    }

    /// @inheritdoc IProtectedToken
    function paymentOf(uint256 id) external view returns (HeldPayment memory p) {
        p = _payments[id];
        p.cancelled = _isCancelled(id);
    }

    /// @inheritdoc IProtectedToken
    function statusOf(uint256 id) external view returns (PaymentStatus) {
        HeldPayment storage p = _payments[id];
        if (p.sender == address(0)) return PaymentStatus.None;
        if (_isCancelled(id)) return PaymentStatus.Cancelled;
        return block.timestamp < p.endsAt ? PaymentStatus.Held : PaymentStatus.Settled;
    }

    /// @inheritdoc IProtectedToken
    function pendingUnwrapOf(address account) external view returns (PendingUnwrap memory) {
        return _unwraps[account];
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
        // A pending unwrap's amount is set aside and cannot be spent (#7).
        if (_settled[owner] < amount + _unwraps[owner].amount) revert InsufficientSettled();

        IPolicy currentPolicy = policy();
        Decision decision = currentPolicy.spend(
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
        uint64 holdLength = decision == Decision.Hold ? currentPolicy.holdLengthOf(owner) : 0;
        uint64 endsAt = uint64(block.timestamp) + holdLength;
        _payments[id] = HeldPayment({
            sender: owner,
            receiver: to,
            amount: amount,
            sentAt: uint64(block.timestamp),
            endsAt: endsAt,
            terms: PaymentTerms({holdLength: holdLength, policy: address(currentPolicy)}),
            swappedOnce: false,
            cancelled: false
        });

        if (decision == Decision.Settle) {
            _settled[to] += amount;
            emit Transfer(owner, to, amount);
            emit PaymentSettled(id, owner, to, amount);
        } else {
            _incoming[to].push(id);
            _outgoing[owner].push(id);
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
            bool cancelled = _isCancelled(ids[i]);
            if (cancelled || block.timestamp >= p.endsAt) {
                if (!cancelled) _settled[account] += p.amount;
                ids[i] = ids[ids.length - 1];
                ids.pop();
            } else {
                ++i;
            }
        }

        _sweep(account, AUTO_SWEEP);
    }

    /// @dev The sender's side of batch cancel. Two jobs:
    /// 1. Drop resolved payments from the front of the queue. Payments are queued in the order sent, so this stops
    ///    at the first one still in hold: about one step per spend, whatever the number in hold.
    /// 2. After a new marker, scan the payments still in hold and refund the ones it covers, `maxSteps` at a time,
    ///    resuming where the last scan stopped. Only this grows with the number of payments, and it runs only after
    ///    a batch cancel.
    /// `p.cancelled` is only ever set once the money is back with the sender, by `cancel` or here.
    function _sweep(address sender, uint256 maxSteps) internal {
        uint256[] storage ids = _outgoing[sender];
        uint256 n = ids.length;
        uint256 head = _outHead[sender];
        bool scanning = _markers[sender].length > _markersApplied[sender];
        uint256 i = head;
        if (scanning) {
            if (_scanFrom[sender] > head) {
                i = _scanFrom[sender]; // resume the running pass
            } else {
                _passMarkers[sender] = _markers[sender].length; // start a pass over every marker made so far
            }
        }
        for (uint256 steps; i < n && steps < maxSteps; ++steps) {
            uint256 id = ids[i];
            HeldPayment storage p = _payments[id];
            if (!p.cancelled && _isCancelled(id)) {
                p.cancelled = true;
                _settled[sender] += p.amount;
                emit PaymentCancelled(id, sender, p.receiver, p.amount, address(this));
            }
            bool resolved = p.cancelled || block.timestamp >= p.endsAt;
            if (resolved && i == head) {
                ++head;
            } else if (!scanning) {
                break; // nothing to refund: the front is still in hold
            }
            ++i;
        }
        _outHead[sender] = head;
        if (scanning) {
            if (i < n) {
                _scanFrom[sender] = i;
            } else {
                // Done. Every payment was checked against the markers counted when this pass began. A marker made
                // since then starts a new pass on the next sweep.
                _markersApplied[sender] = _passMarkers[sender];
                _scanFrom[sender] = 0;
            }
        }
    }

    /// @dev Records a batch-cancel marker for `sender`. Only the sender itself or one of its watchers may.
    function _mark(address sender, uint64 since, address receiver) internal {
        bool byWatcher = msg.sender != sender;
        if (byWatcher && !registry.isWatcher(sender, msg.sender)) revert NotOwnerOrWatcher();
        _markers[sender].push(
            Marker({
                since: since, at: uint64(block.timestamp), lastId: _lastId, receiver: receiver, byWatcher: byWatcher
            })
        );
    }

    /// @dev True if the payment was cancelled on its own, or a batch-cancel marker covers it.
    function _isCancelled(uint256 id) internal view returns (bool) {
        HeldPayment storage p = _payments[id];
        if (p.cancelled) return true;
        Marker[] storage ms = _markers[p.sender];
        for (uint256 i; i < ms.length; ++i) {
            Marker storage m = ms[i];
            if (
                id <= m.lastId && p.sentAt >= m.since && p.endsAt > m.at
                    && (m.receiver == address(0) || m.receiver == p.receiver) && !(m.byWatcher && _passkeyApproved[id])
            ) return true;
        }
        return false;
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
