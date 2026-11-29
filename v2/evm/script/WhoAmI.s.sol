// SPDX-License-Identifier: BSD-2-Clause
pragma solidity 0.8.20;

import { Script, console2 } from "forge-std/Script.sol";

/// @notice Prints the address of DEPLOYER_PRIVATE_KEY (read from the environment; the key is never logged).
///         No RPC, no transaction. Used by the shell wrappers to check EXPECTED_DEPLOYER without putting the key in argv.
contract WhoAmI is Script {
    function run() external view {
        console2.log("deployer-address", vm.addr(vm.envUint("DEPLOYER_PRIVATE_KEY")));
    }
}
