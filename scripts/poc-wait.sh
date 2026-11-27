#!/usr/bin/env bash
set -uo pipefail

usage() {
    printf 'usage: %s <log> [--timeout N]\n' "$0" >&2
    exit 2
}

log=${1:-}
shift || true
timeout=600
while (($# > 0)); do
    case $1 in
        --timeout) timeout=${2:?}; shift ;;
        *) usage ;;
    esac
    shift
done
[[ -n $log ]] || usage

start=$SECONDS
while :; do
    if [[ -f $log ]] && line=$(grep -m1 '^RESULT ' "$log"); then
        printf '%s\n' "$line"
        if [[ $line == *' PASS '* ]]; then
            exit 0
        fi
        exit 1
    fi
    if ((timeout > 0 && SECONDS - start >= timeout)); then
        printf 'timeout after %ss waiting for RESULT in %s\n' "$timeout" "$log" >&2
        exit 124
    fi
    sleep 1
done
