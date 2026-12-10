// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";

import {Chains} from "src/libraries/Chains.sol";
import {RebaseAbsorbHook} from "src/hooks/RebaseAbsorbHook.sol";
import {DeployRebaseAbsorb} from "script/Deploy.s.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/// @notice The deploy script must deploy the hook with the terms it was given. The swap fee and the share token's
/// name and symbol are constructor arguments that cannot change afterwards, so a script that deploys with zeros
/// produces a pool that charges no fee and has an unnamed share token, for good.
/// @dev Process environment variables are shared by every test Foundry runs in parallel, so exactly one test touches
/// the environment.
contract DeployScriptTest is ForgeTest {
    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    /// @dev The runtime of the deterministic deployment proxy that `forge script --broadcast` deploys through.
    bytes internal constant CREATE2_PROXY_RUNTIME =
        hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";

    function test_theScriptDeploysTheHookWithTheTermsItWasGiven() public {
        vm.pauseGasMetering();
        vm.chainId(Chains.BASE);
        vm.etch(Chains.CREATE2_DEPLOYER, CREATE2_PROXY_RUNTIME);
        vm.setEnv("SWAP_FEE_BPS", "30");
        vm.setEnv("SHARE_NAME", "Rebase Absorb LP");
        vm.setEnv("SHARE_SYMBOL", "RA-LP");

        DeployRebaseAbsorb script = new DeployRebaseAbsorb();
        (uint256 fee, string memory name, string memory symbol) = script.termsFromEnv();
        assertEq(fee, 30);
        assertEq(name, "Rebase Absorb LP");
        assertEq(symbol, "RA-LP");

        // Mined before the script runs: the miner skips an address that already holds code.
        bytes memory args = abi.encode(Chains.poolManager(Chains.BASE), uint256(30), "Rebase Absorb LP", "RA-LP");
        (address expected,) = HookMiner.find(Chains.CREATE2_DEPLOYER, FLAGS, type(RebaseAbsorbHook).creationCode, args);

        script.run();


        assertGt(expected.code.length, 0, "a hook built from the supplied terms exists at its mined address");
        assertEq(RebaseAbsorbHook(expected).swapFeeBps(), 30, "and it charges the fee that was asked for");
        assertEq(RebaseAbsorbHook(expected).symbol(), "RA-LP", "and its share token is named");
    }

    function test_aFeeOfTheWholeTradeIsRefused() public {
        DeployRebaseAbsorb script = new DeployRebaseAbsorb();
        vm.expectRevert(abi.encodeWithSelector(DeployRebaseAbsorb.SwapFeeTooHigh.selector, 10_000));
        script.checkedTerms(10_000, "Rebase Absorb LP", "RA-LP");
    }

    function test_aShareTokenWithNoNameOrSymbolIsRefused() public {
        DeployRebaseAbsorb script = new DeployRebaseAbsorb();
        vm.expectRevert(DeployRebaseAbsorb.ShareTokenUnnamed.selector);
        script.checkedTerms(30, "", "RA-LP");
        vm.expectRevert(DeployRebaseAbsorb.ShareTokenUnnamed.selector);
        script.checkedTerms(30, "Rebase Absorb LP", "");
    }

    function test_termsTheHookAcceptsPassThroughUnchanged() public {
        DeployRebaseAbsorb script = new DeployRebaseAbsorb();
        (uint256 fee, string memory name, string memory symbol) = script.checkedTerms(9_999, "Pool", "P");
        assertEq(fee, 9_999);
        assertEq(name, "Pool");
        assertEq(symbol, "P");
    }
}
