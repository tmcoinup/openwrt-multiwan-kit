#!/bin/sh
# shellcheck shell=dash disable=SC2034

# 每个 WAN 启动一个独立 worker。22 个探测天然并发，一个接口等待探测
# 或重启时不会阻塞其他接口。稳定状态尽量不 fork、不写状态文件。

set -u

MW_LIB_DIR="${MW_LIB_DIR:-/usr/libexec/multiwan-health}"
. "$MW_LIB_DIR/common.sh"
. "$MW_LIB_DIR/probe.sh"

MW_IFACE="${1:-}"
MW_ID=$(mw_interface_id "$MW_IFACE") || {
	echo "非法接口名: $MW_IFACE" >&2
	exit 2
}

# 所有配置都有严格上下界，0 秒间隔和 0 次阈值不会形成 busy loop。
MW_HEALTHY_INTERVAL=$(mw_config_uint_range healthy_interval 10 2 3600)
MW_SUSPECT_INTERVAL=$(mw_config_uint_range suspect_interval 2 1 60)
MW_NO_IP_INTERVAL=$(mw_config_uint_range no_ip_interval 10 2 3600)
MW_WARMUP_SECONDS=$(mw_config_uint_range warmup_seconds 5 1 300)
MW_FAIL_THRESHOLD=$(mw_config_uint_range fail_threshold 3 2 20)
MW_RECOVER_THRESHOLD=$(mw_config_uint_range recover_threshold 2 1 20)
MW_PROBE_TIMEOUT=$(mw_config_uint_range probe_timeout 1 1 10)
MW_RESTART_ON_FAILURE=$(mw_config_uint_range restart_on_failure 1 0 1)
MW_RESTART_HOLD=$(mw_config_uint_range restart_hold_seconds 1 1 30)
MW_GUARD_RECHECK_CYCLES=$(mw_config_uint_range guard_recheck_cycles 6 2 360)
MW_ROUTE_GUARD="${MW_ROUTE_GUARD:-$MW_LIB_DIR/route-guard.sh}"
MW_UBUS_BIN="${MW_UBUS_BIN:-/bin/ubus}"
MW_FLOCK_BIN="${MW_FLOCK_BIN:-/usr/bin/flock}"
MW_MAX_CYCLES="${MW_MAX_CYCLES:-0}"
MW_RESTART_IN_PROGRESS=0

if ! mw_prepare_dirs; then
	mw_log err "接口=$MW_IFACE 无法创建root-only运行目录，拒绝启动"
	exit 1
fi
mw_load_state

worker_should_exit() {
	[ "$MW_MAX_CYCLES" -gt 0 ] && [ "$MW_CYCLE" -ge "$MW_MAX_CYCLES" ]
}

worker_save_or_log() {
	local context="$1"
	if ! mw_save_state; then
		mw_log err "接口=$MW_IFACE 状态文件写入失败 场景=$context"
		return 1
	fi
}

worker_sync_guard() {
	local context="$1"
	if "$MW_ROUTE_GUARD" "$MW_IFACE" >/dev/null 2>&1; then
		return 0
	fi
	mw_transition 'GUARD_ERROR' "原因=策略表不可达护栏同步失败 场景=$context 动作=禁止重启并重试"
	worker_save_or_log guard_error || true
	return 1
}

worker_try_up() {
	local attempt=1
	while [ "$attempt" -le 3 ]; do
		if "$MW_UBUS_BIN" call "network.interface.$MW_IFACE" up >/dev/null 2>&1; then
			return 0
		fi
		mw_log warning "接口=$MW_IFACE up失败 重试=$attempt/3"
		attempt=$((attempt + 1))
		mw_sleep 1
	done
	return 1
}

# 如果 shell 在 down/up 事务之间收到 SIGTERM，退出前尽力恢复 up。进程退出会
# 自动释放 flock，避免服务 reload 把接口永久留在 administratively down。
worker_on_signal() {
	trap - INT TERM
	if [ "$MW_RESTART_IN_PROGRESS" = '1' ]; then
		mw_log warning "接口=$MW_IFACE 重启事务被中断，退出前恢复up"
		worker_try_up || mw_log err "接口=$MW_IFACE 中断恢复up失败"
		worker_sync_guard interrupted_restart || true
	fi
	exit 0
}

trap worker_on_signal INT TERM

