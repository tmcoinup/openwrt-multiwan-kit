# 01. netifd、UCI 与 ip4table

## 为什么不再手工复制 DHCP 路由

旧脚本读取：

```sh
ADDR=$(ip -4 addr show dev "$DEV" | awk '/inet / {print $2}')
```

得到 `192.168.30.152/24` 后直接执行：

```sh
ip route add 192.168.30.152/24 dev wan101 table 101
```

该目标带有主机位，BusyBox `ip` 返回 `RTNETLINK answers: Invalid argument`。脚本忽略错误，所以策略表只有 default。

现在每个 WAN 使用 netifd 原生选项：

```uci
config interface 'wan101'
	option device 'wan101'
	option proto 'dhcp'
	option ip4table 'wan101'
```

`ip4table` 会把该接口的地址前缀、DHCP 默认路由和相关规则放入指定表，并在接口 down 时由 netifd 清理。参考 OpenWrt 官方的 [UCI networking options cheatsheet](https://openwrt.org/docs/guide-user/network/ucicheatsheet)。

## 健康表与离线表

健康的表 101：

```text
default via 192.168.30.1 dev wan101 src 192.168.30.152
unreachable default metric 42760
192.168.30.0/24 dev wan101 scope link
```

两条 default 不冲突：正常 DHCP 路由 metric 更低，优先使用；不可达路由只是护栏。

离线表 103：

```text
unreachable default metric 42760
```

如果表完全为空，RPDB 会继续执行后面的 `lookup main`，导致标记为 wan103 的流量从 wan101 泄漏出去。`unreachable default` 会终止查找并返回不可达，保证严格绑定。

## 持久化规则

安装器为每个表生成 UCI rule：

```uci
config rule 'multiwan_mark_101'
	option mark '0x65/0xff'
	option lookup 'wan101'
	option priority '101'
```

运行时对应：

```text
101: from all fwmark 0x65/0xff lookup wan101
```

安装器还生成第二级 terminal rule：

```uci
config rule 'multiwan_guard_101'
	option mark '0x65/0xff'
	option action 'unreachable'
	option priority '1101'
```

运行时是：

```text
101:  from all fwmark 0x65/0xff lookup wan101
1101: from all fwmark 0x65/0xff unreachable
```

两层失败关闭各自处理不同窗口：表内 `unreachable default metric 42760` 负责 WAN 离线；若 network reload 瞬间让表完全为空，priority 101 会继续向后查，priority 1101 会在进入 main 前终止。安装器在启动服务前逐项确认两条规则都恰好存在一份。

这些规则现在由 netifd 持久化，不再依赖手工命令。OpenWrt 原生 rule 说明见 [Routing rules](https://openwrt.org/docs/guide-user/network/routing/ip_rules)。

## 路由资源所有权

| 资源 | 本套件用途 |
|---|---|
| table ID 101–122 / 名称 wan101–wan122 | 每路 DHCP 路由 |
| RPDB priority 101–122 | fwmark lookup |
| RPDB priority 1101–1122 | terminal unreachable |
| mark mask `0x000000ff` | WAN 编号，最低 8 位独占 |
| main route metric（默认 10） | 健康主路由管理器独占，可在健康配置中调整 |

PBR、mwan3、VPN 或 QoS 不得占用这些 ID/priority，也不得写 mark 最低 8 位。

## main 表所有权

健康管理器只管理以下两条 WAN 相关 main 路由：

```text
192.168.30.0/24 dev <健康WAN> src <接口IP>
default via 192.168.30.1 dev <健康WAN> src <接口IP>
```

它不会 flush main，也不会触碰 `br-lan`、`lan101–122` 的直连路由。多个 WAN 同时健康时，默认选择编号最小者，使结果稳定可预测。

## 配置检查

```sh
uci show network | grep -E 'ip4table|multiwan_(mark|guard)'
ip rule show
ip route show table wan101
ip route show table main
```

期望 main 最多只有一个 `dev wanNNN` 默认路由；每张策略表至少有 `unreachable default`；每个 mark 同时有 priority `ID` lookup 和 `ID+1000` terminal 两条规则。
