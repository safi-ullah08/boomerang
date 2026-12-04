// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test, Vm} from "forge-std/Test.sol";
import {KeyRegistry} from "../src/KeyRegistry.sol";
import {IKeyRegistry} from "../src/interfaces/IKeyRegistry.sol";
import {KeyRole, PasskeyPublicKey, PendingChange} from "../src/interfaces/Types.sol";

/// @dev Stands in for the policy: a target that applies a loosening the registry executes.
contract RecordingTarget {
    address public lastOwner;
    uint256 public lastValue;

    function setValue(address owner, uint256 value) external {
        lastOwner = owner;
        lastValue = value;
    }

    function fail(address) external pure {
        revert("target says no");
    }
}

contract KeyRegistryTest is Test {
    uint64 constant LOOSENING_DELAY = 1 days;
    uint64 constant REPLACEMENT_DELAY = 7 days;
    uint256 constant PASSKEY_PK = 0xA11CE;

    KeyRegistry reg;
    RecordingTarget target;

    address owner = makeAddr("owner");
    uint256[3] rulePks;
    address[] ruleKeys;
    address agent;
    uint256 agentPk;
    address watcher = makeAddr("watcher");

    function setUp() public {
        reg = new KeyRegistry(LOOSENING_DELAY, REPLACEMENT_DELAY);
        target = new RecordingTarget();
        for (uint256 i; i < 3; ++i) {
            (address k, uint256 pk) = makeAddrAndKey(string.concat("rule", vm.toString(i)));
            rulePks[i] = pk;
            ruleKeys.push(k);
        }
        (agent, agentPk) = makeAddrAndKey("agent");
        vm.prank(owner);
        reg.register(_passkey(), ruleKeys);
    }

    // ---------------------------------------------------------------- helpers

    function _passkey() internal returns (PasskeyPublicKey memory pk) {
        Vm.Wallet memory w = vm.createWallet(PASSKEY_PK);
        (pk.x, pk.y) = (w.publicKeyX, w.publicKeyY);
    }

    function _sig(uint256 pk, bytes32 hash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, hash);
        return abi.encodePacked(r, s, v);
    }

    function _sigs(bytes32 hash, uint256 a, uint256 b) internal pure returns (bytes[] memory s) {
        s = new bytes[](2);
        s[0] = _sig(a, hash);
        s[1] = _sig(b, hash);
    }

    function _quorum(bytes memory change) internal view returns (bytes[] memory) {
        return _sigs(reg.changeDigest(owner, change), rulePks[0], rulePks[1]);
    }

    function _self(bytes4 sel, address a) internal view returns (bytes memory) {
        return abi.encode(address(reg), abi.encodeWithSelector(sel, owner, a));
    }

    function _passkeySig(bytes32 hash) internal pure returns (bytes memory) {
        return _sig(PASSKEY_PK, hash);
    }

    function _addAgent(address key) internal returns (uint256 id) {
        id = reg.addAgentKey(owner, key, _quorum(_self(reg.addAgentKey.selector, key)));
    }

    function _addAgentNow(address key) internal {
        uint256 id = _addAgent(key);
        vm.warp(block.timestamp + LOOSENING_DELAY);
        reg.execute(id, _self(reg.addAgentKey.selector, key));
    }

    function _replaceChange(address oldKey, address newKey) internal view returns (bytes memory) {
        return abi.encode(address(reg), abi.encodeWithSelector(reg.replaceKey.selector, owner, oldKey, newKey));
    }

    function _startReplace(address oldKey, address newKey) internal returns (uint256) {
        bytes memory change = _replaceChange(oldKey, newKey);
        return reg.replaceKey(owner, oldKey, newKey, _passkeySig(reg.changeDigest(owner, change)));
    }

    // ---------------------------------------------------------------- register

    function test_Register_StoresKeys() public {
        assertEq(reg.ruleKeysOf(owner), ruleKeys);
        PasskeyPublicKey memory pk = reg.passkeyOf(owner);
        assertEq(pk.x, _passkey().x);
        assertEq(uint8(reg.roleOf(owner, ruleKeys[2])), uint8(KeyRole.RuleKey));
        assertEq(reg.ruleKeyThreshold(), 2);
        assertEq(reg.ruleKeyCount(), 3);
    }

    function test_Register_RevertsTwice() public {
        vm.prank(owner);
        vm.expectRevert(IKeyRegistry.AlreadyRegistered.selector);
        reg.register(_passkey(), ruleKeys);
    }

    function test_Register_RevertsOnBadKeys() public {
        address[] memory two = new address[](2);
        two[0] = ruleKeys[0];
        two[1] = ruleKeys[1];
        vm.expectRevert(IKeyRegistry.InvalidKey.selector);
        reg.register(_passkey(), two);

        address[] memory dup = new address[](3);
        (dup[0], dup[1], dup[2]) = (ruleKeys[0], ruleKeys[1], ruleKeys[0]);
        vm.expectRevert(IKeyRegistry.InvalidKey.selector);
        reg.register(_passkey(), dup);

        address[] memory zero = new address[](3);
        (zero[0], zero[1]) = (ruleKeys[0], ruleKeys[1]);
        vm.expectRevert(IKeyRegistry.InvalidKey.selector);
        reg.register(_passkey(), zero);

        vm.expectRevert(IKeyRegistry.InvalidKey.selector);
        reg.register(PasskeyPublicKey(0, 0), ruleKeys);
    }

    function test_UnregisteredOwner_Reverts() public {
        bytes[] memory none;
        vm.expectRevert(IKeyRegistry.NotRegistered.selector);
        reg.addAgentKey(makeAddr("nobody"), agent, none);
    }

    // ---------------------------------------------------------------- agent keys

    function test_AddAgentKey_WaitsOutDelay() public {
        uint256 id = _addAgent(agent);
        assertEq(uint8(reg.roleOf(owner, agent)), uint8(KeyRole.None));
        PendingChange memory p = reg.pendingChange(id);
        assertEq(p.readyAt, block.timestamp + LOOSENING_DELAY);

        vm.warp(block.timestamp + LOOSENING_DELAY - 1);
        vm.expectRevert(IKeyRegistry.ChangeNotReady.selector);
        reg.execute(id, _self(reg.addAgentKey.selector, agent));

        vm.warp(block.timestamp + 1);
        vm.expectEmit(address(reg));
        emit IKeyRegistry.AgentKeyAdded(owner, agent);
        reg.execute(id, _self(reg.addAgentKey.selector, agent));
        assertEq(uint8(reg.roleOf(owner, agent)), uint8(KeyRole.Agent));
        assertEq(reg.ownerOfAgentKey(agent), owner);
    }

    function test_AddAgentKey_RevertsWithOneRuleKey() public {
        bytes32 h = reg.changeDigest(owner, _self(reg.addAgentKey.selector, agent));
        bytes[] memory one = new bytes[](1);
        one[0] = _sig(rulePks[0], h);
        vm.expectRevert(IKeyRegistry.NoRuleQuorum.selector);
        reg.addAgentKey(owner, agent, one);
    }

    function test_AddAgentKey_RevertsForRuleKeyOrWatcher() public {
        vm.expectRevert(IKeyRegistry.InvalidKey.selector);
        reg.addAgentKey(owner, ruleKeys[0], new bytes[](0));
    }

    function test_AgentKey_BelongsToOneOwner() public {
        _addAgentNow(agent);

        // A second owner cannot claim the key, at propose time...
        (address other, uint256[3] memory otherPks) = _registerOther();
        vm.expectRevert(IKeyRegistry.KeyBelongsToAnotherOwner.selector);
        reg.addAgentKey(other, agent, new bytes[](0));

        // ...or by racing a pending addition that executes after the first owner's.
        address fresh = makeAddr("fresh");
        uint256 idOwner = _addAgent(fresh);
        bytes memory otherChange =
            abi.encode(address(reg), abi.encodeWithSelector(reg.addAgentKey.selector, other, fresh));
        uint256 idOther =
            reg.addAgentKey(other, fresh, _sigs(reg.changeDigest(other, otherChange), otherPks[0], otherPks[1]));
        vm.warp(block.timestamp + LOOSENING_DELAY);
        reg.execute(idOwner, _self(reg.addAgentKey.selector, fresh));
        vm.expectRevert(IKeyRegistry.KeyBelongsToAnotherOwner.selector);
        reg.execute(idOther, otherChange);
    }

    function test_RevokeAgentKey_IsImmediate() public {
        _addAgentNow(agent);
        reg.revokeAgentKey(owner, agent, _quorum(_self(reg.revokeAgentKey.selector, agent)));
        assertEq(uint8(reg.roleOf(owner, agent)), uint8(KeyRole.None));
        assertEq(reg.ownerOfAgentKey(agent), address(0));
    }

    function test_RevokeAgentKey_Reverts() public {
        vm.expectRevert(IKeyRegistry.InvalidKey.selector);
        reg.revokeAgentKey(owner, agent, new bytes[](0));

        _addAgentNow(agent);
        vm.expectRevert(IKeyRegistry.NoRuleQuorum.selector);
        reg.revokeAgentKey(owner, agent, new bytes[](0));
    }

    // ---------------------------------------------------------------- watchers

    function test_Watchers_AppointAndRemove() public {
        address w2 = makeAddr("watcher2");
        reg.appointWatcher(owner, watcher, _quorum(_self(reg.appointWatcher.selector, watcher)));
        reg.appointWatcher(owner, w2, _quorum(_self(reg.appointWatcher.selector, w2)));
        assertTrue(reg.isWatcher(owner, watcher) && reg.isWatcher(owner, w2));
        assertEq(uint8(reg.roleOf(owner, watcher)), uint8(KeyRole.Watcher));

        reg.removeWatcher(owner, watcher, _quorum(_self(reg.removeWatcher.selector, watcher)));
        assertFalse(reg.isWatcher(owner, watcher));
        assertTrue(reg.isWatcher(owner, w2));
    }

    function test_Watchers_Revert() public {
        vm.expectRevert(IKeyRegistry.NoRuleQuorum.selector);
        reg.appointWatcher(owner, watcher, new bytes[](0));
        vm.expectRevert(IKeyRegistry.InvalidKey.selector);
        reg.appointWatcher(owner, ruleKeys[0], new bytes[](0));
        vm.expectRevert(IKeyRegistry.InvalidKey.selector);
        reg.removeWatcher(owner, watcher, new bytes[](0));
    }

    function test_Signatures_CannotBeReplayed() public {
        bytes[] memory appoint = _quorum(_self(reg.appointWatcher.selector, watcher));
        reg.appointWatcher(owner, watcher, appoint);
        reg.removeWatcher(owner, watcher, _quorum(_self(reg.removeWatcher.selector, watcher)));
        vm.expectRevert(IKeyRegistry.NoRuleQuorum.selector);
        reg.appointWatcher(owner, watcher, appoint);
    }

    // ---------------------------------------------------------------- quorum and passkey

    function test_IsRuleQuorum(bytes32 h) public view {
        assertTrue(reg.isRuleQuorum(owner, h, _sigs(h, rulePks[0], rulePks[2])));
        // The same key twice counts once.
        assertFalse(reg.isRuleQuorum(owner, h, _sigs(h, rulePks[1], rulePks[1])));
        // A stranger's signature does not count.
        assertFalse(reg.isRuleQuorum(owner, h, _sigs(h, rulePks[1], 0xBEEF)));
        // Garbage is ignored, not fatal.
        bytes[] memory s = _sigs(h, rulePks[0], rulePks[1]);
        bytes[] memory withJunk = new bytes[](3);
        (withJunk[0], withJunk[1], withJunk[2]) = (hex"00", s[0], s[1]);
        assertTrue(reg.isRuleQuorum(owner, h, withJunk));
    }

    function test_VerifyPasskey(bytes32 h) public {
        bytes memory sig = _passkeySig(h);
        assertTrue(reg.verifyPasskey(owner, h, sig));
        assertFalse(reg.verifyPasskey(owner, keccak256(abi.encode(h)), sig));
        assertFalse(reg.verifyPasskey(makeAddr("nobody"), h, sig));
        assertFalse(reg.verifyPasskey(owner, h, abi.encodePacked(sig, uint8(0))));
    }

    // ---------------------------------------------------------------- generic loosenings

    function _setValueChange(address forOwner, uint256 value) internal view returns (bytes memory) {
        return abi.encode(address(target), abi.encodeCall(RecordingTarget.setValue, (forOwner, value)));
    }

    function test_Loosening_ExecutesOnTargetAfterDelay() public {
        bytes memory change = _setValueChange(owner, 42);
        uint256 id = reg.proposeLoosening(owner, change, _quorum(change));

        vm.expectRevert(IKeyRegistry.ChangeNotReady.selector);
        reg.execute(id, change);

        vm.warp(block.timestamp + LOOSENING_DELAY);
        vm.expectRevert(IKeyRegistry.ChangeMismatch.selector);
        reg.execute(id, _setValueChange(owner, 43));

        reg.execute(id, change);
        assertEq(target.lastOwner(), owner);
        assertEq(target.lastValue(), 42);

        vm.expectRevert(IKeyRegistry.ChangeAlreadyExecuted.selector);
        reg.execute(id, change);
    }

    function test_Loosening_MustNameItsOwner() public {
        bytes memory change = _setValueChange(makeAddr("victim"), 1);
        vm.expectRevert(IKeyRegistry.ChangeMismatch.selector);
        reg.proposeLoosening(owner, change, new bytes[](0));

        // The registry's own loosenings cannot skip addAgentKey's checks.
        bytes memory selfChange = _self(reg.addAgentKey.selector, ruleKeys[0]);
        vm.expectRevert(IKeyRegistry.ChangeMismatch.selector);
        reg.proposeLoosening(owner, selfChange, new bytes[](0));
    }

    function test_Loosening_TargetRevertBubbles() public {
        bytes memory change = abi.encode(address(target), abi.encodeCall(RecordingTarget.fail, (owner)));
        uint256 id = reg.proposeLoosening(owner, change, _quorum(change));
        vm.warp(block.timestamp + LOOSENING_DELAY);
        vm.expectRevert(bytes("target says no"));
        reg.execute(id, change);
        assertFalse(reg.pendingChange(id).executed);
    }

    function test_Veto() public {
        bytes memory change = _setValueChange(owner, 1);
        uint256 id = reg.proposeLoosening(owner, change, _quorum(change));

        vm.prank(watcher);
        vm.expectRevert(IKeyRegistry.NotRuleKey.selector);
        reg.veto(id);

        vm.prank(ruleKeys[2]);
        reg.veto(id);
        vm.warp(block.timestamp + LOOSENING_DELAY);
        vm.expectRevert(IKeyRegistry.ChangeVetoed.selector);
        reg.execute(id, change);
    }

    function test_Veto_Reverts() public {
        vm.expectRevert(IKeyRegistry.UnknownChange.selector);
        reg.veto(99);
        vm.expectRevert(IKeyRegistry.UnknownChange.selector);
        reg.execute(99, "");

        bytes memory change = _setValueChange(owner, 1);
        uint256 id = reg.proposeLoosening(owner, change, _quorum(change));
        vm.warp(block.timestamp + LOOSENING_DELAY);
        vm.prank(ruleKeys[0]);
        vm.expectRevert(IKeyRegistry.VetoPeriodOver.selector);
        reg.veto(id);
    }

    // ---------------------------------------------------------------- key replacement

    function test_ReplaceKey_AfterDelay() public {
        address newKey = makeAddr("newRule");
        uint256 id = _startReplace(ruleKeys[0], newKey);
        vm.warp(block.timestamp + REPLACEMENT_DELAY);
        reg.execute(id, _replaceChange(ruleKeys[0], newKey));
        assertEq(reg.ruleKeysOf(owner)[0], newKey);
        assertEq(uint8(reg.roleOf(owner, ruleKeys[0])), uint8(KeyRole.None));
    }

    function test_ReplaceKey_Reverts() public {
        address newKey = makeAddr("newRule");
        vm.expectRevert(IKeyRegistry.BadPasskeySignature.selector);
        reg.replaceKey(owner, ruleKeys[0], newKey, _passkeySig(bytes32(0)));
        vm.expectRevert(IKeyRegistry.InvalidKey.selector);
        reg.replaceKey(owner, watcher, newKey, "");
        vm.expectRevert(IKeyRegistry.InvalidKey.selector);
        reg.replaceKey(owner, ruleKeys[0], ruleKeys[1], "");
    }

    function test_ReplaceKey_VetoBySurvivorOnly() public {
        address newKey = makeAddr("thiefKey");
        uint256 id = _startReplace(ruleKeys[0], newKey);
        vm.prank(ruleKeys[0]);
        vm.expectRevert(IKeyRegistry.NotRuleKey.selector);
        reg.veto(id);
        vm.prank(ruleKeys[1]);
        reg.veto(id);
    }

    // ---------------------------------------------------------------- invariants 7 and 10

    /// Invariant 7: the agent key can never change the budget, the trusted list, the hold length or any key,
    /// whatever it signs. Its signature never counts towards the quorum, even next to a real rule key.
    function testFuzz_Invariant7_AgentKeyChangesNothing(bytes32 h, uint8 ruleIdx, uint256 value) public {
        _addAgentNow(agent);
        uint256 rulePk = rulePks[ruleIdx % 3];
        assertFalse(reg.isRuleQuorum(owner, h, _sigs(h, agentPk, rulePk)));

        bytes memory change = _setValueChange(owner, value);
        bytes32 d = reg.changeDigest(owner, change);
        vm.expectRevert(IKeyRegistry.NoRuleQuorum.selector);
        reg.proposeLoosening(owner, change, _sigs(d, agentPk, rulePk));

        bytes memory rev = _self(reg.revokeAgentKey.selector, agent);
        bytes[] memory revSigs = _sigs(reg.changeDigest(owner, rev), agentPk, rulePk);
        vm.expectRevert(IKeyRegistry.NoRuleQuorum.selector);
        reg.revokeAgentKey(owner, agent, revSigs);

        uint256 id = reg.proposeLoosening(owner, change, _quorum(change));
        vm.prank(agent);
        vm.expectRevert(IKeyRegistry.NotRuleKey.selector);
        reg.veto(id);
    }

    /// Invariant 10: a key replacement never completes before its delay has passed, or after a veto.
    function testFuzz_Invariant10_ReplacementWaitsAndHonoursVeto(uint64 wait, bool vetoed) public {
        address newKey = makeAddr("newRule");
        uint256 id = _startReplace(ruleKeys[0], newKey);
        bytes memory change = _replaceChange(ruleKeys[0], newKey);
        if (vetoed) {
            vm.prank(ruleKeys[2]);
            reg.veto(id);
        }
        wait = uint64(bound(wait, 0, 30 days));
        vm.warp(block.timestamp + wait);
        if (vetoed || wait < REPLACEMENT_DELAY) {
            vm.expectRevert();
            reg.execute(id, change);
            assertEq(reg.ruleKeysOf(owner)[0], ruleKeys[0]);
        } else {
            reg.execute(id, change);
            assertEq(reg.ruleKeysOf(owner)[0], newKey);
        }
    }

    function _registerOther() internal returns (address other, uint256[3] memory pks) {
        other = makeAddr("otherOwner");
        address[] memory keys = new address[](3);
        for (uint256 i; i < 3; ++i) {
            (keys[i], pks[i]) = makeAddrAndKey(string.concat("otherRule", vm.toString(i)));
        }
        vm.prank(other);
        reg.register(_passkey(), keys);
    }
}
