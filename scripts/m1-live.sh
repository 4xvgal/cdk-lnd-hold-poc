#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
CDK=$ROOT/cdk
ELECTRUM=$ROOT/electrum
STATE=/tmp/m1-live
LND_CONTAINER=electrum-regtest-lnd
PROCESSOR_PORT=8090
MINT_URL=http://127.0.0.1:3338
MINT_URL_QUOTE=$MINT_URL/v1/mint/quote/bolt11_hold
BITCOIN_CLI="bitcoin-cli -rpcuser=doggman -rpcpassword=donkey -rpcport=18554 -regtest"
MNEMONIC="abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
SECRET_KEY=0000000000000000000000000000000000000000000000000000000000000003
AMOUNT=10000
CLTV=432
CLTV_MIN=144
FAILED=0
PASSED=0

export HOME=~
export PATH=$ELECTRUM/env/bin:$PATH

install_electrumx() {
    local src=${ELECTRUMX_SRC:-/home/jin/github.com/electrumx}
    mkdir -p "$STATE/bin"
    if [[ -x $src/electrumx_server ]]; then
        cat > "$STATE/bin/electrumx_server" <<EOF
#!/usr/bin/env bash
exec "$ELECTRUM/env/bin/python" "$src/electrumx_server" "\$@"
EOF
        chmod +x "$STATE/bin/electrumx_server"
        export PATH=$STATE/bin:$PATH
    fi
    command -v electrumx_server > /dev/null
}

log() { printf '%s\n' "$*"; }
step() { printf '\n=== %s ===\n' "$*"; }

pass() {
    PASSED=$((PASSED + 1))
    log "PASS $*"
}

fail() {
    FAILED=$((FAILED + 1))
    log "FAIL $*"
}

on_error() {
    local line=$1
    log "ABORTED at scripts/m1-live.sh:$line"
    for f in bitcoind electrumx bob lnd-mint payment-processor mintd; do
        if [[ -f $STATE/$f.log ]]; then
            log "--- tail $STATE/$f.log ---"
            tail -n 15 "$STATE/$f.log"
        fi
    done
    exit 1
}
trap 'on_error $LINENO' ERR

wait_for_tcp() {
    local host=$1 port=$2 timeout=${3:-60} elapsed=0
    while ! (exec 3<>"/dev/tcp/$host/$port") 2> /dev/null; do
        if ((elapsed >= timeout)); then
            log "timeout waiting for $host:$port"
            return 1
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
}

