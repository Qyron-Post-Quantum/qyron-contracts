// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

interface IERC8004Identity {
    function ownerOf(uint256 agentId) external view returns (address);
    function getAgentWallet(uint256 agentId) external view returns (address);
}

/// @title QyronPassportAnchor: append-only evidence log for ERC-8004 agent credentials
/// @notice Stores evidence only. It verifies no post-quantum signature and is NOT an authorization source:
///         an off-chain resolver decides which records are valid. No admin, upgrade, custody or external action.
/// @dev Experimental and unaudited. Spec: docs/PASSPORT_ANCHOR_SPEC.md; TypeScript mirror of the lane head:
///      packages/crypto/src/passport/encoding.ts.
contract QyronPassportAnchor {
    uint256 public constant MAX_RECORD_SIZE = 8192;
    address public immutable identityRegistry;

    mapping(uint256 agentId => mapping(bool ownerLane => uint256)) public count;
    mapping(uint256 agentId => mapping(bool ownerLane => bytes32)) public head;

    event Anchored(
        uint256 indexed agentId,
        bool indexed ownerLane,
        address indexed sender,
        uint256 index,
        address owner,
        address agentWallet,
        uint64 timestamp,
        bytes32 head,
        bytes record
    );

    error InvalidRegistry();
    error NotOwner();
    error InvalidRecordSize();

    constructor(address registry) {
        if (registry.code.length == 0) revert InvalidRegistry();
        identityRegistry = registry;
    }

    /// @notice Anchor as the current ERC-8004 owner.
    function anchorAsOwner(uint256 agentId, bytes calldata record) external {
        address owner = IERC8004Identity(identityRegistry).ownerOf(agentId);
        if (owner != msg.sender) revert NotOwner();
        _anchor(agentId, true, owner, record);
    }

    /// @notice Anchor evidence as anyone. The sender gains no trust from this.
    function anchorAsRelay(uint256 agentId, bytes calldata record) external {
        // ownerOf reverts for an agent that does not exist.
        _anchor(agentId, false, IERC8004Identity(identityRegistry).ownerOf(agentId), record);
    }

    function _anchor(uint256 agentId, bool ownerLane, address owner, bytes calldata record) private {
        if (record.length == 0 || record.length > MAX_RECORD_SIZE) revert InvalidRecordSize();
        address wallet = IERC8004Identity(identityRegistry).getAgentWallet(agentId);
        uint256 index = count[agentId][ownerLane]++;
        uint64 ts = uint64(block.timestamp);
        // block.number is deliberately absent: on this chain it is the parent chain's block.
        bytes32 next = keccak256(
            abi.encode(
                head[agentId][ownerLane],
                block.chainid,
                address(this),
                agentId,
                ownerLane,
                index,
                msg.sender,
                owner,
                wallet,
                ts,
                keccak256(record)
            )
        );
        head[agentId][ownerLane] = next;
        emit Anchored(agentId, ownerLane, msg.sender, index, owner, wallet, ts, next, record);
    }
}