# procd 拉起曾在重启事务中退出的 worker 时，主动补一次 up；只补 up，绝不
# 再执行 down，因此不会扩大故障。
case "$MW_STATE" in
	RESTARTING|RECOVERY_FAILED)
		if worker_try_up && worker_sync_guard startup_recovery; then
			mw_transition 'RECOVERING' '原因=恢复上次被中断的接口重启事务'
		else
			mw_transition 'RECOVERY_FAILED' '原因=启动恢复up失败，后续继续重试'
		fi
		worker_save_or_log startup_recovery || true
		;;
esac

# 固定错峰 0~6 秒，避免服务启动时 22 个快照同时突发。
if [ "${MW_SKIP_STAGGER:-0}" != '1' ]; then
	mw_sleep "$((MW_ID % 7))"
fi

worker_restart_interface() {
	local restart_lock="$MW_LOCK_DIR/restart.lock"

	exec 8> "$restart_lock"
	if ! "$MW_FLOCK_BIN" -n 8; then
		mw_transition 'SUSPECT' '原因=其他接口正在重启，延迟本接口'
		return 1
	fi

	# 安全护栏和持久化重启锁都是破坏性 down 的前置条件。
	if ! worker_sync_guard before_restart; then
		"$MW_FLOCK_BIN" -u 8
		return 1
	fi
	MW_RESTART_USED=1
	MW_FAIL_COUNT=0
	MW_OK_COUNT=0
	mw_transition 'RESTARTING' "原因=连续${MW_FAIL_THRESHOLD}次网关探测失败 动作=仅重启$MW_IFACE"
	if ! worker_save_or_log before_down; then
		MW_RESTART_USED=0
		"$MW_FLOCK_BIN" -u 8
		return 1
	fi

	MW_RESTART_IN_PROGRESS=1
	if ! "$MW_UBUS_BIN" call "network.interface.$MW_IFACE" down >/dev/null 2>&1; then
		MW_RESTART_IN_PROGRESS=0
		mw_transition 'UNKNOWN' '原因=接口down调用失败 动作=停止重启事务'
		worker_save_or_log down_failed || true
		"$MW_FLOCK_BIN" -u 8
		return 1
	fi

	mw_sleep "$MW_RESTART_HOLD"
	if ! worker_try_up; then
		MW_RESTART_IN_PROGRESS=0
		mw_transition 'RECOVERY_FAILED' '原因=接口up连续三次失败，后续循环只重试up'
		worker_save_or_log up_failed || true
		"$MW_FLOCK_BIN" -u 8
		return 1
	fi
	MW_RESTART_IN_PROGRESS=0

	if ! worker_sync_guard after_restart; then
		"$MW_FLOCK_BIN" -u 8
		return 1
	fi
	"$MW_FLOCK_BIN" -u 8
	mw_transition 'RECOVERING' '动作=等待DHCP重新获取地址 本周期已重启=1'
	worker_save_or_log after_restart || true
	return 0
}