wait_for_http() {
    local url=$1 timeout=${2:-60} elapsed=0
    while ! curl -fsS --max-time 5 "$url" > /dev/null 2>&1; do
        if ((elapsed >= timeout)); then
            log "timeout waiting for $url"
            return 1
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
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

stop_all() {
    ( cd "$ELECTRUM" && ./tests/regtest/regtest.sh stop bob > /dev/null 2>&1 ) || true
    pkill -f "$CDK/target/debug/cdk-mintd" > /dev/null 2>&1 || true
    pkill -f "$CDK/target/debug/cdk-payment-processor" > /dev/null 2>&1 || true
    pkill -f "$ELECTRUM/env/.*electrumx_server" > /dev/null 2>&1 || true
    pkill -f "run_electrumx.sh" > /dev/null 2>&1 || true
    pkill -f "bitcoind -regtest" > /dev/null 2>&1 || true
    pkill -f "run_bitcoind.sh" > /dev/null 2>&1 || true
    docker rm -f "$LND_CONTAINER" > /dev/null 2>&1 || true
    sleep 1
}

mine_blocks() {
    $BITCOIN_CLI generatetoaddress "$1" "$($BITCOIN_CLI getnewaddress)" > /dev/null
}

lnd_cli() {
    docker exec "$LND_CONTAINER" lncli --network=regtest "$@"
}

wait_for_lnd_height() {
    local target=$1 timeout=${2:-120} elapsed=0 height
    while true; do
        height=$(lnd_cli getinfo 2> /dev/null | jq -r '.block_height // 0')
        if [[ -n $height ]] && ((height >= target)); then
            return 0
        fi
        if ((elapsed >= timeout)); then
            log "timeout waiting for LND height $target (at $height)"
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

bitcoin_tip() {
    $BITCOIN_CLI getblockcount
}

start_bitcoind() {
    step "bitcoind"
    ( cd "$ELECTRUM" && nohup ./tests/regtest/run_bitcoind.sh > "$STATE/bitcoind.log" 2>&1 & )
    wait_for_tcp 127.0.0.1 18554 60
    local elapsed=0
    until $BITCOIN_CLI getwalletinfo > /dev/null 2>&1 && (($($BITCOIN_CLI getblockcount 2> /dev/null || echo 0) >= 150)); do
        if ((elapsed >= 90)); then
            log "bitcoind wallet not ready"
            return 1
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    log "bitcoind tip $(bitcoin_tip)"
}

start_electrumx() {
    step "electrumx"
    ( cd "$ELECTRUM" && nohup ./tests/regtest/run_electrumx.sh > "$STATE/electrumx.log" 2>&1 & )
    wait_for_tcp 127.0.0.1 51001 90
    log "electrumx listening on 51001"
}

start_bob() {
    step "bob (swapserver node)"
    cd "$ELECTRUM"
    ./tests/regtest/regtest.sh init bob > "$STATE/bob.log" 2>&1
    ./tests/regtest/regtest.sh setconfig bob lightning_listen localhost:9735 >> "$STATE/bob.log" 2>&1
    ./tests/regtest/regtest.sh setconfig bob plugins.swapserver.enabled true >> "$STATE/bob.log" 2>&1
    ./tests/regtest/regtest.sh setconfig bob plugins.swapserver.port 5455 >> "$STATE/bob.log" 2>&1
    ./tests/regtest/regtest.sh setconfig bob nostr_relays "''" >> "$STATE/bob.log" 2>&1
    ./tests/regtest/regtest.sh new_block >> "$STATE/bob.log" 2>&1
    ./tests/regtest/regtest.sh start bob >> "$STATE/bob.log" 2>&1
    log "bob started: $(./run_electrum --regtest -D /tmp/bob nodeid)"
}

start_lnd() {
    step "mint LND (docker)"
    cd "$ELECTRUM"
    ./tests/regtest/regtest.sh init lnd > "$STATE/lnd-mint.log" 2>&1
    ./tests/regtest/regtest.sh start lnd >> "$STATE/lnd-mint.log" 2>&1
    docker exec "$LND_CONTAINER" cat /root/.lnd/tls.cert > "$STATE/tls.cert"
    docker exec "$LND_CONTAINER" cat /root/.lnd/data/chain/bitcoin/regtest/admin.macaroon > "$STATE/admin.macaroon"
    chmod 600 "$STATE/admin.macaroon"
    log "lnd ready: $(lnd_cli getinfo | jq -r '.identity_pubkey')"
}

open_channel() {
    step "bob -> LND channel"
    cd "$ELECTRUM"
    ./tests/regtest/regtest.sh swapserver_lnd_channel > "$STATE/channel.log" 2>&1
    log "channel active"
    lnd_cli listchannels | jq -c '.channels[] | {remote_pubkey, local_balance, remote_balance, active}'
}

build() {
    step "build cdk binaries"
    cd "$CDK"
    cargo build -p cdk-payment-processor --no-default-features --features lnd-hold --bin cdk-payment-processor
    cargo build -p cdk-mintd --no-default-features --features grpc-processor,sqlite --bin cdk-mintd
    cargo build -p cdk --example bolt11-hold-mint
}

start_processor() {
    step "cdk-payment-processor (LND hold)"
    cd "$STATE"
    CDK_PAYMENT_PROCESSOR_BACKEND=LND_HOLD \
    CDK_PAYMENT_PROCESSOR_LISTEN_HOST=127.0.0.1 \
    CDK_PAYMENT_PROCESSOR_LISTEN_PORT=$PROCESSOR_PORT \
    CDK_PAYMENT_PROCESSOR_LND_ADDRESS=https://127.0.0.1:10009 \
    CDK_PAYMENT_PROCESSOR_LND_CERT_FILE=$STATE/tls.cert \
    CDK_PAYMENT_PROCESSOR_LND_MACAROON_FILE=$STATE/admin.macaroon \
    CDK_PAYMENT_PROCESSOR_LND_HOLD_SETTLE_DB_PATH=$STATE/settle.sqlite \
    nohup "$CDK/target/debug/cdk-payment-processor" --enable-logging > "$STATE/payment-processor.log" 2>&1 &
    wait_for_tcp 127.0.0.1 $PROCESSOR_PORT 60
    log "payment processor listening on $PROCESSOR_PORT"
}

write_mintd_config() {
    cat > "$STATE/mintd.toml" <<EOF
[info]
url = "$MINT_URL/"
listen_host = "127.0.0.1"
listen_port = 3338
mnemonic = "env:CDK_MINTD_MNEMONIC"
enable_info_page = false

[info.http_cache]
backend = "memory"
ttl = 60
tti = 60

[database]
engine = "sqlite"

[onchain]
onchain_backend = "none"

[[payment_backend]]
backend = "grpcprocessor"
unit = "sat"

[grpc_processor]
supported_units = ["sat"]
address = "127.0.0.1"
port = $PROCESSOR_PORT
allow_insecure = true
EOF
}

start_mintd() {
    step "cdk-mintd (bolt11_hold over gRPC processor)"
    rm -rf "$STATE/mintd"
    mkdir -p "$STATE/mintd"
    write_mintd_config
    CDK_MINTD_MNEMONIC="$MNEMONIC" "$CDK/target/debug/cdk-mintd" --work-dir "$STATE/mintd" config init --new-mint --file "$STATE/mintd.toml" > "$STATE/mintd-init.log" 2>&1
    CDK_MINTD_MNEMONIC="$MNEMONIC" nohup "$CDK/target/debug/cdk-mintd" --work-dir "$STATE/mintd" > "$STATE/mintd.log" 2>&1 &
    wait_for_http "$MINT_URL/v1/info" 90
    local methods
    methods=$(curl -fsS --max-time 5 "$MINT_URL/v1/info" | jq -r '[.nuts["4"].methods[].method] | join(",")')
    log "mint payment methods: $methods"
    if [[ $methods == *bolt11_hold* ]]; then
        pass "mintd exposes bolt11_hold in /v1/info"
    else
        fail "mintd does not list bolt11_hold in /v1/info (methods: $methods)"
    fi
}

post_quote() {
    local hash=$1 cltv=$2 out=$3
    curl -sS --max-time 10 -o "$out" -w '%{http_code}' -X POST "$MINT_URL_QUOTE" \
        -H 'Content-Type: application/json' \
        -d "{\"amount\":$AMOUNT,\"unit\":\"sat\",\"pubkey\":\"$PUBKEY\",\"payment_hash\":\"$hash\",\"min_final_cltv_expiry_delta\":$cltv}"
}

create_quote() {
    local hash=$1 cltv=$2 out=$3 code
    code=$(post_quote "$hash" "$cltv" "$out")
    if [[ $code != 200 ]]; then
        log "quote creation failed: http $code $(jq -c . "$out" 2> /dev/null || cat "$out")"
        return 1
    fi
    jq -er '.quote' "$out"
}

get_quote() {
    curl -sS --max-time 10 "$MINT_URL_QUOTE/$1"
}

settle_quote() {
    local quote_id=$1 preimage=$2 out=$3
    curl -sS --max-time 20 -o "$out" -w '%{http_code}' -X POST "$MINT_URL_QUOTE/$quote_id/settle" \
        -H 'Content-Type: application/json' -d "{\"preimage\":\"$preimage\"}"
}

expect_error() {
    local label=$1 quote_id=$2 preimage=$3 expected=$4 code actual
    code=$(settle_quote "$quote_id" "$preimage" "$STATE/error.json")
    actual=$(jq -r '.code // "none"' "$STATE/error.json" 2> /dev/null || echo none)
    if [[ $code == 400 && $actual == "$expected" ]]; then
        pass "$label -> $expected"
    else
        fail "$label -> expected 400/$expected, got $code/$actual $(jq -c . "$STATE/error.json" 2> /dev/null || true)"
    fi
}

run_flow() {
    step "bolt11_hold mint quote"
    PUBKEY=$("$CDK/target/debug/examples/bolt11-hold-mint" pubkey "$SECRET_KEY")
    log "NUT-20 pubkey $PUBKEY"

    local preimage hash code quote_id body
    preimage=$(new_preimage)
    hash=$(preimage_hash "$preimage")

    quote_id=$(create_quote "$hash" $CLTV "$STATE/quote.json")
    log "quote $quote_id"
    log "$(jq -c '{quote, hold_state, settle_deadline, amount_paid, payment_hash, expiry}' "$STATE/quote.json")"

    if [[ $(jq -r '.hold_state' "$STATE/quote.json") == UNPAID && $(jq -r '.settle_deadline' "$STATE/quote.json") == null && $(jq -r '.payment_hash' "$STATE/quote.json") == "$hash" ]]; then
        pass "quote is UNPAID with null settle_deadline and matching payment_hash"
    else
        fail "unexpected quote response $(jq -c . "$STATE/quote.json")"
    fi

    local invoice
    invoice=$(jq -r '.request' "$STATE/quote.json")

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
    code=$(settle_quote "$quote_id" "$preimage" "$STATE/settle.json")
    log "settle http $code $(jq -c '{hold_state, settle_deadline, amount_paid}' "$STATE/settle.json")"
    if [[ $code == 200 && $(jq -r '.hold_state' "$STATE/settle.json") == SETTLED && $(jq -r '.amount_paid' "$STATE/settle.json") == "$AMOUNT" && $(jq -r '.settle_deadline' "$STATE/settle.json") == "$deadline" ]]; then
        pass "settle returns SETTLED with amount_paid $AMOUNT and the same settle_deadline"
    else
        fail "unexpected settle response"
    fi

    code=$(settle_quote "$quote_id" "$preimage" "$STATE/settle-again.json")
    if [[ $code == 200 && $(jq -r '.hold_state' "$STATE/settle-again.json") == SETTLED ]]; then
        pass "settle is idempotent"
    else
        fail "repeat settle -> $code $(jq -c . "$STATE/settle-again.json")"
    fi

    wait "$lnpay_pid" || true
    if jq -e --arg p "$preimage" '.success and .preimage == $p' "$STATE/lnpay.json" > /dev/null 2>&1; then
        pass "bob's payment succeeded with the preimage"
    else
        fail "bob's payment: $(cat "$STATE/lnpay.json" 2> /dev/null || cat "$STATE/lnpay.err")"
    fi

    step "mint with a NUT-20 signature"
    if "$CDK/target/debug/examples/bolt11-hold-mint" mint "$MINT_URL" "$quote_id" "$SECRET_KEY" | tee "$STATE/mint.log"; then
        if grep -q "minted $AMOUNT sat" "$STATE/mint.log"; then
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

    step "deadline: 20014 while held, then 20013 after the cancel"
    local preimage3 hash3 quote3 invoice3 deadline3 tip3 mine3
    preimage3=$(new_preimage)
    hash3=$(preimage_hash "$preimage3")
    quote3=$(create_quote "$hash3" $CLTV_MIN "$STATE/quote3.json")
    invoice3=$(jq -r '.request' "$STATE/quote3.json")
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

    code=$(settle_quote "$quote3" "$preimage3" "$STATE/settle-late.json")
    log "settle past the deadline: http $code $(jq -c '{code, detail, hold_state}' "$STATE/settle-late.json")"
    if [[ $code == 400 && $(jq -r '.code' "$STATE/settle-late.json") == 20014 ]]; then
        pass "20014 settle at height $((deadline3 + 1)) past settle_deadline $deadline3 while HELD"
    elif [[ $code == 400 && $(jq -r '.code' "$STATE/settle-late.json") == 20013 ]]; then
        fail "20014 not observed: the processor cancelled before the settle landed (timing), so 20013 was returned first"
    else
        fail "settle past the deadline -> $code $(jq -c . "$STATE/settle-late.json")"
    fi

    wait_for_hold_state "$quote3" CANCELLED 60
    log "CANCELLED: $(jq -c '{hold_state, settle_deadline}' <<< "$HOLD_BODY")"
    code=$(settle_quote "$quote3" "$preimage3" "$STATE/settle-cancelled.json")
    if [[ $code == 400 && $(jq -r '.code' "$STATE/settle-cancelled.json") == 20013 ]]; then
        pass "20013 settle of the cancelled quote"
    else
        fail "20013 settle of the cancelled quote -> $code $(jq -c . "$STATE/settle-cancelled.json")"
    fi

    wait "$lnpay3_pid" || true
    if jq -e '.success == false' "$STATE/lnpay3.json" > /dev/null 2>&1; then
        pass "bob's payment for the cancelled quote failed"
    else
        fail "bob's payment for the cancelled quote: $(cat "$STATE/lnpay3.json" 2> /dev/null || cat "$STATE/lnpay3.err")"
    fi
}

main() {
    mkdir -p "$STATE"
    stop_all
    install_electrumx
    start_bitcoind
    start_electrumx
    start_bob
    start_lnd
    open_channel
    build
    start_processor
    start_mintd
    run_flow

    step "summary"
    log "passed: $PASSED failed: $FAILED"
    if ((FAILED > 0)); then
        exit 1
    fi
}

main "$@"
