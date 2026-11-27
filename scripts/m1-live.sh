#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source "$ROOT/scripts/poc-stack.sh"

SECRET_KEY=0000000000000000000000000000000000000000000000000000000000000003
AMOUNT=10000
CLTV=432
CLTV_MIN=144
FAILED=0
PASSED=0

export BOLT11_HOLD_CLI_DIR=$STATE/wallet

pass() {
    PASSED=$((PASSED + 1))
    log "PASS $*"
}

fail() {
    FAILED=$((FAILED + 1))
    log "FAIL $*"
}

wait_for_hold_state() {
    local quote_id=$1 expected=$2 timeout=${3:-90} elapsed=0
    while true; do
        HOLD_BODY=$(get_quote "$quote_id")
        if [[ $(jq -r '.hold_state // empty' <<< "$HOLD_BODY") == "$expected" ]]; then
            return 0
        fi
        if ((elapsed >= timeout)); then
            log "quote $quote_id never reached $expected: $(jq -c . <<< "$HOLD_BODY" 2> /dev/null || echo "$HOLD_BODY")"
            return 1
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
}

new_preimage() {
    python3 -c 'import os; print(os.urandom(32).hex())'
}

preimage_hash() {
    python3 -c 'import hashlib, sys; print(hashlib.sha256(bytes.fromhex(sys.argv[1])).hexdigest())' "$1"
}

check_mint_info() {
    local methods method
    methods=$(curl -fsS --max-time 5 "$MINT_URL/v1/info" | jq -r '[.nuts["4"].methods[].method] | join(",")')
    if [[ $methods == *bolt11_hold* ]]; then
        pass "mintd exposes bolt11_hold in /v1/info"
    else
        fail "mintd does not list bolt11_hold in /v1/info (methods: $methods)"
    fi

    method=$(curl -fsS --max-time 5 "$MINT_URL/v1/info" \
        | jq -c '.nuts["4"].methods[] | select(.method == "bolt11_hold")')
    if jq -e '.options.auto_settle_onchain == true
        and (.options.settle_margin_blocks | type) == "number"
        and (.options.max_pending_quotes | type) == "number"' <<< "$method" > /dev/null; then
        pass "bolt11_hold advertises auto_settle_onchain, settle_margin_blocks and max_pending_quotes: $method"
    else
        fail "bolt11_hold does not advertise its options in /v1/info: $method"
    fi
}

check_quote_limit() {
    local attempt hash code

    step "max_pending_quotes"
    restart_mintd "$DEFAULT_MARGIN" 1
    for attempt in 1 2 3 4 5; do
        hash=$(preimage_hash "$(new_preimage)")
        code=$(post_quote "$hash" $CLTV "$STATE/limit.json")
        if [[ $code == 400 && $(jq -r '.code' "$STATE/limit.json") == 20018 ]]; then
            pass "20018 quote creation above max_pending_quotes 1"
            return 0
        fi
        log "attempt $attempt: quote creation returned $code $(jq -c . "$STATE/limit.json"), retrying the limit check"
        sleep 2
    done
    fail "max_pending_quotes 1 did not reject quote creation -> $code $(jq -c . "$STATE/limit.json")"
}

post_quote() {
    local hash=$1 cltv=$2 out=$3
    curl -sS --max-time 10 -o "$out" -w '%{http_code}' -X POST "$MINT_URL_QUOTE" \
        -H 'Content-Type: application/json' \
        -d "{\"amount\":$AMOUNT,\"unit\":\"sat\",\"pubkey\":\"$PUBKEY\",\"payment_hash\":\"$hash\",\"min_final_cltv_expiry_delta\":$cltv}"
}

create_quote() {
    local hash=$1 cltv=$2 out=$3
    if ! "$CLI" quote "$MINT_URL" "$hash" "$AMOUNT" --cltv "$cltv" > "$out" 2> "$STATE/quote-err.json"; then
        log "quote creation failed: $(cat "$out" "$STATE/quote-err.json")"
        return 1
    fi
    jq -er '.quote' "$out"
}

get_quote() {
    curl -sS --max-time 10 "$MINT_URL_QUOTE/$1"
}

settle_cli() {
    local quote_id=$1 preimage=$2
    "$CLI" settle "$quote_id" "$preimage" 2> "$STATE/settle-err.json"
}

expect_error() {
    local label=$1 quote_id=$2 preimage=$3 expected=$4 actual
    if settle_cli "$quote_id" "$preimage" > /dev/null; then
        fail "$label -> settle succeeded, expected $expected"
        return
    fi
    actual=$(jq -r '.code // "none"' "$STATE/settle-err.json" 2> /dev/null || echo none)
    if [[ $actual == "$expected" ]]; then
        pass "$label -> $expected"
    else
        fail "$label -> expected $expected, got $actual $(cat "$STATE/settle-err.json")"
    fi
}

