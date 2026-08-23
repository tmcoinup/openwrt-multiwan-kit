#!/bin/sh
# shellcheck shell=dash

# 安装与一键配置脚本共享的基础函数。所有永久修改前都先备份。

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
KIT_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
PAYLOAD_ROOT="$KIT_ROOT/files"
MW_BACKUP_ROOT="${MW_BACKUP_ROOT:-/root/multiwan-backups}"
MW_RT_TABLES_FILE="${MW_RT_TABLES_FILE:-/etc/iproute2/rt_tables}"
MW_TRANSACTION_LOCK="${MW_TRANSACTION_LOCK:-/var/lock/multiwan-kit.lock}"

mw_die() {
	printf '错误: %s\n' "$*" >&2
	exit 1
}

mw_info() {
	printf '[multiwan] %s\n' "$*"
}

mw_need_command() {
	command -v "$1" >/dev/null 2>&1 || mw_die "缺少必要命令: $1"
}

mw_is_uint() {
	case "$1" in
		''|*[!0-9]*|???????????*) return 1 ;;
		*) return 0 ;;
	esac
}

# 所有会写 UCI/文件/运行态的入口共用一把非阻塞锁。provision 调用 install
# 或自动 rollback 时继承已锁定的 FD 和环境标记，不会与自己的子步骤死锁。
mw_begin_transaction() {
	[ "${MW_TRANSACTION_HELD:-0}" != '1' ] || return 0
	mkdir -p "$(dirname "$MW_TRANSACTION_LOCK")" || mw_die '无法创建事务锁目录'
	exec 9> "$MW_TRANSACTION_LOCK" || mw_die '无法打开事务锁'
	flock -n 9 || mw_die '另一项 multiwan 安装、备份或回滚事务正在运行'
	MW_TRANSACTION_HELD=1
	export MW_TRANSACTION_HELD
}

# Linux IFNAMSIZ 为 16（含结尾 NUL），因此可见接口名最多 15 字节。
# 仅允许常见安全字符，供 ip、UCI 和 nft 模板替换共同复用。
mw_is_valid_ifname() {
	case "$1" in
		''|*[!A-Za-z0-9_.-]*|????????????????*) return 1 ;;
		*) return 0 ;;
	esac
}

# firewall zone 名只作为 UCI 值使用，但限制字符集能避免 sed 查找歧义。
mw_is_safe_zone_name() {
	case "$1" in
		''|*[!A-Za-z0-9_-]*) return 1 ;;
		*) return 0 ;;
	esac
}

mw_require_openwrt() {
	[ "$(id -u)" -eq 0 ] || mw_die '必须使用 root 运行'
	[ -r /etc/openwrt_release ] || mw_die '当前系统不是 OpenWrt'
	for command_name in uci ubus ip nft fw4 jsonfilter flock logger; do
		mw_need_command "$command_name"
	done
}

mw_timestamp() {
	date '+%Y%m%d-%H%M%S'
}

mw_backup_file() {
	local backup_dir="$1" source_file="$2" target_dir
	[ -e "$source_file" ] || return 0
	target_dir="$backup_dir$(dirname "$source_file")"
	mkdir -p "$target_dir" || return 1
	cp -a "$source_file" "$target_dir/" || return 1
}

