// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

/// @dev Stands in for the key registry (#3): agent keys and watchers set directly, with no rule keys or delays.
contract MockKeyRegistry {
    mapping(address key => address owner) public ownerOfAgentKey;
    mapping(address owner => mapping(address watcher => bool)) public isWatcher;

    function setAgentKey(address owner, address key) external {
        ownerOfAgentKey[key] = owner;
    }

    function setWatcher(address owner, address watcher, bool on) external {
        isWatcher[owner][watcher] = on;
    }
}
