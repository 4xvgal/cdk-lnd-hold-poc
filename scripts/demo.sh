#!/usr/bin/env bash
set -Eeuo pipefail

SELF=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")
ROOT=$(cd -- "$(dirname -- "$SELF")/.." && pwd)
source "$ROOT/scripts/poc-stack.sh"
source "$ROOT/electrum/tests/regtest/poc.sh"

SWAPS=$poc_swaps_dir
MAX_FEE=200000

cd "$poc_electrum"

die() {
    printf 'FAILED: %s\n' "$*" >&2
    exit 1
}

expect() {
    local actual=$1 expected=$2 what=$3
    [[ $actual == "$expected" ]] || die "$what is $actual, expected $expected"
}

balance_sat() {
    local balance
    balance=$(poc_user_balance_sat)
    [[ $balance =~ ^[0-9]+$ ]] || die "user balance is '$balance', not a number of sat"
    printf '%s' "$balance"
}

preimage_hash() {
    printf '%s' "$1" | xxd -r -p | sha256sum | cut -d' ' -f1
}

scene_stack_up() {
    poc_stack up
    curl -fsS --max-time 5 "$MINT_URL/v1/info" \
        | jq -e '.nuts["4"].methods[] | select(.method == "bolt11_hold")' > /dev/null \
        || die "the mint does not advertise bolt11_hold in /v1/info"
    printf 'mint %s advertises bolt11_hold, swapserver http://127.0.0.1:5455 is up\n' "$MINT_URL"
}

scene_happy_swap() {
    local before after onchain spent fee quote summary hash funding claim preimage locktime deadline status
    poc_stack restart-mint
    poc_user_init
    before=$(balance_sat)
    printf 'user onchain balance before the swap: %s sat\n' "$before"
    new_blocks 1
    poc_swap > /dev/null
    summary=$poc_user_dir/swap.json
    expect "$(jq -r '.status' "$summary")" swapped "swap status"
    quote=$(jq -r '.quote' "$summary")
    locktime=$(jq -r '.locktime' "$summary")
    deadline=$(jq -r '.settle_deadline' "$summary")
    grep -q 'swap conditions ok' "$poc_user_dir/swap.log" \
        || die "the client did not check the swap conditions before funding"
    printf 'mint quote %s went HELD and the client checked the deadline before funding\n' "$quote"
    printf '  settle_deadline %s vs onchain locktime %s, %s blocks of margin\n' \
        "$deadline" "$locktime" "$((deadline - locktime))"
    funding=$(jq -r '.funding_txid' "$summary")
    onchain=$(jq -r '.onchain_amount_sat' "$summary")
    printf 'funding tx %s locks %s sat in the swapserver script\n' "$funding" "$onchain"
    claim=$(jq -r '.claim_txid' "$summary")
    preimage=$(jq -r '.preimage' "$summary")
    hash=$(jq -r '.payment_hash' "$summary")
    expect "$(preimage_hash "$preimage")" "$hash" "sha256 of the claim preimage"
    printf 'bob claimed the lockup in tx %s, revealing preimage %s\n' "$claim" "$preimage"
    status=$(poc_quote_status "$quote")
    expect "$(jq -r '.hold_state' <<< "$status")" SETTLED "mint quote $quote hold_state"
    expect "$(jq -r '.amount_paid' <<< "$status")" "$poc_swap_amount" "amount paid on quote $quote"
    printf 'the client settled the quote with that preimage: SETTLED, amount_paid %s sat\n' \
        "$poc_swap_amount"
    expect "$(jq -r '.ecash_amount_sat' "$summary")" "$poc_swap_amount" "minted ecash amount"
    printf 'minted ecash: %s sat\n' "$poc_swap_amount"
    after=$(balance_sat)
    spent=$((before - after))
    fee=$((spent - onchain))
    ((fee > 0 && fee <= MAX_FEE)) \
        || die "the user spent $spent sat, not lockup $onchain + a fee up to $MAX_FEE sat"
    printf 'user balance %s -> %s sat: spent %s sat onchain (lockup %s + fee %s), %s sat in ecash\n' \
        "$before" "$after" "$spent" "$onchain" "$fee" "$poc_swap_amount"
}

