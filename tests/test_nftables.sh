#!/bin/sh
# shellcheck shell=dash

set -eu

TEST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
KIT_ROOT=$(CDPATH='' cd -- "$TEST_DIR/.." && pwd)
NFT_FILE="$KIT_ROOT/files/etc/nftables.d/90-multiwan.nft"

grep -q 'priority mangle;' "$NFT_FILE" || {
	echo 'not ok - nftables priority 不是 mangle' >&2
	exit 1
}
if grep -v '^[[:space:]]*#' "$NFT_FILE" | grep -q 'ct mark'; then
	echo 'not ok - nftables 不应保存或恢复 ct mark' >&2
	exit 1
fi

# 内部网段绕过必须位于第一条 mark 之前，避免跨 LAN 流量误走 WAN 默认路由。
internal_line=$(grep -nF 'ip daddr @multiwan_internal_v4 counter return' "$NFT_FILE" | cut -d: -f1)
first_mark_line=$(grep -nF 'iifname "lan101" counter meta mark set' "$NFT_FILE" | cut -d: -f1)
[ -n "$internal_line" ] && [ "$internal_line" -lt "$first_mark_line" ] || {
	echo 'not ok - 内部目的地址没有在 WAN 标记前绕过' >&2
	exit 1
}
[ "$(grep -Eo '192\.168\.(1|10[1-9]|11[0-9]|12[0-2])\.0/24' "$NFT_FILE" | wc -l)" -eq 23 ] || {
	echo 'not ok - 内部网段集合不完整' >&2
	exit 1
}

[ "$(grep -c 'iifname "lan1[0-2][0-9]"' "$NFT_FILE")" -eq 22 ] || {
	echo 'not ok - lan101 到 lan122 映射数量错误' >&2
	exit 1
}
[ "$(grep -c 'iifname "br-lan" ip saddr 192\.168\.1\.' "$NFT_FILE")" -eq 22 ] || {
	echo 'not ok - 192.168.1.11 到 .32 映射数量错误' >&2
	exit 1
}
[ "$(grep -c 'counter meta mark set (meta mark & 0xffffff00)' "$NFT_FILE")" -eq 44 ] || {
	echo 'not ok - 低 8 位 mark 安全写法数量错误' >&2
	exit 1
}

# 不只检查总数，还逐条校验接口/IP、WAN 编号与 mark，避免 22 条规则中出现
# 重复一条、漏掉另一条但总数仍恰好为 22 的假阳性。
id=101
while [ "$id" -le 122 ]; do
	source_octet=$((id - 90))
	mark_hex=$(printf '%08x' "$id")
	lan_pattern="iifname \"lan$id\" counter meta mark set (meta mark & 0xffffff00) | 0x$mark_hex comment \"multiwan: lan$id -> wan$id\""
	source_pattern="iifname \"br-lan\" ip saddr 192.168.1.$source_octet counter meta mark set (meta mark & 0xffffff00) | 0x$mark_hex comment \"multiwan: 192.168.1.$source_octet -> wan$id\""
	[ "$(grep -Fc "$lan_pattern" "$NFT_FILE")" -eq 1 ] || {
		echo "not ok - lan$id 到 wan$id/mark 0x$mark_hex 映射错误" >&2
		exit 1
	}
	[ "$(grep -Fc "$source_pattern" "$NFT_FILE")" -eq 1 ] || {
		echo "not ok - 192.168.1.$source_octet 到 wan$id/mark 0x$mark_hex 映射错误" >&2
		exit 1
	}
	id=$((id + 1))
done

echo 'ok - nftables 两组 22 条映射完整且不使用 ct mark'
