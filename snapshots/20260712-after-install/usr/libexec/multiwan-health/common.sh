#!/bin/sh
# shellcheck shell=dash disable=SC2034

# 本文件只放所有进程共享的基础函数，避免 worker、主路由管理器和
# hotplug 各自复制一套校验与状态读写代码。

MW_UCI_BIN="${MW_UCI_BIN:-/sbin/uci}"
MW_LOGGER_BIN="${MW_LOGGER_BIN:-/usr/bin/logger}"
MW_STATE_DIR="${MW_STATE_DIR:-/var/run/multiwan-health}"
MW_LOCK_DIR="${MW_LOCK_DIR:-$MW_STATE_DIR/locks}"
MW_CONFIG="${MW_CONFIG:-multiwan-health.main}"

# 仅允许 wan101 到 wan999 形式，防止接口名进入命令参数时产生注入风险。
mw_interface_id() {
	case "$1" in
		wan[1-9][0-9][0-9]) printf '%s\n' "${1#wan}" ;;
		*) return 1 ;;
	esac
}

# 配置中的计数和时间必须为非负整数。
mw_is_uint() {
	case "$1" in
		''|*[!0-9]*) return 1 ;;
		*) return 0 ;;
	esac
}

mw_config_get() {
	local key="$1"
	local default_value="$2"
	local value

	value=$("$MW_UCI_BIN" -q get "$MW_CONFIG.$key" 2>/dev/null) || value=''
	[ -n "$value" ] || value="$default_value"
	printf '%s\n' "$value"
}

mw_config_uint() {
	local key="$1"
	local default_value="$2"
	local value

	value=$(mw_config_get "$key" "$default_value")
	if ! mw_is_uint "$value"; then
		value="$default_value"
	fi
	printf '%s\n' "$value"
}

# 为轮询、阈值和 metric 设置上下界，防止 0 秒 busy loop 或异常大范围。
mw_config_uint_range() {
	local key="$1"
	local default_value="$2"
	local minimum="$3"
	local maximum="$4"
	local value

	value=$(mw_config_get "$key" "$default_value")
	if ! mw_is_uint "$value" || [ "${#value}" -gt 10 ] \
		|| [ "$value" -lt "$minimum" ] || [ "$value" -gt "$maximum" ]; then
		value="$default_value"
	fi
	printf '%s\n' "$value"
}

mw_log() {
	local priority="$1"
	shift
	"$MW_LOGGER_BIN" -t multiwan-health -p "daemon.$priority" -- "$*"
}

# 仅在状态变化时写日志，避免 22 个 worker 每轮都刷写 flash/日志缓冲区。
mw_transition() {
	local new_state="$1"
	shift
	MW_STATE_CHANGED=0
	if [ "$MW_STATE" != "$new_state" ]; then
		mw_log notice "接口=$MW_IFACE 状态=$MW_STATE->$new_state $*"
		MW_STATE="$new_state"
		MW_STATE_CHANGED=1
	fi
}

mw_prepare_dirs() {
	umask 077
	mkdir -p "$MW_STATE_DIR" "$MW_LOCK_DIR"
	chmod 0700 "$MW_STATE_DIR" "$MW_LOCK_DIR"
}

# 状态格式固定为 6 个字段，禁止 eval；worker 被 procd 拉起后仍能知道
# 本故障周期是否已经重启过，从而保证每个周期最多重启一次。
mw_load_state() {
	local file="$MW_STATE_DIR/$MW_IFACE.state"
	local line

	MW_STATE='INIT'
	MW_FINGERPRINT=''
	MW_FAIL_COUNT=0
	MW_OK_COUNT=0
	MW_RESTART_USED=0
	MW_CYCLE=0

	[ -r "$file" ] || return 0
	IFS= read -r line < "$file" || return 0
	IFS='|' read -r MW_STATE MW_FINGERPRINT MW_FAIL_COUNT MW_OK_COUNT MW_RESTART_USED MW_CYCLE <<EOF
$line
EOF

	mw_is_uint "$MW_FAIL_COUNT" || MW_FAIL_COUNT=0
	mw_is_uint "$MW_OK_COUNT" || MW_OK_COUNT=0
	mw_is_uint "$MW_RESTART_USED" || MW_RESTART_USED=0
	mw_is_uint "$MW_CYCLE" || MW_CYCLE=0
}

mw_save_state() {
	local file="$MW_STATE_DIR/$MW_IFACE.state"
	local temporary="$file.$$"

	printf '%s|%s|%s|%s|%s|%s\n' \
		"$MW_STATE" "$MW_FINGERPRINT" "$MW_FAIL_COUNT" \
		"$MW_OK_COUNT" "$MW_RESTART_USED" "$MW_CYCLE" > "$temporary" || return 1
	mv -f "$temporary" "$file"
}

mw_sleep() {
	"${MW_SLEEP_BIN:-/bin/sleep}" "$1"
}