while :; do
	MW_CYCLE=$((MW_CYCLE + 1))

	if ! mw_read_snapshot; then
		MW_FAIL_COUNT=0
		MW_OK_COUNT=0
		mw_transition 'UNKNOWN' '原因=无法读取或解析ubus接口状态 动作=禁止重启'
		[ "$MW_STATE_CHANGED" = '0' ] || worker_save_or_log unknown || true
		worker_should_exit && exit 0
		mw_sleep "$MW_NO_IP_INTERVAL"
		continue
	fi

	if ! mw_carrier_is_up; then
		MW_FAIL_COUNT=0
		MW_OK_COUNT=0
		mw_transition 'LINK_DOWN' '原因=父物理链路无carrier 动作=等待netifd'
		[ "$MW_STATE_CHANGED" = '0' ] || worker_save_or_log link_down || true
		worker_should_exit && exit 0
		mw_sleep "$MW_NO_IP_INTERVAL"
		continue
	fi

	if [ "$MW_UP" != 'true' ] || [ -z "$MW_IP" ] || [ -z "$MW_GATEWAY" ]; then
		MW_FAIL_COUNT=0
		MW_OK_COUNT=0

		# 若上次 up 失败，只重试 up；普通 NO_IP/pending 不反复触发接口操作。
		if [ "$MW_STATE" = 'RECOVERY_FAILED' ]; then
			if worker_try_up; then
				mw_transition 'RECOVERING' '原因=接口up重试成功，等待DHCP'
			else
				mw_transition 'RECOVERY_FAILED' '原因=接口up重试仍失败'
			fi
			worker_save_or_log recovery_retry || true
		fi

		guard_due=0
		[ "$MW_STATE" = 'NO_IP' ] || guard_due=1
		[ $((MW_CYCLE % MW_GUARD_RECHECK_CYCLES)) -ne 0 ] || guard_due=1
		if [ "$guard_due" = '1' ] && ! worker_sync_guard no_ip; then
			worker_should_exit && exit 0
			mw_sleep "$MW_NO_IP_INTERVAL"
			continue
		fi
		mw_transition 'NO_IP' "原因=无有效DHCP地址或网关 pending=${MW_PENDING:-unknown} 动作=不重启"
		[ "$MW_STATE_CHANGED" = '0' ] || worker_save_or_log no_ip || true
		worker_should_exit && exit 0
		mw_sleep "$MW_NO_IP_INTERVAL"
		continue
	fi

	current_fingerprint="$MW_DEVICE,$MW_IP/$MW_MASK,$MW_GATEWAY"
	if [ "$current_fingerprint" != "$MW_FINGERPRINT" ]; then
		if ! worker_sync_guard address_changed; then
			worker_should_exit && exit 0
			mw_sleep "$MW_NO_IP_INTERVAL"
			continue
		fi
		MW_FINGERPRINT="$current_fingerprint"
		MW_FAIL_COUNT=0
		MW_OK_COUNT=0
		mw_transition 'WARMUP' "原因=地址或网关变化 地址=$MW_IP/$MW_MASK 网关=$MW_GATEWAY"
		worker_save_or_log fingerprint_changed || true
		worker_should_exit && exit 0
		mw_sleep "$MW_WARMUP_SECONDS"
		continue
	fi

	if mw_probe_gateway; then
		MW_FAIL_COUNT=0
		if [ "$MW_STATE" = 'HEALTHY' ]; then
			MW_OK_COUNT="$MW_RECOVER_THRESHOLD"
			# hotplug 已负责事件同步；这里只做低频兜底，不写稳定状态文件。
			if [ $((MW_CYCLE % MW_GUARD_RECHECK_CYCLES)) -eq 0 ]; then
				worker_sync_guard healthy_periodic || true
			fi
		else
			MW_OK_COUNT=$((MW_OK_COUNT + 1))
			if [ "$MW_OK_COUNT" -ge "$MW_RECOVER_THRESHOLD" ]; then
				if worker_sync_guard recovered; then
					MW_OK_COUNT="$MW_RECOVER_THRESHOLD"
					MW_RESTART_USED=0
					mw_transition 'HEALTHY' "地址=$MW_IP/$MW_MASK 网关=$MW_GATEWAY 连续成功=$MW_OK_COUNT"
				fi
			fi
			worker_save_or_log probe_success || true
		fi
		worker_should_exit && exit 0
		mw_sleep "$MW_HEALTHY_INTERVAL"
		continue
	fi

	MW_OK_COUNT=0

	# 已使用重启额度时直接保持 LOCKED，避免每轮 SUSPECT↔LOCKED 日志抖动。
	if [ "$MW_RESTART_USED" = '1' ] || [ "$MW_RESTART_ON_FAILURE" != '1' ]; then
		MW_FAIL_COUNT="$MW_FAIL_THRESHOLD"
		mw_transition 'LOCKED' '原因=本故障周期已重启或自动重启已禁用 动作=继续监测'
		[ "$MW_STATE_CHANGED" = '0' ] || worker_save_or_log locked || true
		worker_should_exit && exit 0
		mw_sleep "$MW_NO_IP_INTERVAL"
		continue
	fi

	MW_FAIL_COUNT=$((MW_FAIL_COUNT + 1))
	mw_transition 'SUSPECT' "原因=绑定$MW_DEVICE探测网关失败 连续失败=$MW_FAIL_COUNT/$MW_FAIL_THRESHOLD"
	worker_save_or_log suspect || true

	if [ "$MW_FAIL_COUNT" -lt "$MW_FAIL_THRESHOLD" ]; then
		worker_should_exit && exit 0
		mw_sleep "$MW_SUSPECT_INTERVAL"
		continue
	fi

	# 达到阈值后再防抖复核一次，避免瞬时 ICMP 抖动造成接口重启。
	mw_sleep "$MW_SUSPECT_INTERVAL"
	if mw_read_snapshot && [ "$MW_UP" = 'true' ] && mw_probe_gateway; then
		MW_FAIL_COUNT=0
		mw_transition 'WARMUP' '原因=防抖复核恢复，取消重启'
		worker_save_or_log debounce_recovered || true
		worker_should_exit && exit 0
		continue
	fi

	worker_restart_interface || true
	worker_should_exit && exit 0
	mw_sleep "$MW_NO_IP_INTERVAL"
done
