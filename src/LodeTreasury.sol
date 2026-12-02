// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "./interfaces/IERC20.sol";
import {IHyperCoreOracle} from "./interfaces/IHyperCoreOracle.sol";

interface ILode {
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
    function totalSupply() external view returns (uint256);
}

/// @title LodeTreasury — a (3,3) with a Hyperliquid-oriented, NAV-tracked treasury
/// @notice Holds a reserve asset plus Hyperliquid-oriented holdings priced live via HyperCore
///         precompiles, and defines $LODE's net asset value from them. Anyone can:
///           - **mint** $LODE by depositing the reserve asset at `backing × (1 + premium)`, or
///           - **redeem** $LODE for `backing` of the reserve asset (the floor).
///         The mint premium stays in the treasury, so backing-per-token only ratchets **up** as
///         people mint — the reflexive (3,3) accrual. Because mint and redeem both quote off NAV, a
///         Uniswap v4 pool is kept pegged to NAV by arbitrage: its price can't drift below the
///         redeem floor or above the mint ceiling, so the pool "tracks NAV through the precompiles"
///         the treasury reads.
///
/// NAV is marked from HyperCore's book, not a trusted feed. Redemptions settle against idle reserve;
/// when capital is deployed into Hyperliquid positions, the keeper returns it to fund the queue.
contract LodeTreasury {
    struct Holding {
        uint32 index; // HyperCore asset index
        uint256 qty; // quantity held (wad)
    }

    IERC20 public immutable reserveAsset;
    ILode public immutable token; // $LODE
    IHyperCoreOracle public oracle;

    address public owner;
    address public keeper;
    address public bridge;
    uint16 public premiumBps; // mint premium over backing (accretes to the treasury)

    Holding[] public holdings;
    mapping(uint32 => uint256) private _holdingPos; // index => 1-based position in `holdings`

    mapping(address => uint256) public pendingRedemption;
    uint256 public totalPending;

    event Minted(address indexed to, uint256 reserveIn, uint256 blstOut, uint256 backingPerToken);
    event RedeemRequested(address indexed to, uint256 blstIn, uint256 reserveOut);
    event Claimed(address indexed user, uint256 amount);
    event HoldingSet(uint32 indexed index, uint256 qty);
    event ReserveDeployed(uint256 amount);
    event ReserveReturned(uint256 amount);
    event OracleSet(address indexed oracle);
    event PremiumSet(uint16 bps);
    event KeeperSet(address indexed keeper);
    event BridgeSet(address indexed bridge);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error NotKeeper();
    error ZeroAddress();
    error ZeroAmount();
    error NothingPending();
    error NoLiquidity();
    error TransferFailed();
    error BadPremium();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyKeeper() {
        if (msg.sender != keeper) revert NotKeeper();
        _;
    }

    constructor(
        address reserveAsset_,
        address token_,
        address oracle_,
        address owner_,
        address keeper_,
        address bridge_,
        uint16 premiumBps_
    ) {
        if (reserveAsset_ == address(0) || token_ == address(0) || oracle_ == address(0) || owner_ == address(0)) {
            revert ZeroAddress();
        }
        if (premiumBps_ > 2000) revert BadPremium(); // cap premium at 20%
        reserveAsset = IERC20(reserveAsset_);
        token = ILode(token_);
        oracle = IHyperCoreOracle(oracle_);
        owner = owner_;
        keeper = keeper_;
        bridge = bridge_;
        premiumBps = premiumBps_;
        emit OwnershipTransferred(address(0), owner_);
    }

    // --------------------------------------------------------------- NAV

    /// @notice Treasury net asset value in reserve-asset units: idle reserve + Hyperliquid holdings
    ///         priced via the HyperCore precompiles.
    function nav() public view returns (uint256 total) {
        uint256 bal = reserveAsset.balanceOf(address(this));
        total = bal > totalPending ? bal - totalPending : 0;
        uint256 n = holdings.length;
        for (uint256 i; i < n; ++i) {
            Holding storage h = holdings[i];
            if (h.qty == 0) continue;
            total += (h.qty * oracle.markPx(h.index)) / 1e18;
        }
    }

    /// @notice Reserve-asset backing per $LODE (the redeem floor), scaled to 1e18.
    function backingPerToken() public view returns (uint256) {
        uint256 supply = token.totalSupply();
        if (supply == 0) return 1e18;
        return (nav() * 1e18) / supply;
    }

    function idleReserve() public view returns (uint256) {
        uint256 bal = reserveAsset.balanceOf(address(this));
        return bal > totalPending ? bal - totalPending : 0;
    }

    // --------------------------------------------------------------- mint / redeem

    /// @notice Deposit `reserveIn` of the reserve asset and mint $LODE at `backing × (1 + premium)`.
    function mint(uint256 reserveIn, address to) external returns (uint256 blstOut) {
        if (reserveIn == 0) revert ZeroAmount();
        uint256 supply = token.totalSupply();
        uint256 bpt = supply == 0 ? 1e18 : backingPerToken(); // measured before the deposit

        if (!reserveAsset.transferFrom(msg.sender, address(this), reserveIn)) revert TransferFailed();

        if (supply == 0) {
            blstOut = reserveIn; // bootstrap 1:1, backing starts at 1e18
        } else {
            uint256 mintPrice = (bpt * (10_000 + premiumBps)) / 10_000;
            blstOut = (reserveIn * 1e18) / mintPrice;
        }
        if (blstOut == 0) revert ZeroAmount();
        token.mint(to, blstOut);
        emit Minted(to, reserveIn, blstOut, bpt);
    }

    /// @notice Burn `blstIn` $LODE and queue a redemption for `backing` of the reserve asset.
    function redeem(uint256 blstIn, address to) external returns (uint256 reserveOut) {
        if (blstIn == 0) revert ZeroAmount();
        uint256 bpt = backingPerToken();
        reserveOut = (blstIn * bpt) / 1e18;
        token.burn(msg.sender, blstIn); // reverts if caller lacks balance
        pendingRedemption[to] += reserveOut;
        totalPending += reserveOut;
        emit RedeemRequested(to, blstIn, reserveOut);
    }

    /// @notice Pay out a queued redemption from idle reserve.
    function claim() external returns (uint256 paid) {
        uint256 owed = pendingRedemption[msg.sender];
        if (owed == 0) revert NothingPending();
        uint256 bal = reserveAsset.balanceOf(address(this));
        paid = owed <= bal ? owed : bal;
        if (paid == 0) revert NoLiquidity();
        pendingRedemption[msg.sender] = owed - paid;
        totalPending -= paid;
        if (!reserveAsset.transfer(msg.sender, paid)) revert TransferFailed();
        emit Claimed(msg.sender, paid);
    }

    // --------------------------------------------------------------- keeper (treasury ops)

    /// @notice Report the treasury's Hyperliquid holding of `index` (set to 0 to clear). Priced by
    ///         the precompile oracle into NAV.
    function setHolding(uint32 index, uint256 qty) external onlyKeeper {
        uint256 pos = _holdingPos[index];
        if (pos == 0) {
            holdings.push(Holding({index: index, qty: qty}));
            _holdingPos[index] = holdings.length;
        } else {
            holdings[pos - 1].qty = qty;
        }
        emit HoldingSet(index, qty);
    }

    /// @notice Move idle reserve to the bridge to open Hyperliquid positions (then {setHolding}).
    function deployReserve(uint256 amount) external onlyKeeper {
        if (bridge == address(0)) revert ZeroAddress();
        if (amount > idleReserve()) revert NoLiquidity();
        if (!reserveAsset.transfer(bridge, amount)) revert TransferFailed();
        emit ReserveDeployed(amount);
    }

    /// @notice Return reserve from `from` (the bridge) so redemptions can be claimed.
    function returnReserve(address from, uint256 amount) external onlyKeeper {
        if (!reserveAsset.transferFrom(from, address(this), amount)) revert TransferFailed();
        emit ReserveReturned(amount);
    }

    function holdingCount() external view returns (uint256) {
        return holdings.length;
    }

    // --------------------------------------------------------------- admin

    function setOracle(address o) external onlyOwner {
        if (o == address(0)) revert ZeroAddress();
        oracle = IHyperCoreOracle(o);
        emit OracleSet(o);
    }

    function setPremium(uint16 bps) external onlyOwner {
        if (bps > 2000) revert BadPremium();
        premiumBps = bps;
        emit PremiumSet(bps);
    }

    function setKeeper(address k) external onlyOwner {
        if (k == address(0)) revert ZeroAddress();
        keeper = k;
        emit KeeperSet(k);
    }

    function setBridge(address b) external onlyOwner {
        bridge = b;
        emit BridgeSet(b);
    }

    function transferOwnership(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, to);
        owner = to;
    }
}
