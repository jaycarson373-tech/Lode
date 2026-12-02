// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {LodeToken} from "../src/LodeToken.sol";
import {LodeTreasury} from "../src/LodeTreasury.sol";

/// @notice Deploys the Lode stack to Elysium: $LODE and the NAV-tracked treasury, and wires the
///         treasury as the token's sole minter. Set RESERVE (the reserve asset) and ORACLE (the
///         HyperCore precompile oracle adapter) via env; governance/keeper/bridge default to the
///         broadcasting account; premium defaults to 5%.
///
/// Usage:
///   export PRIVATE_KEY=0x... RESERVE=0x... ORACLE=0x...
///   forge script script/Deploy.s.sol --rpc-url elysium --broadcast --private-key $PRIVATE_KEY
contract DeployScript is Script {
    function run() external returns (LodeToken token, LodeTreasury treasury) {
        address gov = msg.sender;
        address reserve = vm.envAddress("RESERVE");
        address oracle = vm.envAddress("ORACLE");
        address keeper = vm.envOr("KEEPER", gov);
        address bridge = vm.envOr("BRIDGE", gov);
        uint16 premiumBps = uint16(vm.envOr("PREMIUM_BPS", uint256(500)));

        vm.startBroadcast();
        token = new LodeToken(gov);
        treasury = new LodeTreasury(reserve, address(token), oracle, gov, keeper, bridge, premiumBps);
        token.setTreasury(address(treasury));
        vm.stopBroadcast();

        console2.log("LodeToken ($LODE):", address(token));
        console2.log("LodeTreasury:", address(treasury));
        console2.log("Reserve:", reserve);
        console2.log("Oracle (HyperCore precompile):", oracle);
    }
}
