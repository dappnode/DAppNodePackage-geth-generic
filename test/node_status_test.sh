#!/bin/sh

# Tests for geth/node-status.sh, the healthcheck that prints the node status report
# Run from anywhere with any POSIX sh: sh test/node_status_test.sh
# Needs jq and the shared helpers of dappnode/staker-package-scripts, by default
# from a clone next to this repository; set NODE_STATUS_TOOLS to use another path.
# Geth is stubbed by a curl function that answers per JSON-RPC method.

cd "$(dirname "$0")/.." || exit 1
REPO=$PWD
NODE_STATUS_TOOLS=${NODE_STATUS_TOOLS:-$REPO/../staker-package-scripts/scripts/node_status_tools.sh}
export NODE_STATUS_TOOLS
if [ ! -r "$NODE_STATUS_TOOLS" ]; then
    echo "Shared helpers not found at $NODE_STATUS_TOOLS (set NODE_STATUS_TOOLS)" >&2
    exit 1
fi
SCRIPT=$REPO/geth/node-status.sh

PASS=0
FAIL=0
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT

# check <name> <expected> <actual>
check() {
    if [ "$2" = "$3" ]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
    fi
}

# Stub curl: records the method (or "metrics") and the URL of each call, then
# answers with R_SYNCING, R_BLOCK or R_PEERS (a JSON-RPC result) or R_METRICS
# (a Prometheus page). An empty reply fails like a refused connection; the
# reply "error" is a JSON-RPC error.
# shellcheck disable=SC2329 # called by the script under test
curl() {
    _url="" _body="" _prev=""
    for _arg in "$@"; do
        [ "$_prev" = "--data" ] && _body=$_arg
        [ "$_prev" = "--max-time" ] && printf '%s\n' "$_arg" >>"$TMP/timeouts"
        _prev=$_arg
        _url=$_arg
    done
    printf '%s\n' "$_url" >>"$TMP/urls"
    case $_url in
    */debug/metrics/prometheus)
        echo metrics >>"$TMP/calls"
        [ -n "$R_METRICS" ] || return 7
        printf '%s\n' "$R_METRICS"
        return 0
        ;;
    esac
    _method=$(printf '%s' "$_body" | jq -r .method)
    echo "$_method" >>"$TMP/calls"
    case $_method in
    eth_syncing) _result=$R_SYNCING ;;
    eth_getBlockByNumber) _result=$R_BLOCK ;;
    net_peerCount) _result=$R_PEERS ;;
    *) _result="" ;;
    esac
    case $_result in
    "") return 7 ;;
    error) printf '{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"boom"}}' ;;
    *) printf '{"jsonrpc":"2.0","id":1,"result":%s}' "$_result" ;;
    esac
}

# Replies of a node at the head of mainnet with 40 peers
HEAD_BLOCK='{"number":"0x1312d00","timestamp":"0x6553f100","hash":"0xab"}'
GENESIS_BLOCK='{"number":"0x0","timestamp":"0x0","hash":"0xd4"}'
reset_node() {
    R_SYNCING=false
    R_BLOCK=$HEAD_BLOCK
    R_PEERS='"0x28"'
    R_METRICS=""
}

# Source the script, so that it sees the curl stub; its exit leaves only the subshell it runs in
source_script() {
    # shellcheck source=/dev/null
    . "$SCRIPT"
}

# Run the script with the stubbed curl: sets OUT (stdout), RC, CALLS (methods called, comma separated)
run_script() {
    : >"$TMP/calls"
    : >"$TMP/urls"
    : >"$TMP/timeouts"
    OUT=$(source_script 2>"$TMP/stderr")
    RC=$?
    CALLS=$(paste -s -d, "$TMP/calls")
}

