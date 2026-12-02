// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {LodeToken} from "../src/LodeToken.sol";
import {LodeTreasury} from "../src/LodeTreasury.sol";
import {IHyperCoreOracle} from "../src/interfaces/IHyperCoreOracle.sol";

contract MockOracle is IHyperCoreOracle {
    mapping(uint32 => uint256) public px;

    function setPx(uint32 index, uint256 p) external {
        px[index] = p;
    }

    function markPx(uint32 index) external view returns (uint256) {
        return px[index];
    }
}

contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        uint256 al = allowance[f][msg.sender];
        if (al != type(uint256).max) allowance[f][msg.sender] = al - a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }
}

contract LodeTest is Test {
    MockERC20 reserve;
    MockOracle oracle;
    LodeToken blst;
    LodeTreasury treasury;

    address keeper = address(0x2);
    address bridge = address(0x3);
    address alice = address(0xA1);
    address bob = address(0xB0B);

    function setUp() public {
        reserve = new MockERC20();
        oracle = new MockOracle();
        blst = new LodeToken(address(this));
        treasury = new LodeTreasury(
            address(reserve), address(blst), address(oracle), address(this), keeper, bridge, 500 // 5% premium
        );
        blst.setTreasury(address(treasury));

        reserve.mint(alice, 1_000_000e18);
        reserve.mint(bob, 1_000_000e18);
        reserve.mint(bridge, 1_000_000e18);
        vm.prank(bridge);
        reserve.approve(address(treasury), type(uint256).max);
    }

    function _mint(address who, uint256 amt) internal returns (uint256 out) {
        vm.startPrank(who);
        reserve.approve(address(treasury), type(uint256).max);
        out = treasury.mint(amt, who);
        vm.stopPrank();
    }

    function test_BootstrapMintOneToOne() public {
        uint256 out = _mint(alice, 1000e18);
        assertEq(out, 1000e18);
        assertEq(blst.totalSupply(), 1000e18);
        assertEq(treasury.nav(), 1000e18);
        assertEq(treasury.backingPerToken(), 1e18);
    }

    function test_PremiumAccretesBackingToHolders() public {
        _mint(alice, 1000e18); // 1000 LODE, backing 1.0
        uint256 bobOut = _mint(bob, 1050e18); // pays 1050 reserve at 1.05 price -> 1000 LODE
        assertEq(bobOut, 1000e18);
        // treasury now holds 2050 reserve against 2000 LODE -> backing 1.025
        assertEq(treasury.nav(), 2050e18);
        assertEq(treasury.backingPerToken(), 1.025e18);
    }

    function test_NavTracksHyperCorePriceViaPrecompile() public {
        _mint(alice, 1000e18); // idle 1000, supply 1000
        // deploy 400 reserve to the bridge, open a HyperCore position worth 400 (200 units @ px 2)
        vm.prank(keeper);
        treasury.deployReserve(400e18);
        oracle.setPx(1, 2e18);
        vm.prank(keeper);
        treasury.setHolding(1, 200e18);
        assertEq(treasury.nav(), 1000e18); // 600 idle + 400 holding
        assertEq(treasury.backingPerToken(), 1e18);

        // HyperCore price rises 2 -> 3: holding now worth 600, NAV 1200, backing 1.2
        oracle.setPx(1, 3e18);
        assertEq(treasury.nav(), 1200e18);
        assertEq(treasury.backingPerToken(), 1.2e18);

        // and falls to 1: holding worth 200, NAV 800, backing 0.8
        oracle.setPx(1, 1e18);
        assertEq(treasury.nav(), 800e18);
        assertEq(treasury.backingPerToken(), 0.8e18);
    }

    function test_RedeemAtBackingFloorAndClaim() public {
        _mint(alice, 1000e18);
        _mint(bob, 1050e18); // backing now 1.025, idle 2050

        uint256 before = reserve.balanceOf(alice);
        vm.prank(alice);
        uint256 out = treasury.redeem(1000e18, alice); // 1000 * 1.025 = 1025
        assertEq(out, 1025e18);
        assertEq(blst.totalSupply(), 1000e18);

        vm.prank(alice);
        uint256 paid = treasury.claim();
        assertEq(paid, 1025e18);
        assertEq(reserve.balanceOf(alice) - before, 1025e18);
    }

    function test_RedemptionQueueWhenReserveDeployed() public {
        _mint(alice, 1000e18);
        vm.prank(keeper);
        treasury.deployReserve(1000e18); // all idle sent to bridge
        oracle.setPx(1, 1e18);
        vm.prank(keeper);
        treasury.setHolding(1, 1000e18); // NAV still 1000

        vm.prank(alice);
        treasury.redeem(1000e18, alice); // queued
        vm.prank(alice);
        vm.expectRevert(LodeTreasury.NoLiquidity.selector);
        treasury.claim();

        // keeper closes the position and returns reserve; claim settles
        vm.prank(keeper);
        treasury.returnReserve(bridge, 1000e18);
        vm.prank(alice);
        uint256 paid = treasury.claim();
        assertEq(paid, 1000e18);
    }

    function test_DeployCannotExceedIdle() public {
        _mint(alice, 1000e18);
        vm.prank(keeper);
        vm.expectRevert(LodeTreasury.NoLiquidity.selector);
        treasury.deployReserve(1001e18);
    }

    function test_OnlyKeeperTreasuryOps() public {
        _mint(alice, 1000e18);
        vm.prank(alice);
        vm.expectRevert(LodeTreasury.NotKeeper.selector);
        treasury.deployReserve(1e18);
        vm.prank(alice);
        vm.expectRevert(LodeTreasury.NotKeeper.selector);
        treasury.setHolding(1, 1e18);
    }

    function test_OnlyTreasuryMintsToken() public {
        vm.prank(alice);
        vm.expectRevert(LodeToken.NotTreasury.selector);
        blst.mint(alice, 1e18);
    }

    function test_PremiumCapEnforced() public {
        vm.expectRevert(LodeTreasury.BadPremium.selector);
        new LodeTreasury(
            address(reserve), address(blst), address(oracle), address(this), keeper, bridge, 2001
        );
    }
}
