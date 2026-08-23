#!/bin/sh
# shellcheck shell=dash

set -eu

TEST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
KIT_ROOT=$(CDPATH='' cd -- "$TEST_DIR/.." && pwd)
FIXTURES="$TEST_DIR/fixtures/bin"
LIB_DIR="$KIT_ROOT/files/usr/libexec/multiwan-health"
MAIN_ROUTE="$LIB_DIR/main-route.sh"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

mkdir -p "$TMP_DIR/state" "$TMP_DIR/lock" "$TMP_DIR/sys/wan101"
printf '1\n' > "$TMP_DIR/sys/wan101/carrier"
printf 'HEALTHY|wan101,192.168.30.152/24,192.168.30.1|0|2|0|2\n' \
	> "$TMP_DIR/state/wan101.state"
: > "$TMP_DIR/routes"
: > "$TMP_DIR/log"

run_manager_once() {
	env \
		MW_LIB_DIR="$LIB_DIR" \
		MW_UCI_BIN="$FIXTURES/uci" \
		MW_UBUS_BIN="$FIXTURES/ubus" \
		MW_JSONFILTER_BIN="$FIXTURES/jsonfilter" \
		MW_PING_BIN="$FIXTURES/ping" \
		MW_IP_BIN="$FIXTURES/main-ip" \
		MW_IPCALC_BIN="$FIXTURES/ipcalc.sh" \
		MW_FLOCK_BIN="$FIXTURES/flock" \
		MW_LOGGER_BIN="$FIXTURES/logger" \
		MW_SLEEP_BIN="$FIXTURES/sleep" \
		MW_STATE_DIR="$TMP_DIR/state" \
		MW_LOCK_DIR="$TMP_DIR/lock" \
		MW_SYS_CLASS_NET="$TMP_DIR/sys" \
		MW_MOCK_MODE=healthy \
		MW_MOCK_PROBE=success \
		MW_MOCK_LOG="$TMP_DIR/log" \
		MW_MOCK_MAIN_ROUTES="$TMP_DIR/routes" \
		MW_MAX_CYCLES=1 \
		/bin/sh "$MAIN_ROUTE"
}

run_manager_once
grep -q '^192\.168\.30\.0/24 dev wan101 src 192\.168\.30\.152 metric 10$' "$TMP_DIR/routes"
grep -q '^default via 192\.168\.30\.1 dev wan101 src 192\.168\.30\.152 metric 10$' "$TMP_DIR/routes"
echo 'ok - main 管理器首次建立健康直连和默认路由'

# 模拟 network reload 清掉内核路由但保留状态文件，管理器必须主动复核并重建。
: > "$TMP_DIR/routes"
run_manager_once
[ "$(wc -l < "$TMP_DIR/routes")" -eq 2 ] || {
	echo 'not ok - network reload 后 main 路由未重建' >&2
	exit 1
}
echo 'ok - 状态未变但内核路由丢失时自动重建'

# stop/disable 必须清理 main 路由和所有权状态。
env \
	MW_LIB_DIR="$LIB_DIR" \
	MW_UCI_BIN="$FIXTURES/uci" \
	MW_UBUS_BIN="$FIXTURES/ubus" \
	MW_JSONFILTER_BIN="$FIXTURES/jsonfilter" \
	MW_PING_BIN="$FIXTURES/ping" \
	MW_IP_BIN="$FIXTURES/main-ip" \
	MW_IPCALC_BIN="$FIXTURES/ipcalc.sh" \
	MW_FLOCK_BIN="$FIXTURES/flock" \
	MW_LOGGER_BIN="$FIXTURES/logger" \
	MW_STATE_DIR="$TMP_DIR/state" \
	MW_LOCK_DIR="$TMP_DIR/lock" \
	MW_SYS_CLASS_NET="$TMP_DIR/sys" \
	MW_MOCK_LOG="$TMP_DIR/log" \
	MW_MOCK_MAIN_ROUTES="$TMP_DIR/routes" \
	/bin/sh "$MAIN_ROUTE" --cleanup
[ ! -s "$TMP_DIR/routes" ] && [ ! -e "$TMP_DIR/state/main-route.state" ] || {
	echo 'not ok - main cleanup 未清理路由或状态' >&2
	exit 1
}
echo 'ok - 服务停止清理 main 路由与状态'
