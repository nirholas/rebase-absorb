# Integrating RebaseAbsorb

## From Solidity

```solidity
import {RebaseAbsorbHook} from "rebase-absorb/src/hooks/RebaseAbsorbHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

PoolKey memory key = PoolKey({
    currency0: currencyA,          // must sort below currency1
    currency1: currencyB,
    fee: 3000,                     // ignored: the hook's swapFeeBps is the fee
    tickSpacing: 60,               // ignored
    hooks: IHooks(address(hook))
});

// Deploy with script/Deploy.s.sol, which mines the CREATE2 salt for the 0x2a88 bits. The constructor is
// RebaseAbsorbHook(poolManager, swapFeeBps, shareName, shareSymbol).
poolManager.initialize(key, startingSqrtPriceX96);   // binds the hook to this pool, once

// Providers use the hook, after approving both tokens to it.
uint256 shares = hook.deposit(amount0, amount1);     // the first deposit sets the price
(uint256 out0, uint256 out1) = hook.withdraw(shares);

// Swappers use any router, exact input only.
uint256 expected = hook.quote(true, amountIn);
```

## From TypeScript

`@hookforge/sdk` is not published to npm. Build it from a clone of [HookForge](https://github.com/nirholas/hookforge) (`npm run build -w @hookforge/registry -w @hookforge/sdk`).

```ts
import {getHook, hookAddress, poolKeyFor, poolId} from "@hookforge/sdk";

const hook = getHook("rebase-absorb");
const address = hookAddress("rebase-absorb", 8453);              // Base
const key = poolKeyFor({
  hook: address,
  currencyA: USDC,
  currencyB: WETH,
  tickSpacing: 60,
});
console.log(poolId(key));
```

## Identifying the hook from an address

Any caller holding only a hook address can find out what it is, without a registry:

```solidity
IHookMetadata(hookAddress).hookName();   // "RebaseAbsorb"
IHookMetadata(hookAddress).specURI();    // points at hook.json
```

The permission bits are in the address itself, so a caller can also decode what the hook participates in with no call at all:

```ts
import {permissionsOf} from "@hookforge/sdk";
permissionsOf(address);
```

## Things that will bite you

- **Liquidity goes through the hook.** The pool's own `modifyLiquidity` reverts with `AddLiquidityThroughHook()`, so a position manager or wallet UI that adds liquidity through the `PoolManager` cannot supply to this pool.
- **Exact-output swaps revert** with `ExactOutputUnsupported()`.
- **A deposit takes only what the reserve ratio can use.** Offering more of one side than the ratio needs does not spend it. A taxed side can leave the other marginally over-supplied, and the surplus stays with every share holder.
- **A taxed swap input costs the share holders.** The router has to over-send, the pool quotes as if the whole input arrived, and the claim is taxed again when it is converted.
- **The first initialization binds the hook for good.** Anyone can bind a fresh hook to a pool, and a pool on the native currency binds but is unusable.
- **There is no minimum-output argument** on `deposit` or on the hook's swap path. Check `quote` and set the router's own limit.
- **The deploy script reads `SWAP_FEE_BPS`, `SHARE_NAME` and `SHARE_SYMBOL`** and refuses a fee of 10000 or more and an empty name or symbol.
- **Deterministic addresses are not deployments.** An address published before a deploy is where the hook *will* be. There is no code at it until the deploy runs.

More at https://rebase-absorb.pages.dev.