scene_offline() {
    local before after onchain spent fee quote summary hash funding vout deadline locktime
    local watch watches claim preimage minted
    poc_stack restart-mint
    poc_user_init
    before=$(balance_sat)
    printf 'user onchain balance before the swap: %s sat\n' "$before"
    new_blocks 1
    poc_swap --exit-after-broadcast > /dev/null
    summary=$poc_user_dir/swap.json
    expect "$(jq -r '.status' "$summary")" funded "swap status"
    quote=$(jq -r '.quote' "$summary")
    hash=$(jq -r '.payment_hash' "$summary")
    funding=$(jq -r '.funding_txid' "$summary")
    printf 'the user funds tx %s and goes offline, mint quote %s stays open\n' "$funding" "$quote"
    watch=$SWAPS/$hash.watch.json
    [[ -e $watch ]] || die "no watch file at $watch"
    jq -e 'has("refund_privkey") | not' "$watch" > /dev/null \
        || die "the watch file carries the refund key"
    vout=$(jq -r '.funding_vout' "$watch")
    locktime=$(jq -r '.locktime' "$watch")
    deadline=$(jq -r '.settle_deadline' "$watch")
    printf 'the watch file has no private key: outpoint %s:%s, locktime %s, settle_deadline %s\n' \
        "$funding" "$vout" "$locktime" "$deadline"
    poc_wait_for_quote_state "$quote" HELD 30
    printf 'mint quote %s is HELD and nobody is online to settle it\n' "$quote"
    poc_watcher > /dev/null
    watches=$poc_user_dir/watch.json
    expect "$(jq -r '.watches[0].status' "$watches")" settled "watcher status"
    expect "$(jq -r '.watches[0].quote' "$watches")" "$quote" "watcher quote"
    claim=$(jq -r '.watches[0].claim_txid' "$watches")
    preimage=$(jq -r '.watches[0].preimage' "$watches")
    expect "$(preimage_hash "$preimage")" "$hash" "sha256 of the watcher preimage"
    printf 'the watcher saw bob claim the lockup in tx %s, extracted preimage %s and settled\n' \
        "$claim" "$preimage"
    poc_wait_for_quote_state "$quote" SETTLED 60
    expect "$(jq -r '.amount_paid' <<< "$(poc_quote_status "$quote")")" "$poc_swap_amount" \
        "amount paid on quote $quote"
    printf 'mint quote %s is SETTLED, amount_paid %s sat\n' "$quote" "$poc_swap_amount"
    minted=$(poc_mint "$quote")
    expect "$(jq -r '.amount' <<< "$minted")" "$poc_swap_amount" "late mint amount"
    printf 'the user is back and mints %s sat ecash\n' "$poc_swap_amount"
    onchain=$(jq -r '.onchain_amount_sat' "$summary")
    after=$(balance_sat)
    spent=$((before - after))
    fee=$((spent - onchain))
    ((fee > 0 && fee <= MAX_FEE)) \
        || die "the user spent $spent sat, not lockup $onchain + a fee up to $MAX_FEE sat"
    printf 'user balance %s -> %s sat: spent %s sat onchain (lockup %s + fee %s), %s sat in ecash\n' \
        "$before" "$after" "$spent" "$onchain" "$fee" "$poc_swap_amount"
}

scene_deadline() {
    local before after onchain lost fee quote summary hash funding vout deadline locktime
    local height claim claim_tx preimage
    poc_stack restart-mint 300
    poc_user_init
    before=$(balance_sat)
    printf 'user onchain balance before the swap: %s sat\n' "$before"
    new_blocks 1
    poc_swap --exit-after-broadcast > /dev/null
    summary=$poc_user_dir/swap.json
    expect "$(jq -r '.status' "$summary")" funded "swap status"
    quote=$(jq -r '.quote' "$summary")
    hash=$(jq -r '.payment_hash' "$summary")
    funding=$(jq -r '.funding_txid' "$summary")
    vout=$(jq -r '.funding_vout' "$SWAPS/$hash.watch.json")
    deadline=$(jq -r '.settle_deadline' "$summary")
    locktime=$(jq -r '.locktime' "$summary")
    printf 'quote %s is HELD, settle_deadline %s, onchain locktime %s, and no watcher runs\n' \
        "$quote" "$deadline" "$locktime"
    new_blocks 1
    claim=$(poc_lockup_spender "$funding" "$vout" 60)
    new_blocks 1
    claim_tx=$($bitcoin_cli getrawtransaction "$claim" 1)
    jq -e --arg txid "$funding" --argjson vout "$vout" \
        '.vin[0].txid == $txid and .vin[0].vout == $vout' <<< "$claim_tx" > /dev/null \
        || die "claim tx $claim does not spend $funding:$vout"
    preimage=$(jq -r '.vin[0].txinwitness[1]' <<< "$claim_tx")
    expect "$(preimage_hash "$preimage")" "$hash" "sha256 of the preimage in claim tx $claim"
    printf 'bob claimed the lockup in tx %s, revealing preimage %s, before any deadline\n' \
        "$claim" "$preimage"
    height=$(bitcoin_tip)
    if ((deadline >= height)); then
        new_blocks $((deadline - height + 2))
    fi
    poc_wait_for_quote_state "$quote" CANCELLED 120
    height=$(bitcoin_tip)
    ((height > deadline)) || die "height $height is not past settle_deadline $deadline"
    printf 'height %s passed settle_deadline %s: the mint cancelled, quote is CANCELLED\n' \
        "$height" "$deadline"
    wait_until_lnd_invoice_state "$hash" CANCELED
    printf "bob's lightning payment failed and the mint issued no ecash\n"
    if poc_mint "$quote" > /dev/null 2>&1; then
        die "minting the cancelled quote succeeded"
    fi
    printf 'minting the cancelled quote is refused\n'
    onchain=$(jq -r '.onchain_amount_sat' "$summary")
    after=$(balance_sat)
    lost=$((before - after))
    fee=$((lost - onchain))
    ((fee >= 0 && fee <= MAX_FEE)) \
        || die "the user lost $lost sat, not lockup $onchain + a fee up to $MAX_FEE sat"
    printf 'user balance %s -> %s sat: lost %s sat (lockup %s + fee %s), no ecash\n' \
        "$before" "$after" "$lost" "$onchain" "$fee"
}

