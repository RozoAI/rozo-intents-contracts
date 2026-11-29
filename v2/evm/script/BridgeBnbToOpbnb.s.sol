// SPDX-License-Identifier: BSD-2-Clause
pragma solidity 0.8.20;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";

interface IL1StandardBridge {
    function depositETH(uint32 minGasLimit, bytes calldata extraData) external payable;
    function messenger() external view returns (address);
    function OTHER_BRIDGE() external view returns (address);
}

interface IL1Messenger {
    function PORTAL() external view returns (address);
}

/**
 * @title BridgeBnbToOpbnb
 * @notice Deposits native BNB from BSC (56) to the SAME address on opBNB (204) through the official opBNB
 *         L1StandardBridge proxy with `depositETH(minGasLimit, "")`, which credits msg.sender on L2 (the bridge's
 *         onlyEOA modifier also forbids contract callers). Amount from BRIDGE_AMOUNT_WEI; key only from
 *         DEPLOYER_PRIVATE_KEY. Broadcast only when MAINNET_CHAIN_ID == 56 == eth_chainId.
 *         Addresses verified 2026-11-29: docs.bnbchain.org opBNB protocol addresses page (Proxy__OVM_L1StandardBridge,
 *         OptimismPortalProxy, Proxy__OVM_L1CrossDomainMessenger) and on chain (opBNB L2StandardBridge 0x4200…0010
 *         OTHER_BRIDGE() == L1 bridge; L2 messenger OTHER_MESSENGER() == L1 messenger; L1 messenger PORTAL() == portal;
 *         L1 bridge EIP-1967 implementation = docs' L1StandardBridge 0x6df37de5…c403).
 */
contract BridgeBnbToOpbnb is Script {
    address public constant L1_BRIDGE = 0xF05F0e4362859c3331Cb9395CBC201E3Fa6757Ea;
    address public constant L1_MESSENGER = 0xd95D508f13f7029CCF0fb61984d5dfD11b879c4f;
    address public constant PORTAL = 0x1876EA7702C0ad0C6A2ae6036DE7733edfBca519;
    address public constant L2_BRIDGE = 0x4200000000000000000000000000000000000010;
    uint32 public constant MIN_GAS_LIMIT = 200_000;

    function _rpcChainId() internal returns (uint256 id) {
        bytes memory raw = vm.rpc("eth_chainId", "[]");
        for (uint256 i; i < raw.length; i++) {
            id = (id << 8) | uint8(raw[i]);
        }
        require(id == block.chainid, "eth_chainId differs from EVM chain id");
    }

    function run() external {
        uint256 chainId = _rpcChainId();
        require(chainId == 56, "not BSC mainnet");
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (broadcasting) require(vm.envOr("MAINNET_CHAIN_ID", uint256(0)) == 56, "MAINNET_CHAIN_ID must be 56");

        require(L1_BRIDGE.code.length != 0, "L1 bridge has no code");
        require(IL1StandardBridge(L1_BRIDGE).messenger() == L1_MESSENGER, "bridge messenger mismatch");
        require(IL1StandardBridge(L1_BRIDGE).OTHER_BRIDGE() == L2_BRIDGE, "bridge OTHER_BRIDGE mismatch");
        require(IL1Messenger(L1_MESSENGER).PORTAL() == PORTAL, "messenger portal mismatch");

        uint256 amount = vm.envUint("BRIDGE_AMOUNT_WEI");
        require(amount > 0, "BRIDGE_AMOUNT_WEI is zero");
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address sender = vm.addr(pk);
        console2.log("sender (also the opBNB recipient)", sender);
        console2.log("amount wei", amount);
        console2.log("sender BSC balance wei", sender.balance);

        vm.startBroadcast(pk);
        IL1StandardBridge(L1_BRIDGE).depositETH{ value: amount }(MIN_GAS_LIMIT, "");
        vm.stopBroadcast();
    }
}
