// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @notice ENS's UniversalResolver `resolve`, for `addr(bytes32)` and `data(bytes32,string)`: settable per node, able
/// to break, and reverting for a name with no address, as the real one does when it finds no resolver.
contract MockUniversalResolver {
    mapping(bytes32 node => address) public addrOf;
    mapping(bytes32 node => mapping(string key => bytes)) internal _data;
    bool public broken;

    function setAddr(bytes32 node, address a) external {
        addrOf[node] = a;
    }

    function setData(bytes32 node, string calldata key, bytes calldata value) external {
        _data[node][key] = value;
    }

    function breakIt() external {
        broken = true;
    }

    function resolve(bytes calldata, bytes calldata call) external view returns (bytes memory, address) {
        require(!broken, "broken");
        bytes32 node = bytes32(call[4:36]);
        if (bytes4(call[:4]) == bytes4(keccak256("data(bytes32,string)"))) {
            (, string memory key) = abi.decode(call[4:], (bytes32, string));
            return (abi.encode(_data[node][key]), address(this));
        }
        require(addrOf[node] != address(0), "ResolverNotFound");
        return (abi.encode(addrOf[node]), address(this));
    }
}
