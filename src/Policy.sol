// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IPolicy} from "./interfaces/IPolicy.sol";
import {IKeyRegistry} from "./interfaces/IKeyRegistry.sol";
import {IPriceReference} from "./interfaces/IPriceReference.sol";
import {IVaultFactory} from "./interfaces/IVaultFactory.sol";
import {IVault} from "./interfaces/IVault.sol";
import {IProtectedToken} from "./interfaces/IProtectedToken.sol";
import {Action, ActionKind, Budget, BudgetUsage, Decision} from "./interfaces/Types.sol";

/// @notice ENS's UniversalResolver: one entry point for ENSv2 names and the v1 names it still resolves.
interface IUniversalResolver {
    function resolve(bytes calldata name, bytes calldata data) external view returns (bytes memory, address);
}

interface IAddrResolver {
    function addr(bytes32 node) external view returns (address payable);
}

/// @title Policy
/// @notice Decides each action: reject, settle at once, or hold. Keeps each owner's budgets, trusted list, hold
/// length and swap pairs, and the spent counter it is told to record. Holds no funds, cannot mint, and its only call
/// to a vault is the read-only `token()` that proves a caller of `spend` is a real protected token (invariant 9).
/// @dev Rule changes are signed by the owner's rule keys as an EIP-712 `PolicyChange(owner, nonce, keccak256(change))`
/// where `change` is the setter call without its signature array:
/// `abi.encodeWithSelector(selector, owner, ...args)`. The policy's own per-owner nonce is used up on each one, so a
/// signature works once. Signed directly, only tightenings apply; a loosening goes through the key registry's
/// `proposeLoosening`, which calls the setter itself after the delay with no signatures.
// ponytail: #21 puts this behind the upgrade timelock
contract Policy is IPolicy {
    /// @notice The hold length an owner gets until they set one.
    uint64 public constant DEFAULT_HOLD_LENGTH = 12 hours;
    /// @notice The fixed unwrap delay.
    // ponytail: one delay for everyone, the spec's suggested twelve hours (#7, #22). Per-owner later.
    uint64 public constant UNWRAP_DELAY = 12 hours;
    /// @notice ENS's UniversalResolver, at the same address on mainnet and Sepolia. It resolves ENSv2 names and the
    /// v1 names still in use. On a chain without it, names trust nobody.
    address public constant UNIVERSAL_RESOLVER = 0xeEeEEEeE14D718C2B47D9923Deab1335E144EeEe;
    /// @notice Each trusted name is resolved on every payment decision, so the list is short.
    uint256 public constant MAX_TRUSTED_NAMES = 8;

    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant CHANGE_TYPEHASH = keccak256("PolicyChange(address owner,uint256 nonce,bytes32 change)");

    /// @notice A discretionary payment settled at once. It is the review queue entry for the owner.
    /// @notice An ENS name was trusted or stopped being trusted.
    event TrustedNameSet(address indexed owner, bytes32 indexed node, string name, bool trusted);
    /// @notice The owner already trusts `MAX_TRUSTED_NAMES` names.
    error TooManyNames();
    /// @notice An empty label, or one longer than 255 bytes.
    error InvalidName();
    event DiscretionarySpent(address indexed owner, address indexed key, address indexed recipient, uint256 value);

    /// @notice Who is who for each owner.
    IKeyRegistry public immutable registry;
    /// @notice Values every asset in USDC for the budget.
    IPriceReference public immutable priceReference;
    /// @notice Tells real protected tokens apart from anything else.
    IVaultFactory public immutable factory;

    /// @notice The owner's next rule change nonce. Each signed change uses one.
    mapping(address owner => uint256) public nonceOf;
    /// @dev Trusted by address.
    mapping(address owner => mapping(address account => bool)) internal _trusted;
    /// @dev Trusted ENS names, as namehashes. Each is resolved when a payment is decided, so the entry follows the
    /// name: if it points somewhere new, the new address is trusted and the old one is not.
    mapping(address owner => TrustedName[]) internal _trustedNames;

    /// @dev A trusted name: its namehash, and its DNS encoding, which the UniversalResolver takes.
    struct TrustedName {
        bytes32 node;
        bytes dnsName;
    }
    /// @inheritdoc IPolicy
    mapping(address owner => mapping(address assetIn => mapping(address assetOut => bool))) public isPairApproved;

    mapping(address owner => mapping(address key => Budget)) internal _budgets;
    mapping(address owner => mapping(address key => BudgetUsage)) internal _usage;
    /// @dev Zero means the default.
    mapping(address owner => uint64) internal _holdLengths;

    constructor(address registry_, address priceReference_, address factory_) {
        registry = IKeyRegistry(registry_);
        priceReference = IPriceReference(priceReference_);
        factory = IVaultFactory(factory_);
    }

    /// @notice A token pointed straight at this policy, with no UpgradeTimelock, finds it here.
    function policy() external view returns (address) {
        return address(this);
    }

    // ---------------------------------------------------------------- the decision

    /// @inheritdoc IPolicy
    function check(Action calldata action) external view returns (Decision decision) {
        (decision,,) = _decide(action);
    }

    /// @inheritdoc IPolicy
    /// @dev A cancel never gives the allowance back: the token does not call here on a cancel.
    function spend(Action calldata action) external returns (Decision decision) {
        address asset = IProtectedToken(msg.sender).asset();
        address vault = factory.vaultOf(asset);
        if (vault == address(0) || IVault(vault).token() != msg.sender || action.asset != asset) {
            revert NotAuthorised();
        }

        uint256 value;
        bool discretionary;
        (decision, value, discretionary) = _decide(action);
        if (decision == Decision.Reject || value == 0) return decision;

        BudgetUsage storage u = _usage[action.owner][action.key];
        if (_windowOver(_budgets[action.owner][action.key].window, u.windowStart)) {
            u.windowStart = uint64(block.timestamp);
            u.spent = value;
        } else {
            u.spent += value;
        }
        if (discretionary) {
            u.discretionarySpent += value;
            emit DiscretionarySpent(action.owner, action.key, action.recipient, value);
        }
    }

    /// @dev The flowchart: capability, main budget, passkey if over it, trusted list, discretionary, hold.
    /// @return decision The answer.
    /// @return value What to count against the key's budget, in USDC. Zero when nothing is counted.
    /// @return discretionary True if it settles from the discretionary amount.
    function _decide(Action calldata a) internal view returns (Decision decision, uint256 value, bool discretionary) {
        // An unwrap is the account's own exit, under its own rules: never by an agent key, a plain holder (no rule
        // keys) with its own transaction, a registered owner only with the passkey (invariant 8).
        if (a.kind == ActionKind.Unwrap) {
            if (a.key != a.owner || registry.ownerOfAgentKey(a.key) != address(0)) return (Decision.Reject, 0, false);
            if (registry.ruleKeysOf(a.owner).length == 0) return (Decision.Settle, 0, false);
            return (a.passkeyApproved ? Decision.Settle : Decision.Reject, 0, false);
        }

        if (a.key == a.owner) {
            // Not an agent key. A plain holder, such as a seller, has no rules here.
            if (registry.ruleKeysOf(a.owner).length == 0) return (Decision.Settle, 0, false);
            // A registered owner paying from its own account needs the passkey every time.
            if (!a.passkeyApproved) return (Decision.Reject, 0, false);
            return (_toRecipient(a), 0, false);
        }

        // An agent key spends only from its own owner's balance.
        if (registry.ownerOfAgentKey(a.key) != a.owner) return (Decision.Reject, 0, false);

        Budget storage b = _budgets[a.owner][a.key];
        // 0. An expired budget lets the key do nothing at all, not even with the passkey.
        if (block.timestamp > b.expiry) return (Decision.Reject, 0, false);
        // 1. Capability.
        if (a.kind == ActionKind.Pay ? !b.canPay : (!b.canSwap || !isPairApproved[a.owner][a.asset][a.assetOut])) {
            return (Decision.Reject, 0, false);
        }

        // 2. Main budget, counted in USDC. An asset with no USDC pool cannot be counted, so it cannot be spent.
        try priceReference.valueInUsdc(a.asset, a.amount) returns (uint256 v) {
            // Dust worth less than one USDC unit counts as one, so it can never slip past the budget or the hold
            // by rounding to nothing.
            value = v == 0 ? 1 : v;
        } catch {
            return (Decision.Reject, 0, false);
        }
        BudgetUsage storage u = _usage[a.owner][a.key];
        bool within = (b.perPaymentCap == 0 || value <= b.perPaymentCap) && _spentInWindow(b, u) + value <= b.perWindow;

        // 3. Over the budget: only with the passkey, and then straight to the trusted list or a hold.
        if (!within) {
            if (!a.passkeyApproved) return (Decision.Reject, 0, false);
            return (a.kind == ActionKind.Swap ? Decision.Settle : _toRecipient(a), value, false);
        }
        // A swap pays no one: the output goes back to the same owner.
        if (a.kind == ActionKind.Swap) return (Decision.Settle, value, false);

        // 4. Trusted list.
        if (isTrusted(a.owner, a.recipient)) return (Decision.Settle, value, false);

        // 5. Discretionary amount. It never refills by the clock, only on `clearReview` (invariant 18).
        if (u.discretionarySpent + value <= b.discretionary) return (Decision.Settle, value, true);

        // 6. Hold.
        return (Decision.Hold, value, false);
    }

    function _toRecipient(Action calldata a) internal view returns (Decision) {
        return isTrusted(a.owner, a.recipient) ? Decision.Settle : Decision.Hold;
    }

    function _spentInWindow(Budget storage b, BudgetUsage storage u) internal view returns (uint256) {
        return _windowOver(b.window, u.windowStart) ? 0 : u.spent;
    }

    /// @dev A window of zero never resets: the amount is a total for the life of the budget.
    function _windowOver(uint64 window, uint64 windowStart) internal view returns (bool) {
        return window != 0 && block.timestamp >= uint256(windowStart) + window;
    }

    // ---------------------------------------------------------------- rule changes

    /// @inheritdoc IPolicy
    /// @dev Loosening if it allows more in any way: a bigger amount, cap or discretionary amount, a shorter window,
    /// a later expiry or a new capability. A cap or window of zero means none, the loosest and tightest respectively.
    function setBudget(address owner, address key, Budget calldata budget, bytes[] calldata ruleSignatures) external {
        Budget storage old = _budgets[owner][key];
        bool loosening = budget.perWindow > old.perWindow || _orMax(budget.window) < _orMax(old.window)
            || _orMax(budget.perPaymentCap) > _orMax(old.perPaymentCap) || budget.expiry > old.expiry
            || (budget.canPay && !old.canPay) || (budget.canSwap && !old.canSwap)
            || budget.discretionary > old.discretionary;
        _authorise(
            owner, abi.encodeWithSelector(this.setBudget.selector, owner, key, budget), ruleSignatures, loosening
        );
        _budgets[owner][key] = budget;
        emit BudgetSet(owner, key, budget);
    }

    /// @inheritdoc IPolicy
    /// @dev Adding is a loosening, removing a tightening.
    function setTrusted(address owner, address account, bool trusted, bytes[] calldata ruleSignatures) external {
        _authorise(
            owner,
            abi.encodeWithSelector(this.setTrusted.selector, owner, account, trusted),
            ruleSignatures,
            trusted && !_trusted[owner][account]
        );
        _trusted[owner][account] = trusted;
        emit TrustedSet(owner, account, trusted);
    }

    /// @notice Trust or stop trusting an ENS name, such as "shop.eth". Payments to whatever address it resolves to,
    /// at the moment of each payment, are treated as trusted. Adding a name is a loosening.
    /// @dev A name that stops resolving, or whose resolver reverts, trusts nobody: payments to it are held.
    function setTrustedName(address owner, string calldata name, bool trusted, bytes[] calldata ruleSignatures)
        external
    {
        bytes32 node = namehash(name);
        TrustedName[] storage names = _trustedNames[owner];
        uint256 i;
        while (i < names.length && names[i].node != node) ++i;
        bool listed = i < names.length;
        _authorise(
            owner,
            abi.encodeWithSelector(this.setTrustedName.selector, owner, name, trusted),
            ruleSignatures,
            trusted && !listed
        );
        if (trusted && !listed) {
            if (names.length == MAX_TRUSTED_NAMES) revert TooManyNames();
            names.push(TrustedName(node, dnsEncode(name)));
        } else if (!trusted && listed) {
            names[i] = names[names.length - 1];
            names.pop();
        }
        emit TrustedNameSet(owner, node, name, trusted);
    }

    /// @inheritdoc IPolicy
    /// @dev A shorter hold is a loosening. Zero sets it back to the default.
    function setHoldLength(address owner, uint64 holdLength, bytes[] calldata ruleSignatures) external {
        _authorise(
            owner,
            abi.encodeWithSelector(this.setHoldLength.selector, owner, holdLength),
            ruleSignatures,
            _orDefault(holdLength) < holdLengthOf(owner)
        );
        _holdLengths[owner] = holdLength;
        emit HoldLengthSet(owner, _orDefault(holdLength));
    }

    /// @inheritdoc IPolicy
    /// @dev Approving is a loosening, removing a tightening.
    function setPair(address owner, address assetIn, address assetOut, bool approved, bytes[] calldata ruleSignatures)
        external
    {
        _authorise(
            owner,
            abi.encodeWithSelector(this.setPair.selector, owner, assetIn, assetOut, approved),
            ruleSignatures,
            approved && !isPairApproved[owner][assetIn][assetOut]
        );
        isPairApproved[owner][assetIn][assetOut] = approved;
        emit PairSet(owner, assetIn, assetOut, approved);
    }

    /// @inheritdoc IPolicy
    /// @dev The passkey signs the same digest as a rule change, with
    /// `change = abi.encodeWithSelector(clearReview.selector, owner, key)`, and uses up the same nonce.
    function clearReview(address owner, address key, bytes calldata passkeySignature) external {
        bytes32 digest = _digest(owner, abi.encodeWithSelector(this.clearReview.selector, owner, key));
        if (!registry.verifyPasskey(owner, digest, passkeySignature)) revert NotAuthorised();
        ++nonceOf[owner];
        _usage[owner][key].discretionarySpent = 0;
        emit ReviewCleared(owner, key);
    }

    /// @dev The key registry applies anything, after its delay. Anyone else needs a rule key quorum and may only
    /// tighten.
    function _authorise(address owner, bytes memory change, bytes[] calldata signatures, bool loosening) internal {
        if (msg.sender == address(registry)) return;
        if (!registry.isRuleQuorum(owner, _digest(owner, change), signatures)) revert NotAuthorised();
        if (loosening) revert MustWaitOutDelay();
        ++nonceOf[owner];
    }

    // ---------------------------------------------------------------- reads

    /// @notice The digest the rule keys (or, for `clearReview`, the passkey) sign for a change at the owner's
    /// current nonce.
    /// @param change The setter call without its signature array: `abi.encodeWithSelector(selector, owner, ...)`.
    function changeDigest(address owner, bytes calldata change) external view returns (bytes32) {
        return _digest(owner, change);
    }

    /// @inheritdoc IPolicy
    /// @dev Trusted by address, or by an ENS name that resolves to `account` right now.
    function isTrusted(address owner, address account) public view returns (bool) {
        if (_trusted[owner][account]) return true;
        if (account == address(0)) return false;
        TrustedName[] storage names = _trustedNames[owner];
        for (uint256 i; i < names.length; ++i) {
            if (_resolve(names[i].dnsName, names[i].node) == account) return true;
        }
        return false;
    }

    /// @notice The owner's trusted ENS names, as namehashes. `TrustedNameSet` carries each one's text.
    function trustedNamesOf(address owner) external view returns (bytes32[] memory nodes) {
        TrustedName[] storage names = _trustedNames[owner];
        nodes = new bytes32[](names.length);
        for (uint256 i; i < names.length; ++i) {
            nodes[i] = names[i].node;
        }
    }

    /// @notice The address an ENS name resolves to now, exactly as a payment decision sees it.
    function resolveName(string calldata name) external view returns (address) {
        return _resolve(dnsEncode(name), namehash(name));
    }

    /// @dev Zero when the name does not resolve on-chain: no UniversalResolver here, no resolver, a resolver that
    /// reverts, or a name that needs an off-chain lookup (the UniversalResolver reverts with OffchainLookup).
    function _resolve(bytes memory dnsName, bytes32 node) internal view returns (address) {
        if (UNIVERSAL_RESOLVER.code.length == 0) return address(0);
        try IUniversalResolver(UNIVERSAL_RESOLVER)
            .resolve(dnsName, abi.encodeCall(IAddrResolver.addr, (node))) returns (
            bytes memory result, address
        ) {
            if (result.length != 32) return address(0);
            return abi.decode(result, (address));
        } catch {
            return address(0);
        }
    }

    /// @notice The DNS wire encoding of a name, which the UniversalResolver takes: each label prefixed with its length,
    /// then a zero byte.
    function dnsEncode(string calldata name) public pure returns (bytes memory out) {
        bytes calldata b = bytes(name);
        if (b.length == 0) return hex"00";
        out = new bytes(b.length + 2);
        uint256 start;
        for (uint256 i; i <= b.length; ++i) {
            if (i < b.length && b[i] != ".") continue;
            uint256 len = i - start;
            if (len == 0 || len > 255) revert InvalidName();
            out[start] = bytes1(uint8(len));
            for (uint256 j; j < len; ++j) {
                out[start + 1 + j] = b[start + j];
            }
            start = i + 1;
        }
    }

    /// @notice ENSIP-1 namehash. Labels are hashed as given: pass a normalised name.
    function namehash(string calldata name) public pure returns (bytes32 node) {
        bytes calldata b = bytes(name);
        uint256 end = b.length;
        for (uint256 i = b.length; i > 0; --i) {
            if (b[i - 1] == ".") {
                node = keccak256(abi.encodePacked(node, keccak256(b[i:end])));
                end = i - 1;
            }
        }
        if (end > 0) node = keccak256(abi.encodePacked(node, keccak256(b[0:end])));
    }

    /// @inheritdoc IPolicy
    function budgetOf(address owner, address key) external view returns (Budget memory) {
        return _budgets[owner][key];
    }

    /// @inheritdoc IPolicy
    function usageOf(address owner, address key) external view returns (BudgetUsage memory) {
        return _usage[owner][key];
    }

    /// @inheritdoc IPolicy
    function remaining(address owner, address key) external view returns (uint256) {
        Budget storage b = _budgets[owner][key];
        if (block.timestamp > b.expiry) return 0;
        uint256 spent = _spentInWindow(b, _usage[owner][key]);
        return spent < b.perWindow ? b.perWindow - spent : 0;
    }

    /// @inheritdoc IPolicy
    function holdLengthOf(address owner) public view returns (uint64) {
        return _orDefault(_holdLengths[owner]);
    }

    /// @inheritdoc IPolicy
    function unwrapDelay() external pure returns (uint64) {
        return UNWRAP_DELAY;
    }

    // ---------------------------------------------------------------- internals

    function _digest(address owner, bytes memory change) internal view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256("Boomerang Policy"), keccak256("1"), block.chainid, address(this))
        );
        bytes32 structHash = keccak256(abi.encode(CHANGE_TYPEHASH, owner, nonceOf[owner], keccak256(change)));
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _orDefault(uint64 holdLength) internal pure returns (uint64) {
        return holdLength == 0 ? DEFAULT_HOLD_LENGTH : holdLength;
    }

    /// @dev Zero read as no limit.
    function _orMax(uint256 x) internal pure returns (uint256) {
        return x == 0 ? type(uint256).max : x;
    }
}
