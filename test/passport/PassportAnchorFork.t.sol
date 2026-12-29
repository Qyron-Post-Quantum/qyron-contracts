// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm, console2} from "forge-std/Test.sol";
import {QyronPassportAnchor as Anchor} from "../../src/passport/QyronPassportAnchor.sol";

interface IRegistry {
    function register(string calldata uri) external returns (uint256);
    function ownerOf(uint256 id) external view returns (address);
    function getAgentWallet(uint256 id) external view returns (address);
    function transferFrom(address from, address to, uint256 id) external;
    function unsetAgentWallet(uint256 id) external;
}

interface ISafeFactory {
    function createProxyWithNonce(address singleton, bytes calldata init, uint256 salt) external returns (address);
}

interface ISafe {
    function setup(address[] calldata, uint256, address, bytes calldata, address, address, uint256, address payable) external;
    function execTransaction(address, uint256, bytes calldata, uint8, uint256, uint256, uint256, address, address payable, bytes calldata)
        external payable returns (bool);
}

/// The anchor against the REAL ERC-8004 registry on an in-memory fork of Robinhood Chain, with synthetic accounts.
/// Nothing is broadcast. Opt-in, otherwise SKIPPED:
///   QYRON_FORK_RPC=https://rpc.mainnet.chain.robinhood.com forge test --match-contract PassportAnchorFork -vv
contract PassportAnchorForkTest is Test {
    IRegistry internal constant REG = IRegistry(0x8004A169FB4a3325136EB29fA0ceB6D2e539a432);
    address internal constant IMPL = 0x7274e874CA62410a93Bd8bf61c69d8045E399c02;
    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant TRANSFER = keccak256("Transfer(address,address,uint256)");
    bytes32 internal constant METADATA = keccak256("MetadataSet(uint256,string,string,bytes)");
    address internal alice = makeAddr("synthetic alice");
    address internal bob = makeAddr("synthetic bob");
    Anchor internal anchor;

    function setUp() public {
        string memory rpc = vm.envOr("QYRON_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        uint256 b = vm.envOr("QYRON_FORK_BLOCK", uint256(0));
        if (b == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, b);
        assertEq(block.chainid, 4663);
        assertEq(address(uint160(uint256(vm.load(address(REG), IMPL_SLOT)))), IMPL, "registry was upgraded: review it again");
        anchor = new Anchor(address(REG));
    }

    function _wallet(Vm.Log memory l) internal pure returns (address) {
        (string memory key, bytes memory v) = abi.decode(l.data, (string, bytes));
        assertEq(key, "agentWallet");
        return v.length == 0 ? address(0) : address(bytes20(v));
    }

    function test_fork_registry_event_order_matches_resolver() public {
        vm.recordLogs();
        vm.prank(alice);
        uint256 id = REG.register("data:,synthetic");
        Vm.Log[] memory l = vm.getRecordedLogs();
        assertEq(l[0].topics[0], TRANSFER); // mint first, wallet = owner
        assertEq(l[l.length - 1].topics[0], METADATA);
        assertEq(_wallet(l[l.length - 1]), alice);
        for (uint256 i; i < 2; ++i) { // the second transfer starts from an empty wallet
            (address from, address to) = i == 0 ? (alice, bob) : (bob, alice);
            vm.prank(from);
            REG.transferFrom(from, to, id);
            l = vm.getRecordedLogs();
            assertEq(l.length, 2); // wallet clear, then Transfer, with nothing between
            assertEq(l[0].topics[0], METADATA);
            assertEq(_wallet(l[0]), address(0));
            assertEq(l[1].topics[0], TRANSFER);
            assertEq(REG.getAgentWallet(id), address(0));
        }
    }

    function test_fork_owner_lane_follows_real_ownership() public {
        vm.startPrank(alice);
        uint256 id = REG.register("data:,synthetic");
        anchor.anchorAsOwner(id, hex"01");
        REG.transferFrom(alice, bob, id);
        vm.expectRevert(Anchor.NotOwner.selector);
        anchor.anchorAsOwner(id, hex"01");
        vm.stopPrank();
        vm.prank(bob);
        anchor.anchorAsOwner(id, hex"02");
        assertEq(anchor.count(id, true), 2);
        vm.expectRevert();
        anchor.anchorAsRelay(type(uint256).max, hex"01");
    }

    /// Safe v1.4.1 at its canonical address on this chain.
    function test_fork_real_safe_owner() public {
        address factory = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
        address singleton = 0x41675C099F32341bf84BFc5382aF534df5C7461a;
        if (factory.code.length == 0 || singleton.code.length == 0) vm.skip(true);
        address[] memory owners = new address[](1);
        owners[0] = alice;
        address safe = ISafeFactory(factory).createProxyWithNonce(
            singleton,
            abi.encodeCall(ISafe.setup, (owners, 1, address(0), "", address(0), address(0), 0, payable(address(0)))),
            uint256(keccak256("qyron passport test"))
        );
        vm.startPrank(alice);
        uint256 id = REG.register("data:,synthetic");
        REG.transferFrom(alice, safe, id);
        bytes memory approved = abi.encodePacked(bytes32(uint256(uint160(alice))), bytes32(0), uint8(1)); // caller is the Safe owner
        ISafe(safe).execTransaction(
            address(anchor), 0, abi.encodeCall(Anchor.anchorAsOwner, (id, hex"01")), 0, 0, 0, 0, address(0), payable(address(0)), approved
        );
        vm.stopPrank();
        assertEq(anchor.count(id, true), 1);
    }

    /// Read-only: the pilot identity is never written to.
    function test_fork_glacier_is_readable() public view {
        console2.log("agent 28725 owner", REG.ownerOf(28725));
        console2.log("agent 28725 wallet", REG.getAgentWallet(28725));
        assertNotEq(REG.ownerOf(28725), address(0));
    }
}
