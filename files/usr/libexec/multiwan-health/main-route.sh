#!/bin/sh
# shellcheck shell=dash disable=SC2034

# 为路由器自身产生的流量选择一个健康 WAN。main 只保留一个受本服务
# 管理、带专属 metric 的直连和默认路由；停止服务时会主动清理。

set -u

MW_LIB_DIR="${MW_LIB_DIR:-/usr/libexec/multiwan-health}"
. "$MW_LIB_DIR/common.sh"
. "$MW_LIB_DIR/probe.sh"

MW_IP_BIN="${MW_IP_BIN:-/sbin/ip}"
MW_IPCALC_BIN="${MW_IPCALC_BIN:-/bin/ipcalc.sh}"
MW_FLOCK_BIN="${MW_FLOCK_BIN:-/usr/bin/flock}"
MW_MAIN_INTERVAL=$(mw_config_uint_range main_route_interval 10 2 300)
MW_MAIN_METRIC=$(mw_config_uint_range main_route_metric 10 1 999)
MW_PROBE_TIMEOUT=$(mw_config_uint_range probe_timeout 1 1 10)
MW_MAX_CYCLES="${MW_MAX_CYCLES:-0}"
MW_MAIN_STATE_FILE="$MW_STATE_DIR/main-route.state"
MW_MAIN_LOCK_FILE="$MW_LOCK_DIR/main-route.lock"

if ! mw_prepare_dirs; then
	mw_log err '主路由管理器无法创建root-only运行目录，拒绝启动'
	exit 1
fi

main_prefix_from_snapshot() {
	local result network prefix

	result=$("$MW_IPCALC_BIN" "$MW_IP/$MW_MASK" 2>/dev/null) || return 1
	network=$(printf '%s\n' "$result" | awk -F= '$1 == "NETWORK" { print $2; exit }')
	prefix=$(printf '%s\n' "$result" | awk -F= '$1 == "PREFIX" { print $2; exit }')
	[ -n "$network" ] && [ -n "$prefix" ] || return 1
	MW_MAIN_PREFIX="$network/$prefix"
}

main_read_worker_state() {
	local iface="$1"
	local file="$MW_STATE_DIR/$iface.state"
	local line state

	[ -r "$file" ] || return 1
	IFS= read -r line < "$file" || return 1
	state=${line%%|*}
	[ "$state" = 'HEALTHY' ]
}

# 不只信任状态文件；每轮主动绑定候选接口探测网关。worker 停止或状态陈旧
# 时，旧 HEALTHY 不会被永久用于 main。
main_choose_candidate() {
	local id=101

	while [ "$id" -le 122 ]; do
		MW_IFACE="wan$id"
		if main_read_worker_state "$MW_IFACE" && mw_read_snapshot \
			&& [ "$MW_UP" = 'true' ] && [ -n "$MW_IP" ] \
			&& [ -n "$MW_GATEWAY" ] && mw_carrier_is_up \
			&& mw_probe_gateway && main_prefix_from_snapshot; then
			return 0
		fi
		id=$((id + 1))
	done
	return 1
}

main_load_previous() {
	MW_PREV_IFACE=''
	MW_PREV_DEVICE=''
	MW_PREV_PREFIX=''
	MW_PREV_GATEWAY=''
	MW_PREV_IP=''
	MW_PREV_METRIC="$MW_MAIN_METRIC"
	[ -r "$MW_MAIN_STATE_FILE" ] || return 0
	IFS='|' read -r MW_PREV_IFACE MW_PREV_DEVICE MW_PREV_PREFIX MW_PREV_GATEWAY \
		MW_PREV_IP MW_PREV_METRIC < "$MW_MAIN_STATE_FILE" || true
	case "$MW_PREV_METRIC" in ''|*[!0-9]*) MW_PREV_METRIC="$MW_MAIN_METRIC" ;; esac
}

main_remove_previous_locked() {
	main_load_previous
	[ -n "$MW_PREV_DEVICE" ] || return 0
	[ -z "$MW_PREV_GATEWAY" ] || "$MW_IP_BIN" route del default via "$MW_PREV_GATEWAY" \
		dev "$MW_PREV_DEVICE" metric "$MW_PREV_METRIC" table main 2>/dev/null || true
	[ -z "$MW_PREV_PREFIX" ] || "$MW_IP_BIN" route del "$MW_PREV_PREFIX" \
		dev "$MW_PREV_DEVICE" metric "$MW_PREV_METRIC" table main 2>/dev/null || true
}

