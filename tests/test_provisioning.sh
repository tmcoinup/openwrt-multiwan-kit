#!/bin/sh
# shellcheck shell=dash

set -eu

TEST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
KIT_ROOT=$(CDPATH='' cd -- "$TEST_DIR/.." && pwd)
PROVISION="$KIT_ROOT/scripts/provision-new-device.sh"
PROVISION_LIB="$KIT_ROOT/scripts/provision-lib.sh"
HEALTH_CONFIG="$KIT_ROOT/files/etc/config/multiwan-health"
INIT_SCRIPT="$KIT_ROOT/files/etc/init.d/multiwan-health"
MOCK_BIN="$TEST_DIR/fixtures/provision-bin"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

fail() {
	printf 'not ok - %s\n' "$1" >&2
	exit 1
}

require_text() {
	local file="$1" text="$2" message="$3"
	grep -Fq "$text" "$file" || fail "$message"
}

# 新设备脚本必须覆盖所有关键层：设备、接口、DHCP、zone、NAT、转发，
# 并把同一份变更前备份传给安装器，避免二次备份覆盖原始快照。
require_text "$PROVISION_LIB" 'network.${wan_iface}_device.type=8021q' '缺少 WAN 802.1Q device'
require_text "$PROVISION_LIB" 'network.$wan_iface.proto=dhcp' '缺少 WAN DHCP interface'
require_text "$PROVISION_LIB" 'network.${lan_iface}_device.type=8021q' '缺少 LAN 802.1Q device'
require_text "$PROVISION_LIB" 'network.$lan_iface.proto=static' '缺少 LAN 静态 interface'
require_text "$PROVISION_LIB" 'dhcp.$lan_iface.dhcpv4=server' '缺少 LAN DHCP server'
require_text "$PROVISION_LIB" 'mw_add_list_once "$lan_zone.network" "$lan_iface"' 'LAN 未加入 zone'
require_text "$PROVISION_LIB" 'mw_add_list_once "$wan_zone.network" "$wan_iface"' 'WAN 未加入 zone'
require_text "$PROVISION_LIB" 'uci set "$wan_zone.masq=1"' 'WAN zone 未强制 masquerade'
require_text "$PROVISION_LIB" 'firewall.multiwan_lan_to_wan=forwarding' '缺少 LAN 到 WAN 转发'
require_text "$PROVISION" 'MW_CHANGE_BACKUP="$backup_dir"' '安装器未复用原始备份'
require_text "$PROVISION_LIB" '/bin/sh "$MW_PROVISION_SCRIPT_DIR/rollback.sh" "$MW_PROVISION_BACKUP_DIR"' '失败时未自动回滚'
require_text "$PROVISION" '/etc/init.d/dnsmasq restart' '新增 DHCP 配置后未重启 dnsmasq'

# 所有范围/父设备/已有 section 检查都必须出现在首个永久备份和写入之前。
preflight_line=$(grep -nF '本版本固定配置 101..122' "$PROVISION" | head -n 1 | cut -d: -f1)
backup_line=$(grep -nF 'backup_dir=$(mw_create_backup)' "$PROVISION" | head -n 1 | cut -d: -f1)
[ "$preflight_line" -lt "$backup_line" ] || fail '固定范围没有在配置事务前校验'
require_text "$PROVISION" 'ip link show dev "$parent_name"' '没有验证 trunk 父设备存在'
require_text "$PROVISION" '检测到已有配置 $target_section' '没有拒绝部分既有配置'

# 安装器必须创建原生策略表及两级 RPDB，服务停止需有足够优雅退出时间。
require_text "$KIT_ROOT/scripts/lib.sh" 'network.$iface.ip4table=$iface' '安装器缺少 ip4table'
require_text "$KIT_ROOT/scripts/lib.sh" 'network.multiwan_mark_$id=rule' '缺少主 fwmark rule'
require_text "$KIT_ROOT/scripts/lib.sh" 'network.multiwan_guard_$id=rule' '缺少 terminal rule'
require_text "$HEALTH_CONFIG" "option no_ip_interval '10'" 'NO_IP 探测间隔未优化为 10 秒'
[ "$(grep -c 'procd_set_param term_timeout 15' "$INIT_SCRIPT")" -eq 2 ] || \
	fail 'worker/main 未同时获得 15 秒优雅退出时间'

# 行为测试：fixture 模拟 fresh OpenWrt，所有 `uci -q delete/get` 均返回非零。
# 在 set -e 下函数仍须完整生成 22 组，而不是在第一个不存在的 section 退出。
UCI_LOG="$TMP_DIR/uci.log"
RT_TABLES="$TMP_DIR/rt_tables"
printf '255 local\n254 main\n253 default\n' > "$RT_TABLES"
export MW_MOCK_UCI_LOG="$UCI_LOG"
PATH="$MOCK_BIN:$PATH"
export PATH
. "$KIT_ROOT/scripts/lib.sh"
# 路径来自上方已规范化的 KIT_ROOT；ShellCheck 无法静态展开该变量。
# shellcheck disable=SC1090
. "$PROVISION_LIB"
mw_is_uint 100 || fail '整数校验错误拒绝合法 DHCP start'
if mw_is_uint '12x'; then fail '整数校验错误接受非法 DHCP start'; fi

mw_write_base_topology 'firewall.lan_zone' 'firewall.wan_zone' \
	101 122 wan br-lan lan wan 1
