# 05. 新设备一键配置教程

## 前置条件

- OpenWrt 使用 firewall4/nftables。
- 物理 WAN trunk 设备默认名为 `wan`。
- LAN trunk 父设备默认名为 `br-lan`。
- 已存在名为 `lan` 和 `wan` 的 firewall zone。
- 已具备 `uci ubus ip nft fw4 jsonfilter flock logger` 和 `/etc/init.d/dnsmasq`。
- `br-lan` 已承载 `192.168.1.0/24`，现有 DHCP 动态池不占用 `.11–.32`。
- 管理地址仍可从 LAN 访问，建议在有线本地操作。

## 交换机先行配置

| 交换机端口 | 模式 | PVID/untagged | 23 口 tagged |
|---:|---|---:|---|
| 1 | access | 101 | VLAN 101 |
| 2 | access | 102 | VLAN 102 |
| ... | access | ... | ... |
| 22 | access | 122 | VLAN 122 |
| 23 | trunk | 按设备要求 | VLAN 101–122 |

不要仅根据端口标签推断 VLAN。可在 OpenWrt 上并发执行绑定探测确认实际映射：

```sh
for id in $(seq 101 122); do
    (ping -I "wan$id" -c 1 -W 1 -w 2 192.168.30.1 >/dev/null 2>&1 \
        && echo "wan$id UP" || echo "wan$id DOWN") &
done
wait
```

这张表只配置 WAN 交换机。若要使用 `lan101–122`，还必须在另一条 LAN 物理路径上把 VLAN 101–122 tagged 送入 `br-lan`。脚本不会猜测或改写不同型号的 DSA bridge VLAN 端口成员；详见 [拓扑说明](00-topology-and-address-plan.md)。

## 上传

从管理电脑复制整个目录；旧版 OpenWrt 的 scp 可能需要 `-O`：

```sh
scp -O -r openwrt-multiwan-kit root@192.168.1.1:/root/
```

## 默认一键执行

```sh
ssh root@192.168.1.1
cd /root/openwrt-multiwan-kit
sh scripts/provision-new-device.sh
```

脚本自动完成：

1. 获取全局事务锁并创建带完成标记的完整变更前备份；备份失败则拒绝改机。
2. 创建 `wan101–122` 的 802.1Q device 和 DHCP interface。
3. 创建 `lan101–122` 的 802.1Q device、静态 interface 和 DHCP server。
4. 把 LAN/WAN 接口加入对应 firewall zone。
5. 强制 WAN zone `masq=1`、`mtu_fix=1`；复用已有 `lan → wan` forwarding，不存在时才创建。
6. 写入 22 个 `ip4table`、22 条 primary fwmark rule 和 22 条 terminal rule。
7. 安装 nftables 两组各 22 条映射及内部目的地址绕过集合。
8. 安装 22 worker 健康检查和 main 路由管理器。
9. 执行 ash 语法、fw4 完整规则检查后才 reload。
10. 重启 dnsmasq 立即加载 22 个 DHCP 地址池并启用开机自启动。
11. 任一步骤失败，或收到 HUP/INT/TERM，自动恢复最初的配置前备份。

脚本固定把原生未标记 `network.wan/wan6` 的 `auto` 设为 0，因为本方案只支持 23 口承载 tagged VLAN 101–122，并要求 main WAN 路由只有健康管理器一个所有者。需要 native WAN 时必须另行设计 metric/路由所有权，不能直接套用本一键脚本。

## 写入前安全预检

脚本会在首次 UCI 写入前拒绝以下情况：

- 范围不是固定的 101–122；
- WAN/LAN 父设备不存在、名称非法或二者相同；
- LAN/WAN firewall zone 不存在或同名；
- LAN bridge 没有 `192.168.1.0/24`；
- 基础 DHCP 动态池覆盖 `.11–.32`；
- 任一目标 interface/device/DHCP section 已存在，或存在同名设备。

最后一项表示这是 fresh 设备入口。部分配置过的设备不会被脚本擅自删除，应先人工审计，完整已有结构则用 `install.sh`。

## 父设备名不同

先执行：

```sh
ip link show
uci show network | grep -E "device|name|ifname"
```

再传入实际名称：

```sh
MW_WAN_PARENT='eth1' \
MW_LAN_PARENT='br-main' \
MW_LAN_ZONE_NAME='lan' \
MW_WAN_ZONE_NAME='wan' \
sh scripts/provision-new-device.sh
```

## 为什么已配置设备不能运行 provision

`provision-new-device.sh` 检测到 `wan101` 已存在会停止，防止匿名 device 与新命名 device 重复。已有 22 路结构的设备应运行：

```sh
sh scripts/install.sh
```

## 配置客户端固定 IP

nft 第二组映射依赖源 IP：

```text
192.168.1.11 → wan101
...
192.168.1.32 → wan122
```

应通过静态地址或 DHCP 静态租约确保这些设备不会换 IP。一键脚本不知道客户端 MAC，因此不会虚构静态租约。

静态租约不是反欺骗：同一 br-lan 内的其他主机仍可手工配置 `.11`。不完全可信的 LAN 应使用交换机 IP Source Guard/DHCP snooping、nft IP+MAC 联合匹配或独立 VLAN。

## firewall zone 提醒

默认 `lan` zone 常为 `input ACCEPT`，所以加入其中的 `lan101–122` 可能访问路由器管理服务。一键脚本只建立出口，不替用户决定业务 VLAN 的安全边界。若改用独立 client zone，必须先创建 zone、允许 DHCP/DNS，并把 `MW_LAN_ZONE_NAME` 指向它。

## 完成后验收

```sh
sleep 30
sh scripts/verify.sh
```

全部显示“通过”后，再逐个移动上游网线测试 stale 地址自动清理。

所有 WAN 都离线也是合法现场：此时每张策略表只有 unreachable，main 不应有 WAN 路由；新版 `verify.sh` 会把这一状态视为通过。至少有一个 WAN 在线时，才会额外看到 metric 10 的 main 默认路由。
