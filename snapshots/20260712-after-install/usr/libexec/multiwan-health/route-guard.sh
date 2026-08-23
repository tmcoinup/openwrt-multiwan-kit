#!/bin/sh
# shellcheck shell=dash

# 本脚本只维护策略表中的高 metric unreachable 路由。rt_tables 与 RPDB
# 规则只能由安装器/netifd 持久化，运行期发现缺失时失败关闭，不并发改文件。

MW_IP_BIN="${MW_IP_BIN:-/sbin/ip}"
MW_FLOCK_BIN="${MW_FLOCK_BIN:-/usr/bin/flock}"
MW_UCI_BIN="${MW_UCI_BIN:-/sbin/uci}"
MW_LOGGER_BIN="${MW_LOGGER_BIN:-/usr/bin/logger}"
MW_RT_TABLES="${MW_RT_TABLES:-/etc/iproute2/rt_tables}"
MW_RUNTIME_DIR="${MW_RUNTIME_DIR:-/var/run/multiwan-health}"
MW_LOCK_DIR="${MW_LOCK_DIR:-$MW_RUNTIME_DIR/locks}"

guard_log() {
	local priority="$1"
	shift
	"$MW_LOGGER_BIN" -t multiwan-route -p "daemon.$priority" -- "$*"
}

guard_id() {
	case "$1" in
		wan10[1-9]|wan11[0-9]|wan12[0-2]) printf '%s\n' "${1#wan}" ;;
		*) return 1 ;;
	esac
}

guard_metric() {
	local value
	value=$("$MW_UCI_BIN" -q get multiwan-health.main.unreachable_metric 2>/dev/null) || value='42760'
	case "$value" in
		''|*[!0-9]*) value='42760' ;;
		*)
			if [ "${#value}" -gt 10 ] || [ "$value" -lt 1000 ] || [ "$value" -gt 2000000000 ]; then
				value='42760'
			fi
			;;
	esac
	printf '%s\n' "$value"
}

verify_table_name() {
	local id="$1"
	local name="wan$id"

	if awk -v id="$id" -v name="$name" \
		'$1 == id && $2 == name { found=1 } END { exit !found }' \
		"$MW_RT_TABLES" 2>/dev/null; then
		return 0
	fi
	guard_log err "路由表映射缺失 id=$id name=$name，拒绝运行期修改rt_tables"
	return 1
}

ensure_unreachable_default() {
	local id="$1"
	local metric="$2"

	"$MW_IP_BIN" route show table "$id" | awk -v metric="$metric" \
		'$1 == "unreachable" && $2 == "default" && $NF == metric { found=1 } END { exit !found }' && return 0
	"$MW_IP_BIN" route add unreachable default metric "$metric" table "$id" 2>/dev/null || {
		"$MW_IP_BIN" route show table "$id" | awk \
			'$1 == "unreachable" && $2 == "default" { found=1 } END { exit !found }'
	}
}

guard_one() {
	local iface="$1"
	local id metric lock_file rc

	id=$(guard_id "$iface") || return 2
	metric=$(guard_metric)
	umask 077
	mkdir -p "$MW_RUNTIME_DIR" "$MW_LOCK_DIR" || return 1
	chmod 0700 "$MW_RUNTIME_DIR" "$MW_LOCK_DIR" || return 1
	lock_file="$MW_LOCK_DIR/table-$id.lock"

	exec 9> "$lock_file"
	"$MW_FLOCK_BIN" -x 9 || return 1
	verify_table_name "$id" && ensure_unreachable_default "$id" "$metric"
	rc=$?
	"$MW_FLOCK_BIN" -u 9
	[ "$rc" -eq 0 ] || guard_log err "接口=$iface 表=$id unreachable护栏同步失败"
	return "$rc"
}

guard_all() {
	local id=101 rc=0
	while [ "$id" -le 122 ]; do
		guard_one "wan$id" || rc=1
		id=$((id + 1))
	done
	return "$rc"
}

case "${1:-}" in
	--all) guard_all ;;
	wan10[1-9]|wan11[0-9]|wan12[0-2]) guard_one "$1" ;;
	*) echo "用法: $0 --all | wan101..wan122" >&2; exit 2 ;;
esac
