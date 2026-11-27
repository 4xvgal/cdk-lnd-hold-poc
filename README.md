# cdk-lnd-hold-poc

POC for NUT-XX `bolt11_hold`: an Electrum user swaps on-chain BTC for Cashu ecash. The mint holds the swap server's HTLC with an LND hold invoice and settles it with the preimage revealed on-chain.

- Spec: [docs/NUT-XX-Pay-met-bolt11-hold-invoice.md](docs/NUT-XX-Pay-met-bolt11-hold-invoice.md)
- Plan: [docs/poc-plan.md](docs/poc-plan.md)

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

```bash
scripts/demo.sh             # live demo, Enter between scenes
scripts/demo.sh --no-pause  # unattended, exit 1 on failure
scripts/m1-live.sh          # mint flow and error codes 20011-20016
```

All keys and mnemonics in the scripts are regtest test values.