# Prints true when $1 is a status report that respects the contract
report_valid() {
    printf '%s' "$1" | jq -r '
        def count: type == "number" and . >= 0 and . == floor;
        def text($n): type == "string" and length > 0 and length <= $n;
        type == "object"
        and .version == 1
        and (.state as $s | ["starting", "syncing", "synced", "error"] | index($s) != null)
        and ((keys - ["version", "state", "phase", "progress", "height", "headTime", "position", "target",
            "unit", "peers", "awaitingTarget", "background", "issues", "details"]) == [])
        and (.phase == null or (.phase | text(60) and (endswith(".") | not)))
        and (.progress == null or (.progress | type == "number" and . >= 0)
            and .progress <= (if .state == "synced" then 100 else 99.9 end))
        and all(.height, .headTime, .position, .target, .peers; . == null or count)
        and (.awaitingTarget == null or .awaitingTarget == true)
        and (.background == null or (.background | text(60)))
        and (.issues == null or (.issues | length <= 5 and all(.[]; text(120))))
        and (.details == null or (.details | length <= 8 and all(.[]; (.label | text(40)) and (.value | text(120)))))
        and ((has("progress") and has("position")) | not)
        and (tojson | utf8bytelength <= 2048)
    ' 2>/dev/null
}

# The report must be a single JSON line that respects the contract
check_contract() {
    _lines=$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')
    check "$1: one line" "1" "$_lines"
    check "$1: valid report" "true" "$(report_valid "$OUT")"
    check "$1: nothing on stderr" "" "$(cat "$TMP/stderr")"
    check "$1: only local calls" "" "$(grep -v '^http://127\.0\.0\.1:' "$TMP/urls")"
    check "$1: short timeouts" "" "$(grep -vx 2 "$TMP/timeouts")"
}

# expect_report <name> <expected report> <expected calls>
expect_report() {
    run_script
    check "$1: report" "$2" "$OUT"
    check "$1: exit code" "0" "$RC"
    check "$1: calls" "$3" "$CALLS"
    check_contract "$1"
}

echo "Contract check"
check "rejects an unknown state" "false" "$(report_valid '{"version":1,"state":"waiting"}')"
check "rejects 100% while syncing" "false" "$(report_valid '{"version":1,"state":"syncing","progress":100}')"
check "rejects an unknown field" "false" "$(report_valid '{"version":1,"state":"synced","percent":3}')"
check "rejects a trailing period" "false" "$(report_valid '{"version":1,"state":"syncing","phase":"Healing state."}')"
check "rejects a hex height" "false" "$(report_valid '{"version":1,"state":"synced","height":"0x1"}')"
check "accepts a full report" "true" "$(report_valid '{"version":1,"state":"syncing","phase":"Healing state","height":1,"peers":2,"details":[{"label":"A","value":"b"}]}')"

RPC="eth_syncing,eth_getBlockByNumber,net_peerCount"
AT_HEAD='"height":20000000,"headTime":1700000000,"peers":40'
AT_GENESIS='"height":0,"headTime":0,"peers":40'

echo "Geth not answering"
reset_node
R_SYNCING=""
expect_report "connection refused" '{"version":1,"state":"starting"}' "eth_syncing"
R_SYNCING=error
expect_report "JSON-RPC error" '{"version":1,"state":"starting"}' "eth_syncing"

echo "Synced"
reset_node
expect_report "eth_syncing false" '{"version":1,"state":"synced",'"$AT_HEAD"'}' "$RPC"
R_PEERS='"0x0"'
expect_report "no peers is not an issue" '{"version":1,"state":"synced","height":20000000,"headTime":1700000000,"peers":0}' "$RPC"
reset_node
R_BLOCK=""
expect_report "stops after the latest block fails" '{"version":1,"state":"synced"}' "eth_syncing,eth_getBlockByNumber"
reset_node
R_PEERS=""
expect_report "peers failing" '{"version":1,"state":"synced","height":20000000,"headTime":1700000000}' "$RPC"
reset_node
R_BLOCK=null
expect_report "no latest block" '{"version":1,"state":"synced"}' "eth_syncing,eth_getBlockByNumber"

echo "Nothing to sync towards yet"
reset_node
R_BLOCK=$GENESIS_BLOCK
R_SYNCING='{"startingBlock":"0x0","currentBlock":"0x0","highestBlock":"0x0","syncedAccounts":"0x0","healingTrienodes":"0x0","txIndexFinishedBlocks":"0x0","txIndexRemainingBlocks":"0x1","stateIndexRemaining":"0x0","trienodeIndexRemaining":"0x0"}'
expect_report "fresh node without a consensus client" \
    '{"version":1,"state":"syncing","phase":"Downloading block headers",'"$AT_GENESIS"',"awaitingTarget":true}' "$RPC"
R_BLOCK=""
expect_report "fresh node, latest block failing" \
    '{"version":1,"state":"syncing","phase":"Downloading block headers","awaitingTarget":true}' \
    "eth_syncing,eth_getBlockByNumber"

