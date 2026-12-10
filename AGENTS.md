# AGENTS.md

Operating notes for AI coding agents (Claude Code, Codex, Cursor, Copilot and others) working in this repository. Everything here is derived from the files actually in the tree, so trust it over guesses, and update it when the facts change.

## What this repository is

A Uniswap v4 hook that turns a pool into a constant-product AMM whose reserves are real tokens held at the hook's own address, so rebasing, dividend-paying and fee-on-transfer tokens keep working. Solidity, Foundry, Apache-2.0, unaudited.

- Source: https://github.com/nirholas/rebase-absorb
- Primary language: Solidity
- License: Apache License 2.0 (see the LICENSE file)

## Repository layout

- `src/hooks/RebaseAbsorbHook.sol`: the hook. It is also the pool's AMM and its ERC-20 share token (`deposit`, `withdraw`, `quote`, `reserves`, `pendingClaims`, `sweep`, plus the callbacks `beforeInitialize`, `beforeAddLiquidity`, `beforeRemoveLiquidity` and `beforeSwap`).
- `src/base/ForgeHook.sol`, `src/base/ForgeMetadata.sol`: the hook base and the on-chain `hookName()`, `specURI()` and friends.
- `src/libraries/Chains.sol`: `PoolManager` address per chain id.
- `src/demo/`: a router, plain tokens, a rebasing token and a fee-on-transfer token for the local demo and the tests.
- `test/RebaseAbsorbHook.t.sol`: Foundry tests of the hook; `test/DeployScript.t.sol`: tests that the deploy script builds the hook from the terms it is given; `test/utils/ForgeTest.sol` is the shared harness.
- `script/Deploy.s.sol` (mines a CREATE2 salt for the 0x2a88 flag bits and reads `SWAP_FEE_BPS`, `SHARE_NAME`, `SHARE_SYMBOL`), `script/DeployLocal.s.sol` (anvil demo).
- `hook.json`: manifest the contract's `specURI()` points at. `docs/`: deploying and integrating notes.
- `web/`: static site source (`node web/build.mjs` writes `web/dist`, which is gitignored). `lib/`: git submodules.

## Setup

```bash
git clone --recurse-submodules https://github.com/nirholas/rebase-absorb
```

There is no npm install step: `package.json` only wraps the site build and `forge`.

## Commands

| Task | Command |
|---|---|
| build contracts | `forge build` |
| test | `forge test` (Foundry, solc 0.8.26, EVM `cancun`) |
| build the site | `node web/build.mjs` |

## Rules specific to this repo

- The reserves are the hook's token balances plus its ERC-6909 claims at the `PoolManager`. There is no stored reserve to keep in sync. Do not add one.
- A swap's input is collected as a claim and converted by the next swap, deposit, withdrawal or `sweep()`. Claims are quoted at face value, so a taxed swap input is taxed again on conversion and the share holders bear it. `test_aTaxedInputIsTaxedAgainWhenTheClaimIsConvertedAndThePoolBearsIt` pins this. Do not describe a taxed swap input as handled.
- `deposit` trims the amounts to the reserve ratio before pulling anything and mints shares for what arrived. The deposit-trim tests guard it.
- Exact-input swaps only, and the pool key's `fee` and `tickSpacing` are ignored: the hook's `swapFeeBps` is the fee.
- One hook serves one pool, bound by the first `beforeInitialize`. A pool on the native currency binds but is unusable.
- The constructor takes four arguments (`PoolManager`, `swapFeeBps`, share name, share symbol) and the deploy script reads the last three from the environment. Keep `test/DeployScript.t.sol` passing when the constructor changes.
- The hook has no owner, pause or upgrade path. Do not add one.

Run `forge test` before you consider a change finished. If a command fails on code you did not touch, say so in your report instead of silently skipping it.

## Conventions

- `.env` files are gitignored; never commit credentials, and read configuration from environment variables.
- Read the surrounding code before adding to it, and match its naming, file organisation and error-handling style.
- Keep `README.md` accurate: if a change alters behaviour, commands or configuration, update the docs in the same commit.
- Do not leave TODO comments, stub functions, placeholder data or commented-out code behind. Finish what you start or leave it out.
- Small, focused commits with a subject line that describes the change, not the act of committing.

## Where to raise things

- Bugs and feature requests: https://github.com/nirholas/rebase-absorb/issues
- Questions and ideas: https://github.com/nirholas/rebase-absorb/discussions
- Security issues: report privately at https://github.com/nirholas/rebase-absorb/security/advisories/new, never in a public issue.
