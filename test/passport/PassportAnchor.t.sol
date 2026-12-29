// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {QyronPassportAnchor as Anchor} from "../../src/passport/QyronPassportAnchor.sol";

contract MockIdentity {
    mapping(uint256 => address) internal owners;
    mapping(uint256 => address) internal wallets;
    bool public broken;

    function set(uint256 id, address owner, address wallet) external {
        owners[id] = owner;
        wallets[id] = wallet;
    }

    function setBroken(bool b) external {
        broken = b;
    }

    function ownerOf(uint256 id) external view returns (address o) {
        o = owners[id];
        require(o != address(0), "nonexistent");
    }

    function getAgentWallet(uint256 id) external view returns (address) {
        require(!broken, "unreadable");
        return wallets[id];
    }
}

/// Stand-in for a contract account. The real Safe is covered by PassportAnchorFork.t.sol.
contract MockContractWallet {
    function exec(address to, bytes calldata data) external {
        (bool ok,) = to.call(data);
        require(ok, "call failed");
    }
}

/// Mirror of the TypeScript statement tuple (packages/crypto/src/passport/encoding.ts).
struct Statement {
    uint8 version;
    uint8 kind;
    uint256 chainId;
    address anchor;
    address identityRegistry;
    uint256 agentId;
    address owner;
    address agentWallet;
    address successor;
    address successorWallet;
    bytes32 prev;
    uint32 lineage;
    uint32 keyVersion;
    uint64 epoch;
    uint64 expiresAt;
    bytes32 target;
    bytes rawPk;
}

