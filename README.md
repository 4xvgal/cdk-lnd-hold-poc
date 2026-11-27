# cdk-lnd-hold-poc

POC for NUT-XX `bolt11_hold`: an Electrum user swaps on-chain BTC for Cashu ecash. The mint holds the swap server's HTLC with an LND hold invoice and settles it with the preimage revealed on-chain.

- Spec: [docs/NUT-XX-Pay-met-bolt11-hold-invoice.md](docs/NUT-XX-Pay-met-bolt11-hold-invoice.md)
- Plan: [docs/poc-plan.md](docs/poc-plan.md)

## Demo

Recorded on regtest with the demo TUI (`scripts/demo-tui.sh`): client, swap server and mint cards on top, one message arrow per step below, and the block height bar with the locktime `T` and the settle deadline `D`.

| Scenario | Video | What happens |
| --- | --- | --- |
| happy | [videos/happy.mp4](videos/happy.mp4) | The user funds the lockup, the swap server claims it on-chain and reveals the preimage, the user settles the held HTLC and mints 400,000 sat of ecash. |
| auto | [videos/auto.mp4](videos/auto.mp4) | The user goes offline right after funding. Nobody calls `/settle`: the mint watches the lockup, reads the preimage from the swap server's claim and settles by itself. The user mints later. |

## What was built

A `bolt11_hold` payment method for Cashu mints, backed by an LND hold invoice.

- **Payment processor** (`cdk/crates/cdk-lnd-hold`, served over `cdk-payment-processor` gRPC): creates hold invoices, reports `HELD` with a `settle_deadline`, settles with a preimage, cancels at the deadline, and persists state so it recovers after a restart.
- **Mint side** (`cdk-mintd`, `cdk-axum`): the `bolt11_hold` quote, `POST /v1/mint/quote/bolt11_hold/{quote_id}/settle`, error codes 20011-20018, and the method's options in `/v1/info`.
- **Mint auto-settle (optional)**: the quote can carry the on-chain lockup script. The mint checks that it commits to the payment hash, watches it through LND ChainNotifier, and settles when a spend reveals the preimage, so the user can go offline after funding.
- **Swap client** (`electrum/contrib/bolt11_hold_swap`): an on-chain only Electrum user swaps BTC for ecash through an unmodified Electrum swap server. It checks the deadline against the locktime before funding, and can hand settlement to a key-less watcher or to the mint.
- **Demo tooling**: regtest stack scripts, per-scenario E2E cases, a JSONL event stream and the Textual TUI.

## Use cases

A hold invoice lets a payment arrive and stay locked until someone reveals the preimage (settle) or it is cancelled. `bolt11_hold` brings that to Cashu: the payer, the preimage holder and the recipient of the ecash (NUT-20 key) can be different parties, and none of them needs to run a Lightning node.

| Use case | Locked funds | Settled when | Cancelled when |
| --- | --- | --- | --- |
| Submarine swap, on-chain to ecash (this POC) | The swap server's Lightning payment | The swap server claims the on-chain lockup and reveals the preimage | The deadline passes without a preimage |
| P2P trade escrow (Mostro, RoboSats) | The seller's trade amount | The seller confirms the fiat payment | The buyer never pays, the trade is cancelled, or a dispute is decided for the seller |
| Trade bonds (RoboSats) | Maker and taker bonds | A party breaks the trade rules | The trade completes normally |
| Conditional payments (freelance, marketplaces) | The purchase amount | Delivery is confirmed | Delivery fails or the order is cancelled |
| Deposits (rentals, bookings) | The deposit | Damage or a no-show is charged | The item or booking is returned without issues |
| Betting and prediction markets | The stakes | The outcome is settled | The event is void or the oracle fails |

Only the submarine swap is implemented. The other cases need an early cancel by an authorised party; the spec today cancels only at `settle_deadline` (see the `/cancel` proposal in [docs/poc-plan.md](docs/poc-plan.md)). A hold is limited to the HTLC's CLTV, about 3 to 4 days.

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