echo "Downloading state"
reset_node
R_BLOCK=$GENESIS_BLOCK
R_SYNCING='{"startingBlock":"0x0","currentBlock":"0x1312c9c","highestBlock":"0x1312d00","syncedAccounts":"0x100","healingTrienodes":"0x0","healingBytecode":"0x0","txIndexRemainingBlocks":"0x1"}'
R_METRICS='# TYPE eth_downloader_chain_progress gauge
eth_downloader_chain_progress 0.99
# TYPE eth_protocols_snap_sync_progress gauge
eth_protocols_snap_sync_progress 0.437
# TYPE eth_protocols_snap_sync_progress_other gauge
eth_protocols_snap_sync_progress_other 0.9'
expect_report "measured by the snap progress metric" \
    '{"version":1,"state":"syncing","phase":"Downloading state","progress":43.7,'"$AT_GENESIS"',"details":[{"label":"Accounts downloaded","value":"256"}]}' \
    "$RPC,metrics"
R_METRICS='eth_protocols_snap_sync_progress 1.0000001e+00
eth_downloader_chain_progress 1'
expect_report "metric at the end is capped" \
    '{"version":1,"state":"syncing","phase":"Downloading state","progress":99.9,'"$AT_GENESIS"',"details":[{"label":"Accounts downloaded","value":"256"}]}' \
    "$RPC,metrics"
R_METRICS=""
expect_report "without metrics (Geth before v1.17.6, Lukso)" \
    '{"version":1,"state":"syncing","phase":"Downloading state",'"$AT_GENESIS"',"details":[{"label":"Accounts downloaded","value":"256"}]}' \
    "$RPC,metrics"
R_METRICS='eth_protocols_snap_sync_progress 0
eth_downloader_chain_progress 0'
expect_report "metric not measured yet" \
    '{"version":1,"state":"syncing","phase":"Downloading state",'"$AT_GENESIS"',"details":[{"label":"Accounts downloaded","value":"256"}]}' \
    "$RPC,metrics"

echo "Downloading blocks"
reset_node
R_BLOCK=$GENESIS_BLOCK
R_SYNCING='{"startingBlock":"0x0","currentBlock":"0x4c4b40","highestBlock":"0x1312d00","syncedAccounts":"0x0","healingTrienodes":"0x0","txIndexRemainingBlocks":"0x1"}'
R_METRICS='eth_protocols_snap_sync_progress 0
eth_downloader_chain_progress 0.3'
expect_report "measured by the chain progress metric" \
    '{"version":1,"state":"syncing","phase":"Downloading blocks","progress":30,'"$AT_GENESIS"'}' "$RPC,metrics"
R_METRICS='eth_protocols_snap_sync_progress 0
eth_downloader_chain_progress 0'
expect_report "chain metric not measured yet" \
    '{"version":1,"state":"syncing","phase":"Downloading blocks","progress":25,'"$AT_GENESIS"'}' "$RPC,metrics"
R_METRICS=""
expect_report "without metrics, from current / highest" \
    '{"version":1,"state":"syncing","phase":"Downloading blocks","progress":25,'"$AT_GENESIS"'}' "$RPC,metrics"
R_SYNCING='{"currentBlock":"0x5","highestBlock":"0x0"}'
expect_report "without a target" '{"version":1,"state":"syncing","phase":"Downloading blocks",'"$AT_GENESIS"'}' "$RPC,metrics"

echo "Healing state"
reset_node
R_BLOCK=$GENESIS_BLOCK
R_SYNCING='{"currentBlock":"0x1312c9c","highestBlock":"0x1312d00","syncedAccounts":"0x100","healingTrienodes":"0x50","healingBytecode":"0x0","txIndexRemainingBlocks":"0x1"}'
expect_report "pending trie nodes" \
    '{"version":1,"state":"syncing","phase":"Healing state",'"$AT_GENESIS"',"details":[{"label":"Trie nodes pending","value":"80"}]}' "$RPC"
R_SYNCING='{"currentBlock":"0x1312c9c","highestBlock":"0x1312d00","healingTrienodes":"0x0","healingBytecode":"0x3"}'
expect_report "pending bytecodes" \
    '{"version":1,"state":"syncing","phase":"Healing state",'"$AT_GENESIS"'}' "$RPC"