run_flow() {
    step "bolt11_hold mint quote"
    PUBKEY=$("$CLI" pubkey "$SECRET_KEY")
    log "NUT-20 pubkey $PUBKEY"

    local preimage hash code quote_id body
    preimage=$(new_preimage)
    hash=$(preimage_hash "$preimage")

    quote_id=$(create_quote "$hash" $CLTV "$STATE/quote.json")
    log "quote $quote_id $(jq -c '{bolt11: .bolt11[0:20], payment_hash, expiry}' "$STATE/quote.json")"

    body=$($CLI status "$quote_id")
    log "$body"
    if [[ $(jq -r '.hold_state' <<< "$body") == UNPAID && $(jq -r '.settle_deadline' <<< "$body") == null && $(jq -r '.payment_hash' "$STATE/quote.json") == "$hash" ]]; then
        pass "quote is UNPAID with null settle_deadline and matching payment_hash"
    else
        fail "unexpected quote response $(jq -c . <<< "$body")"
    fi

    local invoice
    invoice=$(jq -r '.bolt11' "$STATE/quote.json")

    step "bob pays the hold invoice"
    ( cd "$ELECTRUM" && ./run_electrum --regtest -D /tmp/bob lnpay "$invoice" > "$STATE/lnpay.json" 2> "$STATE/lnpay.err" ) &
    local lnpay_pid=$!

    local deadline tip
    wait_for_hold_state "$quote_id" HELD 90
    body=$HOLD_BODY
    deadline=$(jq -r '.settle_deadline' <<< "$body")
    tip=$(bitcoin_tip)
    log "HELD: $(jq -c '{hold_state, settle_deadline, amount_paid}' <<< "$body") at tip $tip"
    if ((deadline > tip)) && [[ $(jq -r '.amount_paid' <<< "$body") == 0 ]]; then
        pass "hold_state HELD with settle_deadline $deadline above tip $tip and amount_paid 0"
    else
        fail "unexpected HELD state $(jq -c . <<< "$body")"
    fi

    step "settle with the preimage"
    if settle_cli "$quote_id" "$preimage" > "$STATE/settle.json" \
        && [[ $(jq -r '.hold_state' "$STATE/settle.json") == SETTLED && $(jq -r '.amount_paid' "$STATE/settle.json") == "$AMOUNT" && $(jq -r '.settle_deadline' "$STATE/settle.json") == "$deadline" ]]; then
        log "settle $(jq -c '{hold_state, settle_deadline, amount_paid}' "$STATE/settle.json")"
        pass "settle returns SETTLED with amount_paid $AMOUNT and the same settle_deadline"
    else
        fail "settle failed: $(cat "$STATE/settle.json" "$STATE/settle-err.json")"
    fi

    if settle_cli "$quote_id" "$preimage" > "$STATE/settle-again.json" && [[ $(jq -r '.hold_state' "$STATE/settle-again.json") == SETTLED ]]; then
        pass "settle is idempotent"
    else
        fail "repeat settle -> $(cat "$STATE/settle-again.json" "$STATE/settle-err.json")"
    fi

    wait "$lnpay_pid" || true
    if jq -e --arg p "$preimage" '.success and .preimage == $p' "$STATE/lnpay.json" > /dev/null 2>&1; then
        pass "bob's payment succeeded with the preimage"
    else
        fail "bob's payment: $(cat "$STATE/lnpay.json" 2> /dev/null || cat "$STATE/lnpay.err")"
    fi

    step "mint with a NUT-20 signature"
    if "$CLI" mint "$quote_id" | tee "$STATE/mint.log"; then
        if [[ $(jq -r '.amount' "$STATE/mint.log") == "$AMOUNT" ]]; then
            pass "minted $AMOUNT sat in ecash"
        else
            fail "mint produced the wrong amount"
        fi
    else
        fail "mint failed"
    fi

    body=$(get_quote "$quote_id")
    if [[ $(jq -r '.amount_issued' <<< "$body") == "$AMOUNT" ]]; then
        pass "quote shows amount_issued $AMOUNT"
    else
        fail "quote after mint: $(jq -c . <<< "$body")"
    fi

    step "error codes"
    local preimage2 hash2 quote2
    preimage2=$(new_preimage)
    hash2=$(preimage_hash "$preimage2")
    quote2=$(create_quote "$hash2" $CLTV "$STATE/quote2.json")

    expect_error "20011 wrong preimage" "$quote2" "$(new_preimage)" 20011
    expect_error "20012 settle unpaid quote" "$quote2" "$preimage2" 20012

    code=$(post_quote "$hash" $CLTV "$STATE/error.json")
    if [[ $code == 400 && $(jq -r '.code' "$STATE/error.json") == 20015 ]]; then
        pass "20015 duplicate payment hash"
    else
        fail "20015 duplicate payment hash -> $code $(jq -c . "$STATE/error.json")"
    fi

    code=$(post_quote "$(preimage_hash "$(new_preimage)")" 600 "$STATE/error.json")
    if [[ $code == 400 && $(jq -r '.code' "$STATE/error.json") == 20016 ]]; then
        pass "20016 final CLTV delta above the maximum"
    else
        fail "20016 final CLTV delta above the maximum -> $code $(jq -c . "$STATE/error.json")"
    fi

    code=$(post_quote "$(preimage_hash "$(new_preimage)")" 10 "$STATE/error.json")
    if [[ $code == 400 && $(jq -r '.code' "$STATE/error.json") == 20016 ]]; then
        pass "20016 final CLTV delta below the minimum"
    else
        fail "20016 final CLTV delta below the minimum -> $code $(jq -c . "$STATE/error.json")"
    fi

    local lockup_script
    lockup_script=8201208763a914ea4beb47def8492389a1e16634795441e1b8724588210311111111111111111111111111111111111111111111111111111111111111116775022003b1752102222222222222222222222222222222222222222222222222222222222222222268ac
    code=$(curl -sS --max-time 10 -o "$STATE/error.json" -w '%{http_code}' -X POST "$MINT_URL_QUOTE" \
        -H 'Content-Type: application/json' \
        -d "{\"amount\":$AMOUNT,\"unit\":\"sat\",\"pubkey\":\"$PUBKEY\",\"payment_hash\":\"$(preimage_hash "$(new_preimage)")\",\"lockup\":{\"script\":\"$lockup_script\"}}")
    if [[ $code == 400 && $(jq -r '.code' "$STATE/error.json") == 20017 ]]; then
        pass "20017 lockup script of another payment hash"
    else
        fail "20017 lockup script of another payment hash -> $code $(jq -c . "$STATE/error.json")"
    fi

    step "deadline: 20014 while held, then 20013 after the cancel"
    local preimage3 hash3 quote3 invoice3 deadline3 tip3 mine3
    preimage3=$(new_preimage)
    hash3=$(preimage_hash "$preimage3")
    quote3=$(create_quote "$hash3" $CLTV_MIN "$STATE/quote3.json")
    invoice3=$(jq -r '.bolt11' "$STATE/quote3.json")
    log "quote $quote3 with min_final_cltv_expiry_delta $CLTV_MIN"
    ( cd "$ELECTRUM" && ./run_electrum --regtest -D /tmp/bob lnpay "$invoice3" --timeout 900 > "$STATE/lnpay3.json" 2> "$STATE/lnpay3.err" ) &
    local lnpay3_pid=$!

    wait_for_hold_state "$quote3" HELD 90
    deadline3=$(jq -r '.settle_deadline' <<< "$HOLD_BODY")
    tip3=$(bitcoin_tip)
    mine3=$((deadline3 + 1 - tip3))
    log "tip $tip3, settle_deadline $deadline3, mining $mine3 blocks to height $((deadline3 + 1))"
    if ((mine3 > 0)); then
        mine_blocks "$mine3"
    fi
    wait_for_lnd_height $((deadline3 + 1))

    local late_code
    if settle_cli "$quote3" "$preimage3" > /dev/null; then
        fail "settle past the deadline succeeded"
    fi
    late_code=$(jq -r '.code // "none"' "$STATE/settle-err.json" 2> /dev/null || echo none)
    log "settle past the deadline: $(cat "$STATE/settle-err.json")"
    if [[ $late_code == 20014 ]]; then
        pass "20014 settle at height $((deadline3 + 1)) past settle_deadline $deadline3 while HELD"
    elif [[ $late_code == 20013 ]]; then
        fail "20014 not observed: the processor cancelled before the settle landed (timing), so 20013 was returned first"
    else
        fail "settle past the deadline -> $late_code $(cat "$STATE/settle-err.json")"
    fi

    wait_for_hold_state "$quote3" CANCELLED 60
    log "CANCELLED: $(jq -c '{hold_state, settle_deadline}' <<< "$HOLD_BODY")"
    expect_error "20013 settle of the cancelled quote" "$quote3" "$preimage3" 20013

    wait "$lnpay3_pid" || true
    if jq -e '.success == false' "$STATE/lnpay3.json" > /dev/null 2>&1; then
        pass "bob's payment for the cancelled quote failed"
    else
        fail "bob's payment for the cancelled quote: $(cat "$STATE/lnpay3.json" 2> /dev/null || cat "$STATE/lnpay3.err")"
    fi
}

main() {
    stack_up
    restart_mintd "$DEFAULT_MARGIN"
    check_mint_info
    run_flow
    check_quote_limit

    step "summary"
    log "passed: $PASSED failed: $FAILED"
    if ((FAILED > 0)); then
        return 1
    fi
}

if [[ -n ${POC_RUN_LOG:-} ]]; then
    main "$@"
else
    start_run m1
    finish() {
        rc=$?
        trap - EXIT
        if ((rc == 0)); then end_run PASS; else end_run FAIL; fi
        exit "$rc"
    }
    trap finish EXIT
    trap 'on_error $LINENO' ERR
    main "$@"
fi
