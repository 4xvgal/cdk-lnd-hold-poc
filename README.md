# cdk-lnd-hold-poc

NUT-XX `bolt11_hold` and a POC: a Cashu mint opens an on-chain deposit path without
running its own on-chain wallet or managing liquidity for it.

An Electrum user swaps on-chain BTC for ecash through an existing submarine swap server.
The mint only holds the swap server's Lightning payment with an LND hold invoice and
settles it with the preimage revealed on-chain.

- Hold-invoice compatible: Cashu mints can take part in Lightning protocols built on
  hold invoices (submarine swaps, P2P escrow, bonds), with ecash users who run no node.
- No on-chain wallet, UTXOs or fee management at the mint. The swap server handles the chain.
- Inbound liquidity comes from the swap server's Lightning payment.
- No new trust: the mint settles only with the preimage, and only the user's NUT-20 key can mint.
- The user can go offline after funding; the mint settles from the on-chain claim.
- Works with an unmodified Electrum swap server.

- Spec: [docs/NUT-XX-Pay-met-bolt11-hold-invoice.md](docs/NUT-XX-Pay-met-bolt11-hold-invoice.md)

## Demo

Regtest, demo TUI (`scripts/demo-tui.sh`).

| Scenario| Flow |
| --- | --- |
| happy | User funds, swap server claims, user settles and mints. |
| auto | User goes offline after funding; the mint settles from the on-chain claim. |

**happy**

https://github.com/user-attachments/assets/e28d5902-ae3e-438e-a43e-becbaf15977c

**auto**

https://github.com/user-attachments/assets/e41725f9-9144-472c-bcf6-36dc191d04f9


## What was built

- `bolt11_hold` payment processor on LND hold invoices (`cdk/crates/cdk-lnd-hold`): hold, settle, cancel at deadline, restart recovery.
- Mint: quote, `/settle`, errors 20011-20018, options in `/v1/info`.
- Optional mint auto-settle from the on-chain lockup (LND ChainNotifier).
- Electrum swap client: on-chain BTC to ecash via an unmodified swap server.
- Regtest scripts, E2E cases, JSONL events, TUI.

## Use cases

Payer, preimage holder and ecash recipient can differ; none needs a Lightning node.

| Use case                      | Locked                   | Settle                          | Cancel                 |
| ----------------------------- | ------------------------ | ------------------------------- | ---------------------- |
| Submarine swap (this POC)     | Swap server's LN payment | On-chain claim reveals preimage | Deadline passes        |
| P2P escrow (Mostro, RoboSats) | Seller's trade amount    | Seller confirms fiat            | Trade fails or dispute |
| Trade bonds (RoboSats)        | Maker/taker bond         | Rule broken                     | Trade completes        |
| LSP channel purchase (JIT)    | Channel fee              | Channel opens                   | Open fails             |

Only the swap is implemented. The rest need an early `/cancel` ([plan](docs/poc-plan.md)).
A hold lasts at most the HTLC's CLTV (≈ 3-4 days), so only short-lived trades fit.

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

The TUI only reads the event stream ([EVENTS.md](electrum/contrib/bolt11_hold_swap/EVENTS.md)) and paces the display, not the run.
Headless tests: `electrum/env/bin/python -m pytest electrum/contrib/bolt11_hold_swap/tui`.

All keys and mnemonics in the scripts are regtest test values.
