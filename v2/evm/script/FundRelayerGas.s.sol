// SPDX-License-Identifier: BSD-2-Clause
pragma solidity 0.8.20;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";

/**
 * @title FundRelayerGas
 * @notice Sends native BNB on opBNB (204) from DEPLOYER_PRIVATE_KEY to the hard-coded production flush relayer, topping
 *         its balance up to at most CAP. No recipient parameter. FUND_AMOUNT_WEI (<= CAP) is the requested target;
 *         the sent amount is min(target - relayer balance, signer balance - SIGNER_FLOOR). Broadcast only when
 *         MAINNET_CHAIN_ID == 204 == eth_chainId.
 */
contract FundRelayerGas is Script {
    address public constant RELAYER = 0x14d49bD316F4E664FC790996591f5dD8B060AB04;
    address public constant OLD_COMPROMISED_RELAYER = 0x37C11340cfB514913664C76ca43a4570C7c5e93B;
    uint256 public constant CAP = 300_000_000_000_000; // 0.0003 BNB
    uint256 public constant SIGNER_FLOOR = 500_000_000_000_000; // 0.0005 BNB stays with the signer
    uint256 public constant GAS_RESERVE = 21_000 * 100_000_000; // 21k gas at 0.1 gwei (opBNB runs ~0.001 gwei)

    function _rpcChainId() internal returns (uint256 id) {
        bytes memory raw = vm.rpc("eth_chainId", "[]");
        for (uint256 i; i < raw.length; i++) {
            id = (id << 8) | uint8(raw[i]);
        }
        require(id == block.chainid, "eth_chainId differs from EVM chain id");
    }

    function run() external {
        require(RELAYER != OLD_COMPROMISED_RELAYER, "recipient is the compromised relayer");
        require(_rpcChainId() == 204, "not opBNB mainnet");
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (broadcasting) require(vm.envOr("MAINNET_CHAIN_ID", uint256(0)) == 204, "MAINNET_CHAIN_ID must be 204");

        uint256 target = vm.envOr("FUND_AMOUNT_WEI", CAP);
        require(target > 0 && target <= CAP, "FUND_AMOUNT_WEI must be in (0, 0.0003 BNB]");
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address signer = vm.addr(pk);
        require(signer != RELAYER, "signer is the relayer");

        uint256 rBefore = RELAYER.balance;
        console2.log("relayer balance before", rBefore);
        console2.log("signer balance before ", signer.balance);
        if (rBefore >= target) {
            console2.log("relayer already funded to target, skipped");
            return;
        }
        uint256 amount = target - rBefore;
        uint256 spendable = signer.balance > SIGNER_FLOOR + GAS_RESERVE ? signer.balance - SIGNER_FLOOR - GAS_RESERVE : 0;
        if (amount > spendable) amount = spendable; // reduce so the signer keeps SIGNER_FLOOR
        // Cumulative cap across runs: the wrapper passes CAP minus what earlier broadcasts from this checkout sent.
        uint256 maxSend = vm.envOr("FUND_MAX_SEND_WEI", CAP);
        require(maxSend <= CAP, "FUND_MAX_SEND_WEI above cap");
        if (amount > maxSend) amount = maxSend;
        require(amount > 0, "signer cannot spare anything above the 0.0005 BNB floor");
        console2.log("sending wei", amount);

        vm.startBroadcast(pk);
        (bool ok,) = payable(RELAYER).call{ value: amount }("");
        require(ok, "transfer failed");
        vm.stopBroadcast();

        require(RELAYER.balance <= CAP, "relayer balance above cap after send");
        console2.log("relayer balance after ", RELAYER.balance);
    }
}
