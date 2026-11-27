#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
export POC_STACK_STATE=${POC_STACK_STATE:-/tmp/poc-stack}
source "$ROOT/scripts/poc-stack.sh"
source "$ROOT/electrum/tests/regtest/poc.sh"

cd "$poc_electrum"
export PATH=$poc_electrum/env/bin:$PATH

usage() {
    printf 'usage: %s [--background] <stack|happy|auto|offline|held|abort|m1>\n' "$0" >&2
    exit 2
}

run_case() {
    case $1 in
        stack)
            poc_stack up
            curl -fsS --max-time 5 "$MINT_URL/v1/info" \
                | jq -e '.nuts["4"].methods[] | select(.method == "bolt11_hold")' > /dev/null
            log "mint $MINT_URL advertises bolt11_hold"
            ;;
        happy) poc_case_swap ;;
        auto) poc_case_auto ;;
        offline) poc_case_offline ;;
        held) poc_case_held_deadline ;;
        abort) poc_case_deadline_abort ;;
        m1) bash "$ROOT/scripts/m1-live.sh" ;;
        *) usage ;;
    esac
}

name=
background=0
while (($# > 0)); do
    case $1 in
        --background) background=1 ;;
        -h | --help) usage ;;
        *) name=$1 ;;
    esac
    shift
done
[[ -n $name ]] || usage

if ((background)); then
    printf '%s\n' "$(bg_run "$name" bash "$ROOT/scripts/poc-case.sh" "$name")"
    exit 0
fi

if [[ -n ${POC_RUN_LOG:-} ]]; then
    run_case "$name"
    exit
fi

start_run "$name"
finish() {
    rc=$?
    trap - EXIT
    if ((rc == 0)); then end_run PASS; else end_run FAIL; fi
    exit "$rc"
}
trap finish EXIT
run_case "$name"
