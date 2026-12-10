// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {RebaseAbsorbHook} from "src/hooks/RebaseAbsorbHook.sol";
import {RebasingToken} from "src/demo/RebasingToken.sol";
import {FeeOnTransferToken} from "src/demo/FeeOnTransferToken.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";
import {OverSendingRouter} from "./RebaseAbsorbHook.t.sol";

/**
 * @notice Drives the pool through random deposits, withdrawals, swaps in both directions, sweeps and rebases of the
 * rebasing side, recording any pool action that made a share worth less.
 *
 * @dev A share's worth is measured as sqrt(reserve0 * reserve1) / totalSupply, compared squared to stay in integers.
 * Swaps grow the product (the fee and the rounding stay in the pool), and deposits and withdrawals round in the
 * pool's favour, so no pool action may lower it. A rebase is not a pool action: it legitimately moves the reserves
 * either way, so it resets the baseline instead of being judged against it.
 */
contract RebaseAbsorbHandler is CommonBase, StdUtils {
    uint256 internal constant TAX_BPS = 200;
    uint256 internal constant MAX_REBASES = 12;

    RebaseAbsorbHook internal immutable hook;
    OverSendingRouter internal immutable router;
    RebasingToken internal immutable rebasing;
    FeeOnTransferToken internal immutable taxed;
    PoolKey internal key;

    address[] internal actors;

    uint256 public lastValue;
    uint256 public rebases;
    uint256 public swaps;
    bool public ghostShareValueFell;
    bool public ghostClaimsLeftBehind;

    constructor(
        RebaseAbsorbHook _hook,
        OverSendingRouter _router,
        RebasingToken _rebasing,
        FeeOnTransferToken _taxed,
        PoolKey memory _key
    ) {
        hook = _hook;
        router = _router;
        rebasing = _rebasing;
        taxed = _taxed;
        key = _key;

        for (uint256 i = 0; i < 3; i++) {
            address a = address(uint160(0xA11CE0 + i));
            actors.push(a);
            rebasing.mint(a, 1e24);
            taxed.mint(a, 1e24);
            vm.startPrank(a);
            rebasing.approve(address(hook), type(uint256).max);
            taxed.approve(address(hook), type(uint256).max);
            vm.stopPrank();
        }
        rebasing.mint(address(this), 1e26);
        taxed.mint(address(this), 1e26);
        rebasing.approve(address(router), type(uint256).max);
        taxed.approve(address(router), type(uint256).max);
        lastValue = shareValue();
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function actorAt(uint256 i) external view returns (address) {
        return actors[i];
    }

    /// @notice reserve0 * reserve1 / totalSupply^2, scaled by 1e18.
    function shareValue() public view returns (uint256) {
        uint256 supply = hook.totalSupply();
        if (supply == 0) return 0;
        (uint256 r0, uint256 r1) = hook.reserves();
        return Math.mulDiv(Math.mulDiv(r0, r1, supply), 1e18, supply);
    }

    function deposit(uint256 who, uint256 amount0, uint256 amount1) external {
        address a = actors[who % actors.length];
        amount0 = bound(amount0, 1e9, 500e18);
        amount1 = bound(amount1, 1e9, 500e18);
        bool taxedClaim = _taxedClaimPending();
        vm.prank(a);
        try hook.deposit(amount0, amount1) {
            _checkClaimsSwept();
        } catch {}
        _judge(taxedClaim);
    }

    function withdraw(uint256 who, uint256 fractionBps) external {
        address a = actors[who % actors.length];
        uint256 shares = (hook.balanceOf(a) * bound(fractionBps, 1, 10_000)) / 10_000;
        if (shares == 0) return;
        bool taxedClaim = _taxedClaimPending();
        vm.prank(a);
        try hook.withdraw(shares) {
            _checkClaimsSwept();
        } catch {}
        _judge(taxedClaim);
    }

    function swap(bool zeroForOne, uint256 amountIn) external {
        amountIn = bound(amountIn, 1e12, 300e18);
        Currency currencyIn = zeroForOne ? key.currency0 : key.currency1;
        // The taxed token needs its tax on top to land the full input; the rebasing token can lose a wei to rounding.
        uint256 gross =
            Currency.unwrap(currencyIn) == address(taxed) ? (amountIn * 10_000) / (10_000 - TAX_BPS) + 1 : amountIn + 2;
        bool taxedClaim = _taxedClaimPending();
        try router.swap(key, zeroForOne, amountIn, gross) {
            swaps++;
        } catch {}
        _judge(taxedClaim);
    }

    function sweep() external {
        bool taxedClaim = _taxedClaimPending();
        hook.sweep();
        _checkClaimsSwept();
        _judge(taxedClaim);
    }

    function _taxedClaimPending() internal view returns (bool) {
        (uint256 c0, uint256 c1) = hook.pendingClaims();
        return (Currency.unwrap(key.currency0) == address(taxed) ? c0 : c1) != 0;
    }

    function rebase(uint256 factorBps) external {
        if (rebases >= MAX_REBASES) return;
        rebasing.rebase(bound(factorBps, 9_000, 11_500));
        rebases++;
        // A rebase moves the reserves either way and is not a pool action, so it resets the baseline. A negative one
        // can also leave a pending claim short, written off when it converts, so then the next action is not judged.
        (uint256 c0, uint256 c1) = hook.pendingClaims();
        lastValue = c0 + c1 == 0 ? shareValue() : 0;
    }

    function _checkClaimsSwept() internal {
        (uint256 c0, uint256 c1) = hook.pendingClaims();
        if (c0 != 0 || c1 != 0) ghostClaimsLeftBehind = true;
    }

    /**
     * @dev Tolerates one part in 1e12 for the rebasing token's own share-to-balance rounding.
     *
     * An action that converts a claim on the taxed token is not judged: that conversion is a transfer out of the
     * manager, which the token taxes, and the hook documents that its providers bear that cut (pinned by
     * `test_aTaxedInputIsTaxedAgainWhenTheClaimIsConvertedAndThePoolBearsIt`). It resets the baseline instead.
     */
    function _judge(bool taxedClaimConverted) internal {
        uint256 v = shareValue();
        if (!taxedClaimConverted && lastValue != 0 && v + lastValue / 1e12 + 2 < lastValue) ghostShareValueFell = true;
        lastValue = v;
    }
}

/**
 * @title RebaseAbsorbInvariantTest
 * @notice Stateful invariants for the self-custodied pool over a rebasing token and a fee-on-transfer token: reserves
 * are what the hook holds, shares only come from deposits, no pool action dilutes a share, and every holder can exit.
 */
contract RebaseAbsorbInvariantTest is ForgeTest {
    RebaseAbsorbHook internal hook;
    RebaseAbsorbHandler internal handler;
    PoolKey internal poolKey;
    RebasingToken internal rebasing;
    FeeOnTransferToken internal taxed;
    Currency internal cur0;
    Currency internal cur1;

    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        setUpForge();

        rebasing = new RebasingToken("Rebasing", "REB");
        taxed = new FeeOnTransferToken("Taxed", "TAX", 200);
        (address a, address b) = address(rebasing) < address(taxed)
            ? (address(rebasing), address(taxed))
            : (address(taxed), address(rebasing));
        cur0 = Currency.wrap(a);
        cur1 = Currency.wrap(b);

        hook = RebaseAbsorbHook(
            deployHookTo(
                "src/hooks/RebaseAbsorbHook.sol:RebaseAbsorbHook",
                FLAGS,
                abi.encode(address(manager), uint256(30), "Rebase Absorb LP", "RA-LP")
            )
        );
        poolKey = PoolKey(cur0, cur1, 3000, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        rebasing.mint(address(this), 1_000e18);
        taxed.mint(address(this), 1_000e18);
        IERC20(a).approve(address(hook), type(uint256).max);
        IERC20(b).approve(address(hook), type(uint256).max);
        hook.deposit(1_000e18, 1_000e18);

        handler = new RebaseAbsorbHandler(hook, new OverSendingRouter(manager), rebasing, taxed, poolKey);
        targetContract(address(handler));
    }

    /// @dev The reserve is the hook's own token balance plus any claims not yet swept, and nothing else.
    function invariant_reservesAreWhatTheHookHolds() public view {
        (uint256 r0, uint256 r1) = hook.reserves();
        (uint256 c0, uint256 c1) = hook.pendingClaims();
        assertEq(r0, IERC20(Currency.unwrap(cur0)).balanceOf(address(hook)) + c0, "reserve0");
        assertEq(r1, IERC20(Currency.unwrap(cur1)).balanceOf(address(hook)) + c1, "reserve1");
    }

    /// @dev A successful deposit, withdrawal or sweep converts every claim to tokens before returning, even after a
    /// negative rebase has left the manager short of what a claim says.
    function invariant_claimsNeverOutliveANonSwapAction() public view {
        assertFalse(handler.ghostClaimsLeftBehind(), "claims were left unswept");
    }

    /// @dev No deposit, withdrawal, swap or sweep ever makes an existing share worth less.
    function invariant_noPoolActionDilutesAShare() public view {
        assertFalse(handler.ghostShareValueFell(), "a pool action lowered reserve0*reserve1 per share squared");
    }

    /// @dev Shares are held only by the seed depositor, the handler's actors and the burned minimum.
    function invariant_sharesAddUp() public view {
        uint256 sum = hook.balanceOf(address(hook)) + hook.balanceOf(address(this));
        for (uint256 i = 0; i < handler.actorCount(); i++) {
            sum += hook.balanceOf(handler.actorAt(i));
        }
        assertEq(sum, hook.totalSupply(), "shares outside the known holders");
    }

    /// @dev The pool can never be emptied on either side while shares are outstanding.
    function invariant_bothReservesStayNonZero() public view {
        (uint256 r0, uint256 r1) = hook.reserves();
        assertGt(r0, 0, "reserve0 drained");
        assertGt(r1, 0, "reserve1 drained");
    }

    /// @dev Every holder can redeem every share they own, in any order, and the burned minimum keeps a remainder.
    function invariant_everyHolderCanExit() public {
        uint256 snap = vm.snapshotState();
        for (uint256 i = 0; i < handler.actorCount(); i++) {
            address a = handler.actorAt(i);
            uint256 shares = hook.balanceOf(a);
            if (shares == 0) continue;
            vm.prank(a);
            hook.withdraw(shares);
        }
        hook.withdraw(hook.balanceOf(address(this)));
        assertEq(hook.totalSupply(), 1_000, "only the burned minimum remains");
        (uint256 r0, uint256 r1) = hook.reserves();
        assertGt(r0 + r1, 0, "the minimum still backs a remainder");
        vm.revertToState(snap);
    }

    function afterInvariant() public view {
        assertGt(handler.swaps(), 0, "no swap ever filled");
    }
}
