#!/bin/sh
# shellcheck shell=dash

set -eu

TEST_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
KIT_ROOT=$(CDPATH='' cd -- "$TEST_DIR/.." && pwd)
COMMON="$KIT_ROOT/files/usr/libexec/multiwan-health/common.sh"
FIXTURE_UCI="$TEST_DIR/fixtures/bin/uci"

# fixture 对 healthy_interval 返回 10；用一个临时 mock 返回非法 0。
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM
printf '%s\n' '#!/bin/sh' 'echo 0' > "$TMP_DIR/uci"
chmod +x "$TMP_DIR/uci"

value=$(MW_UCI_BIN="$TMP_DIR/uci" /bin/sh -c ". '$COMMON'; mw_config_uint_range healthy_interval 10 2 3600")
[ "$value" = '10' ] || {
	echo 'not ok - 0 秒配置没有回落安全默认值' >&2
	exit 1
}

value=$(MW_UCI_BIN="$FIXTURE_UCI" /bin/sh -c ". '$COMMON'; mw_config_uint_range healthy_interval 15 2 3600")
[ "$value" = '10' ] || {
	echo 'not ok - 合法整数配置读取失败' >&2
	exit 1
}

echo 'ok - 数值配置上下界验证有效'
