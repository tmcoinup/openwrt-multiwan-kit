#!/bin/sh
# shellcheck shell=dash

# 回滚只恢复本套件涉及的文件；运行前仍会再做一次当前状态备份。

set -eu
. "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/lib.sh"

mw_require_openwrt
mw_begin_transaction
requested_backup="${1:-$MW_BACKUP_ROOT/latest}"
source_backup=$(mw_resolve_backup_dir "$requested_backup") || \
	mw_die "备份目录不存在或无法解析: $requested_backup"

emergency_backup=$(mw_create_backup) || mw_die '无法创建回滚前紧急备份，拒绝回滚'
mw_info "回滚前状态已备份到: $emergency_backup"
/etc/init.d/multiwan-health stop >/dev/null 2>&1 || true
/etc/init.d/multiwan-health disable >/dev/null 2>&1 || true
rm -rf /var/run/multiwan-health

# 自动回滚可能发生在 UCI 尚未 commit 的中途；先清掉临时 delta，避免随后
# network reload 又把失败事务中的未提交值叠加到已恢复文件上。
for uci_package in network firewall dhcp pbr multiwan-health; do
	uci -q revert "$uci_package" || true
done

for relative in \
	/etc/config/network /etc/config/firewall /etc/config/dhcp /etc/config/pbr \
	/etc/config/multiwan-health /etc/iproute2/rt_tables \
	/etc/nftables.d/90-multiwan.nft /etc/hotplug.d/iface/99-multiwan-route \
	/etc/init.d/multiwan-health /usr/libexec/multiwan-health; do
	# 先删除当前托管文件：若旧快照中原本不存在该文件，这一步就是正确回滚。
	# 旧实现只在备份里存在文件时才覆盖，会把新装的 nft/init 残留在系统中。
	rm -rf "$relative"
	if [ -e "$source_backup$relative" ]; then
		mkdir -p "$(dirname "$relative")"
		cp -a "$source_backup$relative" "$relative"
	fi
done

ubus call network reload >/dev/null
/etc/init.d/firewall reload
[ ! -x /etc/init.d/dnsmasq ] || /etc/init.d/dnsmasq restart
service_restore_failed=0
for service_name in pbr multiwan-health; do
	mw_restore_service_state "$source_backup" "$service_name" || {
		mw_info "警告: 无法恢复 $service_name 的启用/运行状态"
		service_restore_failed=1
	}
done
mw_info "已回滚到: $source_backup"
[ "$service_restore_failed" = '0' ] || mw_die '配置已恢复，但部分服务状态恢复失败'
