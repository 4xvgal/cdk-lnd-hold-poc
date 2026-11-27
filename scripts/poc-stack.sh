#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
CDK=${POC_STACK_CDK:-$ROOT/cdk}
ELECTRUM=${POC_STACK_ELECTRUM:-$ROOT/electrum}
STATE=${POC_STACK_STATE:-/tmp/poc-stack}
LND_CONTAINER=${POC_STACK_LND_CONTAINER:-electrum-regtest-lnd}
CLI=$CDK/target/debug/examples/bolt11-hold-mint
PROCESSOR_PORT=${POC_STACK_PROCESSOR_PORT:-8090}
MINT_URL=${POC_STACK_MINT_URL:-http://127.0.0.1:3338}
MINT_URL_QUOTE=$MINT_URL/v1/mint/quote/bolt11_hold
BITCOIN_CLI="bitcoin-cli -rpcuser=doggman -rpcpassword=donkey -rpcport=18554 -regtest"
MNEMONIC="abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

export PATH=$ELECTRUM/env/bin:$PATH

log() { printf '%s\n' "$*"; }
step() { printf '\n=== %s ===\n' "$*"; }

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

start_bitcoind() {
    step "bitcoind"
    ( cd "$ELECTRUM" && exec nohup ./tests/regtest/run_bitcoind.sh > "$STATE/bitcoind.log" 2>&1 < /dev/null ) &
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
    local settle_margin=${1:-22}
    step "cdk-payment-processor (LND hold, settle_margin_blocks $settle_margin)"
    cd "$STATE"
    CDK_PAYMENT_PROCESSOR_BACKEND=LND_HOLD \
    CDK_PAYMENT_PROCESSOR_LISTEN_HOST=127.0.0.1 \
    CDK_PAYMENT_PROCESSOR_LISTEN_PORT=$PROCESSOR_PORT \
    CDK_PAYMENT_PROCESSOR_LND_ADDRESS=https://127.0.0.1:10009 \
    CDK_PAYMENT_PROCESSOR_LND_CERT_FILE=$STATE/tls.cert \
    CDK_PAYMENT_PROCESSOR_LND_MACAROON_FILE=$STATE/admin.macaroon \
    CDK_PAYMENT_PROCESSOR_LND_HOLD_SETTLE_DB_PATH=$STATE/settle.sqlite \
    CDK_PAYMENT_PROCESSOR_LND_HOLD_SETTLE_MARGIN_BLOCKS=$settle_margin \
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
    log "mint payment methods: $(curl -fsS --max-time 5 "$MINT_URL/v1/info" | jq -r '[.nuts["4"].methods[].method] | join(",")')"
}

stop_mintd() {
    pkill -f "$CDK/target/debug/cdk-mintd" > /dev/null 2>&1 || true
    pkill -f "$CDK/target/debug/cdk-payment-processor" > /dev/null 2>&1 || true
    sleep 1
}

restart_mintd() {
    local settle_margin=${1:-22}
    stop_mintd
    start_processor "$settle_margin"
    start_mintd
}

stack_up() {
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
    log "stack up: mint $MINT_URL, swapserver http://127.0.0.1:5455, cli $CLI"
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

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    case ${1:-} in
        up)
            trap 'on_error $LINENO' ERR
            stack_up
            ;;
        down) stop_all ;;
        restart-mint) restart_mintd "${2:-22}" ;;
        *)
            log "usage: scripts/poc-stack.sh up|down|restart-mint [settle_margin_blocks]"
            exit 1
            ;;
    esac
fi
