// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";

import {Chains} from "src/libraries/Chains.sol";
import {IHookMetadata} from "src/interfaces/IHookMetadata.sol";
import {RebaseAbsorbHook} from "src/hooks/RebaseAbsorbHook.sol";

/**
 * @title DeployRebaseAbsorb
 * @notice Deploys RebaseAbsorb deterministically to any chain with a Uniswap v4 `PoolManager`.
 *
 * @dev A v4 hook only works at an address whose low fourteen bits spell out the callbacks it implements, so the
 * deployment starts by mining a CREATE2 salt. Mining against `Chains.CREATE2_DEPLOYER` makes the result
 * reproducible: anyone can re-run this script and derive the same address without trusting a published one.
 *
 * The address is not the same on every chain, because the hook takes its `PoolManager` as a constructor argument
 * and that changes the init code. What is guaranteed is that the address is a pure function of (source, compiler
 * settings, chain).
 *
 * Usage:
 *
 *   forge script script/Deploy.s.sol --rpc-url $RPC_URL                       # dry run, sends nothing
 *   forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify  # for real
 *
 * Salt mining is a view loop that never reaches the chain, but it does consume script gas; some chains need
 * `--gas-limit 30000000000` or it fails with `EvmError: OutOfGas` inside the miner.
 *
 * Requires `SWAP_FEE_BPS`, `SHARE_NAME` and `SHARE_SYMBOL` in the environment: the pool's swap fee and the name of its
 * share token are constructor arguments that cannot change afterwards. For example, the terms the tests use:
 *
 *   SWAP_FEE_BPS=30 SHARE_NAME="Rebase Absorb LP" SHARE_SYMBOL=RA-LP
 *
 * Also requires `PRIVATE_KEY` in the environment (or `--account` / `--ledger`). Re-running is safe: a hook already
 * deployed at its mined address is reported and skipped rather than redeployed.
 */
contract DeployRebaseAbsorb is Script {
    uint160 internal constant FLAGS = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG);

    /// @dev `SWAP_FEE_BPS` is not a fee: the hook's constructor needs it below 10000.
    error SwapFeeTooHigh(uint256 value);

    /// @dev `SHARE_NAME` and `SHARE_SYMBOL` name the pool's share token, which cannot be renamed after deployment.
    error ShareTokenUnnamed();

    /// @notice Reads the pool's terms from `SWAP_FEE_BPS` (basis points, below 10000), `SHARE_NAME` and
    /// `SHARE_SYMBOL`. They are constructor arguments and cannot change after deployment, so they are supplied by
    /// whoever deploys rather than baked into the script.
    function termsFromEnv() public view returns (uint256 swapFeeBps, string memory shareName, string memory shareSymbol) {
        return checkedTerms(vm.envUint("SWAP_FEE_BPS"), vm.envString("SHARE_NAME"), vm.envString("SHARE_SYMBOL"));
    }

    /// @notice Refuses terms the hook would deploy with but nobody meant: a fee of the whole trade or more, or a share
    /// token with no name or symbol.
    function checkedTerms(uint256 swapFeeBps, string memory shareName, string memory shareSymbol)
        public
        pure
        returns (uint256, string memory, string memory)
    {
        if (swapFeeBps >= 10_000) revert SwapFeeTooHigh(swapFeeBps);
        if (bytes(shareName).length == 0 || bytes(shareSymbol).length == 0) revert ShareTokenUnnamed();
        return (swapFeeBps, shareName, shareSymbol);
    }

    function run() external {
        IPoolManager manager = Chains.poolManager(block.chainid);
        require(address(manager) != address(0), "no Uniswap v4 PoolManager known for this chain");

        (uint256 swapFeeBps, string memory shareName, string memory shareSymbol) = termsFromEnv();

        bytes memory creationCode = type(RebaseAbsorbHook).creationCode;
        bytes memory constructorArgs = abi.encode(manager, swapFeeBps, shareName, shareSymbol);

        (address predicted, bytes32 salt) =
            HookMiner.find(Chains.CREATE2_DEPLOYER, FLAGS, creationCode, constructorArgs);

        console2.log("chain          ", block.chainid);
        console2.log("PoolManager    ", address(manager));
        console2.log("RebaseAbsorb ", predicted);

        if (predicted.code.length > 0) {
            console2.log("already deployed; nothing to do");
            return;
        }

        vm.startBroadcast();
        RebaseAbsorbHook hook = new RebaseAbsorbHook{salt: salt}(manager, swapFeeBps, shareName, shareSymbol);
        vm.stopBroadcast();

        require(address(hook) == predicted, "mined address did not match the deployment");
        // A hook that cannot say what it is defeats the point of the catalogue, so prove it answers before finishing.
        require(
            keccak256(bytes(IHookMetadata(address(hook)).hookName())) == keccak256(bytes("RebaseAbsorb")),
            "deployed hook does not identify itself"
        );

        console2.log("deployed and verified self-description");
    }
}
