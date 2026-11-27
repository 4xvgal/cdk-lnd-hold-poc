#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
CDK=${POC_STACK_CDK:-$ROOT/cdk}
ELECTRUM=${POC_STACK_ELECTRUM:-$ROOT/electrum}
STATE=${POC_STACK_STATE:-/tmp/poc-stack}
RUNS=$STATE/run
LND_CONTAINER=${POC_STACK_LND_CONTAINER:-electrum-regtest-lnd}
CLI=$CDK/target/debug/examples/bolt11-hold-mint
PROCESSOR_PORT=${POC_STACK_PROCESSOR_PORT:-8090}
MINT_URL=${POC_STACK_MINT_URL:-http://127.0.0.1:3338}
MINT_URL_QUOTE=$MINT_URL/v1/mint/quote/bolt11_hold
BITCOIN_CLI="bitcoin-cli -rpcuser=doggman -rpcpassword=donkey -rpcport=18554 -regtest"
MNEMONIC="abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
DEFAULT_MARGIN=22
DEFAULT_MAX_PENDING_QUOTES=100

export PATH=$ELECTRUM/env/bin:$PATH

RUN_ID=
RUN_START=0

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
step() { log ""; log "=== $* ==="; }

start_run() {
    RUN_ID=$1
    RUN_START=$(date +%s)
    mkdir -p "$RUNS"
    export POC_RUN_LOG=${POC_RUN_LOG_FILE:-$RUNS/$RUN_ID.$$.log}
    : > "$POC_RUN_LOG"
    if [[ ${POC_RUN_TEE:-1} == 1 ]]; then
        exec > >(tee -a "$POC_RUN_LOG") 2>&1
    fi
    log "start $RUN_ID, log $POC_RUN_LOG"
}

end_run() {
    printf 'RESULT %s %s %ss\n' "$RUN_ID" "$1" "$(( $(date +%s) - RUN_START ))"
}

bg_run() {
    local name=$1
    shift
    mkdir -p "$RUNS"
    local logfile
    logfile=$(mktemp -p "$RUNS" "$name.XXXXXX.log")
    POC_RUN_LOG= POC_RUN_LOG_FILE=$logfile POC_RUN_TEE=0 nohup "$@" >> "$logfile" 2>&1 &
    printf '%s\n' "$logfile"
}

port_open() { (exec 3<>"/dev/tcp/$1/$2") > /dev/null 2>&1; }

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

wait_for_tcp() {
    local host=$1 port=$2 timeout=${3:-60} elapsed=0
    while ! port_open "$host" "$port"; do
        if ((elapsed >= timeout * 5)); then
            log "timeout waiting for $host:$port"
            return 1
        fi
        sleep 0.2
        elapsed=$((elapsed + 1))
    done
}

wait_for_http() {
    local url=$1 timeout=${2:-60} elapsed=0
    while ! curl -fsS --max-time 5 "$url" > /dev/null 2>&1; do
        if ((elapsed >= timeout * 5)); then
            log "timeout waiting for $url"
            return 1
        fi
        sleep 0.2
        elapsed=$((elapsed + 1))
    done
}

lnd_cli() {
    docker exec "$LND_CONTAINER" lncli --network=regtest "$@"
}

bitcoin_tip() {
    $BITCOIN_CLI getblockcount
}

mine_blocks() {
    $BITCOIN_CLI generatetoaddress "$1" "$($BITCOIN_CLI getnewaddress)" > /dev/null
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
        if ((elapsed > 0 && elapsed % 5 == 0)); then
            log "waiting for LND height $target, at $height"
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
    rm -f "$STATE/mint-margin" "$STATE/mint-bins"
    sleep 1
}

start_bitcoind() {
    step "bitcoind"
    ( cd "$ELECTRUM" && exec nohup ./tests/regtest/run_bitcoind.sh > "$STATE/bitcoind.log" 2>&1 < /dev/null ) &
    wait_for_tcp 127.0.0.1 18554 60
    local elapsed=0
    until $BITCOIN_CLI getwalletinfo > /dev/null 2>&1 && (($($BITCOIN_CLI getblockcount 2> /dev/null || echo 0) >= 150)); do
        if ((elapsed >= 450)); then
            log "bitcoind wallet not ready"
            return 1
        fi
        sleep 0.2
        elapsed=$((elapsed + 1))
    done
    log "bitcoind tip $(bitcoin_tip)"
}

start_electrumx() {
    step "electrumx"
    ( cd "$ELECTRUM" && exec nohup ./tests/regtest/run_electrumx.sh > "$STATE/electrumx.log" 2>&1 < /dev/null ) &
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
    log "bob started: $(bob_nodeid)"
}

start_lnd() {
    step "mint LND (docker)"
    cd "$ELECTRUM"
    ./tests/regtest/regtest.sh init lnd > "$STATE/lnd-mint.log" 2>&1
    ./tests/regtest/regtest.sh start lnd >> "$STATE/lnd-mint.log" 2>&1
    lnd_credentials
    log "lnd ready: $(lnd_cli getinfo | jq -r '.identity_pubkey')"
}

lnd_credentials() {
    docker exec "$LND_CONTAINER" cat /root/.lnd/tls.cert > "$STATE/tls.cert"
    docker exec "$LND_CONTAINER" cat /root/.lnd/data/chain/bitcoin/regtest/admin.macaroon > "$STATE/admin.macaroon"
    chmod 600 "$STATE/admin.macaroon"
}

bob_nodeid() { ( cd "$ELECTRUM" && ./run_electrum --regtest -D /tmp/bob nodeid ) 2> /dev/null; }

lnd_info() { docker exec "$LND_CONTAINER" lncli --network=regtest getinfo 2> /dev/null; }

mint_has_hold() {
    curl -fsS --max-time 5 "$MINT_URL/v1/info" 2> /dev/null \
        | jq -r '[.nuts["4"].methods[].method] | join(",")' 2> /dev/null \
        | grep -qw bolt11_hold
}

channel_active() {
    local bob_pubkey=$1
    lnd_cli listchannels 2> /dev/null \
        | jq -e --arg pk "$bob_pubkey" '.channels[] | select(.remote_pubkey == $pk and .active)' > /dev/null 2>&1
}

current_margin() {
    cat "$STATE/mint-margin" 2> /dev/null || printf '%s\n' "$DEFAULT_MARGIN"
}

current_max_pending() {
    cat "$STATE/mint-max-pending" 2> /dev/null || printf '%s\n' "$DEFAULT_MAX_PENDING_QUOTES"
}

bin_stamps() {
    stat -c %Y "$CDK/target/debug/cdk-mintd" "$CDK/target/debug/cdk-payment-processor" | tr '\n' ' '
}

bins_current() {
    [[ -r $STATE/mint-bins ]] && [[ $(cat "$STATE/mint-bins") == "$(bin_stamps)" ]]
}

retry() {
    local tries=$1 attempt
    shift
    for ((attempt = 0; attempt < tries; attempt++)); do
        if "$@"; then
            return 0
        fi
        sleep 0.5
    done
    return 1
}

stack_status() {
    local failures=0 value node bob_pubkey=
    if value=$(bitcoin_tip 2> /dev/null); then
        log "OK   bitcoind tip $value"
    else
        log "FAIL bitcoind"
        failures=$((failures + 1))
    fi
    if port_open 127.0.0.1 51001; then
        log "OK   electrumx 127.0.0.1:51001"
    else
        log "FAIL electrumx 127.0.0.1:51001"
        failures=$((failures + 1))
    fi
    if node=$(retry 3 bob_nodeid) && [[ -n $node ]]; then
        bob_pubkey=${node%%@*}
        log "OK   swapserver bob ${node##*@}"
    else
        log "FAIL swapserver bob"
        failures=$((failures + 1))
    fi
    if value=$(retry 3 lnd_info) && [[ $(jq -r '.synced_to_chain // false' <<< "$value") == true ]]; then
        log "OK   lnd height $(jq -r '.block_height' <<< "$value")"
    else
        log "FAIL lnd"
        failures=$((failures + 1))
    fi
    if [[ -n $bob_pubkey ]] && channel_active "$bob_pubkey"; then
        log "OK   channel bob <-> lnd active"
    else
        log "FAIL channel bob <-> lnd"
        failures=$((failures + 1))
    fi
    if port_open 127.0.0.1 "$PROCESSOR_PORT"; then
        log "OK   payment processor 127.0.0.1:$PROCESSOR_PORT"
    else
        log "FAIL payment processor 127.0.0.1:$PROCESSOR_PORT"
        failures=$((failures + 1))
    fi
    if mint_has_hold; then
        log "OK   mintd $MINT_URL bolt11_hold (settle_margin_blocks $(current_margin))"
    else
        log "FAIL mintd $MINT_URL bolt11_hold"
        failures=$((failures + 1))
    fi
    if bins_current; then
        log "OK   mintd runs the current cdk-mintd and cdk-payment-processor binaries"
    else
        log "FAIL mintd binaries changed since the mint started"
        failures=$((failures + 1))
    fi
    ((failures == 0))
}

stack_healthy() { stack_status > /dev/null 2>&1; }

open_channel() {
    step "bob -> LND channel"
    cd "$ELECTRUM"
    ./tests/regtest/regtest.sh swapserver_lnd_channel > "$STATE/channel.log" 2>&1
    log "channel active"
    lnd_cli listchannels | jq -c '.channels[] | {remote_pubkey, local_balance, remote_balance, active}'
}

needs_build() {
    local bin
    for bin in "$CLI" "$CDK/target/debug/cdk-payment-processor" "$CDK/target/debug/cdk-mintd"; do
        if [[ ! -x $bin ]]; then
            return 0
        fi
        if [[ -n $(find "$CDK/crates" "$CDK/Cargo.toml" "$CDK/Cargo.lock" -newer "$bin" -print -quit 2> /dev/null) ]]; then
            return 0
        fi
    done
    return 1
}

build() {
    if [[ ${1:-} != --force ]] && ! needs_build; then
        log "binaries are newer than the sources, skipping the build"
        return 0
    fi
    step "build cdk binaries"
    cd "$CDK"
    cargo build -p cdk-payment-processor --no-default-features --features lnd-hold --bin cdk-payment-processor
    cargo build -p cdk-mintd --no-default-features --features grpc-processor,sqlite --bin cdk-mintd
    cargo build -p cdk --example bolt11-hold-mint
    touch "$CDK/target/debug/cdk-mintd" "$CDK/target/debug/cdk-payment-processor" "$CLI"
}

start_processor() {
    local settle_margin=${1:-$DEFAULT_MARGIN} max_pending=${2:-$DEFAULT_MAX_PENDING_QUOTES}
    step "cdk-payment-processor (LND hold, settle_margin_blocks $settle_margin, max_pending_quotes $max_pending)"
    lnd_credentials
    printf '%s\n' "$settle_margin" > "$STATE/mint-margin"
    printf '%s\n' "$max_pending" > "$STATE/mint-max-pending"
    cd "$STATE"
    CDK_PAYMENT_PROCESSOR_BACKEND=LND_HOLD \
    CDK_PAYMENT_PROCESSOR_LISTEN_HOST=127.0.0.1 \
    CDK_PAYMENT_PROCESSOR_LISTEN_PORT=$PROCESSOR_PORT \
    CDK_PAYMENT_PROCESSOR_LND_ADDRESS=https://127.0.0.1:10009 \
    CDK_PAYMENT_PROCESSOR_LND_CERT_FILE=$STATE/tls.cert \
    CDK_PAYMENT_PROCESSOR_LND_MACAROON_FILE=$STATE/admin.macaroon \
    CDK_PAYMENT_PROCESSOR_LND_HOLD_SETTLE_DB_PATH=$STATE/settle.sqlite \
    CDK_PAYMENT_PROCESSOR_LND_HOLD_SETTLE_MARGIN_BLOCKS=$settle_margin \
    CDK_PAYMENT_PROCESSOR_LND_HOLD_MAX_PENDING_QUOTES=$max_pending \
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
    bin_stamps > "$STATE/mint-bins"
    log "mint payment methods: $(curl -fsS --max-time 5 "$MINT_URL/v1/info" | jq -r '[.nuts["4"].methods[].method] | join(",")')"
}

stop_mintd() {
    pkill -f "$CDK/target/debug/cdk-mintd" > /dev/null 2>&1 || true
    pkill -f "$CDK/target/debug/cdk-payment-processor" > /dev/null 2>&1 || true
    sleep 1
}

lnd_credentials_current() {
    docker exec "$LND_CONTAINER" cat /root/.lnd/tls.cert 2> /dev/null | cmp -s - "$STATE/tls.cert"
}

restart_mintd() {
    local settle_margin=${1:-$DEFAULT_MARGIN} max_pending=${2:-$DEFAULT_MAX_PENDING_QUOTES}
    if [[ $(current_margin) == "$settle_margin" ]] && [[ $(current_max_pending) == "$max_pending" ]] \
        && mint_has_hold && lnd_credentials_current \
        && bins_current && port_open 127.0.0.1 "$PROCESSOR_PORT"; then
        log "mint already runs settle_margin_blocks $settle_margin, max_pending_quotes $max_pending, no restart"
        return 0
    fi
    stop_mintd
    start_processor "$settle_margin" "$max_pending"
    start_mintd
}

stack_up() {
    mkdir -p "$STATE" "$RUNS"
    if stack_healthy; then
        if needs_build; then
            log "sources are newer than the mint binaries, rebuilding and restarting the mint"
            build
            restart_mintd "$(current_margin)" "$(current_max_pending)"
        fi
        log "stack already healthy, reusing it"
        return 0
    fi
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
    log "stack up: mint $MINT_URL, swapserver http://127.0.0.1:5455, cli $CLI"
    stack_status
}

on_error() {
    local line=$1 file=${BASH_SOURCE[1]:-${BASH_SOURCE[0]}}
    log "ABORTED at $(basename "$file"):$line"
    for f in bitcoind electrumx bob lnd-mint payment-processor mintd; do
        if [[ -f $STATE/$f.log ]]; then
            log "--- tail $STATE/$f.log ---"
            tail -n 15 "$STATE/$f.log"
        fi
    done
    exit 1
}

run_action() {
    local action=$1
    shift
    case $action in
        up) stack_up ;;
        status) stack_status ;;
        build) build "$@" ;;
        down) stop_all ;;
        restart-mint) restart_mintd "$@" ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    args=()
    background=0
    for arg in "$@"; do
        if [[ $arg == --background ]]; then
            background=1
        else
            args+=("$arg")
        fi
    done
    set -- ${args[@]+"${args[@]}"}
    action=${1:-}
    case $action in
        up | status | build | down | restart-mint) ;;
        *)
            printf 'usage: %s <up|status|build|down|restart-mint> [args] [--background]\n' "$0"
            exit 1
            ;;
    esac
    shift
    if ((background)); then
        printf '%s\n' "$(bg_run "$action" bash "$ROOT/scripts/poc-stack.sh" "$action" "$@")"
        exit 0
    fi
    if [[ -n ${POC_RUN_LOG:-} ]]; then
        run_action "$action" "$@"
        exit
    fi
    start_run "$action"
    finish() {
        rc=$?
        trap - EXIT
        if ((rc == 0)); then end_run PASS; else end_run FAIL; fi
        exit "$rc"
    }
    trap finish EXIT
    if [[ $action != status ]]; then
        trap 'on_error $LINENO' ERR
    fi
    run_action "$action" "$@"
fi
