#!/bin/sh
# shellcheck shell=dash

set -eu
. "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/lib.sh"

mw_require_openwrt
mw_begin_transaction
backup_dir=$(mw_create_backup) || mw_die '无法创建完整备份'
mw_info "备份完成: $backup_dir"
