# RebaseAbsorb

RebaseAbsorb is a Uniswap v4 hook that turns a pool into a constant-product AMM whose reserves are real tokens held at the hook's own address, not ERC-6909 claims in the `PoolManager`. A rebase, a dividend or a transfer tax on those tokens is therefore already in the balance the next quote reads, and it accrues to the liquidity providers, who hold ERC-20 shares of the hook. It has no owner. It is **unaudited**.

- **Site:** https://rebase-absorb.pages.dev
- **Contract:** [`src/hooks/RebaseAbsorbHook.sol`](src/hooks/RebaseAbsorbHook.sol)
- **Catalogue:** the [HookForge](https://hookforge.pages.dev) collection this hook was spun out of
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| Callbacks | `beforeInitialize` (binds the hook to the first pool that initializes with it), `beforeAddLiquidity` and `beforeRemoveLiquidity` (both revert, because liquidity goes through the hook), `beforeSwap` (takes the whole swap). The swap callback returns a delta. Flag mask `0x2a88`. |
| Curve | Constant product on the real reserves. `quote(zeroForOne, amountIn)` gives the output. The pool key's own `fee` and `tickSpacing` are ignored. |
| Fee | `swapFeeBps` from the constructor, in basis points of the input, below 10000. It stays in the reserves, so it accrues to every share. The hook takes nothing for itself. |
| Liquidity | `deposit(amount0Desired, amount1Desired)` and `withdraw(shares)` on the hook, not the pool. Shares are the hook's own ERC-20 token, with the name and symbol from the constructor. |
| Reserves | The tokens at the hook's address plus any ERC-6909 claims it holds at the `PoolManager`. `reserves()` reads them and `pendingClaims()` shows the claim part. |
| Swaps | Exact input only. The hook consumes the whole amount, so the pool's own AMM never runs. |
| Pools served | One. The first pool that initializes with the hook binds it for good. |
| Admin | None. No owner, pause switch, fee switch or upgrade path. The hook holds all the pool's funds itself, and shares are the only claim on them. |

## What it does not do

- **It does not use the pool's own liquidity.** `modifyLiquidity` on the pool reverts with `AddLiquidityThroughHook()`. Providers call `deposit` and `withdraw` on the hook. Wallets and routers that only know how to add liquidity through the `PoolManager` cannot supply to it.
- **It does not do exact-output swaps.** They revert with `ExactOutputUnsupported()`, because a taxed transfer cannot be guaranteed to deliver an exact amount.
- **It does not make a taxed swap input free.** A token that taxes the transfer into the `PoolManager` makes the router over-send to get the swap through. The pool quotes as if the whole input arrived, and when the claim is converted into tokens the transfer is taxed again, so the share holders bear that cut. A test pins it.
- **It does not convert a swap's input at once.** The input sits as a claim until the next swap, deposit, withdrawal or `sweep()`, and a rebase that lands in that window misses that amount.
- **It does not let you pick a pool.** The first pool to initialize with the hook binds it. A stranger can bind a fresh hook to a pool you did not mean, which costs a redeploy. A pool on the native currency binds but can never be used, because reserves are read with `balanceOf`.
- **It does not take a slippage limit.** `deposit` and `swap` have no minimum-output argument at the hook level, so a caller protects itself with the quote and the router's own limit.
- **It does not reach a third token.** An airdrop of a token that is not one of the pool's two sits at the hook address and nobody can claim it.
- **It does not separate donations from deposits.** A direct transfer to the hook raises every share's value, which is harmless but moves value without a deposit.

## How it works

Uniswap v4 keeps every pool's tokens in one singleton and tracks ownership as ERC-6909 claims. That is what makes it cheap, and it has a consequence that wrapper tokens exist to work around: a claim does not rebase. If a rebasing token gains supply, the gain lands on the singleton's balance, where it belongs to no pool in particular and cannot be attributed to one, because the singleton holds the same token for every pool that trades it.

The same is true of a dividend paid to holders, and of an airdrop. The value arrives and strands. That is a property of where the tokens sit, not of v4.

A hook serving one pool is not a singleton. If the reserves live at the hook's own address, every one of those events is unambiguous: there is exactly one pool it could belong to, and its providers own it in proportion to their shares, with no accounting to do at all. The reserve is simply read as the balance, so a rebase up is already in the next quote and a rebase down is already priced in.

Nothing has to notice. Holding real tokens costs more gas per swap than holding claims, and that is the whole trade. It is the right trade for exactly the tokens the claims model cannot serve.

The same habit of measuring balances makes some fee-on-transfer tokens work, which is a second thing v4 cannot do. The hook credits a deposit by what arrived and settles a payout by what the manager was credited, so a token that taxes its own transfers is accounted correctly going into and out of the pool, with no configuration, no oracle, and nothing to keep up to date when the token changes its own fee. A taxed swap input is the exception, described under the limitations.

## Prior art

Wrappers are the standard answer: wstETH wraps a rebasing token into a fixed-balance one, and Uniswap v2's supporting-fee router functions handle fee-on-transfer tokens by measuring balances rather than trusting the amount sent. On v4 the singleton cannot attribute a supply change to a pool, which is why a rebasing token is normally wrapped first. Moving the reserves to a per-pool hook address, so that the attribution question does not arise and the balance itself is the reserve, is what this hook does. A dividend paid to holders is the same event as a rebase from the pool's point of view, so it is covered the same way.

## Where it does not help

Real transfers on every swap, which is more gas than the claims model and the reason v4 does not do this by default. Exact-output swaps are refused outright rather than approximated: a taxed transfer cannot deliver an exact amount to the recipient, so promising one would be a lie the contract could not keep. A taxed token is handled when the pool pays it out and when it is deposited, because both are measured by what arrived. It is not handled as a swap input: the router has to over-send to get the swap through, the pool quotes as if the whole input arrived, and when the claim is converted into tokens the transfer is taxed again, so the share holders bear that cut. That is outside what a hook can fix, because the tax cannot be known before the quote. One swap's input is also held as a claim until the next swap, deposit, withdrawal or a `sweep` converts it, and a rebase that lands in that window applies to everything except that amount, unless it is negative and leaves the manager holding less than the claim, in which case the shortfall is written off when the claim converts. Reading the balance as the reserve also means a direct transfer to the hook is a donation to every share, which is harmless but is a way to move share value without a deposit. A token that can seize or freeze balances can do so here, exactly as it can anywhere else it is held. And only the pool's own two tokens are absorbed; an airdrop of a third token sits at the hook address with no way to reach anybody. The first pool to initialize with the hook binds it for good, so a stranger can bind a fresh hook to a pool you did not mean (the cost is a redeploy), and a pool on the native currency binds but can never be used, because reserves are read with `balanceOf`.

## Using it

The constructor takes the `PoolManager`, the swap fee and the name and symbol of the share token. There is no per-pool configuration: the pool is whichever one initializes with the hook first, and the terms are fixed at deploy time.

```solidity
RebaseAbsorbHook hook = new RebaseAbsorbHook{salt: salt}(
    poolManager,
    30,                    // swapFeeBps: 0.30% of the input, kept in the reserves
    "Rebase Absorb LP",    // share token name
    "RA-LP"                // share token symbol
);

PoolKey memory key = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
poolManager.initialize(key, startingSqrtPriceX96);   // binds the hook to this pool

// Providers use the hook, not the pool. Approve both tokens to the hook first.
uint256 shares = hook.deposit(1_000e18, 1_000e18);   // the first deposit sets the price
(uint256 out0, uint256 out1) = hook.withdraw(shares);

// A swap is an ordinary exact-input swap through any router.
uint256 expected = hook.quote(true, 10e18);          // currency0 in, currency1 out
(uint256 reserve0, uint256 reserve1) = hook.reserves();
hook.sweep();                                        // optional: convert the last swap's input claim into tokens
```

### Worked example

With a fee of 30 and reserves of 1000 and 1000, a swap of 10 of currency0 has `afterFee = 10 * 9970`, so the output is `afterFee * 1000 / (1000 * 10000 + afterFee)`, which is about 9.87 of currency1. The whole 10 goes into the reserves and 9.87 comes out, and the difference is what the fee leaves behind for the shares. If the token's supply then rebases up 10 percent, `reserves()` reads 10 percent more the moment the balance changes, and a provider's shares are worth 10 percent more with no transaction. In a pool with equal reserves, a later `deposit` of 400 of one token against 100 of the other takes about 100 of the first, not 400: the amounts are trimmed to the pool's ratio before anything is pulled, and shares are minted for what arrived.

### Parameters

| Parameter | Type | Units and limits |
| --- | --- | --- |
| `_poolManager` | `IPoolManager` | The chain's `PoolManager`. |
| `_swapFeeBps` | `uint256` | Basis points of the swap input. Below 10000, otherwise `InvalidFee()`. 30 is 0.30%. |
| `shareName`, `shareSymbol` | `string` | The ERC-20 name and symbol of the liquidity share. The deploy script refuses an empty one. |
| `amount0Desired`, `amount1Desired` | `uint256` | Raw token units, the most the caller will supply. After the first deposit they are trimmed to the reserve ratio. The first one must mint more than 1000 shares, otherwise `InsufficientInitialLiquidity()`. |
| `shares` | `uint256` | Share units to burn. Not 0, and not so few that both amounts round to 0, otherwise `AmountTooSmall()`. |

## What it reverts with

v4 wraps a hook's reverts, so a rejected pool operation reaches the caller inside the `PoolManager`'s wrapper error. The errors raised on the hook's own functions (`deposit`, `withdraw`) arrive plain.

| Error | Meaning |
| --- | --- |
| `AddLiquidityThroughHook()` | Liquidity belongs to the hook, not to the pool, so the pool's own path is closed. |
| `AlreadyBound()` | This hook serves one pool, bound the first time one initializes with it. |
| `AmountTooSmall()` | The deposit was too small to mint a share, or the withdrawal too small to return anything. |
| `CallbackNotPoolManager()` | Only the `PoolManager` may drive the unlock callback. |
| `ERC20InsufficientAllowance(address,uint256,uint256)` | Indicates a failure with the `spender`’s `allowance`. Used in transfers. |
| `ERC20InsufficientBalance(address,uint256,uint256)` | Indicates an error related to the current `balance` of a `sender`. Used in transfers. |
| `ERC20InvalidApprover(address)` | Indicates a failure with the `approver` of a token to be approved. Used in approvals. |
| `ERC20InvalidReceiver(address)` | Indicates a failure with the token `receiver`. Used in transfers. |
| `ERC20InvalidSender(address)` | Indicates a failure with the token `sender`. Used in transfers. |
| `ERC20InvalidSpender(address)` | Indicates a failure with the `spender` to be approved. Used in approvals. |
| `ExactOutputUnsupported()` | An exact-output swap cannot promise an exact receipt when the token taxes its own transfers. |
| `InsufficientInitialLiquidity()` | The first deposit must exceed the permanently locked minimum. |
| `InvalidFee()` | A fee at or above the whole trade is not a fee. |
| `NoReserves()` | The pool has no reserves to quote against yet. |
| `SafeCastOverflowedIntDowncast(uint8,int256)` | Value doesn't fit in an int of `bits` size. |
| `SafeCastOverflowedUintToInt(uint256)` | A uint value doesn't fit in an int of `bits` size. |
| `SafeERC20FailedOperation(address)` | An operation with an ERC-20 token failed. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 5 of the fourteen:

- `beforeInitialize`
- `beforeAddLiquidity`
- `beforeRemoveLiquidity`
- `beforeSwap`
- `beforeSwapReturnsDelta`

Mask: `0x2a88`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # RebaseAbsorb
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # curve, rebasing, fee-on-transfer, custom-curve, no-admin
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/rebase-absorb
cd rebase-absorb
forge build
forge test
```

Foundry (the tests here run on 1.10.1), Solidity 0.8.26, EVM version `cancun` (Uniswap v4 requires transient storage).

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs `PRIVATE_KEY` in the environment and a funded deployer on the target chain, plus the three terms the constructor takes: `SWAP_FEE_BPS` (basis points, below 10000), `SHARE_NAME` and `SHARE_SYMBOL` (see [`.env.example`](.env.example)). The script refuses a fee of 10000 or more and an empty name or symbol, and the terms are part of the hook's init code, so they change the address it mines to. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** Tested against a real `PoolManager` (28 tests, including rebasing and fee-on-transfer tokens, that a deposit takes only what the reserve ratio can use, and that the deploy script builds the hook from the terms it is given), but no third party has reviewed it. No deployment is recorded in this repository: `hook.json` lists none. Read "what it does not do" and "where it does not help" before putting money behind it.

Not affiliated with Uniswap Labs.

## FAQ

### What is RebaseAbsorb?

It is a Uniswap v4 hook that makes a pool a constant-product AMM whose reserves are real tokens held at the hook's own address. Because the reserves are balances, not claims in the `PoolManager`, a rebase, a dividend or a transfer tax on the pool's tokens is already in the next quote. Liquidity providers hold ERC-20 shares of the hook. It has no owner.

### Why does a rebasing token not work in an ordinary v4 pool?

v4 keeps every pool's tokens in one singleton and tracks them as ERC-6909 claims. A claim does not rebase, and a supply change on the singleton's balance belongs to no pool in particular. Wrapping the token first is the usual answer. Here the reserves live at a per-pool hook address, so the balance is the reserve and there is nothing to attribute.

### How do liquidity providers add and remove liquidity?

With `deposit(amount0Desired, amount1Desired)` and `withdraw(shares)` on the hook, after approving both tokens to it. The pool's own `modifyLiquidity` reverts with `AddLiquidityThroughHook()`. After the first deposit the amounts are trimmed to the pool's ratio before anything is pulled, so offering more of one side than the ratio can use does not spend it.

### What does the first deposit do?

It sets the price. It mints the square root of the two amounts received in shares, and locks 1000 of them in the hook so the share supply never returns to zero. The first deposit must be worth more than 1000 shares, otherwise it reverts with `InsufficientInitialLiquidity()`.

### Which fee does the pool charge?

`swapFeeBps` from the constructor, taken off the swap input and kept in the reserves, so it accrues to every share. The pool key's own `fee` and `tickSpacing` are ignored. The hook takes no fee for itself.

### Does it work with fee-on-transfer tokens?

On the way in and out, yes: a deposit is credited by what arrived and a payout is settled by what the `PoolManager` was credited. As a swap input, no. The router has to over-send, and the second transfer, when the input claim is converted into tokens, is taxed again and comes out of the reserves, so the share holders bear it. Exact-output swaps are refused.

### Can I use it for several pools, or on the native currency?

No. One hook serves one pool, bound by the first initialization, and a second one reverts. A pool on the native currency binds but can never be used, because the reserves are read with `balanceOf`. Deploy one hook per pair.

### Is it audited, and who can take the funds?

It is unaudited. The hook holds all the pool's funds itself and shares are the only claim on them. It has no owner, pause switch or upgrade path, and nothing in it sends funds anywhere but to a share holder withdrawing or a swapper being paid. A token that can seize or freeze balances can do so here, as anywhere else it is held.

<!-- three.ws:growth -->
## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/rebase-absorb/issues) or [start a discussion](https://github.com/nirholas/rebase-absorb/discussions)

<!-- /three.ws:growth -->