scene_abort() {
    local before after summary hash
    poc_stack restart-mint 380
    poc_user_init
    before=$(balance_sat)
    printf 'user onchain balance before the swap: %s sat\n' "$before"
    new_blocks 1
    if poc_swap > /dev/null 2>&1; then
        die "the client funded the swap although settle_deadline was too low"
    fi
    summary=$poc_user_dir/swap.json
    expect "$(jq -r '.status' "$summary")" failed "swap status"
    jq -e '.error | test("settle_deadline")' "$summary" > /dev/null \
        || die "the swap did not fail on the deadline check"
    printf 'the client refused to fund the swap: %s\n' "$(jq -r '.error' "$summary")"
    jq -e 'has("funding_txid") | not' "$summary" > /dev/null \
        || die "the swap built a funding tx"
    hash=$(jq -r '.payment_hash' "$summary")
    [[ ! -e $SWAPS/$hash.json ]] || die "the recovery file $SWAPS/$hash.json exists"
    expect "$(jq 'length' <<< "$($bitcoin_cli getrawmempool)")" 0 "mempool size"
    printf 'nothing was broadcast: empty mempool, no recovery file\n'
    after=$(balance_sat)
    expect "$after" "$before" "user balance"
    printf 'user balance unchanged at %s sat\n' "$after"
}

SCENES=(scene_stack_up scene_happy_swap scene_offline scene_deadline scene_abort)
SCENE_TITLES=(
    "stack up"
    "happy swap: onchain BTC becomes ecash"
    "user offline: a key-less watcher settles"
    "no watcher: the deadline passes"
    "safety abort: the deadline check refuses to fund"
)
SCENE_NOTES=(
    "bitcoind, ElectrumX, the swapserver, the mint LND, the hold processor and cdk-mintd come up; the mint advertises bolt11_hold."
    "the user swaps 400000 sat: quote HELD, deadline check, funding broadcast, bob claims with the preimage, the client settles and ecash is minted."
    "the user exits after the funding broadcast; the watcher reads the key-less watch file, settles from bob's claim, and the user mints later."
    "no watcher runs, bob claims the lockup onchain, the mint cancels at settle_deadline and the user loses the lockup."
    "the mint accepts the payment only until a deadline below the locktime: the client refuses to fund, nothing is broadcast and the balance is unchanged."
)
TABLE_ROWS=(
    "happy swap|400000 sat onchain became ecash, mint quote SETTLED"
    "user offline|the key-less watcher settled, the user minted later"
    "no watcher|quote CANCELLED, bob claimed onchain, the user lost the lockup"
    "safety abort|the deadline check failed, nothing broadcast, no balance change"
)
NO_PAUSE=0

usage() {
    printf 'usage: %s [--no-pause] [--scene 0-4]\n' "$0"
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

main() {
    local index status=0 row name outcome
    local -a results=()
    printf '\033[1mBOLT11 HOLD POC DEMO\033[0m: NUT-XX hold invoices over LND, regtest\n'
    banner 0
    if bash "$SELF" --scene 0; then
        printf 'the stack is up\n'
    else
        printf 'FAILED: the stack did not come up\n' >&2
        exit 1
    fi
    for index in 1 2 3 4; do
        banner "$index"
        if bash "$SELF" --scene "$index"; then
            results+=("PASS")
        else
            results+=("FAIL")
            status=1
        fi
    done
    printf '\n\033[1m== demo summary ==\033[0m\n'
    printf '%-14s %-63s %s\n' "SCENE" "WHAT HAPPENED" "RESULT"
    index=0
    for row in "${TABLE_ROWS[@]}"; do
        name=${row%%|*}
        outcome=${row#*|}
        printf '%-14s %-63s %s\n' "$name" "$outcome" "${results[$index]}"
        index=$((index + 1))
    done
    if ((status == 0)); then
        printf '\nall four scenes passed\n'
    else
        printf '\nnot all scenes passed\n' >&2
    fi
    return "$status"
}

scene=
while (($# > 0)); do
    case $1 in
        --no-pause) NO_PAUSE=1 ;;
        --scene) scene=$2; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
    shift
done

if [[ -n $scene ]]; then
    "${SCENES[$scene]}"
else
    main
fi
