#!/bin/sh
# shellcheck shell=dash

set -eu

TEST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
KIT_ROOT=$(CDPATH='' cd -- "$TEST_DIR/.." && pwd)
FIXTURES="$TEST_DIR/fixtures/bin"
GUARD="$KIT_ROOT/files/usr/libexec/multiwan-health/route-guard.sh"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

: > "$TMP_DIR/rules"
: > "$TMP_DIR/routes"
printf '255 local\n254 main\n101 wan101\n' > "$TMP_DIR/rt_tables"
mkdir -p "$TMP_DIR/lock"

run_guard() {
	env \
		MW_IP_BIN="$FIXTURES/ip" \
		MW_UCI_BIN="$FIXTURES/uci" \
		MW_FLOCK_BIN="$FIXTURES/flock" \
		MW_LOGGER_BIN="$FIXTURES/logger" \
		MW_MOCK_LOG="$TMP_DIR/log" \
		MW_MOCK_RULES="$TMP_DIR/rules" \
		MW_MOCK_ROUTES="$TMP_DIR/routes" \
		MW_RT_TABLES="$TMP_DIR/rt_tables" \
		MW_RUNTIME_DIR="$TMP_DIR/runtime" \
		MW_LOCK_DIR="$TMP_DIR/lock" \
		/bin/sh "$GUARD" wan101
}

: > "$TMP_DIR/log"
run_guard
run_guard

[ "$(grep -c '^101 wan101$' "$TMP_DIR/rt_tables")" -eq 1 ] || {
	echo 'not ok - rt_tables 映射不幂等' >&2
	exit 1
}
[ ! -s "$TMP_DIR/rules" ] || {
	echo 'not ok - route guard 不应绕过 netifd 写入 fwmark rule' >&2
	exit 1
}
[ "$(wc -l < "$TMP_DIR/routes")" -eq 1 ] || {
	echo 'not ok - unreachable 路由重复' >&2
	exit 1
}

echo 'ok - route guard 重复执行保持幂等'

# rt_tables 缺失时必须失败关闭，运行期不得自行并发追加系统文件。
grep -v '^101 wan101$' "$TMP_DIR/rt_tables" > "$TMP_DIR/rt_tables.new"
mv "$TMP_DIR/rt_tables.new" "$TMP_DIR/rt_tables"
: > "$TMP_DIR/routes"
if run_guard; then
	echo 'not ok - rt_tables 缺失时 route guard 仍返回成功' >&2
	exit 1
fi
[ ! -s "$TMP_DIR/routes" ] || {
	echo 'not ok - rt_tables 缺失时仍修改了路由' >&2
	exit 1
}
echo 'ok - rt_tables 缺失时失败关闭且不修改运行态'