mw_create_backup() {
	local stamp base_dir backup_dir suffix file service_name service_enabled service_running
	umask 077
	stamp=$(mw_timestamp) || return 1
	base_dir="$MW_BACKUP_ROOT/$stamp"
	backup_dir="$base_dir"
	suffix=1
	# provision、install 或 rollback 可能在同一秒连续备份。目录名必须唯一，
	# 否则后一次 cp 会覆盖前一次真正的变更前快照。
	while [ -e "$backup_dir" ]; do
		backup_dir="$base_dir-$suffix"
		suffix=$((suffix + 1))
	done
	mkdir -p "$backup_dir/runtime" || return 1

	for file in \
		/etc/config/network /etc/config/firewall /etc/config/dhcp /etc/config/pbr \
		/etc/config/multiwan-health /etc/iproute2/rt_tables \
		/etc/nftables.d/90-multiwan.nft \
		/etc/hotplug.d/iface/99-multiwan-route \
		/etc/init.d/multiwan-health \
		/usr/libexec/multiwan-health; do
		mw_backup_file "$backup_dir" "$file" || return 1
	done

	uci export network > "$backup_dir/runtime/network.uci" 2>/dev/null || return 1
	uci export firewall > "$backup_dir/runtime/firewall.uci" 2>/dev/null || return 1
	uci export dhcp > "$backup_dir/runtime/dhcp.uci" 2>/dev/null || return 1
	ip rule show > "$backup_dir/runtime/ip-rule.txt" || return 1
	ip route show table all > "$backup_dir/runtime/ip-route-all.txt" || return 1
	nft list ruleset > "$backup_dir/runtime/nft-ruleset.txt" || return 1
	for service_name in pbr multiwan-health; do
		if [ -x "/etc/init.d/$service_name" ]; then
			if "/etc/init.d/$service_name" enabled >/dev/null 2>&1; then
				service_enabled='enabled'
			else
				service_enabled='disabled'
			fi
			if "/etc/init.d/$service_name" running >/dev/null 2>&1; then
				service_running='running'
			else
				service_running='stopped'
			fi
		else
			service_enabled='absent'
			service_running='absent'
		fi
		printf '%s|%s\n' "$service_enabled" "$service_running" \
			> "$backup_dir/runtime/$service_name.state" || return 1
	done
	# 完整捕获全部核心文件和运行态后才写完成标记。rollback 只接受带标记
	# 或满足旧版完整结构的目录，防止误传普通目录后删空系统配置。
	printf 'multiwan-backup-v1\n' > "$backup_dir/.multiwan-backup-v1" || return 1
	ln -sfn "$backup_dir" "$MW_BACKUP_ROOT/latest" || return 1
	printf '%s\n' "$backup_dir" || return 1
}

# 在创建“回滚前紧急备份”之前，把 latest 软链接解析为稳定的绝对目录。
# 如果继续保留 latest 字符串，mw_create_backup 更新该链接后，回滚就会错误地
# 恢复刚备份的当前状态，而不是用户选择的旧状态。
mw_resolve_backup_dir() {
	local requested="$1" target parent backup_root required

	[ -d "$requested" ] || return 1
	if [ -L "$requested" ]; then
		target=$(readlink "$requested") || return 1
		case "$target" in
			/*) requested="$target" ;;
			*)
				parent=$(dirname "$requested")
				requested="$parent/$target"
				;;
		esac
	fi
	[ -d "$requested" ] || return 1
	requested=$(CDPATH='' cd -- "$requested" && pwd -P) || return 1
	backup_root=$(CDPATH='' cd -- "$MW_BACKUP_ROOT" && pwd -P) || return 1
	case "$requested/" in
		"$backup_root"/*/) ;;
		*) return 1 ;;
	esac

	# network/firewall/dhcp 与三份运行态导出是安全恢复的最小集合。
	# `.multiwan-backup-v1` 是新版完成标记；旧备份没有标记时仍须完整满足
	# 这些结构要求，既兼容事故前快照，又拒绝 /tmp 等任意目录。
	[ ! -e "$requested/.multiwan-backup-v1" ] \
		|| grep -qx 'multiwan-backup-v1' "$requested/.multiwan-backup-v1" \
		|| return 1
	for required in \
		/etc/config/network /etc/config/firewall /etc/config/dhcp \
		/runtime/network.uci /runtime/firewall.uci /runtime/dhcp.uci \
		/runtime/ip-rule.txt /runtime/ip-route-all.txt /runtime/nft-ruleset.txt; do
		[ -s "$requested$required" ] || return 1
	done
	printf '%s\n' "$requested"
}

# 新版备份会记录服务启用和运行状态，使 standalone install 自动回滚不仅
# 恢复文件，也恢复 PBR/健康服务所有权；旧版备份无此文件时安全跳过。
mw_restore_service_state() {
	local backup_dir="$1" service_name="$2" state_file enabled_state running_state
	state_file="$backup_dir/runtime/$service_name.state"
	[ -r "$state_file" ] || return 0
	IFS='|' read -r enabled_state running_state < "$state_file" || return 1
	if [ ! -x "/etc/init.d/$service_name" ]; then
		[ "$enabled_state" = 'absent' ] && return 0
		return 1
	fi

	case "$enabled_state" in
		enabled) "/etc/init.d/$service_name" enable >/dev/null 2>&1 || return 1 ;;
		disabled) "/etc/init.d/$service_name" disable >/dev/null 2>&1 || return 1 ;;
		absent) return 0 ;;
		*) return 1 ;;
	esac
	case "$running_state" in
		running) "/etc/init.d/$service_name" start >/dev/null 2>&1 || return 1 ;;
		stopped) "/etc/init.d/$service_name" stop >/dev/null 2>&1 || return 1 ;;
		*) return 1 ;;
	esac
}