contract PassportAnchorTest is Test {
    uint256 internal constant ID = 28725;
    address internal constant DEPLOYER = address(0xd3910);
    MockIdentity internal constant REG = MockIdentity(address(0x8004));
    address internal constant ALICE = address(0xa11ce);
    address internal constant RELAY = address(0x5e1a);
    address internal constant WALLET = address(0x3a11e7);
    Anchor internal anchor;
    string internal fx;

    function setUp() public {
        vm.chainId(4663);
        vm.warp(1_800_000_000);
        vm.etch(address(REG), address(new MockIdentity()).code);
        REG.set(ID, ALICE, WALLET);
        vm.prank(DEPLOYER);
        anchor = new Anchor(address(REG));
        fx = vm.readFile("test/fixtures/passport.json");
    }

    function _owner(bytes memory r) internal {
        vm.prank(ALICE);
        anchor.anchorAsOwner(ID, r);
    }

    function _relay(uint256 id, bytes memory r) internal {
        vm.prank(RELAY);
        anchor.anchorAsRelay(id, r);
    }

    function _repeat(bytes1 b, uint256 n) internal pure returns (bytes memory r) {
        r = new bytes(n);
        for (uint256 i; i < n; ++i) r[i] = b;
    }

    function test_parity_record_bytes_and_statement_hash() public view {
        Statement memory s = Statement({
            version: 1, kind: 5, chainId: 4663, anchor: address(anchor), identityRegistry: address(REG), agentId: ID,
            owner: ALICE, agentWallet: WALLET, successor: RELAY, successorWallet: DEPLOYER, prev: keccak256(hex"01"), lineage: 3, keyVersion: 7, epoch: 11,
            expiresAt: 1_900_000_000, target: keccak256(hex"02"), rawPk: _repeat(0xa5, 1312)
        });
        bytes memory r = abi.encode(s, _repeat(0xb6, 2420), _repeat(0xc7, 2420));
        assertEq(address(anchor), vm.parseJsonAddress(fx, ".anchor"));
        assertEq(r, vm.parseJsonBytes(fx, ".record"));
        assertEq(keccak256(r), vm.parseJsonBytes32(fx, ".recordHash"));
        assertEq(keccak256(bytes.concat("QYRON-PASSPORT-V1", abi.encode(s))), vm.parseJsonBytes32(fx, ".statementHash"));
        assertLt(r.length, anchor.MAX_RECORD_SIZE()); // the largest valid kind fits
    }

    function test_parity_lane_heads_and_counts() public {
        _owner(hex"01");
        assertEq(anchor.head(ID, true), vm.parseJsonBytes32(fx, ".heads[0]"));
        _owner(vm.parseJsonBytes(fx, ".record"));
        assertEq(anchor.head(ID, true), vm.parseJsonBytes32(fx, ".heads[1]"));
        assertEq(anchor.count(ID, true), 2);
        assertEq(anchor.count(ID, false), 0);
        assertEq(anchor.head(ID, false), bytes32(0));
        _relay(ID, hex"01");
        assertEq(anchor.head(ID, false), vm.parseJsonBytes32(fx, ".relayHead"));
        assertEq(anchor.count(ID, false), 1);
        assertEq(anchor.count(ID, true), 2);
    }

    function test_event_records_owner_and_wallet_in_both_lanes() public {
        vm.expectEmit(address(anchor));
        emit Anchor.Anchored(ID, true, ALICE, 0, ALICE, WALLET, 1_800_000_000, vm.parseJsonBytes32(fx, ".heads[0]"), hex"01");
        _owner(hex"01");
        vm.expectEmit(address(anchor));
        emit Anchor.Anchored(ID, false, RELAY, 0, ALICE, WALLET, 1_800_000_000, vm.parseJsonBytes32(fx, ".relayHead"), hex"01");
        _relay(ID, hex"01");
    }

    function test_owner_lane_only_for_current_owner() public {
        vm.prank(RELAY);
        vm.expectRevert(Anchor.NotOwner.selector);
        anchor.anchorAsOwner(ID, hex"01");
        vm.prank(WALLET); // the agent wallet has no owner authority
        vm.expectRevert(Anchor.NotOwner.selector);
        anchor.anchorAsOwner(ID, hex"01");
        REG.set(ID, RELAY, address(0));
        vm.prank(ALICE); // a previous owner loses the lane at once
        vm.expectRevert(Anchor.NotOwner.selector);
        anchor.anchorAsOwner(ID, hex"01");
        vm.prank(RELAY);
        anchor.anchorAsOwner(ID, hex"01"); // zero wallet is allowed
    }

    function test_contract_wallet_owner_mock() public {
        MockContractWallet w = new MockContractWallet();
        REG.set(ID, address(w), address(0));
        w.exec(address(anchor), abi.encodeCall(Anchor.anchorAsOwner, (ID, hex"01")));
        assertEq(anchor.count(ID, true), 1);
    }

    function test_record_size_bounds_both_lanes() public {
        for (uint256 i; i < 2; ++i) {
            bytes memory bad = i == 0 ? bytes("") : new bytes(8193);
            vm.prank(ALICE);
            vm.expectRevert(Anchor.InvalidRecordSize.selector);
            anchor.anchorAsOwner(ID, bad);
            vm.expectRevert(Anchor.InvalidRecordSize.selector);
            anchor.anchorAsRelay(ID, bad);
        }
        _owner(new bytes(1));
        _owner(new bytes(8192));
        _relay(ID, new bytes(8192));
        assertEq(anchor.count(ID, true), 2);
    }

    function test_missing_agent_and_unreadable_registry_revert_without_state() public {
        vm.expectRevert();
        anchor.anchorAsRelay(999, hex"01");
        vm.expectRevert();
        anchor.anchorAsOwner(999, hex"01");
        REG.setBroken(true);
        vm.expectRevert();
        anchor.anchorAsRelay(ID, hex"01");
        assertEq(anchor.count(ID, false), 0);
        assertEq(anchor.head(ID, false), bytes32(0));
    }

    function test_rejects_registry_without_code() public {
        vm.expectRevert(Anchor.InvalidRegistry.selector);
        new Anchor(address(0xBEEF));
    }

    function test_heads_separate_chain_anchor_and_agent() public {
        Anchor other = new Anchor(address(REG));
        REG.set(ID + 1, ALICE, WALLET);
        _relay(ID, hex"01");
        _relay(ID + 1, hex"01");
        vm.prank(RELAY);
        other.anchorAsRelay(ID, hex"01");
        bytes32 h = anchor.head(ID, false);
        assertNotEq(h, anchor.head(ID + 1, false));
        assertNotEq(h, other.head(ID, false));
        vm.chainId(1);
        Anchor third = new Anchor(address(REG));
        vm.prank(RELAY);
        third.anchorAsRelay(ID, hex"01");
        assertNotEq(h, third.head(ID, false));
    }

    /// Every accepted call adds one to its own lane, and only the owner reaches the owner lane.
    function testFuzz_lanes(address caller, bytes calldata record, uint8 n) public {
        vm.assume(record.length > 0 && record.length <= 8192);
        n = uint8(bound(n, 1, 8));
        for (uint256 i; i < n; ++i) {
            bytes32 before = anchor.head(ID, false);
            vm.prank(caller);
            anchor.anchorAsRelay(ID, record);
            assertNotEq(anchor.head(ID, false), before);
        }
        assertEq(anchor.count(ID, false), n);
        assertEq(anchor.count(ID, true), 0);
        if (caller != ALICE) {
            vm.prank(caller);
            vm.expectRevert(Anchor.NotOwner.selector);
            anchor.anchorAsOwner(ID, record);
        }
    }
}
