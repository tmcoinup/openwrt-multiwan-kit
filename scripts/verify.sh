#!/bin/sh
# shellcheck shell=dash

# 运行态验收脚本。inactive WAN 没有 IP 属于正常状态，不会被当成失败。

set -u
. "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/lib.sh"

failures=0

check_ok() {
	printf '通过: %s\n' "$1"
}

check_fail() {
	printf '失败: %s\n' "$1" >&2
	failures=$((failures + 1))
}

mw_require_openwrt

if fw4 check >/dev/null 2>&1; then
	check_ok 'firewall4 完整规则集语法'
else
	check_fail 'firewall4 完整规则集语法'
fi

for script_file in /etc/init.d/multiwan-health /etc/hotplug.d/iface/99-multiwan-route \
	/usr/libexec/multiwan-health/*.sh; do
	if /bin/ash -n "$script_file"; then
		check_ok "ash 语法: $script_file"
	else
		check_fail "ash 语法: $script_file"
	fi
done

if /etc/init.d/multiwan-health running; then
	check_ok 'multiwan-health procd 服务正在运行'
else
	check_fail 'multiwan-health procd 服务未运行'
fi

worker_count=$(ps w | awk '$5 == "{worker.sh}" && $NF ~ /^wan(10[1-9]|11[0-9]|12[0-2])$/ { count++ } END { print count+0 }')
# procd reload 时旧进程和新进程可能有极短重叠；两秒后复核再判失败。
if [ "$worker_count" -ne 22 ]; then
	sleep 2
	worker_count=$(ps w | awk '$5 == "{worker.sh}" && $NF ~ /^wan(10[1-9]|11[0-9]|12[0-2])$/ { count++ } END { print count+0 }')
fi
[ "$worker_count" -eq 22 ] \
	&& check_ok '精确运行 22 个健康 worker' \
	|| check_fail "健康 worker 数量异常: $worker_count"

main_count=$(ps w | awk '$5 == "{main-route.sh}" { count++ } END { print count+0 }')
[ "$main_count" -eq 1 ] \
	&& check_ok '精确运行 1 个 main 路由管理器' \
	|| check_fail "main 路由管理器数量异常: $main_count"

healthy_interval=$(uci -q get multiwan-health.main.healthy_interval 2>/dev/null || echo 10)
no_ip_interval=$(uci -q get multiwan-health.main.no_ip_interval 2>/dev/null || echo 10)
main_route_interval=$(uci -q get multiwan-health.main.main_route_interval 2>/dev/null || echo 10)
if mw_is_uint "$healthy_interval" && [ "$healthy_interval" -ge 2 ] && [ "$healthy_interval" -le 3600 ] \
	&& mw_is_uint "$no_ip_interval" && [ "$no_ip_interval" -ge 2 ] && [ "$no_ip_interval" -le 3600 ] \
	&& mw_is_uint "$main_route_interval" && [ "$main_route_interval" -ge 2 ] && [ "$main_route_interval" -le 300 ]; then
	check_ok "轮询间隔有效: healthy=$healthy_interval no_ip=$no_ip_interval main=$main_route_interval 秒"
else
	check_fail '健康、无 IP 或 main 轮询间隔超出运行时安全范围'
fi

runtime_chain=$(nft list chain inet fw4 multiwan_policy_prerouting 2>/dev/null || true)
printf '%s\n' "$runtime_chain" | grep -q 'priority mangle' \
	&& check_ok 'nftables hook priority=mangle' \
	|| check_fail 'nftables hook 不是 mangle'
printf '%s\n' "$runtime_chain" | grep -q 'ct mark' \
	&& check_fail 'nftables 仍包含危险的 ct mark' \
	|| check_ok 'nftables 不保存/恢复 ct mark'
if nft list chain inet fw4 multiwan_prerouting >/dev/null 2>&1; then
	check_fail '旧版 raw multiwan_prerouting 链仍然残留'
else
	check_ok '旧版 raw 链已清理'
fi

policy_lan_iif=$(uci -q get multiwan-health.main.policy_lan_iif 2>/dev/null || echo br-lan)
lan_zone_name=$(uci -q get multiwan-health.main.lan_zone_name 2>/dev/null || echo lan)
wan_zone_name=$(uci -q get multiwan-health.main.wan_zone_name 2>/dev/null || echo wan)
printf '%s\n' "$runtime_chain" | grep -q 'ip daddr @multiwan_internal_v4.*return' \
	&& check_ok '内部目的地址在设置 WAN mark 前返回 main' \
	|| check_fail '缺少内部目的地址绕过规则'

# 逐条验证运行态映射，不让“数量正确但某两条错位”蒙混过关。
mapping_failures=0
id=101
while [ "$id" -le 122 ]; do
	source_octet=$((id - 90))
	mark_hex=$(printf '%x' "$id")
	printf '%s\n' "$runtime_chain" | grep -Eq \
		"iifname \"lan$id\".*mark.*\\| 0x0*$mark_hex.*comment \"multiwan: lan$id -> wan$id\"" \
		|| mapping_failures=$((mapping_failures + 1))
	printf '%s\n' "$runtime_chain" | grep -Eq \
		"iifname \"$policy_lan_iif\".*ip saddr 192\\.168\\.1\\.$source_octet.*mark.*\\| 0x0*$mark_hex.*comment \"multiwan: 192.168.1.$source_octet -> wan$id\"" \
		|| mapping_failures=$((mapping_failures + 1))
	id=$((id + 1))
done
[ "$mapping_failures" -eq 0 ] \
	&& check_ok '运行态 22 条 VLAN 与 22 条固定源 IP 映射逐项正确' \
	|| check_fail "运行态 nft 映射错位或缺失: $mapping_failures 条"

lan_zone=$(mw_find_zone "$lan_zone_name")
wan_zone=$(mw_find_zone "$wan_zone_name")
if [ -n "$lan_zone" ] && [ -n "$wan_zone" ]; then
	check_ok "找到 firewall zones: $lan_zone_name / $wan_zone_name"
else
	check_fail "找不到 firewall zones: $lan_zone_name / $wan_zone_name"
fi
lan_networks=$(uci -q get "$lan_zone.network" 2>/dev/null || true)
wan_networks=$(uci -q get "$wan_zone.network" 2>/dev/null || true)
[ "$(uci -q get "$wan_zone.masq" 2>/dev/null)" = '1' ] \
	&& check_ok 'WAN zone 已启用 masquerade' \
	|| check_fail 'WAN zone 未启用 masquerade'
[ "$(uci -q get "$wan_zone.mtu_fix" 2>/dev/null)" = '1' ] \
	&& check_ok 'WAN zone 已启用 MTU fix' \
	|| check_fail 'WAN zone 未启用 MTU fix'

forwarding_ok=0
for forwarding_section in $(uci show firewall | sed -n 's/^\(firewall\.[^.]*\)=forwarding$/\1/p'); do
	forward_src=$(uci -q get "$forwarding_section.src" 2>/dev/null || true)
	forward_dest=$(uci -q get "$forwarding_section.dest" 2>/dev/null || true)
	[ "$forward_src" = "$lan_zone_name" ] && [ "$forward_dest" = "$wan_zone_name" ] \
		&& forwarding_ok=1
done
[ "$forwarding_ok" = '1' ] \
	&& check_ok 'firewall 存在 LAN 到 WAN forwarding' \
	|| check_fail 'firewall 缺少 LAN 到 WAN forwarding'
nft list chain inet fw4 "srcnat_$wan_zone_name" 2>/dev/null | grep -q 'masquerade' \
	&& check_ok '运行态 WAN masquerade 规则存在' \
	|| check_fail '运行态 WAN masquerade 规则缺失'

marked_rule_count=$(ip rule show | grep -Ec 'fwmark 0x[0-9a-f]+/0xff')
[ "$marked_rule_count" -eq 44 ] \
	&& check_ok 'RPDB 最低 8 位 mark 恰由 44 条本套规则占用' \
	|| check_fail "RPDB /0xff 规则数量异常或存在其他所有者: $marked_rule_count"
if { [ -x /etc/init.d/pbr ] && /etc/init.d/pbr running; } \
	|| { [ -x /etc/init.d/mwan3 ] && /etc/init.d/mwan3 running; }; then
	check_fail 'PBR 或 mwan3 仍在运行，会争用 mark/RPDB'
else
	check_ok 'PBR 与 mwan3 均未运行'
fi

first_id=$(uci -q get multiwan-health.main.first_id 2>/dev/null || echo 101)
last_id=$(uci -q get multiwan-health.main.last_id 2>/dev/null || echo 122)
[ "$first_id" = '101' ] && [ "$last_id" = '122' ] \
	&& check_ok '健康检查范围固定为 wan101..wan122' \
	|| check_fail "健康检查范围非法: $first_id..$last_id"
id="$first_id"
while [ "$id" -le "$last_id" ]; do
	iface="wan$id"
	mark_hex=$(printf '%x' "$id")
	case " $lan_networks " in
		*" lan$id "*) ;;
		*) check_fail "lan$id 未加入 $lan_zone_name zone" ;;
	esac
	case " $wan_networks " in
		*" wan$id "*) ;;
		*) check_fail "wan$id 未加入 $wan_zone_name zone" ;;
	esac

	[ "$(uci -q get "network.$iface.ip4table" 2>/dev/null)" = "$iface" ] \
		&& check_ok "$iface 使用原生 ip4table" \
		|| check_fail "$iface 缺少 ip4table"

	[ "$(ip rule show | grep -Ec "^$id:.*fwmark 0x$mark_hex/0xff lookup ($iface|$id)")" -eq 1 ] \
		&& check_ok "$iface fwmark 规则" \
		|| check_fail "$iface fwmark 规则缺失或重复"
	[ "$(ip rule show | grep -Ec "^$((id + 1000)):.*fwmark 0x$mark_hex/0xff.*unreachable")" -eq 1 ] \
		&& check_ok "$iface terminal RPDB 护栏" \
		|| check_fail "$iface terminal RPDB 护栏缺失或重复"

	ip route show table "$id" | grep -q '^unreachable default' \
		&& check_ok "$iface 空表防串线护栏" \
		|| check_fail "$iface 缺少 unreachable default"

	status_json=$(ubus call "network.interface.$iface" status 2>/dev/null || true)
	ipv4=$(printf '%s' "$status_json" | jsonfilter -e '@["ipv4-address"][0].address' 2>/dev/null) || ipv4=''
	gateway=$(printf '%s' "$status_json" | jsonfilter \
		-e '@.route[@.target="0.0.0.0" && @.mask=0].nexthop' 2>/dev/null) || gateway=''
	if [ -n "$ipv4" ] && [ -n "$gateway" ]; then
		table_routes=$(ip route show table "$id")
		printf '%s\n' "$table_routes" | grep -q '^default via ' \
			&& check_ok "$iface 表包含 DHCP 默认路由" \
			|| check_fail "$iface 表缺少 DHCP 默认路由"
		printf '%s\n' "$table_routes" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+ dev '"$iface" \
			&& check_ok "$iface 表包含规范直连路由" \
			|| check_fail "$iface 表缺少规范直连路由"
		if ping -4 -I "$iface" -c 1 -W 1 -w 2 -q "$gateway" >/dev/null 2>&1; then
			check_ok "$iface 在线 地址=$ipv4 网关=$gateway"
		else
			check_fail "$iface 有地址但网关不可达 地址=$ipv4 网关=$gateway"
		fi
	else
		printf '信息: %s 当前无 DHCP 地址，等待 discover\n' "$iface"
	fi
	id=$((id + 1))
done

configured_main_metric=$(uci -q get multiwan-health.main.main_route_metric 2>/dev/null || echo 10)
main_wan_routes=$(ip route show table main | awk '$1 == "default" && $0 ~ / dev wan1[0-9][0-9]/ { count++ } END { print count+0 }')
[ "$main_wan_routes" -le 1 ] \
	&& check_ok 'main 表最多只有一个健康 WAN 默认出口' \
	|| check_fail 'main 表仍有多个重叠 WAN 默认出口'
main_wan_links=$(ip route show table main | awk '$1 != "default" && $0 ~ / dev wan1[0-9][0-9]/ { count++ } END { print count+0 }')
[ "$main_wan_links" -le 1 ] \
	&& check_ok 'main 表最多只有一个健康 WAN 直连前缀' \
	|| check_fail 'main 表仍有多个重叠 WAN 直连前缀'
if [ "$main_wan_routes" -eq 1 ]; then
	ip route show table main | grep -Eq "^default .* metric ${configured_main_metric}[[:space:]]*$" \
		&& check_ok "main 默认路由使用健康管理器 metric $configured_main_metric" \
		|| check_fail "main 默认路由缺少配置的 metric $configured_main_metric"
else
	[ "$main_wan_links" -eq 0 ] \
		&& check_ok '当前无健康 WAN，main 不保留 WAN 路由' \
		|| check_fail '无健康默认路由时 main 仍残留 WAN 直连前缀'
fi

[ "$(uci -q get network.wan.auto 2>/dev/null || echo 0)" = '0' ] \
	&& check_ok '原生未标记 wan 已禁用自动启动' \
	|| check_fail '原生未标记 wan 仍会争用 main 路由'
[ ! -x /root/multiwan-route.sh ] \
	&& check_ok '危险旧 multiwan-route.sh 已归档禁用' \
	|| check_fail '危险旧 multiwan-route.sh 仍可执行'

if logread | tail -n 500 | grep -Eq 'multiwan-(health|route).*([Ee]rror|失败失败|RTNETLINK)'; then
	check_fail '最近日志中存在 multiwan 错误'
else
	check_ok '最近日志无 multiwan 脚本错误'
fi

printf '\n健康状态摘要:\n'
for state_file in /var/run/multiwan-health/wan*.state; do
	[ -r "$state_file" ] || continue
	printf '%s: %s\n' "$(basename "$state_file" .state)" "$(cut -d'|' -f1-5 "$state_file")"
done

[ "$failures" -eq 0 ] || exit 1
printf '\n全部运行态检查通过。\n'