main_kernel_matches() {
	local default_ok prefix_ok

	default_ok=$("$MW_IP_BIN" route show table main | awk \
		-v gateway="$MW_GATEWAY" -v device="$MW_DEVICE" -v metric="$MW_MAIN_METRIC" \
		'$1 == "default" && $3 == gateway && $5 == device && $(NF-1) == "metric" && $NF == metric { print 1; exit }')
	prefix_ok=$("$MW_IP_BIN" route show table main | awk \
		-v prefix="$MW_MAIN_PREFIX" -v device="$MW_DEVICE" -v metric="$MW_MAIN_METRIC" \
		'$1 == prefix && $3 == device && $(NF-1) == "metric" && $NF == metric { print 1; exit }')
	[ "$default_ok" = '1' ] && [ "$prefix_ok" = '1' ]
}

main_save_current() {
	local temporary="$MW_MAIN_STATE_FILE.$$"

	printf '%s|%s|%s|%s|%s|%s\n' "$MW_IFACE" "$MW_DEVICE" "$MW_MAIN_PREFIX" \
		"$MW_GATEWAY" "$MW_IP" "$MW_MAIN_METRIC" > "$temporary" || return 1
	mv -f "$temporary" "$MW_MAIN_STATE_FILE"
}

main_clear_current() {
	[ -r "$MW_MAIN_STATE_FILE" ] || return 0
	exec 7> "$MW_MAIN_LOCK_FILE"
	"$MW_FLOCK_BIN" -x 7 || return 1
	main_remove_previous_locked
	rm -f "$MW_MAIN_STATE_FILE"
	"$MW_FLOCK_BIN" -u 7
}

main_apply_candidate() {
	local desired

	desired="$MW_IFACE|$MW_DEVICE|$MW_MAIN_PREFIX|$MW_GATEWAY|$MW_IP|$MW_MAIN_METRIC"
	main_load_previous
	if [ "$desired" = "$MW_PREV_IFACE|$MW_PREV_DEVICE|$MW_PREV_PREFIX|$MW_PREV_GATEWAY|$MW_PREV_IP|$MW_PREV_METRIC" ] \
		&& main_kernel_matches; then
		return 0
	fi

	exec 7> "$MW_MAIN_LOCK_FILE"
	"$MW_FLOCK_BIN" -x 7 || return 1
	main_remove_previous_locked

	# 必须先放入直连网段，内核才允许添加经由同网段网关的默认路由。
	if "$MW_IP_BIN" route replace "$MW_MAIN_PREFIX" dev "$MW_DEVICE" src "$MW_IP" \
		metric "$MW_MAIN_METRIC" table main \
		&& "$MW_IP_BIN" route replace default via "$MW_GATEWAY" dev "$MW_DEVICE" src "$MW_IP" \
		metric "$MW_MAIN_METRIC" table main; then
		if main_save_current; then
			mw_log notice "主路由切换 接口=$MW_IFACE 地址=$MW_IP 网关=$MW_GATEWAY metric=$MW_MAIN_METRIC"
			"$MW_FLOCK_BIN" -u 7
			return 0
		fi
		mw_log err "主路由状态文件写入失败 接口=$MW_IFACE"
		"$MW_IP_BIN" route del default via "$MW_GATEWAY" dev "$MW_DEVICE" \
			metric "$MW_MAIN_METRIC" table main 2>/dev/null || true
		"$MW_IP_BIN" route del "$MW_MAIN_PREFIX" dev "$MW_DEVICE" \
			metric "$MW_MAIN_METRIC" table main 2>/dev/null || true
		"$MW_FLOCK_BIN" -u 7
		return 1
	fi

	mw_log err "主路由更新失败 接口=$MW_IFACE 地址=$MW_IP 网关=$MW_GATEWAY"
	"$MW_FLOCK_BIN" -u 7
	return 1
}

main_on_signal() {
	trap - INT TERM
	main_clear_current || true
	exit 0
}

case "${1:-}" in
	--cleanup) main_clear_current; exit $? ;;
	'') ;;
	*) echo "用法: $0 [--cleanup]" >&2; exit 2 ;;
esac

trap main_on_signal INT TERM

cycle=0
while :; do
	cycle=$((cycle + 1))
	if main_choose_candidate; then
		main_apply_candidate || true
	else
		main_clear_current || true
	fi

	[ "$MW_MAX_CYCLES" -gt 0 ] && [ "$cycle" -ge "$MW_MAX_CYCLES" ] && exit 0
	mw_sleep "$MW_MAIN_INTERVAL"
done
