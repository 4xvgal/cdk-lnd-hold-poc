#!/usr/bin/env bash
set -Eeuo pipefail

SELF=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")
ROOT=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
source "$ROOT/scripts/poc-stack.sh"

SCENE_CASES=(stack happy auto offline held abort)
SCENE_TITLES=(
    "stack up"
    "happy swap: onchain BTC becomes ecash"
    "mint auto-settle: the user goes offline, no watcher"
    "user offline: a key-less watcher settles"
    "no watcher: the deadline passes"
    "safety abort: the deadline check refuses to fund"
)
SCENE_NOTES=(
    "bitcoind, ElectrumX, the swapserver, the mint LND, the hold processor and cdk-mintd come up; the mint advertises bolt11_hold."
    "the user swaps 400000 sat: quote HELD, deadline check, funding broadcast, bob claims with the preimage, the client settles and ecash is minted."
    "the user sends the lockup script in the quote and exits after the funding broadcast; the mint watches the lockup, settles from bob's claim and the user mints later."
    "the user exits after the funding broadcast; the watcher reads the key-less watch file, settles from bob's claim, and the user mints later."
    "no watcher runs, bob claims the lockup onchain, the mint cancels at settle_deadline and the user loses the lockup."
    "the mint accepts the payment only until a deadline below the locktime: the client refuses to fund, nothing is broadcast and the balance is unchanged."
)
TABLE_ROWS=(
    "happy swap|400000 sat onchain became ecash, mint quote SETTLED"
    "mint auto-settle|the mint settled from the lockup, the user minted later"
    "user offline|the key-less watcher settled, the user minted later"
    "no watcher|quote CANCELLED, bob claimed onchain, the user lost the lockup"
    "safety abort|the deadline check failed, nothing broadcast, no balance change"
)
NO_PAUSE=0

usage() {
    printf 'usage: %s [--no-pause] [--scene 0-5] [--background]\n' "$0"
}

banner() {
    local index=$1
    printf '\n\033[1m== scene %s: %s ==\033[0m\n' "$index" "${SCENE_TITLES[$index]}"
    printf '%s\n' "${SCENE_NOTES[$index]}"
    if ((NO_PAUSE == 0)); then
        read -r -p 'press Enter to run it ' _ || true
        printf '\n'
    fi
}

run_scene() {
    bash "$ROOT/scripts/poc-case.sh" "${SCENE_CASES[$1]}"
}

main() {
    local index status=0 row name outcome
    local -a results=()
    printf '\033[1mBOLT11 HOLD POC DEMO\033[0m: NUT-XX hold invoices over LND, regtest\n'
    banner 0
    if run_scene 0; then
        printf 'the stack is up\n'
    else
        printf 'FAILED: the stack did not come up\n' >&2
        exit 1
    fi
    for index in 1 2 3 4 5; do
        banner "$index"
        if run_scene "$index"; then
            results+=("PASS")
        else
            results+=("FAIL")
            status=1
        fi
    done
    printf '\n\033[1m== demo summary ==\033[0m\n'
    printf '%-16s %-63s %s\n' "SCENE" "WHAT HAPPENED" "RESULT"
    index=0
    for row in "${TABLE_ROWS[@]}"; do
        name=${row%%|*}
        outcome=${row#*|}
        printf '%-16s %-63s %s\n' "$name" "$outcome" "${results[$index]}"
        index=$((index + 1))
    done
    if ((status == 0)); then
        printf '\nall five scenes passed\n'
    else
        printf '\nnot all scenes passed\n' >&2
    fi
    return "$status"
}

begin_run_log() {
    start_run "$1"
    finish() {
        rc=$?
        trap - EXIT
        if ((rc == 0)); then end_run PASS; else end_run FAIL; fi
        exit "$rc"
    }
    trap finish EXIT
}

scene=
background=0
while (($# > 0)); do
    case $1 in
        --no-pause) NO_PAUSE=1 ;;
        --background) background=1 ;;
        --scene) scene=${2:-}; shift; [[ -n $scene ]] || { usage >&2; exit 1; } ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
    shift
done

if ((background)); then
    if [[ -n $scene ]]; then
        printf '%s\n' "$(bg_run "demo-scene$scene" bash "$ROOT/scripts/demo.sh" --no-pause --scene "$scene")"
    else
        printf '%s\n' "$(bg_run demo bash "$ROOT/scripts/demo.sh" --no-pause)"
    fi
    exit 0
fi

if [[ -n $scene ]]; then
    begin_run_log "demo-scene$scene"
    run_scene "$scene"
else
    begin_run_log demo
    main
fi
