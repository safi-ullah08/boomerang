// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IVault} from "../../src/interfaces/IVault.sol";

/// @dev A plain ERC-20 with open minting.
contract MockERC20 {
    mapping(address => uint256) internal _bal;
    mapping(address => mapping(address => uint256)) public allowance;

    function balanceOf(address account) public view virtual returns (uint256) {
        return _bal[account];
    }

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function mint(address to, uint256 amount) external {
        _bal[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external virtual returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external virtual returns (bool) {
        allowance[from][msg.sender] -= amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) internal {
        _bal[from] -= amount;
        _bal[to] += amount;
    }
}

/// @dev A token that attacks the vault holding it: re-enters, lies about balances, takes a fee or returns false.
contract HostileToken is MockERC20 {
    enum Mode {
        None,
        Reenter,
        Lie,
        Fee,
        ReturnFalse
    }

    Mode public mode;
    address public vault;
    mapping(address => uint256) public fake;

    function setMode(Mode mode_, address vault_) external {
        (mode, vault) = (mode_, vault_);
    }

    function balanceOf(address account) public view override returns (uint256) {
        return _bal[account] + fake[account];
    }

    function transfer(address to, uint256 amount) external override returns (bool) {
        if (mode == Mode.ReturnFalse) return false;
        if (mode == Mode.Reenter) IVault(vault).burn(to, amount);
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        if (mode == Mode.ReturnFalse) return false;
        if (mode == Mode.Reenter) IVault(vault).mint(from, amount);
        allowance[from][msg.sender] -= amount;
        if (mode == Mode.Fee) {
            uint256 fee = amount / 100;
            _move(from, address(0xFEE), fee);
            amount -= fee;
        }
        if (mode == Mode.Lie) fake[to] += amount; // reports twice what arrived
        _move(from, to, amount);
        return true;
    }
}
