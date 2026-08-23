#!/bin/sh
# shellcheck shell=dash

set -eu

TEST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
KIT_ROOT=$(CDPATH='' cd -- "$TEST_DIR/.." && pwd)

echo '开始运行 OpenWrt 多 WAN 配置包测试'

# 所有脚本同时通过目标 BusyBox ash 和本机 dash 语法检查。
find "$KIT_ROOT" -type f \( -name '*.sh' -o -path '*/etc/init.d/multiwan-health' \
	-o -path '*/etc/hotplug.d/iface/99-multiwan-route' \) -print | while IFS= read -r script_file; do
	/bin/dash -n "$script_file"
	/bin/busybox ash -n "$script_file"
done
echo 'ok - dash 与 BusyBox ash 语法检查'

# ShellCheck 以 warning 为失败阈值，确保交付脚本运行无警告。
find "$KIT_ROOT" -type f \( -name '*.sh' -o -path '*/etc/init.d/multiwan-health' \
	-o -path '*/etc/hotplug.d/iface/99-multiwan-route' \) -print0 \
	| xargs -0 shellcheck -S warning
echo 'ok - ShellCheck 零 warning'

# 非注释代码超过 500 行直接失败；大型 UCI network 由一键脚本生成并在文档说明例外。
find "$KIT_ROOT" -type f | while IFS= read -r source_file; do
	case "$source_file" in
		*/snapshots/*/etc/config/network)
			# 目标系统的集中式 UCI 快照属于 README 已说明的结构性例外。
			continue
			;;
	esac
	code_lines=$(awk '!/^[[:space:]]*(#|$)/ { count++ } END { print count+0 }' "$source_file")
	[ "$code_lines" -le 500 ] || {
		echo "not ok - 单文件非注释代码超过 500 行: $source_file ($code_lines)" >&2
		exit 1
	}
done
echo 'ok - 单文件非注释代码均不超过 500 行'

"$TEST_DIR/test_nftables.sh"
"$TEST_DIR/test_route_guard.sh"
"$TEST_DIR/test_worker.sh"
"$TEST_DIR/test_main_route.sh"
"$TEST_DIR/test_config_validation.sh"
"$TEST_DIR/test_backup_safety.sh"
"$TEST_DIR/test_provisioning.sh"