[ "$(grep -c 'type=8021q$' "$UCI_LOG")" -eq 44 ] || fail 'fresh 行为测试未生成 44 个 VLAN device'
[ "$(grep -c 'proto=dhcp$' "$UCI_LOG")" -eq 22 ] || fail 'fresh 行为测试未生成 22 个 WAN DHCP interface'
[ "$(grep -c 'proto=static$' "$UCI_LOG")" -eq 22 ] || fail 'fresh 行为测试未生成 22 个 LAN interface'
[ "$(grep -c '^set dhcp\.lan1[0-2][0-9]=dhcp$' "$UCI_LOG")" -eq 22 ] || \
	fail 'fresh 行为测试未生成 22 个 DHCP server'
[ "$(grep -c '^add_list firewall\.lan_zone\.network=lan' "$UCI_LOG")" -eq 22 ] || \
	fail 'fresh 行为测试 LAN zone 成员不完整'
[ "$(grep -c '^add_list firewall\.wan_zone\.network=wan' "$UCI_LOG")" -eq 22 ] || \
	fail 'fresh 行为测试 WAN zone 成员不完整'
grep -q '^set firewall\.wan_zone\.masq=1$' "$UCI_LOG" || fail 'fresh 行为测试未启用 NAT'
grep -q '^set firewall\.multiwan_lan_to_wan=forwarding$' "$UCI_LOG" || \
	fail 'fresh 行为测试未生成转发'

# stock OpenWrt 已有匿名 lan→wan forwarding 时必须复用，不能再建重复条目。
: > "$UCI_LOG"
export MW_MOCK_UCI_EXIST_FORWARD=1
mw_write_base_topology 'firewall.lan_zone' 'firewall.wan_zone' \
	101 122 wan br-lan lan wan 1
if grep -q '^set firewall\.multiwan_lan_to_wan=forwarding$' "$UCI_LOG"; then
	fail '已有匿名 lan→wan forwarding 时仍创建重复条目'
fi
unset MW_MOCK_UCI_EXIST_FORWARD

# 升级补默认值时不得覆盖用户已经调整过的健康参数。
: > "$UCI_LOG"
export MW_MOCK_HEALTH_EXIST=1
mw_ensure_health_defaults
if grep -q '^set multiwan-health\.main\.healthy_interval=' "$UCI_LOG"; then
	fail '升级错误覆盖用户 healthy_interval'
fi
grep -q '^set multiwan-health\.main\.no_ip_interval=10$' "$UCI_LOG" || \
	fail '升级没有补齐缺失的健康配置默认值'
unset MW_MOCK_HEALTH_EXIST

# 再让 mock 报告 wan101..122 已存在，行为执行安装阶段的 ip4table 和两级规则。
: > "$UCI_LOG"
export MW_MOCK_UCI_EXIST_WAN=1
MW_RT_TABLES_FILE="$RT_TABLES"
export MW_RT_TABLES_FILE
MW_FIRST_ID=101 MW_LAST_ID=122 mw_configure_policy_tables
[ "$(grep -c '^set network\.wan1[0-2][0-9]\.ip4table=wan' "$UCI_LOG")" -eq 22 ] || \
	fail '安装行为测试未生成 22 个 ip4table'
[ "$(grep -c '^set network\.multiwan_mark_1[0-2][0-9]=rule$' "$UCI_LOG")" -eq 22 ] || \
	fail '安装行为测试未生成 22 条主 RPDB rule'
[ "$(grep -c '^set network\.multiwan_guard_1[0-2][0-9]=rule$' "$UCI_LOG")" -eq 22 ] || \
	fail '安装行为测试未生成 22 条 terminal rule'
[ "$(grep -Ec '^(10[1-9]|11[0-9]|12[0-2]) wan(10[1-9]|11[0-9]|12[0-2])$' "$RT_TABLES")" -eq 22 ] || \
	fail '安装行为测试未生成 22 个 rt_tables 映射'

# 信号注入：BusyBox ash 子进程持有事务 trap 后收到 TERM，必须调用真实的
# provision-lib 信号路径执行 mock rollback，并以 143 退出。
ROLLBACK_LOG="$TMP_DIR/rollback.log"
READY_FILE="$TMP_DIR/provision.ready"
export MW_MOCK_ROLLBACK_LOG="$ROLLBACK_LOG"
MW_TRANSACTION_HELD=1 /bin/busybox ash -c \
	". '$KIT_ROOT/scripts/lib.sh'; . '$PROVISION_LIB'; mw_enable_provision_rollback '$MOCK_BIN' '$TMP_DIR/backup'; : > '$READY_FILE'; while :; do sleep 1; done" &
signal_pid=$!
ready_attempt=0
while [ ! -e "$READY_FILE" ] && [ "$ready_attempt" -lt 20 ]; do
	sleep 0.1
	ready_attempt=$((ready_attempt + 1))
done
[ -e "$READY_FILE" ] || fail '信号测试事务没有进入等待状态'
kill -TERM "$signal_pid"
signal_status=0
wait "$signal_pid" || signal_status=$?
[ "$signal_status" -eq 143 ] || fail "TERM 后退出码错误: $signal_status"
grep -qx "$TMP_DIR/backup" "$ROLLBACK_LOG" || fail 'TERM 没有触发自动回滚'

printf 'ok - 一键配置覆盖设备、接口、DHCP、NAT、转发、策略表与失败回滚\n'
