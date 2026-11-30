// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";

import {ArgusRouter} from "../src/ArgusRouter.sol";
import {ArgusTreasury} from "../src/ArgusTreasury.sol";
import {EyesStaking} from "../src/EyesStaking.sol";

/// @title Deploy
/// @notice Deploys EyesStaking, ArgusTreasury and ArgusRouter on Elysium (chain 99901) and wires them.
/// @dev Env: PRIVATE_KEY (required), ARGUS_TOKEN (optional, set once), OWNER (optional final owner; ownership is
///      offered with Ownable2Step and must be accepted by OWNER with `acceptOwnership()` on each contract).
///
///      Dry run (no transactions):
///        forge script script/Deploy.s.sol --fork-url $ELYSIUM_RPC
///      Broadcast (lead only, after review):
///        forge script script/Deploy.s.sol --rpc-url $ELYSIUM_RPC --broadcast --slow
///
///      A broadcast writes deployments/elysium.json; a dry run writes deployments/elysium.dryrun.json.
contract Deploy is Script {
    uint256 internal constant ELYSIUM_CHAIN_ID = 99901;
    address internal constant POOL_MANAGER = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;
    address internal constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    function run() external returns (EyesStaking staking, ArgusTreasury treasury, ArgusRouter router) {
        require(block.chainid == ELYSIUM_CHAIN_ID, "Deploy: not Elysium");
        require(POOL_MANAGER.code.length != 0 && WHYPE.code.length != 0, "Deploy: missing core contracts");
        if (PERMIT2.code.length == 0) console2.log("note: Permit2 not deployed; swapExactInWithPermit2 unusable");

        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address argus = vm.envOr("ARGUS_TOKEN", address(0));
        address finalOwner = vm.envOr("OWNER", address(0));

        vm.startBroadcast(pk);
        staking = new EyesStaking(deployer);
        treasury = new ArgusTreasury(deployer, WHYPE, staking);
        router = new ArgusRouter(deployer, IPoolManager(POOL_MANAGER), WHYPE, PERMIT2, address(treasury), staking);
        treasury.setRouter(address(router));
        if (argus != address(0)) {
            staking.setArgusToken(argus);
            treasury.setArgusToken(argus);
        }
        if (finalOwner != address(0) && finalOwner != deployer) {
            staking.transferOwnership(finalOwner);
            treasury.transferOwnership(finalOwner);
            router.transferOwnership(finalOwner);
        }
        vm.stopBroadcast();

        // Post-deploy wiring checks.
        require(router.treasury() == address(treasury), "wiring: treasury");
        require(address(router.staking()) == address(staking), "wiring: staking");
        require(address(treasury.router()) == address(router), "wiring: router");
        require(address(treasury.staking()) == address(staking), "wiring: treasury staking");
        require(address(router.poolManager()) == POOL_MANAGER && router.WHYPE() == WHYPE, "wiring: core");

        string memory k = "argus";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "block", block.number);
        vm.serializeAddress(k, "deployer", deployer);
        vm.serializeAddress(k, "pendingOwner", finalOwner);
        vm.serializeAddress(k, "poolManager", POOL_MANAGER);
        vm.serializeAddress(k, "whype", WHYPE);
        vm.serializeAddress(k, "permit2", PERMIT2);
        vm.serializeAddress(k, "argusToken", argus);
        vm.serializeAddress(k, "EyesStaking", address(staking));
        vm.serializeAddress(k, "ArgusTreasury", address(treasury));
        string memory json = vm.serializeAddress(k, "ArgusRouter", address(router));
        bool live = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        string memory path = live ? "deployments/elysium.json" : "deployments/elysium.dryrun.json";
        vm.writeJson(json, path);

        console2.log("EyesStaking   ", address(staking));
        console2.log("ArgusTreasury ", address(treasury));
        console2.log("ArgusRouter   ", address(router));
        console2.log("written to    ", path);
    }
}
