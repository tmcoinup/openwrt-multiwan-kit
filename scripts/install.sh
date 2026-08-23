#!/bin/sh
# shellcheck shell=dash

# 在已经存在 wan101–122/lan101–122 的设备上安装健康检查和策略路由。

set -eu
. "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/lib.sh"
. "$SCRIPT_DIR/provision-lib.sh"

mw_require_openwrt
mw_begin_transaction
stored_policy_iif=$(uci -q get multiwan-health.main.policy_lan_iif 2>/dev/null) || stored_policy_iif=''
stored_lan_zone=$(uci -q get multiwan-health.main.lan_zone_name 2>/dev/null) || stored_lan_zone=''
stored_wan_zone=$(uci -q get multiwan-health.main.wan_zone_name 2>/dev/null) || stored_wan_zone=''
policy_lan_iif="${MW_POLICY_LAN_IIF:-${stored_policy_iif:-br-lan}}"
lan_zone_name="${MW_LAN_ZONE_NAME:-${stored_lan_zone:-lan}}"
wan_zone_name="${MW_WAN_ZONE_NAME:-${stored_wan_zone:-wan}}"
mw_is_valid_ifname "$policy_lan_iif" || mw_die "非法策略 LAN 入接口: $policy_lan_iif"
mw_is_safe_zone_name "$lan_zone_name" || mw_die "非法 LAN zone 名: $lan_zone_name"
mw_is_safe_zone_name "$wan_zone_name" || mw_die "非法 WAN zone 名: $wan_zone_name"
if [ -n "${MW_CHANGE_BACKUP:-}" ]; then
	install_owns_rollback=0
	backup_dir=$(mw_resolve_backup_dir "$MW_CHANGE_BACKUP") || \
		mw_die "无法复用变更前备份: $MW_CHANGE_BACKUP"
	mw_info "复用一键配置开始前的备份: $backup_dir"
else
	install_owns_rollback=1
	mw_info '创建变更前备份'
	backup_dir=$(mw_create_backup) || mw_die '无法创建完整变更前备份，拒绝安装'
	mw_info "备份目录: $backup_dir"
	mw_enable_provision_rollback "$SCRIPT_DIR" "$backup_dir"
fi

mw_info '安装分拆后的健康检查、hotplug 与 nftables 文件'
mw_install_payload
mw_customize_policy_lan_iif "$policy_lan_iif"
mw_ensure_health_defaults
uci set multiwan-health.main.first_id='101'
uci set multiwan-health.main.last_id='122'
uci set "multiwan-health.main.policy_lan_iif=$policy_lan_iif"
uci set "multiwan-health.main.lan_zone_name=$lan_zone_name"
uci set "multiwan-health.main.wan_zone_name=$wan_zone_name"
uci commit multiwan-health
mw_configure_policy_tables
mw_disable_pbr_conflict

# 本方案固定用于只承载 tagged 101..122 的 trunk。禁用未标记 wan/wan6
# DHCP，确保 main 的 WAN 路由只有健康管理器一个所有者。
uci -q get network.wan >/dev/null 2>&1 && uci set network.wan.auto='0'
uci -q get network.wan6 >/dev/null 2>&1 && uci set network.wan6.auto='0'

uci commit network

mw_info '执行 shell 与 firewall4 语法检查'
for script_file in /etc/init.d/multiwan-health /etc/hotplug.d/iface/99-multiwan-route \
	/usr/libexec/multiwan-health/*.sh; do
	/bin/ash -n "$script_file" || mw_die "脚本语法失败: $script_file"
done
fw4 check || mw_die "firewall4 校验失败，请使用 $backup_dir 回滚"

mw_info '重新加载网络，让 ip4table 清理 main 中的重叠 WAN 路由'
/etc/init.d/multiwan-health stop >/dev/null 2>&1 || true
rm -rf /tmp/multiwan-health /var/run/multiwan-health
mw_cleanup_legacy_main_routes

# 当前设备的 22 条规则来自手工运行态、没有持久化来源。先按唯一优先级
# 删除旧副本，再由 netifd 根据刚写入的 UCI 规则恢复，避免产生重复规则。
id="${MW_FIRST_ID:-101}"
while [ "$id" -le "${MW_LAST_ID:-122}" ]; do
	while ip rule show | grep -q "^$id:"; do
		ip rule del priority "$id" 2>/dev/null || break
	done
	id=$((id + 1))
done
ubus call network reload >/dev/null
sleep 3
mw_cleanup_legacy_main_routes

# netifd 应同时恢复 lookup rule 和 terminal unreachable rule。
id="${MW_FIRST_ID:-101}"
while [ "$id" -le "${MW_LAST_ID:-122}" ]; do
	mark_hex=$(printf '%x' "$id")
	primary_count=$(ip rule show | grep -Ec \
		"^$id:.*fwmark 0x$mark_hex/0xff lookup (wan$id|$id)") || primary_count=0
	terminal_count=$(ip rule show | grep -Ec \
		"^$((id + 1000)):.*fwmark 0x$mark_hex/0xff.*unreachable") || terminal_count=0
	[ "$primary_count" -eq 1 ] || \
		mw_die "wan$id primary RPDB rule 缺失或重复: $primary_count"
	[ "$terminal_count" -eq 1 ] || \
		mw_die "wan$id terminal RPDB 护栏缺失或重复: $terminal_count"
	id=$((id + 1))
done

mw_info '重新加载 firewall4 并启动健康检查'
/etc/init.d/firewall reload

# firewall4 reload 会清空但可能保留旧版自定义 base chain。该链已无规则，
# 一次性删除，避免 raw(-300) hook 遗留在运行态。
if nft list chain inet fw4 multiwan_prerouting >/dev/null 2>&1; then
	nft delete chain inet fw4 multiwan_prerouting || \
		mw_die '无法删除旧版空 multiwan_prerouting 链'
fi

# 旧脚本会 flush 新策略表，保留备份后归档为不可执行文件，避免手工误运行。
if [ -f /root/multiwan-route.sh ]; then
	mv -f /root/multiwan-route.sh /root/multiwan-route.sh.disabled-by-multiwan-kit
	chmod 0600 /root/multiwan-route.sh.disabled-by-multiwan-kit
fi
/etc/init.d/multiwan-health enable
/etc/init.d/multiwan-health start

[ "$install_owns_rollback" != '1' ] || mw_finish_provision_transaction
mw_info '安装完成；建议等待 30 秒后运行 scripts/verify.sh'