echo "Snap/2 (after the Amsterdam fork)"
reset_node
R_BLOCK=$GENESIS_BLOCK
R_SYNCING='{"currentBlock":"0x1312c9c","highestBlock":"0x1312d00","syncedAccounts":"0x100","syncedAccessLists":"0x0","totalAccessLists":"0x0","trieGenProgress":"0x2a"}'
expect_report "generating the trie" \
    '{"version":1,"state":"syncing","phase":"Generating state trie","progress":42,'"$AT_GENESIS"'}' "$RPC"
R_SYNCING='{"currentBlock":"0x1312c9c","highestBlock":"0x1312d00","syncedAccounts":"0x100","syncedAccessLists":"0x10","totalAccessLists":"0x40","trieGenProgress":"0x0"}'
expect_report "catching up with access lists" \
    '{"version":1,"state":"syncing","phase":"Catching up state","progress":25,'"$AT_GENESIS"'}' "$RPC"
R_SYNCING='{"currentBlock":"0x1312c9c","highestBlock":"0x1312d00","syncedAccounts":"0x100","syncedAccessLists":"0x40","totalAccessLists":"0x40","trieGenProgress":"0x64"}'
R_METRICS='eth_protocols_snap_sync_progress 0.5'
expect_report "finished catch-up and generation fall through" \
    '{"version":1,"state":"syncing","phase":"Downloading state","progress":50,'"$AT_GENESIS"',"details":[{"label":"Accounts downloaded","value":"256"}]}' \
    "$RPC,metrics"

echo "Background work at the head"
reset_node
R_SYNCING='{"startingBlock":"0x0","currentBlock":"0x1312d00","highestBlock":"0x1312d00","healingTrienodes":"0x0","txIndexFinishedBlocks":"0x100","txIndexRemainingBlocks":"0x10","stateIndexRemaining":"0x0"}'
expect_report "indexing transactions" \
    '{"version":1,"state":"syncing",'"$AT_HEAD"',"background":"Indexing transactions","details":[{"label":"Blocks left to index","value":"16"}]}' "$RPC"
R_SYNCING='{"currentBlock":"0x1312d00","highestBlock":"0x1312d00","txIndexRemainingBlocks":"0x0","stateIndexRemaining":"0x5","trienodeIndexRemaining":"0x0"}'
expect_report "indexing state history" \
    '{"version":1,"state":"syncing",'"$AT_HEAD"',"background":"Indexing state history"}' "$RPC"
R_SYNCING='{"currentBlock":"0x1312d00","highestBlock":"0x1312d00","txIndexRemainingBlocks":"0x0","stateIndexRemaining":"0x0","trienodeIndexRemaining":"0x7"}'
expect_report "indexing trie node history" \
    '{"version":1,"state":"syncing",'"$AT_HEAD"',"background":"Indexing state history"}' "$RPC"

echo "Nothing more to tell"
reset_node
R_SYNCING='{"startingBlock":"0x1312900","currentBlock":"0x1312a00","highestBlock":"0x1312d00","txIndexRemainingBlocks":"0x0"}'
expect_report "catching up after downtime" '{"version":1,"state":"syncing",'"$AT_HEAD"'}' "$RPC"
R_SYNCING=true
expect_report "eth_syncing not an object" '{"version":1,"state":"syncing",'"$AT_HEAD"'}' "$RPC"
R_SYNCING='{"currentBlock":"0x1312a00","highestBlock":"0x1312d00"}'
R_BLOCK=""
expect_report "latest block failing" '{"version":1,"state":"syncing"}' "eth_syncing,eth_getBlockByNumber"

echo "Run as a command"
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 7\n' >"$TMP/bin/curl"
chmod +x "$TMP/bin/curl"
OUT=$(PATH="$TMP/bin:$PATH" sh "$SCRIPT" 2>"$TMP/stderr")
RC=$?
check "command: report" '{"version":1,"state":"starting"}' "$OUT"
check "command: exit code" "0" "$RC"
check "command: nothing on stderr" "" "$(cat "$TMP/stderr")"
OUT=$(NODE_STATUS_TOOLS=/nonexistent sh "$SCRIPT" 2>/dev/null)
RC=$?
check "command: missing helpers print nothing" "" "$OUT"
check "command: missing helpers fail" "true" "$([ "$RC" -ne 0 ] && echo true)"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
