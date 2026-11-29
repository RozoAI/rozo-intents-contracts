// SPDX-License-Identifier: BSD-2-Clause
pragma solidity 0.8.20;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";

interface IERC20T {
    function balanceOf(address) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

/**
 * @title SendTestUsdtOpbnb
 * @notice Transfers opBNB USDT (18 decimals) from DEPLOYER_PRIVATE_KEY to SEND_TO, at most SEND_MAX_WEI (the wrapper
 *         passes min(0.2 USDT, cumulative remainder)). Broadcast only when MAINNET_CHAIN_ID == 204 == eth_chainId.
 */
contract SendTestUsdtOpbnb is Script {
    address public constant USDT = 0x9e5AAC1Ba1a2e6aEd6b32689DFcF62A509Ca96f3;
    uint256 public constant PER_RUN_CAP = 200_000_000_000_000_000; // 0.2 USDT

    function _rpcChainId() internal returns (uint256 id) {
        bytes memory raw = vm.rpc("eth_chainId", "[]");
        for (uint256 i; i < raw.length; i++) {
            id = (id << 8) | uint8(raw[i]);
        }
        require(id == block.chainid, "eth_chainId differs from EVM chain id");
    }

    function run() external {
        require(_rpcChainId() == 204, "not opBNB mainnet");
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (broadcasting) require(vm.envOr("MAINNET_CHAIN_ID", uint256(0)) == 204, "MAINNET_CHAIN_ID must be 204");

        address to = vm.envAddress("SEND_TO");
        uint256 amount = vm.envUint("SEND_AMOUNT_WEI");
        uint256 maxSend = vm.envUint("SEND_MAX_WEI");
        require(maxSend <= PER_RUN_CAP, "SEND_MAX_WEI above 0.2 USDT");
        require(amount > 0 && amount <= maxSend, "amount outside (0, SEND_MAX_WEI]");
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address signer = vm.addr(pk);
        require(to != address(0) && to != signer && to != USDT, "bad recipient");
        require(IERC20T(USDT).balanceOf(signer) >= amount, "signer USDT balance too low");

        uint256 before = IERC20T(USDT).balanceOf(to);
        vm.startBroadcast(pk);
        require(IERC20T(USDT).transfer(to, amount), "transfer returned false");
        vm.stopBroadcast();
        require(IERC20T(USDT).balanceOf(to) - before == amount, "recipient did not receive the exact amount");
        console2.log("sent", amount);
        console2.log("to", to);
    }
}
