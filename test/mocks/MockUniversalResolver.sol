// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @notice ENS's UniversalResolver `resolve`, for `addr(bytes32)` only: settable per node, able to break, and
/// reverting for a name with no record, as the real one does when it finds no resolver.
contract MockUniversalResolver {
    mapping(bytes32 node => address) public addrOf;
    mapping(bytes32 node => bytes) public lastName;
    bool public broken;

    function setAddr(bytes32 node, address a) external {
        addrOf[node] = a;
    }

    function breakIt() external {
        broken = true;
    }

    function resolve(bytes calldata, bytes calldata data) external view returns (bytes memory, address) {
        require(!broken, "broken");
        bytes32 node = abi.decode(data[4:], (bytes32));
        require(addrOf[node] != address(0), "ResolverNotFound");
        return (abi.encode(addrOf[node]), address(this));
    }
}
