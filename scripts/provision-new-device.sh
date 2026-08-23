#!/bin/sh
# shellcheck shell=dash

# 新设备一键配置入口。它生成 22 组 WAN/LAN VLAN、DHCP、firewall 成员，
# 再调用 install.sh 安装 nftables、策略表和健康检查。

set -eu
. "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/lib.sh"
. "$SCRIPT_DIR/provision-lib.sh"

MW_FIRST_ID="${MW_FIRST_ID:-101}"
MW_LAST_ID="${MW_LAST_ID:-122}"
MW_WAN_PARENT="${MW_WAN_PARENT:-wan}"
MW_LAN_PARENT="${MW_LAN_PARENT:-br-lan}"
MW_LAN_ZONE_NAME="${MW_LAN_ZONE_NAME:-lan}"
MW_WAN_ZONE_NAME="${MW_WAN_ZONE_NAME:-wan}"
MW_DISABLE_NATIVE_WAN=1

mw_require_openwrt
mw_begin_transaction

# nft 文件和健康管理器是为 101..122 固定生成的。必须在任何 UCI 写入前
# 拒绝错误范围，避免先生成半套接口、再由 install.sh 报错。
[ "$MW_FIRST_ID" = '101' ] && [ "$MW_LAST_ID" = '122' ] || \
	mw_die "本版本固定配置 101..122，收到范围 $MW_FIRST_ID..$MW_LAST_ID"
# 父设备必须已经存在且 WAN/LAN 不能是同一对象。
for parent_name in "$MW_WAN_PARENT" "$MW_LAN_PARENT"; do
	mw_is_valid_ifname "$parent_name" || \
		mw_die "非法或过长的父设备名: $parent_name"
	ip link show dev "$parent_name" >/dev/null 2>&1 || \
		mw_die "父设备不存在: $parent_name"
done
[ "$MW_WAN_PARENT" != "$MW_LAN_PARENT" ] || \
	mw_die 'WAN 与 LAN trunk 父设备不能相同'
# 固定源 IP 策略明确绑定 192.168.1.11..32，因此 LAN bridge 必须已经承载
# 192.168.1.0/24；这也证明当前 SSH 管理路径与脚本假设一致。
ip -4 addr show dev "$MW_LAN_PARENT" | \
	grep -Eq 'inet 192\.168\.1\.[0-9]+/24([[:space:]]|$)' || \
	mw_die "$MW_LAN_PARENT 未承载 192.168.1.0/24，不能应用固定源 IP 映射"
mw_is_safe_zone_name "$MW_LAN_ZONE_NAME" || \
	mw_die "非法 LAN zone 名: $MW_LAN_ZONE_NAME"
mw_is_safe_zone_name "$MW_WAN_ZONE_NAME" || \
	mw_die "非法 WAN zone 名: $MW_WAN_ZONE_NAME"
[ "$MW_LAN_ZONE_NAME" != "$MW_WAN_ZONE_NAME" ] || \
	mw_die 'LAN 与 WAN firewall zone 不能同名'
[ -x /etc/init.d/dnsmasq ] || mw_die '缺少 /etc/init.d/dnsmasq，无法提供 LAN DHCP'

