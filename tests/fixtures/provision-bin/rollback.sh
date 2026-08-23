#!/bin/sh
# shellcheck shell=dash

# 信号注入测试只记录收到的备份目录，不执行任何系统写操作。
printf '%s\n' "${1:-}" >> "${MW_MOCK_ROLLBACK_LOG:?}"
