# cdk-lnd-hold-poc

POC for NUT-XX `bolt11_hold`: an Electrum user swaps on-chain BTC for Cashu ecash. The mint holds the swap server's HTLC with an LND hold invoice and settles it with the preimage revealed on-chain.

- Spec: [docs/NUT-XX-Pay-met-bolt11-hold-invoice.md](docs/NUT-XX-Pay-met-bolt11-hold-invoice.md)
- Plan: [docs/poc-plan.md](docs/poc-plan.md)

## Demo

Regtest, demo TUI (`scripts/demo-tui.sh`).

| Scenario | Video | Flow |
| --- | --- | --- |
| happy | [videos/happy.mp4](videos/happy.mp4) | User funds, swap server claims, user settles and mints. |
| auto | [videos/auto.mp4](videos/auto.mp4) | User goes offline after funding; the mint settles from the on-chain claim. |

## What was built

- `bolt11_hold` payment processor on LND hold invoices (`cdk/crates/cdk-lnd-hold`): hold, settle, cancel at deadline, restart recovery.
- Mint: quote, `/settle`, errors 20011-20018, options in `/v1/info`.
- Optional mint auto-settle from the on-chain lockup (LND ChainNotifier).
- Electrum swap client: on-chain BTC to ecash via an unmodified swap server.
- Regtest scripts, E2E cases, JSONL events, Textual TUI.

## Use cases

Payer, preimage holder and ecash recipient can differ; none needs a Lightning node.

| Use case | Locked | Settle | Cancel |
| --- | --- | --- | --- |
| Submarine swap (this POC) | Swap server's LN payment | On-chain claim reveals preimage | Deadline passes |
| P2P escrow (Mostro, RoboSats) | Seller's trade amount | Seller confirms fiat | Trade fails or dispute |
| Trade bonds (RoboSats) | Maker/taker bond | Rule broken | Trade completes |
| Conditional payments (marketplaces) | Purchase amount | Delivery confirmed | Order cancelled |
| Deposits (rentals, bookings) | Deposit | Damage charged | Returned intact |

Only the swap is implemented. The rest need an early `/cancel` ([plan](docs/poc-plan.md)). Max hold ≈ 3-4 days (CLTV).

## Repositories

| Path | Repository | Branch |
| --- | --- | --- |
| `cdk/` | [4xvgal/cdk](https://github.com/4xvgal/cdk/tree/poc/bolt11-hold) | `poc/bolt11-hold` |
| `electrum/` | [4xvgal/electrum](https://github.com/4xvgal/electrum/tree/poc/bolt11-hold) | `poc/bolt11-hold` |

```bash
git clone https://github.com/4xvgal/cdk-lnd-hold-poc && cd cdk-lnd-hold-poc
git clone -b poc/bolt11-hold https://github.com/4xvgal/cdk
git clone -b poc/bolt11-hold https://github.com/4xvgal/electrum
```

## Run (regtest)

Requires bitcoind, Docker (`lightninglabs/lnd:v0.21.8-beta`), Rust, and an Electrum venv at `electrum/env` with ElectrumX (`ELECTRUMX_SRC`).

Long commands write timestamped steps to `$POC_STACK_STATE/run/<name>.<id>.log` (default `/tmp/poc-stack/run`, one file per run) and end with `RESULT <name> PASS|FAIL <seconds>`.

```bash
scripts/poc-stack.sh up          # bring up or reuse a healthy stack (seconds if it is up)
scripts/poc-stack.sh status      # one line per component, exit 0 only if all healthy
scripts/poc-stack.sh build       # build the CDK binaries, skipped when up to date
scripts/poc-stack.sh down

scripts/poc-case.sh happy        # onchain BTC -> ecash
scripts/poc-case.sh auto         # user offline, mint settles from the lockup
scripts/poc-case.sh offline      # user offline, watcher settles
scripts/poc-case.sh held         # no watcher, deadline passes
scripts/poc-case.sh abort        # deadline check refuses to fund
scripts/poc-case.sh m1           # mint flow and error codes 20011-20017
scripts/poc-case.sh stack        # up + bolt11_hold advertised

log=$(scripts/poc-case.sh --background held)
scripts/poc-wait.sh "$log" --timeout 240   # default 600s

scripts/demo.sh                  # live demo, Enter between scenes
scripts/demo.sh --no-pause       # unattended, exit 1 on failure
scripts/demo.sh --background     # prints the demo log path, see poc-wait.sh
scripts/m1-live.sh               # same as poc-case.sh m1

scripts/demo-tui.sh              # Textual TUI, scenario buttons run poc-case.sh live
scripts/demo-tui.sh --replay electrum/contrib/bolt11_hold_swap/fixtures/events/happy.jsonl --speed 5
scripts/demo-tui.sh --follow <events.jsonl>
scripts/demo-tui.sh --pace 3        # hold each step on screen for 3 s (0 = off, default 1.5)
scripts/demo-tui.sh --step          # space shows the next step, p pauses
```

The TUI only reads the events stream (`electrum/contrib/bolt11_hold_swap/EVENTS.md`).
Three actor cards (client, swap server, mint) show holdings, locks and knowledge, and a
message lane below them draws one arrow row per event, highlighting the acting card.
It paces the display only: `--pace` never slows the run itself, and `height` events
move the height bar's `now` marker while the run continues.
Live scenarios write to `$POC_STACK_STATE/run/tui-<case>-<pid>.jsonl` and the footer
shows the run's `RESULT` line. Textual is pinned in
`electrum/contrib/bolt11_hold_swap/tui/requirements.txt`; its headless tests need no
stack: `electrum/env/bin/python -m pytest electrum/contrib/bolt11_hold_swap/tui`.

All keys and mnemonics in the scripts are regtest test values.
