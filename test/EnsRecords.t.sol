// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {EnsRecords} from "../src/EnsRecords.sol";
import {EnsLib} from "../src/libraries/EnsLib.sol";
import {MockUniversalResolver} from "./mocks/MockUniversalResolver.sol";

/// @notice Who is whose, as the key registry sees it.
contract MockRegistry {
    mapping(address => address) public ownerOfAgentKey;
    mapping(address => mapping(address => bool)) public isWatcher;

    function set(address agent, address owner, address watcher) external {
        ownerOfAgentKey[agent] = owner;
        isWatcher[owner][watcher] = true;
    }
}

/// @notice A smart account that accepts one digest (ERC-1271).
contract MockWallet {
    bytes32 public good;

    function setGood(bytes32 digest) external {
        good = digest;
    }

    function isValidSignature(bytes32 digest, bytes calldata) external view returns (bytes4) {
        return digest == good ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

/// @notice ENSIP-28 (owned accounts with consent) and ENSIP-31 (payment preferences), read through a mock
/// UniversalResolver at the real one's address.
contract EnsRecordsTest is Test {
    string constant OWNER_NAME = "owner.eth";

    EnsRecords records;
    MockUniversalResolver ur;
    MockRegistry registry;
    bytes32 node = vm.ensNamehash(OWNER_NAME);
    address owner = makeAddr("owner");
    uint256 agentPk;
    address agent;
    uint256 watcherPk;
    address watcher;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.etch(EnsLib.UNIVERSAL_RESOLVER, address(new MockUniversalResolver()).code);
        ur = MockUniversalResolver(EnsLib.UNIVERSAL_RESOLVER);
        registry = new MockRegistry();
        records = new EnsRecords(address(registry));
        (agent, agentPk) = makeAddrAndKey("agent");
        (watcher, watcherPk) = makeAddrAndKey("watcher");
        registry.set(agent, owner, watcher);
        ur.setAddr(node, owner);
    }

    function _key(uint256 chainId) internal pure returns (string memory) {
        return string.concat("accounts[", vm.toString(chainId), "]");
    }

    function _proofKey(uint256 chainId, address account) internal pure returns (string memory) {
        return string.concat(_key(chainId), "[", vm.toLowercase(vm.toString(account)), "]");
    }

    function _list(address a, address b) internal {
        ur.setData(node, _key(block.chainid), abi.encode(a, b));
    }

    function _consent(uint256 pk, address account, uint256 expiresAt) internal {
        bytes32 digest = records.consentDigest(node, block.chainid, account, expiresAt);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        ur.setData(node, _proofKey(block.chainid, account), abi.encode(expiresAt, abi.encodePacked(r, s, v)));
    }

    function _ok() internal view returns (uint256) {
        return block.timestamp + 365 days;
    }

    // ---------------------------------------------------------------- ENSIP-28

    /// The digest matches the draft's published Sepolia domain separator and Consent typehash.
    function test_ConsentDigest_MatchesTheDraft() public {
        vm.chainId(11155111);
        assertEq(records.CONSENT_TYPEHASH(), 0x8dff32c14409d396587044aa7663b77f60b1d374ec13710f3f0acdc3a810a94d);
        bytes32 domain = 0x0e8de794261382cbb6e04b05bebc36d7e32e3461ee7f992d81fb7236a1419cd6;
        bytes32 structHash = keccak256(abi.encode(records.CONSENT_TYPEHASH(), node, 11155111, agent, 1798761600));
        assertEq(
            records.consentDigest(node, 11155111, agent, 1798761600),
            keccak256(abi.encodePacked("\x19\x01", domain, structHash))
        );
    }

    function test_ListedAccountsWithConsentAreOwned() public {
        _list(agent, watcher);
        _consent(agentPk, agent, _ok());
        _consent(watcherPk, watcher, _ok());
        (address[] memory accounts, bool[] memory verified) = records.ownedAccounts(OWNER_NAME, block.chainid);
        assertEq(accounts.length, 2);
        assertEq(accounts[0], agent);
        assertEq(accounts[1], watcher);
        assertTrue(verified[0] && verified[1]);
    }

    function test_AListingWithoutTheAccountsConsentIsNotOwned() public {
        _list(agent, watcher);
        _consent(agentPk, agent, _ok());
        // The watcher's proof is signed by someone else, so the name cannot claim it.
        bytes32 digest = records.consentDigest(node, block.chainid, watcher, _ok());
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD, digest);
        ur.setData(node, _proofKey(block.chainid, watcher), abi.encode(_ok(), abi.encodePacked(r, s, v)));
        (, bool[] memory verified) = records.ownedAccounts(OWNER_NAME, block.chainid);
        assertTrue(verified[0]);
        assertFalse(verified[1]);
    }

    function test_ConsentMustBeCurrentAndAtMostTwoYears() public {
        _list(agent, watcher);
        _consent(agentPk, agent, block.timestamp); // expires now
        _consent(watcherPk, watcher, block.timestamp + 731 days); // too long
        (, bool[] memory verified) = records.ownedAccounts(OWNER_NAME, block.chainid);
        assertFalse(verified[0]);
        assertFalse(verified[1]);

        _consent(agentPk, agent, 0);
        assertFalse(records.isOwnedAccount(OWNER_NAME, block.chainid, agent));
    }

    function test_MissingOrMalformedProofIsNotOwnedAndNeverReverts() public {
        _list(agent, watcher);
        ur.setData(node, _proofKey(block.chainid, watcher), hex"00112233");
        ur.setData(node, _proofKey(block.chainid, agent), abi.encode(_ok(), uint256(64), uint256(1e30)));
        (, bool[] memory verified) = records.ownedAccounts(OWNER_NAME, block.chainid);
        assertFalse(verified[0]);
        assertFalse(verified[1]);
    }

    function test_AccountsOnAnotherChainCannotBeCheckedHere() public {
        ur.setData(node, _key(1), abi.encode(agent));
        (address[] memory accounts, bool[] memory verified) = records.ownedAccounts(OWNER_NAME, 1);
        assertEq(accounts[0], agent);
        assertFalse(verified[0]);
    }

    function test_ASmartAccountConsentsThroughErc1271() public {
        MockWallet wallet = new MockWallet();
        ur.setData(node, _key(block.chainid), abi.encode(address(wallet)));
        ur.setData(node, _proofKey(block.chainid, address(wallet)), abi.encode(_ok(), hex"01"));
        assertFalse(records.isOwnedAccount(OWNER_NAME, block.chainid, address(wallet)));
        wallet.setGood(records.consentDigest(node, block.chainid, address(wallet), _ok()));
        assertTrue(records.isOwnedAccount(OWNER_NAME, block.chainid, address(wallet)));
    }

    function test_AnswersTo_NeedsTheRegistryAndTheNameToAgree() public {
        _list(agent, watcher);
        assertFalse(records.answersTo(OWNER_NAME, agent), "no consent yet");
        _consent(agentPk, agent, _ok());
        _consent(watcherPk, watcher, _ok());
        assertTrue(records.answersTo(OWNER_NAME, agent));
        assertTrue(records.watchesFor(OWNER_NAME, watcher));

        // The name points at someone else: the registry's owner is no longer the name's.
        ur.setAddr(node, makeAddr("elsewhere"));
        assertFalse(records.answersTo(OWNER_NAME, agent));
        assertFalse(records.watchesFor(OWNER_NAME, watcher));
    }

    function test_AnswersTo_FalseWhenTheRegistryDisagrees() public {
        uint256 otherPk = uint256(keccak256("other agent"));
        address other = vm.addr(otherPk);
        _list(agent, other);
        _consent(otherPk, other, _ok());
        assertTrue(records.isOwnedAccount(OWNER_NAME, block.chainid, other));
        assertFalse(records.answersTo(OWNER_NAME, other), "listed, but not this owner's agent key");
    }

    // ---------------------------------------------------------------- ENSIP-31

    /// The draft's own example: USDC on Ethereum, USDC on Base, native ETH on Ethereum.
    function test_PaymentPreference_ParsesTheDraftExample() public {
        ur.setData(
            node,
            "payment-preference",
            hex"00010000010114a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
            hex"0001000002210514833589fcd6edb6e08f4c7c32d4f71b54bda02913" hex"00010000010100"
        );
        (uint256[] memory chainIds, address[] memory assets) = records.paymentPreference(OWNER_NAME);
        assertEq(chainIds.length, 3);
        assertEq(chainIds[0], 1);
        assertEq(assets[0], 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
        assertEq(chainIds[1], 8453);
        assertEq(assets[1], 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
        assertEq(chainIds[2], 1);
        assertEq(assets[2], address(0));
    }

    function test_PaymentPreference_SepoliaTokensAndAccepts() public {
        vm.chainId(11155111);
        address bEth = makeAddr("bEth");
        ur.setData(node, "payment-preference", abi.encodePacked(hex"00010000" hex"03aa36a7" hex"14", bEth));
        (uint256[] memory chainIds, address[] memory assets) = records.paymentPreference(OWNER_NAME);
        assertEq(chainIds[0], 11155111);
        assertEq(assets[0], bEth);
        assertTrue(records.accepts(OWNER_NAME, bEth));
        assertFalse(records.accepts(OWNER_NAME, makeAddr("bUsdc")));
    }

    function test_PaymentPreference_MalformedReadsAsNoPreference() public {
        // A good entry followed by a truncated one: the whole record is ignored.
        ur.setData(node, "payment-preference", hex"00010000010100" hex"000100000101");
        (uint256[] memory chainIds,) = records.paymentPreference(OWNER_NAME);
        assertEq(chainIds.length, 0);
        ur.setData(node, "payment-preference", hex"0002000001010100"); // unknown version
        (chainIds,) = records.paymentPreference(OWNER_NAME);
        assertEq(chainIds.length, 0);
        ur.setData(node, "payment-preference", "");
        (chainIds,) = records.paymentPreference(OWNER_NAME);
        assertEq(chainIds.length, 0);
    }
}
