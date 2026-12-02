// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// Minimal interfaces of the Aero (Slipstream) contracts on Base that the guard talks to.
/// Signatures taken from the verified ABIs of the position manager
/// 0x4857DB576eE0e45F10525eC59527BfD10beeC60b and a CL gauge (Nov 2026).

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

interface INonfungiblePositionManager {
    struct MintParams {
        address token0;
        address token1;
        int24 tickSpacing;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
        uint160 sqrtPriceX96;
    }

    struct DecreaseLiquidityParams {
        uint256 tokenId;
        uint128 liquidity;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
    }

    struct IncreaseLiquidityParams {
        uint256 tokenId;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
    }

    struct CollectParams {
        uint256 tokenId;
        address recipient;
        uint128 amount0Max;
        uint128 amount1Max;
    }

    function factory() external view returns (address);
    function ownerOf(uint256 tokenId) external view returns (address);
    function approve(address to, uint256 tokenId) external;
    function transferFrom(address from, address to, uint256 tokenId) external;
    function safeTransferFrom(address from, address to, uint256 tokenId) external;

    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96 nonce,
            address operator,
            address token0,
            address token1,
            int24 tickSpacing,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        );

    function mint(MintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);

    function decreaseLiquidity(DecreaseLiquidityParams calldata params)
        external
        payable
        returns (uint256 amount0, uint256 amount1);

    function collect(CollectParams calldata params) external payable returns (uint256 amount0, uint256 amount1);

    function increaseLiquidity(IncreaseLiquidityParams calldata params)
        external
        payable
        returns (uint128 liquidity, uint256 amount0, uint256 amount1);
}

interface ICLFactory {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

interface ICLPool {
    function gauge() external view returns (address);
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function tickSpacing() external view returns (int24);
    /// Liquidity in range at the current price.
    function liquidity() external view returns (uint128);
    /// AERO paid so far per unit of in-range staked liquidity, X128.
    function rewardGrowthGlobalX128() external view returns (uint256);
    /// The pool brings rewardGrowthGlobalX128 up to date only when it is touched (swaps, liquidity
    /// changes, the gauge). What has accrued since is the gauge's unsettled reward share
    /// (ILeafVoter.projectedCumulativeRewardShare − ICLGauge.lastCumulativeRewardShare).
    function stakedLiquidity() external view returns (uint128);
    function lastUpdated() external view returns (uint48);
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            bool unlocked
        );
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
}

/// Aero's Slipstream SugarHelper on Base (0x0AD09A66af0154a84e86F761313d02d0abB6edd5):
/// position maths done by Aero's own deployed code.
interface ISugarHelper {
    function principal(address positionManager, uint256 tokenId, uint160 sqrtRatioX96)
        external
        view
        returns (uint256 amount0, uint256 amount1);
    function fees(address positionManager, uint256 tokenId) external view returns (uint256 amount0, uint256 amount1);
    function getSqrtRatioAtTick(int24 tick) external pure returns (uint160 sqrtRatioX96);
}

interface ICLGauge {
    function deposit(uint256 tokenId) external;
    function withdraw(uint256 tokenId) external;
    function claimEmissions(address account, address recipient, uint256[] calldata tokenIds) external;
    function earned(address account, uint256[] calldata tokenIds) external view returns (uint256);
    function stakedContains(address depositor, uint256 tokenId) external view returns (bool);
    /// The LeafVoter that settles this gauge's emissions.
    function voter() external view returns (address);
    /// Cumulative reward share the gauge has settled into its pool so far (AERO, 1e18).
    function lastCumulativeRewardShare() external view returns (uint256);
    /// Block of the position's latest deposit: rewards claimed before depositBlock + minStakeBlocks are forfeited.
    function depositBlock(uint256 tokenId) external view returns (uint256);
    /// AERO the gauge owes an account (not a position) after a mint that failed on withdraw.
    function deferredEmissions(address account) external view returns (uint256);
    function gaugeFactory() external view returns (address);
}

/// Aero's CL gauge factory: the early-unstake penalty of each gauge.
interface ICLGaugeFactory {
    /// minStakeBlocks: blocks after a deposit during which claimed rewards lose penaltyRate / 1e6.
    function effectivePenaltyConfig(address gauge) external view returns (uint256 minStakeBlocks, uint256 penaltyRate);
}

/// Aero's LeafVoter (CLGauge.voter()): what each gauge has accrued, settled or not.
interface ILeafVoter {
    /// Cumulative reward share the gauge would settle to if settled now; minus the gauge's
    /// lastCumulativeRewardShare it is the AERO accrued to the pool since its last settlement.
    function projectedCumulativeRewardShare(address gauge) external view returns (uint256);
}

/// Aero LeafVoter on Base (the gauge's `voter()`): a gauge gets emissions only once it is activated there.
interface IVoter {
    function isActivated(address gauge) external view returns (bool);
}