# 找到使用同一 LAN bridge 的现有 DHCP 池，确保动态范围不会占用 .11..32。
# 不存在 DHCP server 时允许继续，因为用户可能全部使用静态地址。
for dhcp_section in $(uci show dhcp | sed -n 's/^\(dhcp\.[^.]*\)=dhcp$/\1/p'); do
	base_interface=$(uci -q get "$dhcp_section.interface" 2>/dev/null) || base_interface=''
	[ -n "$base_interface" ] || continue
	base_device=$(uci -q get "network.$base_interface.device" 2>/dev/null) || base_device=''
	[ -n "$base_device" ] || \
		base_device=$(uci -q get "network.$base_interface.ifname" 2>/dev/null) || base_device=''
	[ "$base_device" = "$MW_LAN_PARENT" ] || continue
	pool_start=$(uci -q get "$dhcp_section.start" 2>/dev/null) || pool_start=100
	pool_limit=$(uci -q get "$dhcp_section.limit" 2>/dev/null) || pool_limit=150
	mw_is_uint "$pool_start" && mw_is_uint "$pool_limit" \
		&& [ "$pool_start" -ge 1 ] && [ "$pool_start" -le 254 ] \
		&& [ "$pool_limit" -ge 1 ] && [ "$pool_limit" -le 254 ] || \
		mw_die "无法解析 $dhcp_section 的 DHCP 地址池"
	pool_end=$((pool_start + pool_limit - 1))
	[ "$pool_end" -le 254 ] || mw_die "$dhcp_section 的 DHCP 地址池超过 /24 范围"
	if [ "$pool_start" -le 32 ] && [ "$pool_end" -ge 11 ]; then
		mw_die "$dhcp_section 动态池 $pool_start..$pool_end 与固定地址 11..32 重叠"
	fi
done

# 这是“新设备”入口：只要目标范围有任意残留 section 或同名 device，
# 就失败关闭，避免删除用户已有的部分配置。已有结构请使用 install.sh。
id="$MW_FIRST_ID"
while [ "$id" -le "$MW_LAST_ID" ]; do
	for target_section in \
		"network.wan$id" "network.wan${id}_device" \
		"network.lan$id" "network.lan${id}_device" "dhcp.lan$id"; do
		if uci -q get "$target_section" >/dev/null 2>&1; then
			mw_die "检测到已有配置 $target_section；请改用 scripts/install.sh"
		fi
	done
	if uci show network | grep -Fq ".name='wan$id'" \
		|| uci show network | grep -Fq ".name='lan$id'"; then
		mw_die "检测到 wan$id/lan$id 同名 device；拒绝重复创建"
	fi
	id=$((id + 1))
done

lan_zone=$(mw_find_zone "$MW_LAN_ZONE_NAME")
wan_zone=$(mw_find_zone "$MW_WAN_ZONE_NAME")
[ -n "$lan_zone" ] || mw_die "找不到 firewall zone: $MW_LAN_ZONE_NAME"
[ -n "$wan_zone" ] || mw_die "找不到 firewall zone: $MW_WAN_ZONE_NAME"

backup_dir=$(mw_create_backup) || mw_die '无法创建完整变更前备份，拒绝一键配置'
mw_info "新设备配置前备份: $backup_dir"
mw_enable_provision_rollback "$SCRIPT_DIR" "$backup_dir"

mw_write_base_topology "$lan_zone" "$wan_zone" \
	"$MW_FIRST_ID" "$MW_LAST_ID" "$MW_WAN_PARENT" "$MW_LAN_PARENT" \
	"$MW_LAN_ZONE_NAME" "$MW_WAN_ZONE_NAME" "$MW_DISABLE_NATIVE_WAN"

mw_info '基础 VLAN、接口、DHCP 和 firewall 配置已生成，继续安装策略路由组件'
MW_FIRST_ID="$MW_FIRST_ID" MW_LAST_ID="$MW_LAST_ID" \
	MW_POLICY_LAN_IIF="$MW_LAN_PARENT" \
	MW_LAN_ZONE_NAME="$MW_LAN_ZONE_NAME" MW_WAN_ZONE_NAME="$MW_WAN_ZONE_NAME" \
	MW_CHANGE_BACKUP="$backup_dir" sh "$SCRIPT_DIR/install.sh"

# network reload 会建立新接口，但 dnsmasq 仍需显式重启才能立即读取新增的
# 22 个 DHCP section；失败同样触发上面的自动回滚。
/etc/init.d/dnsmasq restart
mw_finish_provision_transaction
mw_info '一键配置全部完成；建议等待 30 秒后运行 scripts/verify.sh'
