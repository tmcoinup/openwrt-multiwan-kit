# 08. 备份与回滚

## 自动备份

每次安装和一键配置都会创建：

```text
/root/multiwan-backups/YYYYMMDD-HHMMSS/
```

包含：

- `/etc/config/network`
- `/etc/config/firewall`
- `/etc/config/dhcp`
- `/etc/config/pbr`
- `/etc/config/multiwan-health`
- `/etc/iproute2/rt_tables`
- nft、hotplug、init 和 libexec
- UCI export
- `ip rule`、全部 route、完整 nft ruleset 运行态快照
- PBR 与 multiwan-health 的 enabled/running 状态
- `.multiwan-backup-v1` 完成标记

只有所有核心文件和运行态采集成功后才写完成标记并更新 `/root/multiwan-backups/latest`。同一秒发生多个备份时会自动追加 `-1`、`-2`，不会覆盖前一份。

## 手工备份

```sh
cd /root/openwrt-multiwan-kit
sh scripts/backup.sh
```

## 回滚最新备份

```sh
sh scripts/rollback.sh
```

## 回滚指定版本

```sh
sh scripts/rollback.sh /root/multiwan-backups/20260712-113600
```

回滚脚本会先备份“回滚前状态”，然后停止健康服务、恢复文件、reload network/firewall。通过 LAN SSH 执行，避免 WAN reload 影响会话。

安全细节：

- 在创建紧急备份前先把 `latest` 解析成稳定绝对路径，避免软链接改指向后“回滚到自己”。
- 只接受 `/root/multiwan-backups` 下带完整核心结构的目录；误传 `/tmp` 或空目录会拒绝。
- 先清除未提交 UCI delta，再恢复文件；旧快照中原本不存在的新文件会被正确删除。
- reload network/firewall 后重启 dnsmasq，使恢复的 DHCP 配置立即生效。
- 新版备份会恢复 PBR/健康服务原先的 enabled/running 状态；旧版无状态记录时不擅自启动。
- 一键 provision 的任一步骤失败或收到 HUP/INT/TERM，会自动调用同一回滚路径恢复配置前快照。

## 当前关键备份

```text
/root/multiwan-backups/20260712-113449  # 首次尝试前，最接近原始状态
/root/multiwan-backups/20260712-113527  # 第二次预检前
/root/multiwan-backups/20260712-113600  # 正式成功安装前
/root/multiwan-backups/20260712-124209  # 本次最终加固版部署前
/root/multiwan-backups/latest          # 当前最近一次完整变更前备份
```

本地还保存：

```text
snapshots/20260712-before-install/
snapshots/20260712-after-install/
```

本地快照便于设备损坏或更换闪存后离线查阅。

## 回滚范围限制

回滚恢复本套件托管的 UCI、nft、hotplug、init、libexec 和记录的服务状态；它不会盲目回放备份里的 `ip rule`/`ip route` 文本，因为运行态应由恢复后的 netifd/hotplug 重建。早期备份也未包含已归档的 `/root/multiwan-route.sh`，需要完全回到事故前手工方案时，应从本地 `snapshots/20260712-before-install/root/` 取回并人工审计，不能在新方案仍运行时直接执行旧脚本。
