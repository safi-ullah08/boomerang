// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @notice ENS's UniversalResolver: one entry point for ENSv2 names and the v1 names it still resolves.
interface IUniversalResolver {
    function resolve(bytes calldata name, bytes calldata data) external view returns (bytes memory, address);
}

/// @notice The resolver profiles read here: an address (ENSIP-1) and a data record (ENSIP-24).
interface IEnsProfiles {
    function addr(bytes32 node) external view returns (address payable);
    function data(bytes32 node, string calldata key) external view returns (bytes memory);
}

/// @title EnsLib
/// @notice Reads ENS records on-chain through the UniversalResolver. A name that does not resolve on-chain (no
/// resolver, a resolver that reverts, or one that needs an off-chain lookup) reads as empty, never as a revert.
library EnsLib {
    /// @notice The UniversalResolver, at the same address on mainnet and Sepolia.
    address internal constant UNIVERSAL_RESOLVER = 0xeEeEEEeE14D718C2B47D9923Deab1335E144EeEe;

    /// @notice An empty label, or one longer than 255 bytes.
    error InvalidName();

    /// @notice The address `name` resolves to now, or zero.
    function addr(bytes memory dnsName, bytes32 node) internal view returns (address) {
        bytes memory result = _resolve(dnsName, abi.encodeCall(IEnsProfiles.addr, (node)));
        return result.length == 32 ? abi.decode(result, (address)) : address(0);
    }

    /// @notice The data record `key` on `name` now, or empty.
    function data(bytes memory dnsName, bytes32 node, string memory key) internal view returns (bytes memory) {
        bytes memory result = _resolve(dnsName, abi.encodeCall(IEnsProfiles.data, (node, key)));
        return bytesAt(result, 0);
    }

    /// @notice The `bytes` value whose ABI head is at `head` in `encoded`, or empty if the encoding is malformed.
    /// Copied by hand, so a malformed record reads as empty instead of reverting.
    function bytesAt(bytes memory encoded, uint256 head) internal pure returns (bytes memory out) {
        if (encoded.length < head + 32) return "";
        uint256 offset;
        assembly ("memory-safe") {
            offset := mload(add(add(encoded, 32), head))
        }
        if (offset > encoded.length || offset + 32 > encoded.length) return "";
        uint256 length;
        assembly ("memory-safe") {
            length := mload(add(add(encoded, 32), offset))
        }
        if (length > encoded.length - offset - 32) return "";
        out = new bytes(length);
        for (uint256 i; i < length; ++i) {
            out[i] = encoded[offset + 32 + i];
        }
    }

    function _resolve(bytes memory dnsName, bytes memory call) private view returns (bytes memory) {
        if (UNIVERSAL_RESOLVER.code.length == 0) return "";
        try IUniversalResolver(UNIVERSAL_RESOLVER).resolve(dnsName, call) returns (bytes memory result, address) {
            return result;
        } catch {
            return "";
        }
    }

    /// @notice The DNS wire encoding the UniversalResolver takes: each label prefixed with its length, then a zero.
    function dnsEncode(string memory name) internal pure returns (bytes memory out) {
        bytes memory b = bytes(name);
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
    function namehash(string memory name) internal pure returns (bytes32 node) {
        bytes memory b = bytes(name);
        uint256 end = b.length;
        for (uint256 i = b.length; i > 0; --i) {
            if (b[i - 1] == ".") {
                node = keccak256(abi.encodePacked(node, _hashSlice(b, i, end)));
                end = i - 1;
            }
        }
        if (end > 0) node = keccak256(abi.encodePacked(node, _hashSlice(b, 0, end)));
    }

    function _hashSlice(bytes memory b, uint256 from, uint256 to) private pure returns (bytes32 h) {
        assembly ("memory-safe") {
            h := keccak256(add(add(b, 32), from), sub(to, from))
        }
    }
}
