#!/bin/sh
# shellcheck shell=dash

set -eu

TEST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
KIT_ROOT=$(CDPATH='' cd -- "$TEST_DIR/.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM
MW_BACKUP_ROOT="$TMP_DIR"
export MW_BACKUP_ROOT

# 只加载纯函数，不调用任何 OpenWrt 写操作。
. "$KIT_ROOT/scripts/lib.sh"

fail() {
	printf 'not ok - %s\n' "$1" >&2
	exit 1
}

make_valid_backup() {
	local directory="$1" required
	mkdir -p "$directory/etc/config" "$directory/runtime"
	for required in network firewall dhcp; do
		printf 'config test\n' > "$directory/etc/config/$required"
		printf "package '$required'\n" > "$directory/runtime/$required.uci"
	done
	printf '0: from all lookup local\n' > "$directory/runtime/ip-rule.txt"
	printf 'local 127.0.0.0/8 dev lo\n' > "$directory/runtime/ip-route-all.txt"
	printf 'table inet fw4 {}\n' > "$directory/runtime/nft-ruleset.txt"
	printf 'multiwan-backup-v1\n' > "$directory/.multiwan-backup-v1"
}

make_valid_backup "$TMP_DIR/original"
make_valid_backup "$TMP_DIR/emergency"
ln -s "$TMP_DIR/original" "$TMP_DIR/latest"

# 必须先解析成稳定路径；之后 latest 即使被紧急备份更新，也不能改变来源。
resolved=$(mw_resolve_backup_dir "$TMP_DIR/latest") || fail 'latest 无法解析'
ln -sfn "$TMP_DIR/emergency" "$TMP_DIR/latest"
[ "$resolved" = "$TMP_DIR/original" ] || fail 'latest 未冻结为原始备份路径'
[ "$(mw_resolve_backup_dir "$TMP_DIR/latest")" = "$TMP_DIR/emergency" ] || \
	fail '更新后的 latest 解析错误'

# 相对软链接也是 BusyBox ln 常见写法，必须正确按链接所在目录解析。
make_valid_backup "$TMP_DIR/relative-target"
ln -sfn relative-target "$TMP_DIR/relative-latest"
[ "$(mw_resolve_backup_dir "$TMP_DIR/relative-latest")" = "$TMP_DIR/relative-target" ] || \
	fail '相对 latest 软链接解析错误'

# 即使任意目录真实存在，也不能被当成恢复源，避免 rollback 把托管文件删空。
mkdir -p "$TMP_DIR/not-a-backup"
if mw_resolve_backup_dir "$TMP_DIR/not-a-backup" >/dev/null 2>&1; then
	fail '缺少完整结构的普通目录被错误接受为备份'
fi

# 备份根目录以外的目录必须拒绝，即使伪造了相同文件结构。
OUTSIDE_DIR=$(mktemp -d)
make_valid_backup "$OUTSIDE_DIR/fake"
if mw_resolve_backup_dir "$OUTSIDE_DIR/fake" >/dev/null 2>&1; then
	rm -rf "$OUTSIDE_DIR"
	fail '备份根目录外的伪造目录被错误接受'
fi
rm -rf "$OUTSIDE_DIR"

# BusyBox ash 的 errexit 不会可靠传播进命令替换；函数自身必须在 mkdir
# 失败时返回非零，入口脚本才能真正做到“无完整备份则拒绝改机”。
if MW_BACKUP_ROOT='/dev/null/multiwan-test' /bin/busybox ash -c \
	". '$KIT_ROOT/scripts/lib.sh'; mw_create_backup" >/dev/null 2>&1; then
	fail '备份目录创建失败却被错误报告为成功'
fi

# 两个写事务不能同时进入；第一个子进程持锁时，第二个必须立即失败。
LOCK_FILE="$TMP_DIR/transaction.lock"
READY_FILE="$TMP_DIR/transaction.ready"
MW_TRANSACTION_LOCK="$LOCK_FILE" /bin/busybox ash -c \
	". '$KIT_ROOT/scripts/lib.sh'; mw_begin_transaction; : > '$READY_FILE'; sleep 2" &
lock_pid=$!
ready_attempt=0
while [ ! -e "$READY_FILE" ] && [ "$ready_attempt" -lt 20 ]; do
	sleep 0.1
	ready_attempt=$((ready_attempt + 1))
done
[ -e "$READY_FILE" ] || fail '第一个事务没有成功持锁'
if MW_TRANSACTION_LOCK="$LOCK_FILE" /bin/busybox ash -c \
	". '$KIT_ROOT/scripts/lib.sh'; mw_begin_transaction" >/dev/null 2>&1; then
	kill "$lock_pid" 2>/dev/null || true
	fail '并发写事务未被全局锁拒绝'
fi
wait "$lock_pid"

printf 'ok - latest 回滚来源在紧急备份前被安全冻结\n'
