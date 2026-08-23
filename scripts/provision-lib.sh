#!/bin/sh
# shellcheck shell=dash

# 新设备 UCI 生成逻辑单独拆分，使它可以用“空 UCI + delete 返回失败”的
# fixture 做真实函数测试；入口脚本只负责预检、备份、安装和自动回滚。

# dash/BusyBox ash 在 TERM/HUP 下不保证自动执行 EXIT trap，因此显式把三种
# 中断信号转成退出码，再由仍保留的 EXIT trap 执行同一个回滚函数。
mw_provision_on_exit() {
	local exit_code="$1"
	trap - EXIT HUP INT TERM
	if [ "${MW_PROVISION_SUCCESS:-0}" != '1' ]; then
		mw_info "配置事务未完成，自动回滚到: $MW_PROVISION_BACKUP_DIR"
		/bin/sh "$MW_PROVISION_SCRIPT_DIR/rollback.sh" "$MW_PROVISION_BACKUP_DIR" || \
			mw_info "自动回滚失败，请手工运行: sh scripts/rollback.sh $MW_PROVISION_BACKUP_DIR"
	fi
	exit "$exit_code"
}

mw_provision_on_signal() {
	local exit_code="$1"
	trap - HUP INT TERM
	exit "$exit_code"
}

mw_enable_provision_rollback() {
	MW_PROVISION_SCRIPT_DIR="$1"
	MW_PROVISION_BACKUP_DIR="$2"
	MW_PROVISION_SUCCESS=0
	export MW_PROVISION_SCRIPT_DIR MW_PROVISION_BACKUP_DIR MW_PROVISION_SUCCESS
	trap 'mw_provision_on_exit $?' EXIT
	trap 'mw_provision_on_signal 129' HUP
	trap 'mw_provision_on_signal 130' INT
	trap 'mw_provision_on_signal 143' TERM
}

mw_finish_provision_transaction() {
	MW_PROVISION_SUCCESS=1
	export MW_PROVISION_SUCCESS
	trap - EXIT HUP INT TERM
}

mw_write_base_topology() {
	local lan_zone="$1" wan_zone="$2" first_id="$3" last_id="$4"
	local wan_parent="$5" lan_parent="$6" lan_zone_name="$7"
	local wan_zone_name="$8" disable_native_wan="$9"
	local id wan_iface lan_iface forwarding_section

	# tagged trunk 不应同时运行未标记 WAN DHCP。`get && set` 在 section
	# 不存在时安全跳过，不会因调用者使用 set -e 而终止。
	if [ "$disable_native_wan" = '1' ]; then
		uci -q get network.wan >/dev/null 2>&1 && uci set network.wan.auto='0'
		uci -q get network.wan6 >/dev/null 2>&1 && uci set network.wan6.auto='0'
	fi

	id="$first_id"
	while [ "$id" -le "$last_id" ]; do
		wan_iface="wan$id"
		lan_iface="lan$id"

		# WAN 侧：物理 trunk 上的 802.1Q device 加 DHCP interface。
		# fresh 系统中 delete 必然返回非零，因此所有清理都显式容错。
		uci -q delete "network.${wan_iface}_device" || true
		uci set "network.${wan_iface}_device=device"
		uci set "network.${wan_iface}_device.type=8021q"
		uci set "network.${wan_iface}_device.ifname=$wan_parent"
		uci set "network.${wan_iface}_device.vid=$id"
		uci set "network.${wan_iface}_device.name=$wan_iface"
		uci -q delete "network.$wan_iface" || true
		uci set "network.$wan_iface=interface"
		uci set "network.$wan_iface.device=$wan_iface"
		uci set "network.$wan_iface.proto=dhcp"
		uci set "network.$wan_iface.ip4table=$wan_iface"

		# LAN 侧：同编号 VLAN、192.168.ID.1/24 网关和 DHCPv4 地址池。
		uci -q delete "network.${lan_iface}_device" || true
		uci set "network.${lan_iface}_device=device"
		uci set "network.${lan_iface}_device.type=8021q"
		uci set "network.${lan_iface}_device.ifname=$lan_parent"
		uci set "network.${lan_iface}_device.vid=$id"
		uci set "network.${lan_iface}_device.name=$lan_iface"
		uci -q delete "network.$lan_iface" || true
		uci set "network.$lan_iface=interface"
		uci set "network.$lan_iface.device=$lan_iface"
		uci set "network.$lan_iface.proto=static"
		uci set "network.$lan_iface.ipaddr=192.168.$id.1"
		uci set "network.$lan_iface.netmask=255.255.255.0"

		uci -q delete "dhcp.$lan_iface" || true
		uci set "dhcp.$lan_iface=dhcp"
		uci set "dhcp.$lan_iface.interface=$lan_iface"
		uci set "dhcp.$lan_iface.start=100"
		uci set "dhcp.$lan_iface.limit=150"
		uci set "dhcp.$lan_iface.leasetime=12h"
		uci set "dhcp.$lan_iface.dhcpv4=server"

		mw_add_list_once "$lan_zone.network" "$lan_iface"
		mw_add_list_once "$wan_zone.network" "$wan_iface"
		id=$((id + 1))
	done

	# 所有 LAN/VLAN 可转发到 WAN；动态 DHCP 地址由 masquerade 做 NAT。
	uci set "$wan_zone.masq=1"
	uci set "$wan_zone.mtu_fix=1"
	forwarding_section=$(mw_find_forwarding "$lan_zone_name" "$wan_zone_name") || \
		forwarding_section=''
	if [ -z "$forwarding_section" ]; then
		uci -q delete firewall.multiwan_lan_to_wan || true
		uci set firewall.multiwan_lan_to_wan=forwarding
		uci set "firewall.multiwan_lan_to_wan.src=$lan_zone_name"
		uci set "firewall.multiwan_lan_to_wan.dest=$wan_zone_name"
	fi

	# 三个 package 全部生成后再提交，降低中途留下部分磁盘配置的概率。
	uci commit network
	uci commit dhcp
	uci commit firewall
}
