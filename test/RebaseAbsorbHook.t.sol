// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";

import {RebaseAbsorbHook} from "src/hooks/RebaseAbsorbHook.sol";
import {RebasingToken} from "src/demo/RebasingToken.sol";
import {FeeOnTransferToken} from "src/demo/FeeOnTransferToken.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/// @dev A router that pays more than the swap needs, so a token that taxes its own transfers still leaves the manager
/// credited with the full input. It takes back whatever credit is left over and sends the output to the payer.
contract OverSendingRouter is IUnlockCallback {
    using TransientStateLibrary for IPoolManager;

    IPoolManager public immutable manager;

    struct Job {
        PoolKey key;
        bool zeroForOne;
        uint256 amountIn;
        uint256 gross;
        address payer;
    }

    constructor(IPoolManager _manager) {
        manager = _manager;
    }

    function swap(PoolKey memory key, bool zeroForOne, uint256 amountIn, uint256 gross) external {
        manager.unlock(abi.encode(Job(key, zeroForOne, amountIn, gross, msg.sender)));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        Job memory job = abi.decode(raw, (Job));
        (Currency currencyIn, Currency currencyOut) =
            job.zeroForOne ? (job.key.currency0, job.key.currency1) : (job.key.currency1, job.key.currency0);

        manager.swap(
            job.key,
            SwapParams(
                job.zeroForOne,
                -int256(job.amountIn),
                job.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            ""
        );

        manager.sync(currencyIn);
        IERC20(Currency.unwrap(currencyIn)).transferFrom(job.payer, address(manager), job.gross);
        manager.settle();

        int256 leftIn = manager.currencyDelta(address(this), currencyIn);
        if (leftIn > 0) manager.take(currencyIn, job.payer, uint256(leftIn));
        int256 owedOut = manager.currencyDelta(address(this), currencyOut);
        if (owedOut > 0) manager.take(currencyOut, job.payer, uint256(owedOut));
        return "";
    }
}

contract RebaseAbsorbHookTest is ForgeTest {
    RebaseAbsorbHook internal hook;
    PoolKey internal poolKey;
    RebasingToken internal rebasing;
    FeeOnTransferToken internal taxed;
    Currency internal cur0;
    Currency internal cur1;

    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    uint256 internal constant FEE_BPS = 30; // 0.30%
    uint256 internal constant TRANSFER_TAX_BPS = 200; // 2% taken by the token itself

    address internal alice = address(0xA11CE);

    function setUp() public {
        setUpForge();

        rebasing = new RebasingToken("Rebasing", "REB");
        taxed = new FeeOnTransferToken("Taxed", "TAX", TRANSFER_TAX_BPS);

        (address a, address b) = address(rebasing) < address(taxed)
            ? (address(rebasing), address(taxed))
            : (address(taxed), address(rebasing));
        cur0 = Currency.wrap(a);
        cur1 = Currency.wrap(b);

        hook = RebaseAbsorbHook(
            deployHookTo(
                "src/hooks/RebaseAbsorbHook.sol:RebaseAbsorbHook",
                FLAGS,
                abi.encode(address(manager), FEE_BPS, "Rebase Absorb LP", "RA-LP")
            )
        );

        poolKey = PoolKey(cur0, cur1, 3000, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        rebasing.mint(address(this), 10_000e18);
        taxed.mint(address(this), 10_000e18);
        rebasing.mint(alice, 10_000e18);
        taxed.mint(alice, 10_000e18);

        IERC20(a).approve(address(hook), type(uint256).max);
        IERC20(b).approve(address(hook), type(uint256).max);
        IERC20(a).approve(address(swapRouter), type(uint256).max);
        IERC20(b).approve(address(swapRouter), type(uint256).max);

        hook.deposit(1_000e18, 1_000e18);
    }

    function test_metadata() public view {
        assertMetadata(address(hook), "RebaseAbsorb");
    }

    // --- structure ----------------------------------------------------------

    function test_theReserveIsTheHooksOwnBalance() public view {
        (uint256 reserve0, uint256 reserve1) = hook.reserves();
        assertEq(reserve0, IERC20(Currency.unwrap(cur0)).balanceOf(address(hook)), "no stored reserve to drift");
        assertEq(reserve1, IERC20(Currency.unwrap(cur1)).balanceOf(address(hook)), "on either side");
    }

    function test_thePoolsOwnLiquidityPathIsClosed() public {
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(
            poolKey, ModifyLiquidityParams(-60, 60, 1e18, bytes32(0)), ZERO_BYTES
        );
    }

    function test_theHookBindsToOnePoolOnly() public {
        PoolKey memory other = PoolKey(cur0, cur1, 500, 10, IHooks(address(hook)));
        vm.expectRevert();
        manager.initialize(other, SQRT_PRICE_1_1);
    }

    function test_exactOutputIsRefusedRatherThanApproximated() public {
        vm.expectRevert();
        swap(poolKey, true, 1e18, ZERO_BYTES);
    }

    /// @dev Pinned: whoever initializes first chooses the pool, so a stranger can bind a freshly deployed hook to a pool
    /// the deployer did not mean. The cost is one redeploy, since the hook holds nothing until somebody deposits.
    function test_anyoneCanBindAFreshHookToAPoolOfTheirChoosing() public {
        RebaseAbsorbHook fresh = RebaseAbsorbHook(
            deployHookToNamespace(
                "src/hooks/RebaseAbsorbHook.sol:RebaseAbsorbHook",
                FLAGS,
                abi.encode(address(manager), FEE_BPS, "Fresh LP", "F-LP"),
                0x5555
            )
        );

        vm.prank(alice);
        manager.initialize(PoolKey(currency0, currency1, 100, 1, IHooks(address(fresh))), SQRT_PRICE_1_1);

        (Currency bound0,,,,) = fresh.poolKey();
        assertEq(Currency.unwrap(bound0), Currency.unwrap(currency0), "the first caller's pool is the hook's pool for good");
        vm.expectRevert(); // v4 wraps the hook's AlreadyBound() in its own error
        manager.initialize(PoolKey(cur0, cur1, 3000, 60, IHooks(address(fresh))), SQRT_PRICE_1_1);
    }

    /// @dev Pinned: the reserves are read with `balanceOf`, so a pool on the chain's native currency can be created
    /// but never quoted, deposited into or swapped.
    function test_aNativeCurrencyPoolBindsButCannotBeUsed() public {
        RebaseAbsorbHook fresh = RebaseAbsorbHook(
            deployHookToNamespace(
                "src/hooks/RebaseAbsorbHook.sol:RebaseAbsorbHook",
                FLAGS,
                abi.encode(address(manager), FEE_BPS, "Native LP", "N-LP"),
                0x6666
            )
        );
        manager.initialize(PoolKey(Currency.wrap(address(0)), cur0, 3000, 60, IHooks(address(fresh))), SQRT_PRICE_1_1);

        vm.expectRevert();
        fresh.reserves();
    }

    // --- rebasing -----------------------------------------------------------

    /// @dev The property v4's singleton cannot deliver: a supply change lands on the pool that holds the token.
    function test_aPositiveRebaseIncreasesTheReserves() public {
        (uint256 before0, uint256 before1) = hook.reserves();
        rebasing.rebase(11_000); // +10%

        (uint256 after0, uint256 after1) = hook.reserves();
        bool zeroIsRebasing = Currency.unwrap(cur0) == address(rebasing);
        if (zeroIsRebasing) {
            assertGt(after0, before0, "the rebasing side grew");
            assertEq(after1, before1, "and the other did not");
        } else {
            assertGt(after1, before1, "the rebasing side grew");
            assertEq(after0, before0, "and the other did not");
        }
    }

    /// @dev And it belongs to the share holders, with no accounting step in between.
    function test_aRebaseIsWorthMoreToEveryShare() public {
        uint256 shares = hook.balanceOf(address(this));
        rebasing.rebase(12_000); // +20%

        (uint256 amount0, uint256 amount1) = hook.withdraw(shares);
        bool zeroIsRebasing = Currency.unwrap(cur0) == address(rebasing);
        uint256 rebased = zeroIsRebasing ? amount0 : amount1;

        // The deposit was 1000; a 20% rebase should return meaningfully more than that.
        assertGt(rebased, 1_100e18, "the rebase reached the share holder");
    }

    function test_aNegativeRebaseIsPricedInImmediately() public {
        uint256 quoteBefore = hook.quote(true, 1e18);
        rebasing.rebase(5_000); // halve every balance
        uint256 quoteAfter = hook.quote(true, 1e18);

        assertTrue(quoteBefore != quoteAfter, "the quote moved with the supply");
    }

    /**
     * @dev A negative rebase that lands while a swap's input is still a claim leaves the manager holding fewer tokens
     * than the claim says. Converting the claim at face value then fails, and since every entry point converts claims
     * first, the pool would refuse every withdrawal, deposit, swap and sweep. The shortfall is the pool's own share of
     * the rebase, so it is written off and the providers can still leave.
     */
    function test_aNegativeRebaseWhileAnInputIsAClaimDoesNotLockTheProvidersIn() public {
        bool rebasingIn = _taxedIsOutputDirection();
        swap(poolKey, rebasingIn, -100e18, ZERO_BYTES);
        (uint256 claims0, uint256 claims1) = hook.pendingClaims();
        assertGt(rebasingIn ? claims0 : claims1, 0, "the input is still a claim");

        rebasing.rebase(9_000); // -10% while the input sits in the manager

        uint256 shares = hook.balanceOf(address(this));
        (uint256 amount0, uint256 amount1) = hook.withdraw(shares);
        assertGt(amount0, 0, "the provider got currency0 back");
        assertGt(amount1, 0, "and currency1");

        (claims0, claims1) = hook.pendingClaims();
        assertEq(claims0 + claims1, 0, "the claim was converted, with the shortfall written off");
    }

    function test_aRebaseNeedsNobodyToNoticeIt() public {
        rebasing.rebase(11_000);
        // No poke, no settle, no keeper: the very next quote already reflects it.
        assertGt(hook.quote(true, 1e18), 0, "still quoting, from the new reserves");
    }

    // --- fee on transfer ----------------------------------------------------

    /// @dev Whether selling the untaxed token buys the taxed one, which is the direction a hook can settle.
    function _taxedIsOutputDirection() private view returns (bool) {
        return Currency.unwrap(cur1) == address(taxed);
    }

    /// @dev A taxed payout balances, because the hook declares what settlement actually credited.
    function test_aTaxedOutputSettlesAtWhatActuallyArrived() public {
        bool zeroForOne = _taxedIsOutputDirection();
        uint256 got = _swapAndMeasure(zeroForOne, 50e18);
        assertGt(got, 0, "the swap went through with a taxed token on the way out");
    }

    function test_aTaxedOutputPaysTheTraderNetOfTheTokensCut() public {
        bool zeroForOne = _taxedIsOutputDirection();
        taxed.setFee(0);
        uint256 untaxed = _swapAndMeasure(zeroForOne, 50e18);

        taxed.setFee(TRANSFER_TAX_BPS);
        uint256 afterTax = _swapAndMeasure(zeroForOne, 50e18);

        assertLt(afterTax, untaxed, "the token took its cut from the trader, as it does everywhere");
    }

    function test_aTokenThatChangesItsFeeNeedsNoReconfiguration() public {
        bool zeroForOne = _taxedIsOutputDirection();
        uint256 atTwoPercent = _swapAndMeasure(zeroForOne, 50e18);

        taxed.setFee(1_000); // the token raises its own fee to 10%
        uint256 atTenPercent = _swapAndMeasure(zeroForOne, 50e18);

        assertLt(atTenPercent, atTwoPercent, "a bigger cut reaches the trader as a smaller payout");
        assertGt(atTenPercent, 0, "and nothing reverted, with no configuration anywhere");
    }

    /**
     * @dev The stated boundary, held to.
     *
     * A taxed input cannot balance through the manager: whatever the swapper sends is taxed before the manager
     * counts it, so the swapper is always short by the tax and only a router that over-sends can cover it. The hook
     * does not pretend to fix this, and this test is here so nobody later assumes it does.
     */
    function test_aTaxedInputNeedsARouterThatOverSends() public {
        bool zeroForOne = !_taxedIsOutputDirection();
        vm.expectRevert();
        swap(poolKey, zeroForOne, -50e18, ZERO_BYTES);
    }

    /**
     * @dev What a taxed input costs the pool, pinned.
     *
     * A router that over-sends gets the swap through, and the swap is quoted as if the whole input arrived. The input
     * is held as a claim at face value until the next swap or a sweep converts it, and converting it is a transfer out
     * of the manager, which the token taxes. So the pool ends up holding less of the taxed token than it was credited
     * and paid out against, and that shortfall is borne by the share holders, not by the trader. The hook cannot
     * measure the tax before it quotes, so this is documented rather than fixed.
     */
    function test_aTaxedInputIsTaxedAgainWhenTheClaimIsConvertedAndThePoolBearsIt() public {
        OverSendingRouter router = new OverSendingRouter(manager);
        IERC20(Currency.unwrap(cur0)).approve(address(router), type(uint256).max);
        IERC20(Currency.unwrap(cur1)).approve(address(router), type(uint256).max);

        bool zeroForOne = !_taxedIsOutputDirection();
        uint256 amountIn = 50e18;
        uint256 gross = (amountIn * 10_000) / (10_000 - TRANSFER_TAX_BPS) + 1;

        (uint256 before0, uint256 before1) = hook.reserves();
        router.swap(poolKey, zeroForOne, amountIn, gross);

        (uint256 claimed0, uint256 claimed1) = hook.reserves();
        uint256 taxedBeforeSweep = zeroForOne ? claimed0 : claimed1;
        assertEq(taxedBeforeSweep, (zeroForOne ? before0 : before1) + amountIn, "quoted as if the whole input arrived");

        hook.sweep();
        (uint256 swept0, uint256 swept1) = hook.reserves();
        uint256 taxedAfterSweep = zeroForOne ? swept0 : swept1;

        uint256 shortfall = taxedBeforeSweep - taxedAfterSweep;
        assertApproxEqAbs(shortfall, (amountIn * TRANSFER_TAX_BPS) / 10_000, 1, "the pool lost the token's cut of the input");
    }

    /// @dev Swaps and reports what the caller's output balance actually gained.
    function _swapAndMeasure(bool zeroForOne, uint256 amountIn) private returns (uint256) {
        IERC20 out = IERC20(Currency.unwrap(zeroForOne ? cur1 : cur0));
        uint256 before = out.balanceOf(address(this));
        swap(poolKey, zeroForOne, -int256(amountIn), ZERO_BYTES);
        return out.balanceOf(address(this)) - before;
    }

    // --- shares -------------------------------------------------------------

    function test_depositMintsSharesAndLocksTheMinimum() public {
        assertGt(hook.balanceOf(address(this)), 0, "the depositor holds shares");
        assertGt(hook.totalSupply(), hook.balanceOf(address(this)), "with the minimum locked away");
    }

    function test_withdrawReturnsBothSides() public {
        uint256 shares = hook.balanceOf(address(this));
        (uint256 amount0, uint256 amount1) = hook.withdraw(shares);
        assertGt(amount0, 0, "currency0 came back");
        assertGt(amount1, 0, "and currency1");
    }

    function test_aDepositIsCreditedOnWhatArrived() public {
        // The taxed side loses 2% on the way in, so the deposit is trimmed to the ratio that actually landed.
        vm.startPrank(alice);
        IERC20(Currency.unwrap(cur0)).approve(address(hook), type(uint256).max);
        IERC20(Currency.unwrap(cur1)).approve(address(hook), type(uint256).max);
        uint256 shares = hook.deposit(100e18, 100e18);
        vm.stopPrank();

        assertGt(shares, 0, "alice got a position");
        assertEq(hook.balanceOf(alice), shares, "and it is hers");
    }

    // --- deposits trim to the reserve ratio ---------------------------------

    function _aliceApproves() private {
        vm.startPrank(alice);
        IERC20(Currency.unwrap(cur0)).approve(address(hook), type(uint256).max);
        IERC20(Currency.unwrap(cur1)).approve(address(hook), type(uint256).max);
        vm.stopPrank();
    }

    function _balanceOf(Currency currency, address who) private view returns (uint256) {
        return IERC20(Currency.unwrap(currency)).balanceOf(who);
    }

    /// @dev The pool holds the two tokens at about one to one, so 400 offered against 100 can only use about 100.
    function test_aDepositDoesNotTakeTheSideOfferedInExcessOfTheRatio() public {
        _aliceApproves();
        uint256 before1 = _balanceOf(cur1, alice);

        vm.prank(alice);
        hook.deposit(100e18, 400e18);

        uint256 spent1 = before1 - _balanceOf(cur1, alice);
        assertLt(spent1, 150e18, "alice offered 400 of currency1 and only about 100 of it can be used");
    }

    function test_aDepositDoesNotTakeTheOtherSideOfferedInExcessEither() public {
        _aliceApproves();
        uint256 before0 = _balanceOf(cur0, alice);

        vm.prank(alice);
        hook.deposit(400e18, 100e18);

        uint256 spent0 = before0 - _balanceOf(cur0, alice);
        assertLt(spent0, 150e18, "alice offered 400 of currency0 and only about 100 of it can be used");
    }

    /// @dev Trimming must not cost the depositor shares: an unbalanced offer mints what its limiting side earns.
    function test_anUnbalancedDepositMintsTheSameSharesAsTheBalancedOneItContains() public {
        _aliceApproves();
        uint256 snapshot = vm.snapshotState();

        vm.prank(alice);
        uint256 unbalanced = hook.deposit(100e18, 400e18);

        vm.revertToState(snapshot);
        vm.prank(alice);
        uint256 balanced = hook.deposit(100e18, 100e18);

        assertApproxEqRel(unbalanced, balanced, 0.01e18, "the excess earns nothing, so it must not be paid for");
    }

    // --- invariants ---------------------------------------------------------

    /// @dev Whatever the size, a swap the hook can settle leaves the pool holding more of what came in.
    function testFuzz_anInputAlwaysGrowsTheReserveItArrivedIn(uint256 amountIn) public {
        amountIn = bound(amountIn, 1e15, 200e18);
        bool zeroForOne = _taxedIsOutputDirection();

        (uint256 before0, uint256 before1) = hook.reserves();
        swap(poolKey, zeroForOne, -int256(amountIn), ZERO_BYTES);
        (uint256 after0, uint256 after1) = hook.reserves();

        assertGt(after0, 0, "the pool still holds currency0");
        assertGt(after1, 0, "and currency1");
        uint256 grew = zeroForOne ? after0 - before0 : after1 - before1;
        assertGt(grew, 0, "the side the input arrived in grew");
    }

    /// @dev However the supply moves, a share is always redeemable for a slice of whatever is there.
    function testFuzz_sharesTrackWhateverTheReservesBecome(uint256 factorBps) public {
        factorBps = bound(factorBps, 5_000, 20_000);
        rebasing.rebase(factorBps);

        uint256 shares = hook.balanceOf(address(this));
        (uint256 amount0, uint256 amount1) = hook.withdraw(shares);
        assertGt(amount0 + amount1, 0, "a share is worth a slice of whatever the pool holds now");
    }
}
