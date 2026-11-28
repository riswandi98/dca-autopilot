# DCA Autopilot

Dollar-cost averaging that runs itself. I deposit a stablecoin once, set an
amount and an interval once, and a reactive contract on the Reactive Network
makes the buys on schedule — no server, no keeper bot, no cron job on a VPS,
and no further signatures from me.

Built for the **Reactive Omni Buildathon** (track: *Set It and Forget It*).

## How it works

Two contracts on two chains, talking through the Reactive Network:

**On Ethereum Sepolia** (a supported destination chain):

- `DcaVault` — holds my deposit. I call `deposit()` once and
  `createSchedule(amountPerBuy, intervalSeconds, totalBuys, firstBuyAt)`
  once. After that, the only way a buy can happen is the vault's
  `executeBuy`, which is callable solely by the chain's callback proxy on
  behalf of my scheduler contract — and which re-checks everything itself
  (schedule active, not paused, actually due, balance sufficient) before
  swapping one slice on the pool and crediting me the target token.
  I can pause, resume, or cancel the schedule at any time, and withdraw
  unspent quote or accumulated target tokens whenever I want.
- `MockAMM` — a small constant-product pool (TUSD/TTGT) that acts as the
  swap counterparty. It is a labelled testnet stand-in for a real DEX;
  the vault doesn't care what sits behind that interface.
- `MockERC20` — the two test tokens (public mint, no value).

**On Reactive Lasna:**

- `DcaScheduler` — the reactive half. It subscribes to:
  - the vault's `ScheduleCreated` / `ScheduleCancelled` events on Sepolia,
    and mirrors each schedule (owner, interval, next due time) in its own
    storage;
  - the `Cron100` events the legacy service contract emits on Lasna
    (roughly every 100 blocks ≈ 2 minutes — a heartbeat that needs no
    keeper).
  On every cron tick it checks its mirrors, and for any schedule whose time
  has come it requests an `executeBuy` callback to the vault. The scheduler
  decides *when to knock*; the vault alone decides *whether a buy is valid*.

Safety rails: per-buy cap (10,000 tokens), interval between 60 seconds and
30 days, at most 365 buys per schedule, one active schedule per user, and a
buy that can't be covered by the remaining deposit is skipped (and counted)
rather than reverting the schedule.

One operational note, learned live: the callback gas limit you request is
the gas limit of the delivery transaction on the destination chain, and the
callback proxy reserves its overhead (~200k gas on Sepolia) out of it.
Requesting 500k starved the delivery and the callbacks failed; 1,000,000
works. The proxy charges only for gas actually consumed, so the headroom is
free.

## Live deployment (testnet)

Deployer / demo user: `0xbce7d87535D0A98418C7D19de73CD9712CC80a51`

| Contract | Chain | Address |
|---|---|---|
| DcaScheduler | Reactive Lasna (5318007) | `0xf9Ef601D400a04C107A32c1b5A73A41948C365e0` |
| DcaVault | Ethereum Sepolia (11155111) | `0x0C547d00eD94A83c0eDfCA7f31293b4357b6652f` |
| MockAMM | Ethereum Sepolia | `0x0fC68F6915dAb938c9c8C40ec1FFb48c9E80dd61` |
| MockERC20 "Test USD" (TUSD) | Ethereum Sepolia | `0x1bE72bf48F925ed87eB8882749016E181e14E901` |
| MockERC20 "Test Target" (TTGT) | Ethereum Sepolia | `0x4ed72b889ef585A75aC8DA986Cb3665468cc7258` |

Demo schedule: deposit 500 TUSD, buy 50 TUSD worth of TTGT every 60
seconds, 3 buys. The first buy executed with nobody touching anything after
`createSchedule`:

| Step | Chain | Transaction |
|---|---|---|
| Deposit 500 TUSD | Sepolia | `0x39fb985b0dcf7f51fa6fecf15d2811682782479363a794f53aa4f3ca4880cedc` |
| Create schedule | Sepolia | `0x9f9adc4d58862d863d003e16fa389cc109002d4a3037af733e25b51d7a1eea9b` |
| Scheduler mirrors it (reactive tx) | Lasna | `0x64dcce2b9210337bea0e213c91e0b25f453251bd89a9b9de7bce2c37fc163ae4` |
| Cron tick triggers the buy (reactive tx) | Lasna | `0xd19726c02b4d1dbe5b91aa25d039cc5d9aa2349cd01ee9b649ab64e41ba2b576` |
| Callback executes the buy (BuyExecuted) | Sepolia | `0x9b3f2d07e823f5f7bf7906a6d8d33a235a482140962fead5935fe1fb39cb7207` |

Result of buy #1: 50 TUSD → 99.502487562189054726 TTGT at the pool price.

Explorers: https://lasna.reactscan.net (Lasna),
https://sepolia.etherscan.io (Sepolia).

## Run the tests

```bash
forge build
forge test
```

16 tests cover schedule mirroring from vault events, cron due-checks, the
full emulated loop (cron log → scheduler reaction → callback request →
proxy delivery → pool buy), both callback authentication guards, pause /
cancel, the safety caps, schedule completion, the insufficient-balance
skip, and withdrawals.

## Layout

- `src/DcaScheduler.sol` — reactive scheduler (Lasna)
- `src/DcaVault.sol` — vault + schedule logic + callback entry point (Sepolia)
- `src/MockAMM.sol` — constant-product testnet pool
- `src/MockERC20.sol` — test tokens
- `test/` — Foundry tests with a mock system contract etched over the real
  system-contract address, emulating both network roles (log delivery and
  callback delivery with the scheduler address injected)

Built with Foundry and the official `reactive-lib-omni` v0.1.0.
