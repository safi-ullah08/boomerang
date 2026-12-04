// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {IVault} from "./interfaces/IVault.sol";
import {IVaultFactory} from "./interfaces/IVaultFactory.sol";
import {IProtectedToken} from "./interfaces/IProtectedToken.sol";
import {IAdapter} from "./interfaces/IAdapter.sol";
import {IPriceReference} from "./interfaces/IPriceReference.sol";
import {IERC20} from "./interfaces/external/IERC20.sol";

/// @title Vault
/// @notice Holds one asset 1:1 against its protected token: native ETH (asset zero) or any ERC-20. No owner, no
/// admin, no proxy: every setting is fixed at deployment. Only its own protected token can mint and burn through it.
/// @dev Every entry point is locked against re-entry, and the books are updated before any outside call except
/// the one transfer whose arrival is being measured.
contract Vault is IVault {
    /// @notice The slippage the vault allows below the reference price on a swap, in hundredths of a percent.
    // ponytail: one protocol-wide cap. The spec wants the owner's own setting on top; the token or policy can
    // only tighten it, never loosen it, so add that once the policy (#6) exists.
    uint256 public constant SLIPPAGE_BPS = 100;

    /// @notice The factory that created this vault.
    address public immutable factory;
    /// @inheritdoc IVault
    address public immutable asset;
    /// @notice Where the swap minimum comes from. A price that cannot be moved within one block.
    IPriceReference public immutable priceReference;

    /// @inheritdoc IVault
    address public token;
    /// @inheritdoc IVault
    uint256 public reserves;
    /// @inheritdoc IVault
    mapping(address adapter => bool) public isAdapter;

    bool private transient _locked;

    modifier lock() {
        if (_locked) revert Reentered();
        _locked = true;
        _;
        _locked = false;
    }

    modifier onlyToken() {
        if (msg.sender != token) revert NotToken();
        _;
    }

    /// @param asset_ The asset this vault holds: zero for native ETH, otherwise an ERC-20.
    /// @param priceReference_ Where the swap minimum comes from.
    /// @param adapters The approved adapters. Fixed for the life of the vault.
    constructor(address asset_, address priceReference_, address[] memory adapters) {
        factory = msg.sender;
        asset = asset_;
        priceReference = IPriceReference(priceReference_);
        for (uint256 i; i < adapters.length; ++i) {
            isAdapter[adapters[i]] = true;
        }
    }

    /// @notice Bind this vault to its protected token. Called once by the factory, in the transaction that creates
    /// the vault.
    /// @dev The token takes the vault's address in its constructor, so the vault exists first and learns the token
    /// right after. Not an admin function: only the factory can call it, and only while no token is set.
    function setToken(address token_) external {
        if (msg.sender != factory) revert NotFactory();
        if (token != address(0)) revert TokenAlreadySet();
        token = token_;
    }

    /// @notice Accepts ETH sent back by an adapter during a swap. ETH that arrives any other way sits outside the
    /// books until the next `receiveFor` credits it.
    receive() external payable {}

    /// @inheritdoc IVault
    /// @dev Native ETH: `msg.value` must equal `amount`. ERC-20: pulls `amount` from `owner`, who approved this vault,
    /// and credits what arrived, never more than `amount`. A token that takes a fee is credited the smaller amount;
    /// one that over-reports is capped.
    function mint(address owner, uint256 amount) external payable lock onlyToken returns (uint256 minted) {
        if (asset == address(0)) {
            if (msg.value != amount) revert TransferFailed();
            minted = amount;
        } else {
            if (msg.value != 0) revert TransferFailed();
            uint256 before = IERC20(asset).balanceOf(address(this));
            if (!IERC20(asset).transferFrom(owner, address(this), amount)) revert TransferFailed();
            uint256 arrived = IERC20(asset).balanceOf(address(this)) - before;
            minted = arrived < amount ? arrived : amount;
        }
        reserves += minted;
        emit Minted(owner, minted);
    }

    /// @inheritdoc IVault
    /// @dev The token burns first. The books drop before the transfer, and an amount above the reserves reverts.
    function burn(address owner, uint256 amount) external lock onlyToken {
        reserves -= amount;
        _send(owner, amount);
        emit Burned(owner, amount);
    }

    /// @inheritdoc IVault
    /// @dev The token burns `amount` before calling. The minimum is computed here from the price reference, never
    /// supplied by the caller, and checked against what the receiving vault measured. Whatever the adapter does,
    /// the whole call reverts unless at least the minimum arrived and was credited to `owner`.
    function swapOut(address adapter, address toVault, address owner, uint256 amount)
        external
        lock
        onlyToken
        returns (uint256 amountOut)
    {
        if (!isAdapter[adapter]) revert AdapterNotApproved();
        if (toVault == address(this) || !IVaultFactory(factory).isVault(toVault)) revert NotVault();
        address assetOut = IVault(toVault).asset();
        uint256 minimum = priceReference.minimumOut(asset, assetOut, amount, SLIPPAGE_BPS);

        reserves -= amount;
        _send(adapter, amount);
        // The adapter's own report is ignored: only what the receiving vault measures counts.
        IAdapter(adapter).execute(asset, amount, assetOut, toVault);
        amountOut = IVault(toVault).receiveFor(owner);
        if (amountOut < minimum) revert BelowMinimum(amountOut, minimum);
        emit SwappedOut(owner, adapter, toVault, amount);
    }

    /// @inheritdoc IVault
    /// @dev Credits everything held above the reserves. Only another vault from the same factory can call it, so an
    /// adapter cannot credit an owner of its choosing.
    function receiveFor(address owner) external lock returns (uint256 received) {
        if (msg.sender == address(this) || !IVaultFactory(factory).isVault(msg.sender)) revert NotVault();
        received = _balance() - reserves;
        reserves += received;
        IProtectedToken(token).mintForSwap(owner, received);
        emit Received(owner, received);
    }

    /// @dev What the vault holds of its asset.
    function _balance() internal view returns (uint256) {
        return asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
    }

    /// @dev Sends `amount` of the asset to `to`.
    function _send(address to, uint256 amount) internal {
        if (asset == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else if (!IERC20(asset).transfer(to, amount)) {
            revert TransferFailed();
        }
    }
}
