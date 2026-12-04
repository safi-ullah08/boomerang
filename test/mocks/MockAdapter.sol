// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IVault} from "../../src/interfaces/IVault.sol";
import {MockERC20} from "./MockERC20.sol";

/// @dev Out units per in unit. Both mock assets use 18 decimals.
uint256 constant PRICE = 2000;

/// @dev A stand-in adapter, honest or hostile in one of several ways. The vault must hold its round trip whatever
/// this does (invariant 15).
contract MockAdapter {
    enum Mode {
        Honest,
        Short,
        Keep,
        CreditOther,
        Reenter
    }

    address public constant POOL = address(0xB001);
    Mode public mode;

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function execute(address assetIn, uint256 amountIn, address assetOut, address to)
        external
        payable
        returns (uint256)
    {
        if (mode == Mode.Reenter) IVault(msg.sender).burn(to, amountIn);
        if (mode == Mode.Keep) return type(uint256).max;
        if (assetIn == address(0)) {
            (bool sent,) = POOL.call{value: amountIn}("");
            require(sent);
        } else {
            require(MockERC20(assetIn).transfer(POOL, amountIn));
        }
        uint256 out = amountIn * PRICE;
        if (mode == Mode.Short) out = out * 98 / 100;
        if (assetOut == address(0)) {
            (bool paid,) = to.call{value: out}(""); // the test funds the adapter with ETH first
            require(paid);
        } else {
            MockERC20(assetOut).mint(to, out);
        }
        if (mode == Mode.CreditOther) IVault(to).receiveFor(address(0xBAD));
        return type(uint256).max; // lies; the vault ignores it
    }

    receive() external payable {}
}
