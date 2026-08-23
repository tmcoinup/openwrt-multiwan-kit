# 06. 当前设备安装、升级与文件说明

## 安装文件

| 本地路径 | OpenWrt 路径 | 作用 |
|---|---|---|
| `files/etc/config/multiwan-health` | `/etc/config/multiwan-health` | 阈值与范围 |
| `files/etc/init.d/multiwan-health` | `/etc/init.d/multiwan-health` | procd 多实例 |
| `files/etc/hotplug.d/iface/99-multiwan-route` | 同路径 | 补齐离线护栏 |
| `files/etc/nftables.d/90-multiwan.nft` | 同路径 | 两组 mark 映射 |
| `files/usr/libexec/multiwan-health/common.sh` | 同路径 | 配置、状态、日志 |
| `probe.sh` | 同路径 | ubus 快照与绑定探测 |
| `worker.sh` | 同路径 | 单 WAN 状态机 |
| `route-guard.sh` | 同路径 | unreachable 护栏 |
| `main-route.sh` | 同路径 | main 健康出口 |
| `scripts/provision-lib.sh` | 仅配置包内 | 可测试的新机 UCI 生成与信号回滚 |

## 已有设备安装顺序

```sh
cd /root/openwrt-multiwan-kit
sh scripts/backup.sh
sh scripts/install.sh
sleep 30
sh scripts/verify.sh
```

`install.sh` 自己也会备份，额外执行 `backup.sh` 是为了手工留下清晰检查点。

安装器按以下安全顺序运行：

1. 获取全局事务锁，备份 UCI、nft、hotplug、rt_tables 和运行态；完整成功后才写备份标记。
2. 复制新文件并设置权限。
3. 写 UCI `ip4table`、primary lookup rule 和 terminal unreachable rule。
4. 禁用残留 PBR。
5. `ash -n` 检查所有脚本。
6. `fw4 check` 检查完整规则集。
7. 停健康服务并清理临时状态。
8. 删除旧手工运行态 rule，让 netifd 从 UCI 恢复唯一副本。
9. reload network，使重叠 WAN 路由迁移到各自表，并逐项确认 22 组 lookup/terminal 各唯一一条。
10. reload firewall，清理旧 raw 链并启动服务。

独立运行 `install.sh` 时，步骤 1 后会安装 HUP/INT/TERM/EXIT 失败回滚；任一步失败自动恢复该备份。由 `provision-new-device.sh` 调用时则复用最外层的原始备份和回滚事务，不会用第二份中间快照覆盖它。

## 升级

修改本地源码后先运行：

```sh
sh tests/run.sh
```

再复制目录并重新运行 `scripts/install.sh`。安装器是幂等的：命名 UCI rule 会先删除后重建，rt_tables 映射会去重，unreachable route 重复检查后不重复添加。

升级不会用模板覆盖已有 `/etc/config/multiwan-health`：用户调整的 interval、threshold、restart、enabled、main metric 会保留，只补入旧版本缺少的新字段；固定的 101–122 范围和实际 policy LAN/zone 元数据会校正。

`install.sh` 只用于已经完整存在 `wan101–122/lan101–122` 的设备，不创建基础 VLAN/DHCP/firewall zone。fresh 新机必须运行 `provision-new-device.sh`。所有写入口共用 `/var/lock/multiwan-kit.lock`，并发执行会立即拒绝，避免两个安装/回滚互相覆盖。

在非纯净设备运行前，必须先确认 table ID 101–122、RPDB priority 101–122/1101–1122 和 mark 最低 8 位没有被其他业务占用。安装器会接管这些固定资源；当前设备和 stock fresh OpenWrt 已验收，但它不是面向任意既有 PBR/VPN 规则的自动合并器。

## 权限

```text
0600 /etc/config/multiwan-health
0644 /etc/nftables.d/90-multiwan.nft
0755 init、hotplug 和 libexec shell
```

## 服务命令

```sh
/etc/init.d/multiwan-health status
/etc/init.d/multiwan-health restart
/etc/init.d/multiwan-health stop
/etc/init.d/multiwan-health start
/etc/init.d/multiwan-health enable
```

调整阈值后：

```sh
uci set multiwan-health.main.fail_threshold='4'
uci commit multiwan-health
/etc/init.d/multiwan-health restart
```
