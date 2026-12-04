// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test, Vm} from "forge-std/Test.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {ProtectedToken} from "../src/ProtectedToken.sol";
import {IProtectedToken} from "../src/interfaces/IProtectedToken.sol";
import {PasskeyApproval, PasskeyPublicKey, UnwrapApproval} from "../src/interfaces/Types.sol";

/// @dev Exposes the shared passkey check that payApproved (#9) and requestUnwrap (#7) build on.
contract PasskeyHarness is ProtectedToken {
    constructor(address registry_) ProtectedToken(address(0), address(1), registry_, address(1)) {}

    function use(address owner, bytes32 digest, uint256 nonce, uint64 deadline, bytes calldata sig) external {
        _usePasskey(owner, digest, nonce, deadline, sig);
    }
}

contract PasskeyHelperTest is Test {
    uint256 constant PASSKEY_PK = 0xA11CE;
    KeyRegistry reg;
    PasskeyHarness token;
    address owner = makeAddr("owner");
    address seller = makeAddr("seller");

    function setUp() public {
        reg = new KeyRegistry(1 days, 7 days);
        token = new PasskeyHarness(address(reg));
        address[] memory ruleKeys = new address[](3);
        for (uint256 i; i < 3; ++i) {
            ruleKeys[i] = makeAddr(string.concat("rule", vm.toString(i)));
        }
        Vm.Wallet memory w = vm.createWallet(PASSKEY_PK);
        vm.prank(owner);
        reg.register(PasskeyPublicKey(w.publicKeyX, w.publicKeyY), ruleKeys);
    }

    function _sign(bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PASSKEY_PK, digest);
        return abi.encodePacked(r, s, v);
    }

    function _payDigest(uint256 nonce) internal view returns (bytes32) {
        return token.passkeyApprovalDigest(
            PasskeyApproval(owner, address(token), seller, 5e6, nonce, uint64(block.timestamp + 1 hours))
        );
    }

    function test_UsesOnce() public {
        bytes32 d = _payDigest(7);
        uint64 deadline = uint64(block.timestamp + 1 hours);
        token.use(owner, d, 7, deadline, _sign(d));
        assertTrue(token.isNonceUsed(owner, 7));
        vm.expectRevert(IProtectedToken.ApprovalUsed.selector);
        token.use(owner, d, 7, deadline, _sign(d));
    }

    function test_RevertsAfterDeadline() public {
        bytes32 d = _payDigest(1);
        uint64 deadline = uint64(block.timestamp + 1 hours);
        vm.warp(deadline + 1);
        vm.expectRevert(IProtectedToken.ApprovalExpired.selector);
        token.use(owner, d, 1, deadline, _sign(d));
    }

    function test_RevertsForWrongSignerOrMessage() public {
        bytes32 d = _payDigest(1);
        uint64 deadline = uint64(block.timestamp + 1 hours);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBEEF, d);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        token.use(owner, d, 1, deadline, abi.encodePacked(r, s, v));
        bytes32 other = _payDigest(2);
        vm.expectRevert(IProtectedToken.BadApproval.selector);
        token.use(owner, other, 1, deadline, _sign(d));
        assertFalse(token.isNonceUsed(owner, 1));
    }

    /// @dev A payment approval and an unwrap approval with the same fields hash differently.
    function test_PaymentAndUnwrapDigestsDiffer() public view {
        uint64 deadline = uint64(block.timestamp + 1 hours);
        bytes32 pay = token.passkeyApprovalDigest(PasskeyApproval(owner, address(token), address(0), 5, 1, deadline));
        bytes32 unwrap = token.unwrapApprovalDigest(UnwrapApproval(owner, address(token), 5, 1, deadline));
        assertTrue(pay != unwrap);
    }
}
