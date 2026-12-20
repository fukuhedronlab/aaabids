// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IFaceToFace
/// @notice Interface for the "Face to Face" genesis/registry contract
///         (mainnet: 0x42348fA4F0f60a04dD9E7468650728fabAccC796).
/// @dev The sibling of the Artificial After All genesis (same artist, same architecture).
///      Used as the canonical on-chain source of truth for collection membership
///      (`isFace`) and the artist royalty recipient (`artist`). Pieces are individual
///      `Ownable` contracts created via CREATE (nonce 1..thisMany); only the first
///      `created()` of them exist at any time, because the collection mints over time.
interface IFaceToFace {
    /// @notice Returns true iff `addr` is a genuine "Face to Face" piece contract.
    function isFace(address addr) external view returns (bool);

    /// @notice The collection artist address (default royalty recipient).
    function artist() external view returns (address);

    /// @notice Final total supply of Faces (512).
    function thisMany() external view returns (uint256);

    /// @notice Primary mint price in wei.
    function thisMuch() external view returns (uint256);

    /// @notice How many Faces have been created so far (<= thisMany). Pieces exist only at
    ///         CREATE nonces 1..created(); the rest have no code yet.
    function created() external view returns (uint256);

    /// @notice The linked Artificial After All genesis contract.
    function artificialAfterAll() external view returns (address);
}
