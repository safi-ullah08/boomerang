// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @notice The ENS registry's `resolver` lookup, settable.
contract MockENS {
    mapping(bytes32 => address) public resolver;

    function setResolver(bytes32 node, address r) external {
        resolver[node] = r;
    }
}

/// @notice A public resolver's `addr`, settable, and able to revert.
contract MockResolver {
    mapping(bytes32 => address) internal _addrs;
    bool public broken;

    function setAddr(bytes32 node, address a) external {
        _addrs[node] = a;
    }

    function breakIt() external {
        broken = true;
    }

    function addr(bytes32 node) external view returns (address payable) {
        require(!broken, "broken");
        return payable(_addrs[node]);
    }
}
