// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {RebaseToken} from "../src/RebaseToken.sol";
import {Vault} from "../src/Vault.sol";
import {IRebaseToken} from "../src/Interfaces/IRebaseToken.sol";

contract DeployRebaseTokenAndVault is Script {
    function run() external returns (RebaseToken, Vault) {
        vm.startBroadcast();

        // 1. Deploy RebaseToken (deployer becomes owner)
        RebaseToken rebaseToken = new RebaseToken();

        // 2. Deploy Vault with RebaseToken address
        Vault vault = new Vault(IRebaseToken(address(rebaseToken)));

        // 3. Grant mint and burn role to the Vault
        rebaseToken.grantMintAndBurnRole(address(vault));

        vm.stopBroadcast();

        return (rebaseToken, vault);
    }
}
