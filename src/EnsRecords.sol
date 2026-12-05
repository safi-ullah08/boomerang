// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {EnsLib} from "./libraries/EnsLib.sol";
import {IKeyRegistry} from "./interfaces/IKeyRegistry.sol";

interface IERC1271 {
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
}

/// @title EnsRecords
/// @notice Reads two draft ENS records on-chain and checks them against the key registry, so anyone can verify who an
/// agent answers to and whether a seller takes protected tokens.
/// - ENSIP-28, owned accounts: a name lists accounts in `accounts[<chainId>]`, each with an EIP-712 consent signed by
///   the account itself in `accounts[<chainId>][<account>]`. Only accounts with a valid, unexpired consent count.
/// - ENSIP-31, payment preferences: a name lists the assets it accepts in `payment-preference`, as ERC-7930
///   addresses, most preferred first.
/// Holds no state and no funds: every answer is read live.
contract EnsRecords {
    bytes32 internal constant DOMAIN_TYPEHASH = keccak256("EIP712Domain(string name,string version,uint256 chainId)");
    bytes32 public constant CONSENT_TYPEHASH =
        keccak256("Consent(bytes32 node,uint256 accountChainId,address account,uint256 expiresAt)");
    /// @notice ENSIP-28: a consent can be valid for at most two years.
    uint256 public constant MAX_CONSENT = 730 days;
    /// @notice A listing longer than this is cut off: each account costs a record read and a signature check.
    uint256 public constant MAX_ACCOUNTS = 16;

    IKeyRegistry public immutable registry;

    constructor(address registry_) {
        registry = IKeyRegistry(registry_);
    }

    // ---------------------------------------------------------------- ENSIP-28

    /// @notice The accounts `name` lists on `chainId`, and which of them consented. A consent can only be checked
    /// for an account on this chain: elsewhere it reads as unverified.
    function ownedAccounts(string calldata name, uint256 chainId)
        public
        view
        returns (address[] memory accounts, bool[] memory verified)
    {
        bytes memory dns = EnsLib.dnsEncode(name);
        bytes32 node = EnsLib.namehash(name);
        bytes memory list = EnsLib.data(dns, node, string.concat("accounts[", _dec(chainId), "]"));
        uint256 n = list.length / 32;
        if (n > MAX_ACCOUNTS) n = MAX_ACCOUNTS;
        accounts = new address[](n);
        verified = new bool[](n);
        for (uint256 i; i < n; ++i) {
            uint256 word;
            assembly ("memory-safe") {
                word := mload(add(add(list, 32), mul(i, 32)))
            }
            if (word >> 160 != 0) continue; // not an address: leave it zero and unverified
            accounts[i] = address(uint160(word));
            verified[i] = _consented(dns, node, chainId, accounts[i]);
        }
    }

    /// @notice Whether `name` lists `account` on `chainId` with a valid consent.
    function isOwnedAccount(string calldata name, uint256 chainId, address account) public view returns (bool) {
        (address[] memory accounts, bool[] memory verified) = ownedAccounts(name, chainId);
        for (uint256 i; i < accounts.length; ++i) {
            if (verified[i] && accounts[i] == account) return true;
        }
        return false;
    }

    /// @notice Who an agent answers to, checked both ways: the registry says `agentKey` is the agent key of the
    /// address `ownerName` resolves to, and the name lists the key with the key's own consent.
    function answersTo(string calldata ownerName, address agentKey) external view returns (bool) {
        address owner = EnsLib.addr(EnsLib.dnsEncode(ownerName), EnsLib.namehash(ownerName));
        return owner != address(0) && registry.ownerOfAgentKey(agentKey) == owner
            && isOwnedAccount(ownerName, block.chainid, agentKey);
    }

    /// @notice The same check for a watcher: appointed in the registry, and listed with its consent.
    function watchesFor(string calldata ownerName, address watcher) external view returns (bool) {
        address owner = EnsLib.addr(EnsLib.dnsEncode(ownerName), EnsLib.namehash(ownerName));
        return
            owner != address(0) && registry.isWatcher(owner, watcher)
                && isOwnedAccount(ownerName, block.chainid, watcher);
    }

    /// @notice The EIP-712 digest an account signs to consent to being listed by `node`.
    function consentDigest(bytes32 node, uint256 accountChainId, address account, uint256 expiresAt)
        public
        view
        returns (bytes32)
    {
        bytes32 domain = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256("ENS Name Owned Accounts"), keccak256("1"), block.chainid)
        );
        return keccak256(
            abi.encodePacked(
                "\x19\x01", domain, keccak256(abi.encode(CONSENT_TYPEHASH, node, accountChainId, account, expiresAt))
            )
        );
    }

    function _consented(bytes memory dns, bytes32 node, uint256 chainId, address account) internal view returns (bool) {
        if (chainId != block.chainid) return false;
        bytes memory proof =
            EnsLib.data(dns, node, string.concat("accounts[", _dec(chainId), "][", _hexAddress(account), "]"));
        if (proof.length < 96) return false;
        (uint256 expiresAt, bytes memory sig) = _decodeProof(proof);
        if (expiresAt == 0 || sig.length == 0) return false;
        if (block.timestamp >= expiresAt || expiresAt > block.timestamp + MAX_CONSENT) return false;
        bytes32 digest = consentDigest(node, chainId, account, expiresAt);
        if (account.code.length != 0) {
            try IERC1271(account).isValidSignature(digest, sig) returns (bytes4 magic) {
                return magic == IERC1271.isValidSignature.selector;
            } catch {
                return false;
            }
        }
        if (sig.length != 65) return false;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := mload(add(sig, 32))
            s := mload(add(sig, 64))
            v := byte(0, mload(add(sig, 96)))
        }
        address signer = ecrecover(digest, v, r, s);
        return signer != address(0) && signer == account;
    }

    /// @dev `abi.encode(uint256 expiresAt, bytes signature)`. A malformed record reads as no consent, not a revert.
    function _decodeProof(bytes memory proof) internal pure returns (uint256 expiresAt, bytes memory sig) {
        assembly ("memory-safe") {
            expiresAt := mload(add(proof, 32))
        }
        sig = EnsLib.bytesAt(proof, 32);
    }

    // ---------------------------------------------------------------- ENSIP-31

    /// @notice The assets `name` prefers to be paid in, most preferred first: each a chain id and a token, where a
    /// zero token is the chain's native asset. A malformed record reads as no preference, as ENSIP-31 says.
    function paymentPreference(string calldata name)
        public
        view
        returns (uint256[] memory chainIds, address[] memory assets)
    {
        bytes memory r = EnsLib.data(EnsLib.dnsEncode(name), EnsLib.namehash(name), "payment-preference");
        // Two passes: count the entries, then fill them. Any malformed entry empties the whole answer.
        (bool ok, uint256 n) = _walk(r, new uint256[](0), new address[](0));
        if (!ok) return (new uint256[](0), new address[](0));
        chainIds = new uint256[](n);
        assets = new address[](n);
        _walk(r, chainIds, assets);
    }

    /// @notice Whether `name` lists `token` on this chain. Absent means no preference, not a refusal: check the
    /// whole list with `paymentPreference` before treating a name as not taking a token.
    function accepts(string calldata name, address token) external view returns (bool) {
        (uint256[] memory chainIds, address[] memory assets) = paymentPreference(name);
        for (uint256 i; i < assets.length; ++i) {
            if (chainIds[i] == block.chainid && assets[i] == token) return true;
        }
        return false;
    }

    /// @dev ERC-7930 v1, EVM chains only: version 0x0001, chain type 0x0000, chain reference length and big-endian
    /// chain id, address length (20, or 0 for the native asset) and address. Fills the arrays when they are long
    /// enough to hold every entry.
    function _walk(bytes memory r, uint256[] memory chainIds, address[] memory assets)
        internal
        pure
        returns (bool ok, uint256 n)
    {
        uint256 p;
        bool fill = chainIds.length != 0;
        while (p < r.length) {
            if (p + 5 > r.length || r[p] != 0x00 || r[p + 1] != 0x01 || r[p + 2] != 0x00 || r[p + 3] != 0x00) {
                return (false, 0);
            }
            uint256 refLen = uint8(r[p + 4]);
            if (refLen == 0 || refLen > 32 || p + 5 + refLen + 1 > r.length) return (false, 0);
            uint256 chainId;
            for (uint256 k; k < refLen; ++k) {
                chainId = (chainId << 8) | uint8(r[p + 5 + k]);
            }
            p += 5 + refLen;
            uint256 addrLen = uint8(r[p]);
            if ((addrLen != 0 && addrLen != 20) || p + 1 + addrLen > r.length) return (false, 0);
            address asset;
            for (uint256 k; k < addrLen; ++k) {
                asset = address(uint160((uint160(asset) << 8) | uint8(r[p + 1 + k])));
            }
            p += 1 + addrLen;
            if (fill) (chainIds[n], assets[n]) = (chainId, asset);
            ++n;
        }
        return (true, n);
    }

    // ---------------------------------------------------------------- helpers

    function _dec(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        bytes memory b;
        while (v != 0) {
            b = abi.encodePacked(bytes1(uint8(48 + v % 10)), b);
            v /= 10;
        }
        return string(b);
    }

    function _hexAddress(address a) internal pure returns (string memory) {
        bytes memory out = new bytes(42);
        (out[0], out[1]) = ("0", "x");
        for (uint256 i; i < 20; ++i) {
            uint8 x = uint8(uint160(a) >> (8 * (19 - i)));
            out[2 + 2 * i] = _nibble(x >> 4);
            out[3 + 2 * i] = _nibble(x & 15);
        }
        return string(out);
    }

    function _nibble(uint8 x) private pure returns (bytes1) {
        return bytes1(x < 10 ? 48 + x : 87 + x);
    }
}
