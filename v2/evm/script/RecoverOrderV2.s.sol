// SPDX-License-Identifier: BSD-2-Clause
pragma solidity 0.8.20;

import { console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { DeployV2 } from "./DeployV2.s.sol";
import { MPForwarderFactoryV2 } from "../src/MPForwarderFactoryV2.sol";
import { MPForwarderV2 } from "../src/MPForwarderV2.sol";
import { IERC20Minimal } from "../src/interface/IERC20Minimal.sol";

/**
 * @title RecoverOrderV2
 * @notice One-shot recovery of a customer payment sent to a V2 forwarder on a chain where F2 / P2 did not exist
 *         yet: deploy F2 (if missing), create P2 (if missing), then `cloneForwarderAndFlush(P2, salt, token)` so
 *         the payment lands on the hub. Entry point `recover()` (run with `--sig "recover()"`).
 *           RECOVER_SALT            order forwarder_salt (decimal or 0x uint256), required
 *           RECOVER_TOKEN           ERC-20 to flush (0x0 = native), required
 *           RECOVER_IS_USDT         no-bool token path (default false)
 *           RECOVER_EXPECT_CLONE    the order's forwarder_address, required; aborts if the derived clone differs
 *           RECOVER_EXPECT_AMOUNT   if non-zero, a non-empty clone must hold exactly this amount (token units)
 *           RECOVER_MIN_SENDER_WEI  if non-zero and there is work to do, the sender must hold at least this much
 *         Rails (inherited from DeployV2): eth_chainId from the RPC must match the EVM view; broadcast only to a
 *         mainnet named via MAINNET_CHAIN_ID; key only from DEPLOYER_PRIVATE_KEY; Nick's factory runtime checked;
 *         F2 / P2 must equal the frozen addresses and runtime hashes below; P2.destination() must be the hub, which
 *         is the only place `cloneForwarderAndFlush` can send funds. Idempotent: every step already on chain is
 *         skipped and a run with nothing to do sends no transaction.
 */
contract RecoverOrderV2 is DeployV2 {
    address public constant EXPECTED_F2 = 0xcfa4aff9A884F51997ceE2916b7D31aEE9aFb9f7;
    address public constant EXPECTED_P2 = 0x7E9b8B4662EBB74Ad488E8F69705A27Bfb6EcFD8;
    bytes32 public constant EXPECTED_F2_RUNTIME = 0x4a6726a2a9012bb4f1bfe84bf7c12edb0b0aebb5a343e657db54a806ff0564de;
    bytes32 public constant EXPECTED_P2_RUNTIME = 0x4c384edb455d22a16677307549341859f4a877b37fd6fa7928eed1c896d83641;

    struct Job {
        uint256 chainId;
        uint256 salt;
        address token;
        bool isUSDT;
        address clone;
        uint256 expectAmount;
        uint256 minSenderWei;
    }

    function _bal(address token, address who) internal view returns (uint256) {
        return token == address(0) ? who.balance : IERC20Minimal(token).balanceOf(who);
    }

    function _load() internal returns (Job memory j) {
        j.chainId = rpcChainId();
        verifyNicksFactory();
        require(predictFactory() == EXPECTED_F2, "predicted F2 differs from frozen F2");
        require(predictParent(EXPECTED_F2) == EXPECTED_P2, "predicted P2 differs from frozen P2");
        require(factoryRuntimeHash() == EXPECTED_F2_RUNTIME, "F2 runtime hash differs from frozen value");
        require(expectedParentRuntimeHash(EXPECTED_F2) == EXPECTED_P2_RUNTIME, "P2 runtime hash differs from frozen value");
        j.salt = vm.envUint("RECOVER_SALT");
        j.token = vm.envAddress("RECOVER_TOKEN");
        j.isUSDT = vm.envOr("RECOVER_IS_USDT", false);
        j.expectAmount = vm.envOr("RECOVER_EXPECT_AMOUNT", uint256(0));
        j.minSenderWei = vm.envOr("RECOVER_MIN_SENDER_WEI", uint256(0));
        j.clone = _cloneAddress(j.salt);
        require(j.clone == vm.envAddress("RECOVER_EXPECT_CLONE"), "clone address does not match RECOVER_EXPECT_CLONE");
    }

    /// @dev Same formula as MPForwarderFactoryV2.getCloneAddress, computed locally so it works before F2 exists.
    function _cloneAddress(uint256 salt) internal returns (address) {
        if (EXPECTED_F2.code.length != 0) return MPForwarderFactoryV2(EXPECTED_F2).getCloneAddress(EXPECTED_P2, salt);
        // F2 not deployed yet: derive through a simulation-only factory instance at the same bytecode, then
        // re-base the CREATE2 address onto EXPECTED_F2 (the clone init code depends only on the parent).
        MPForwarderFactoryV2 ref = new MPForwarderFactoryV2();
        address viaRef = ref.getCloneAddress(EXPECTED_P2, salt);
        bytes32 initHash = _initHashFromRef(address(ref), viaRef, salt);
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), EXPECTED_F2, bytes32(salt), initHash)))));
    }

    /// @dev Recovers the clone init-code hash by brute-checking the CREATE2 formula against the reference factory.
    ///      The clone init code is CLONE_PREFIX ‖ parent ‖ CLONE_SUFFIX (EIP-1167); read from the factory's runtime.
    function _initHashFromRef(address ref, address viaRef, uint256 salt) internal view returns (bytes32 h) {
        h = keccak256(
            abi.encodePacked(
                hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", EXPECTED_P2, hex"5af43d82803e903d91602b57fd5bf3"
            )
        );
        address check = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), ref, bytes32(salt), h)))));
        require(check == viaRef, "clone init code is not the expected EIP-1167 proxy");
    }

    function recover() external {
        Job memory j = _load();
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (broadcasting && !isBroadcastAllowed(j.chainId, vm.envOr("MAINNET_CHAIN_ID", uint256(0)))) {
            revert BroadcastNotAllowed(j.chainId);
        }

        bool needF2 = EXPECTED_F2.code.length == 0;
        bool needP2 = EXPECTED_P2.code.length == 0;
        uint256 cloneBefore = _bal(j.token, j.clone);
        if (j.expectAmount != 0 && cloneBefore != 0) require(cloneBefore == j.expectAmount, "clone balance differs from RECOVER_EXPECT_AMOUNT");
        uint256 hubBefore = _bal(j.token, HUB);

        console2.log("chainId            ", j.chainId);
        console2.log("broadcast          ", broadcasting);
        console2.log("F2 needs deploy    ", needF2);
        console2.log("P2 needs create    ", needP2);
        console2.log("clone              ", j.clone);
        console2.log("token              ", j.token);
        console2.log("clone balance      ", cloneBefore);
        console2.log("hub balance        ", hubBefore);

        if (!needF2 && !needP2 && cloneBefore == 0) {
            verifyParent(EXPECTED_F2, EXPECTED_P2, EXPECTED_P2_RUNTIME);
            console2.log("nothing to do: F2 and P2 deployed, clone empty");
            return;
        }

        uint256 pk = vm.envOr("DEPLOYER_PRIVATE_KEY", uint256(0));
        if (broadcasting) {
            if (pk == 0) revert MissingDeployerKey();
            requireArcFee(j.chainId);
        }
        if (pk != 0) {
            address sender = vm.addr(pk);
            console2.log("sender             ", sender);
            console2.log("sender balance wei ", sender.balance);
            if (j.minSenderWei != 0) require(sender.balance >= j.minSenderWei, "sender balance below RECOVER_MIN_SENDER_WEI");
            vm.startBroadcast(pk);
        }
        deployOrVerifyFactory();
        createOrVerifyParent(EXPECTED_F2, EXPECTED_P2_RUNTIME);
        if (cloneBefore != 0) MPForwarderFactoryV2(EXPECTED_F2).cloneForwarderAndFlush(EXPECTED_P2, j.salt, j.token, j.isUSDT);
        if (pk != 0) vm.stopBroadcast();

        require(keccak256(EXPECTED_F2.code) == EXPECTED_F2_RUNTIME, "F2 runtime mismatch after run");
        verifyParent(EXPECTED_F2, EXPECTED_P2, EXPECTED_P2_RUNTIME);
        require(_bal(j.token, j.clone) == 0, "clone not empty after run");
        require(_bal(j.token, HUB) - hubBefore == cloneBefore, "hub did not receive the full clone balance");
        console2.log("clone balance after", _bal(j.token, j.clone));
        console2.log("hub balance after  ", _bal(j.token, HUB));
    }
}
