// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IHyperCoreOracle
/// @notice Reads live Hyperliquid prices via the HyperCore read-precompiles exposed on Elysium.
///         The treasury values its Hyperliquid-oriented holdings through this, so NAV is marked from
///         HyperCore's own book rather than a trusted off-chain oracle — the Uniswap v4 pool that
///         tracks the token's NAV then reads the same source.
///
/// On mainnet this is backed by the precompile adapter at the HyperCore oracle address; in tests a
/// mock stands in. `markPx` returns the price of an asset index scaled to 1e18 (quote per unit).
interface IHyperCoreOracle {
    function markPx(uint32 assetIndex) external view returns (uint256 priceWad);
}