mw_install_payload() {
	[ -d "$PAYLOAD_ROOT" ] || mw_die "找不到配置载荷目录: $PAYLOAD_ROOT"

	# OpenWrt 精简固件通常没有 coreutils install，统一使用 BusyBox 自带命令。
	mkdir -p /etc/config /etc/init.d /etc/hotplug.d/iface /etc/nftables.d \
		/usr/libexec/multiwan-health
	# 升级时保留用户调整过的阈值/间隔；仅在配置不存在或为空时安装模板。
	[ -s /etc/config/multiwan-health ] || \
		cp -f "$PAYLOAD_ROOT/etc/config/multiwan-health" /etc/config/multiwan-health
	cp -f "$PAYLOAD_ROOT/etc/init.d/multiwan-health" /etc/init.d/multiwan-health
	cp -f "$PAYLOAD_ROOT/etc/hotplug.d/iface/99-multiwan-route" \
		/etc/hotplug.d/iface/99-multiwan-route
	cp -f "$PAYLOAD_ROOT/etc/nftables.d/90-multiwan.nft" \
		/etc/nftables.d/90-multiwan.nft
	cp -f "$PAYLOAD_ROOT/usr/libexec/multiwan-health/"*.sh \
		/usr/libexec/multiwan-health/
	chmod 0600 /etc/config/multiwan-health
	chmod 0644 /etc/nftables.d/90-multiwan.nft
	chmod 0755 /etc/init.d/multiwan-health \
		/etc/hotplug.d/iface/99-multiwan-route \
		/usr/libexec/multiwan-health/*.sh
}

mw_ensure_uci_option() {
	local key="$1" default_value="$2"
	uci -q get "$key" >/dev/null 2>&1 || uci set "$key=$default_value"
}

# 为旧版本缺少的新字段补默认值，但不覆盖用户已经调整的探测阈值、间隔、
# main metric 或 enabled 状态。接口范围属于 nft 固定契约，由 install 强制写回。
mw_ensure_health_defaults() {
	uci -q get multiwan-health.main >/dev/null 2>&1 || \
		uci set multiwan-health.main=health
	mw_ensure_uci_option multiwan-health.main.enabled 1
	mw_ensure_uci_option multiwan-health.main.healthy_interval 10
	mw_ensure_uci_option multiwan-health.main.suspect_interval 2
	mw_ensure_uci_option multiwan-health.main.no_ip_interval 10
	mw_ensure_uci_option multiwan-health.main.warmup_seconds 5
	mw_ensure_uci_option multiwan-health.main.fail_threshold 3
	mw_ensure_uci_option multiwan-health.main.recover_threshold 2
	mw_ensure_uci_option multiwan-health.main.probe_timeout 1
	mw_ensure_uci_option multiwan-health.main.restart_on_failure 1
	mw_ensure_uci_option multiwan-health.main.restart_hold_seconds 1
	mw_ensure_uci_option multiwan-health.main.manage_main_route 1
	mw_ensure_uci_option multiwan-health.main.main_route_interval 10
	mw_ensure_uci_option multiwan-health.main.main_route_metric 10
	mw_ensure_uci_option multiwan-health.main.guard_recheck_cycles 6
	mw_ensure_uci_option multiwan-health.main.unreachable_metric 42760
}

# 源文件以常见的 br-lan 为默认入口；换新设备使用其他 LAN bridge 时，
# 在已安装副本中做受限替换，不改动可迁移模板本身。
mw_customize_policy_lan_iif() {
	local iface="$1" nft_file='/etc/nftables.d/90-multiwan.nft' temporary
	mw_is_valid_ifname "$iface" || mw_die "非法策略 LAN 入接口: $iface"
	[ "$iface" = 'br-lan' ] && return 0

	temporary="/tmp/90-multiwan.nft.$$"
	awk -v iface="$iface" '{
		old = "iifname \"br-lan\""
		new = "iifname \"" iface "\""
		gsub(old, new)
		print
	}' "$nft_file" > "$temporary"
	mv -f "$temporary" "$nft_file"
}

mw_ensure_table_name() {
	local id="$1" table_file="$MW_RT_TABLES_FILE" temporary
	temporary="/tmp/rt_tables.multiwan.$$"

	awk -v id="$id" '$1 != id && $2 != ("wan" id) { print }' "$table_file" > "$temporary"
	printf '%s wan%s\n' "$id" "$id" >> "$temporary"
	mv -f "$temporary" "$table_file"
}

mw_add_list_once() {
	local key="$1" value="$2" current
	current=$(uci -q get "$key" 2>/dev/null) || current=''
	case " $current " in
		*" $value "*) return 0 ;;
	esac
	uci add_list "$key=$value"
}

mw_find_zone() {
	local zone_name="$1"
	uci show firewall | sed -n \
		"s/^\(firewall\.[^.]*\)\.name='$zone_name'$/\1/p" | head -n 1
}

mw_find_forwarding() {
	local source_zone="$1" destination_zone="$2" section source destination
	for section in $(uci show firewall | sed -n \
		's/^\(firewall\.[^.]*\)=forwarding$/\1/p'); do
		source=$(uci -q get "$section.src" 2>/dev/null) || source=''
		destination=$(uci -q get "$section.dest" 2>/dev/null) || destination=''
		if [ "$source" = "$source_zone" ] && [ "$destination" = "$destination_zone" ]; then
			printf '%s\n' "$section"
			return 0
		fi
	done
	return 1
}

mw_configure_policy_tables() {
	local first_id="${MW_FIRST_ID:-101}" last_id="${MW_LAST_ID:-122}"
	local id iface mark_hex
	[ "$first_id" = '101' ] && [ "$last_id" = '122' ] || \
		mw_die "本版本 nft 映射固定支持 101..122，收到范围 $first_id..$last_id"

	id="$first_id"
	while [ "$id" -le "$last_id" ]; do
		iface="wan$id"
		uci -q get "network.$iface" >/dev/null || mw_die "缺少逻辑接口: $iface"
		mw_ensure_table_name "$id"

		# ip4table 让 netifd 原生维护 DHCP 直连/默认路由和 ifdown 清理。
		uci set "network.$iface.ip4table=$iface"

		# nftables 只写 mark；持久化 RPDB 规则由 netifd 从 UCI 恢复。
		mark_hex=$(printf '%x' "$id")
		uci -q delete "network.multiwan_mark_$id" || true
		uci set "network.multiwan_mark_$id=rule"
		uci set "network.multiwan_mark_$id.mark=0x$mark_hex/0xff"
		uci set "network.multiwan_mark_$id.lookup=$iface"
		uci set "network.multiwan_mark_$id.priority=$id"

		# 查表异常为空时，第二条 terminal rule 阻止继续落入 main 串线。
		uci -q delete "network.multiwan_guard_$id" || true
		uci set "network.multiwan_guard_$id=rule"
		uci set "network.multiwan_guard_$id.mark=0x$mark_hex/0xff"
		uci set "network.multiwan_guard_$id.action=unreachable"
		uci set "network.multiwan_guard_$id.priority=$((id + 1000))"
		id=$((id + 1))
	done
}

mw_disable_pbr_conflict() {
	if uci -q get pbr.config >/dev/null 2>&1; then
		mw_info '检测到残留 PBR 配置，设置 enabled=0，避免与本方案冲突'
		uci set pbr.config.enabled='0'
		uci commit pbr
	fi
	[ -x /etc/init.d/pbr ] && /etc/init.d/pbr stop >/dev/null 2>&1 || true
}

# 在健康管理器尚未启动时清理旧版脚本遗留在 main 的 WAN 路由。
# 只处理明确的 wan101..122 设备，不 flush 整张 main 表。
mw_cleanup_legacy_main_routes() {
	local id=101 iface first_line target
	while [ "$id" -le 122 ]; do
		iface="wan$id"
		while :; do
			first_line=$(ip route show table main dev "$iface" 2>/dev/null | sed -n '1p')
			[ -n "$first_line" ] || break
			target=${first_line%% *}
			if [ "$target" = 'default' ]; then
				ip route del default dev "$iface" table main 2>/dev/null || break
			else
				ip route del "$target" dev "$iface" table main 2>/dev/null || break
			fi
		done
		id=$((id + 1))
	done
}
