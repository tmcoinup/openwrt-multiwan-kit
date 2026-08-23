#!/bin/sh
# shellcheck shell=dash

set -eu

TEST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
KIT_ROOT=$(CDPATH='' cd -- "$TEST_DIR/.." && pwd)
FIXTURES="$TEST_DIR/fixtures/bin"
WORKER="$KIT_ROOT/files/usr/libexec/multiwan-health/worker.sh"
LIB_DIR="$KIT_ROOT/files/usr/libexec/multiwan-health"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

fail() {
	printf 'not ok - %s\n' "$1" >&2
	exit 1
}

pass() {
	printf 'ok - %s\n' "$1"
}

prepare_case() {
	local name="$1"
	CASE_DIR="$TMP_DIR/$name"
	mkdir -p "$CASE_DIR/state" "$CASE_DIR/lock" "$CASE_DIR/sys/wan101"
	printf '1\n' > "$CASE_DIR/sys/wan101/carrier"
	: > "$CASE_DIR/actions"
	: > "$CASE_DIR/log"
	: > "$CASE_DIR/guard"
}

run_worker() {
	local mode="$1" probe="$2" max_cycles="$3"
	local guard_fail="${4:-0}" up_fail="${5:-0}"
	env \
		MW_LIB_DIR="$LIB_DIR" \
		MW_UCI_BIN="$FIXTURES/uci" \
		MW_UBUS_BIN="$FIXTURES/ubus" \
		MW_JSONFILTER_BIN="$FIXTURES/jsonfilter" \
		MW_PING_BIN="$FIXTURES/ping" \
		MW_LOGGER_BIN="$FIXTURES/logger" \
		MW_SLEEP_BIN="$FIXTURES/sleep" \
		MW_FLOCK_BIN="$FIXTURES/flock" \
		MW_ROUTE_GUARD="$FIXTURES/route-guard" \
		MW_SYS_CLASS_NET="$CASE_DIR/sys" \
		MW_STATE_DIR="$CASE_DIR/state" \
		MW_LOCK_DIR="$CASE_DIR/lock" \
		MW_MOCK_MODE="$mode" \
		MW_MOCK_PROBE="$probe" \
		MW_MOCK_ACTIONS="$CASE_DIR/actions" \
		MW_MOCK_LOG="$CASE_DIR/log" \
		MW_MOCK_GUARD="$CASE_DIR/guard" \
		MW_MOCK_GUARD_FAIL="$guard_fail" \
		MW_MOCK_UP_FAIL="$up_fail" \
		MW_SKIP_STAGGER=1 \
		MW_MAX_CYCLES="$max_cycles" \
		/bin/sh "$WORKER" wan101
}

prepare_case 'continuous_failure'
run_worker healthy failure 4
[ "$(sed -n '1p' "$CASE_DIR/actions")" = 'down' ] || fail '连续失败没有执行 down'
[ "$(sed -n '2p' "$CASE_DIR/actions")" = 'up' ] || fail '连续失败没有执行 up'
[ "$(wc -l < "$CASE_DIR/actions")" -eq 2 ] || fail '一次故障发生了多次重启'
cut -d'|' -f5 "$CASE_DIR/state/wan101.state" | grep -qx '1' || fail '重启锁没有持久化'
pass '连续三次失败仅重启一次并持久化锁'

# procd 重启 worker 后继续失败，也不能在同一故障周期再次 down/up。
run_worker healthy failure 7
[ "$(wc -l < "$CASE_DIR/actions")" -eq 2 ] || fail 'worker 重启后重复重启接口'
grep -q 'LOCKED->SUSPECT' "$CASE_DIR/log" && fail 'LOCKED 状态发生日志抖动'
pass 'worker 被重新拉起后不重复重启'

# 连续两次成功后进入 HEALTHY 并解除重启锁。
run_worker healthy success 9
cut -d'|' -f1 "$CASE_DIR/state/wan101.state" | grep -qx 'HEALTHY' || fail '恢复后未进入 HEALTHY'
cut -d'|' -f5 "$CASE_DIR/state/wan101.state" | grep -qx '0' || fail '恢复后未解除重启锁'
pass '恢复连续成功后开启新的故障周期'

prepare_case 'no_ip'
run_worker no_ip failure 4
[ ! -s "$CASE_DIR/actions" ] || fail '无 IP 状态发生了接口重启'
cut -d'|' -f1 "$CASE_DIR/state/wan101.state" | grep -qx 'NO_IP' || fail '无 IP 状态错误'
pass '无 IP 时只等待 DHCP，永不重启'

prepare_case 'healthy'
run_worker healthy success 3
[ ! -s "$CASE_DIR/actions" ] || fail '健康接口被重启'
cut -d'|' -f1 "$CASE_DIR/state/wan101.state" | grep -qx 'HEALTHY' || fail '健康状态未建立'
pass '健康接口保持在线'

prepare_case 'unknown'
run_worker unknown failure 1
[ ! -s "$CASE_DIR/actions" ] || fail 'ubus 异常时发生重启'
cut -d'|' -f1 "$CASE_DIR/state/wan101.state" | grep -qx 'UNKNOWN' || fail 'UNKNOWN 状态未建立'
pass '状态读取异常时失败关闭且不重启'

prepare_case 'guard_failure'
run_worker healthy failure 4 1 0
[ ! -s "$CASE_DIR/actions" ] || fail '安全护栏失败后仍执行接口重启'
cut -d'|' -f1 "$CASE_DIR/state/wan101.state" | grep -qx 'GUARD_ERROR' || fail '护栏失败未进入 GUARD_ERROR'
pass '安全护栏失败时禁止破坏性重启'

prepare_case 'up_failure'
run_worker healthy failure 4 0 1
cut -d'|' -f1 "$CASE_DIR/state/wan101.state" | grep -qx 'RECOVERY_FAILED' || fail 'up失败未持久化 RECOVERY_FAILED'
[ "$(grep -c '^up_failed$' "$CASE_DIR/actions")" -eq 3 ] || fail 'up失败没有执行三次有限重试'
run_worker healthy failure 5 0 0
tail -n 1 "$CASE_DIR/actions" | grep -qx 'up' || fail 'worker重启后没有补偿up'
pass 'up失败有限重试且下次启动自动恢复'
