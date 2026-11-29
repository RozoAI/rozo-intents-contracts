// SPDX-License-Identifier: BSD-2-Clause
pragma solidity 0.8.20;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";

interface IPancakeV3Factory {
    function getPool(address a, address b, uint24 fee) external view returns (address);
}

interface IPancakeV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
    function factory() external view returns (address);
}

interface IPeriphery {
    function factory() external view returns (address);
    function WETH9() external view returns (address);
}

interface IQuoterV2 {
    struct QuoteExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }

    function quoteExactInputSingle(QuoteExactInputSingleParams memory params)
        external
        returns (uint256 amountOut, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);
}

interface ISwapRouterV3 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

interface IERC20Bal {
    function balanceOf(address) external view returns (uint256);
}

/**
 * @title SwapBnbToUsdtOpbnb
 * @notice Swaps native BNB for USDT on opBNB (204) through the PancakeSwap v3 SwapRouter, output to the signer itself.
 *         Addresses from https://developer.pancake.xyz/contracts/v3/addresses (opBNB column) and re-checked on chain at
 *         run time: factory.getPool(WBNB, USDT, 500) == POOL, pool tokens / fee / factory, router + quoter factory()
 *         and WETH9(). amountOutMinimum = QuoterV2 quote - 1%; deadline now + 300 s; amountIn <= CAP.
 *         Broadcast only when MAINNET_CHAIN_ID == 204 == eth_chainId. Key only from DEPLOYER_PRIVATE_KEY.
 */
contract SwapBnbToUsdtOpbnb is Script {
    address public constant FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address public constant SWAP_ROUTER = 0x1b81D678ffb9C0263b24A97847620C99d213eB14;
    address public constant QUOTER_V2 = 0xB048Bbc1Ee6b733FFfCFb9e9CeF7375518e25997;
    address public constant WBNB = 0x4200000000000000000000000000000000000006;
    address public constant USDT = 0x9e5AAC1Ba1a2e6aEd6b32689DFcF62A509Ca96f3; // 18 decimals
    address public constant POOL = 0xc4f981189558682F15F60513158B699354B30204;
    uint24 public constant FEE = 500;
    uint256 public constant CAP = 500_000_000_000_000; // 0.0005 BNB

    function _rpcChainId() internal returns (uint256 id) {
        bytes memory raw = vm.rpc("eth_chainId", "[]");
        for (uint256 i; i < raw.length; i++) {
            id = (id << 8) | uint8(raw[i]);
        }
        require(id == block.chainid, "eth_chainId differs from EVM chain id");
    }

    function _verify() internal view {
        require(IPancakeV3Factory(FACTORY).getPool(WBNB, USDT, FEE) == POOL, "factory.getPool != POOL");
        require(IPancakeV3Pool(POOL).token0() == WBNB && IPancakeV3Pool(POOL).token1() == USDT, "pool tokens mismatch");
        require(IPancakeV3Pool(POOL).fee() == FEE && IPancakeV3Pool(POOL).factory() == FACTORY, "pool fee/factory mismatch");
        require(IPeriphery(SWAP_ROUTER).factory() == FACTORY && IPeriphery(SWAP_ROUTER).WETH9() == WBNB, "router mismatch");
        require(IPeriphery(QUOTER_V2).factory() == FACTORY && IPeriphery(QUOTER_V2).WETH9() == WBNB, "quoter mismatch");
    }

    /// @notice Read-only quote (used by --simulate): no key needed.
    function quote() external returns (uint256 amountOut, uint256 minOut) {
        require(_rpcChainId() == 204, "not opBNB mainnet");
        _verify();
        uint256 amountIn = vm.envUint("SWAP_AMOUNT_IN_WEI");
        require(amountIn > 0 && amountIn <= CAP, "amountIn must be in (0, 0.0005 BNB]");
        (amountOut,,,) = IQuoterV2(QUOTER_V2).quoteExactInputSingle(
            IQuoterV2.QuoteExactInputSingleParams(WBNB, USDT, amountIn, FEE, 0)
        );
        minOut = amountOut * 99 / 100;
        console2.log("quote-amount-out", amountOut);
        console2.log("quote-min-out", minOut);
    }

    function run() external {
        require(_rpcChainId() == 204, "not opBNB mainnet");
        bool broadcasting = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
        if (broadcasting) require(vm.envOr("MAINNET_CHAIN_ID", uint256(0)) == 204, "MAINNET_CHAIN_ID must be 204");
        _verify();

        uint256 amountIn = vm.envUint("SWAP_AMOUNT_IN_WEI");
        require(amountIn > 0 && amountIn <= CAP, "amountIn must be in (0, 0.0005 BNB]");
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address signer = vm.addr(pk);

        (uint256 q,,,) = IQuoterV2(QUOTER_V2).quoteExactInputSingle(
            IQuoterV2.QuoteExactInputSingleParams(WBNB, USDT, amountIn, FEE, 0)
        );
        uint256 minOut = q * 99 / 100;
        require(minOut > 0, "quote is zero");
        uint256 usdtBefore = IERC20Bal(USDT).balanceOf(signer);
        console2.log("signer", signer);
        console2.log("amount in wei", amountIn);
        console2.log("quote out", q);
        console2.log("min out", minOut);

        ISwapRouterV3.ExactInputSingleParams memory p = ISwapRouterV3.ExactInputSingleParams({
            tokenIn: WBNB,
            tokenOut: USDT,
            fee: FEE,
            recipient: signer,
            deadline: block.timestamp + 300,
            amountIn: amountIn,
            amountOutMinimum: minOut,
            sqrtPriceLimitX96: 0
        });
        require(p.recipient == signer, "recipient must be the signer");

        vm.startBroadcast(pk);
        ISwapRouterV3(SWAP_ROUTER).exactInputSingle{ value: amountIn }(p);
        vm.stopBroadcast();

        uint256 got = IERC20Bal(USDT).balanceOf(signer) - usdtBefore;
        require(got >= minOut, "received less than minOut");
        console2.log("usdt received", got);
    }
}
