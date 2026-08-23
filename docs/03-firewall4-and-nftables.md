# 03. firewall4 与 nftables 详解

这是迁移时最需要仔细核对的部分。

## 文件如何加载

OpenWrt 22.03 以后默认使用 firewall4，它生成 `table inet fw4`。fw4 会自动在这个 table 内包含：

```text
/etc/nftables.d/*.nft
```

因此 `90-multiwan.nft` 只是“表内片段”，文件中不能再次写 `table inet fw4 { ... }`。完整校验必须使用：

```sh
fw4 check
```

不能单独运行 `nft -c -f /etc/nftables.d/90-multiwan.nft`，因为片段脱离外层 table 后语法上下文不完整。参考 OpenWrt 官方 [Firewall configuration](https://openwrt.org/docs/guide-user/firewall/firewall_configuration)。

## hook 与 priority

旧配置写成：

```nft
priority mangle -150;
```

`mangle` 本身就是 `-150`，再减 150 后实际得到 `-300`，运行时显示 `priority raw`。正确写法是：

```nft
type filter hook prerouting priority mangle; policy accept;
```

当前运行时必须看到：

```sh
nft list chain inet fw4 multiwan_policy_prerouting
# type filter hook prerouting priority mangle; policy accept;
```

常用 hook 优先级：

```text
raw       -300
conntrack -200
mangle    -150
dstnat    -100
filter       0
srcnat     100
```

## 为什么只使用 meta mark

规则示例：

```nft
meta nfproto ipv4 iifname "lan103" counter \
    meta mark set (meta mark & 0xffffff00) | 0x00000067
```

- `meta mark` 是当前数据包的 32 位 skb mark。
- RPDB 只匹配 `/0xff`，即最低 8 位。
- `meta mark & 0xffffff00` 保留 QoS/VPN 等可能使用的高 24 位。
- `| 0x67` 写入十进制 103。
- `counter` 便于确认规则是否命中。

nft 运行时可能把表达式等价优化显示为：

```text
meta mark & 0xffffff67 | 0x00000067
```

这是常量折叠：被 OR 强制为 1 的位是否先保留不影响结果，语义仍然是“保留高位并把低字节设为 0x67”。

本方案不使用：

```nft
ct mark != 0 meta mark set ct mark
ct state new ct mark set meta mark
```

因为回包恢复 WAN mark 后可能再次被送入 WAN 策略表，破坏回程路由。

## 内部目的地址先绕过

在 44 条分类规则之前定义内部集合并返回：

```nft
set multiwan_internal_v4 {
    type ipv4_addr
    flags interval
    elements = { 192.168.1.0/24, 192.168.101.0/24, ..., 192.168.122.0/24 }
}

ip daddr @multiwan_internal_v4 counter return
```

这避免跨 LAN 包被策略表的 WAN default 送往上游。`return` 只退出本 base chain，不绕过 firewall4 后续过滤；跨 VLAN 互访最终是否允许仍由 zone/forwarding 决定。

## 两组分类规则

第一组根据 VLAN L3 入接口：

```text
lan101 → mark 0x65 → table wan101
...
lan122 → mark 0x7a → table wan122
```

第二组只在 `br-lan` 上根据源 IP：

```text
192.168.1.11 → mark 0x65 → table wan101
...
192.168.1.32 → mark 0x7a → table wan122
```

其他 `192.168.1.x` 地址不匹配这些规则，走 main 的当前健康 WAN。

## mark 与路由资源归属

| 资源 | 范围/值 | 所有者 |
|---|---|---|
| skb mark 最低 8 位 | mask `0x000000ff` | multiwan 独占 |
| table ID | 101–122 | wan101–wan122 |
| RPDB primary priority | 101–122 | lookup 对应表 |
| RPDB terminal priority | 1101–1122 | reload 空表时 unreachable |
| main route metric | 默认 10，可配置 | main-route.sh |

高 24 位会被保留，但其他软件不得写最低 8 位。PBR/mwan3 必须停止；VPN/QoS 若也使用 mark，应显式避开 `0xff`。

## firewall zone 与 NAT

WAN zone 包含 `wan101–wan122`，并配置：

```uci
option masq '1'
option mtu_fix '1'
```

策略路由先决定出口，postrouting 阶段再根据实际 `oifname` 执行 masquerade。DHCP 地址改变时无需更新固定 SNAT 地址。

查看 NAT：

```sh
nft list chain inet fw4 srcnat
nft list chain inet fw4 srcnat_wan
```

## zone 安全边界

一键脚本默认把 `lan101–122` 加入现有 `lan` zone。它会继承该 zone 的 input/forward 策略；常见默认配置是 `input ACCEPT`，这意味着业务 VLAN 可以尝试访问 LuCI、SSH、DNS 等路由器服务。此方案的 WAN 绑定不等于 VLAN 安全隔离。

需要隔离时，应预先创建独立 client zone（通常 input/forward REJECT、output ACCEPT），再显式允许 DHCP UDP 67 和所需 DNS TCP/UDP 53，并建立 client→wan forwarding。不要只改为 REJECT 而忘记 DHCP/DNS。是否允许业务 VLAN 互访也应写成明确 firewall 规则。

## 固定源 IP 不是身份认证

`.11–.32` 规则只看 `ip saddr`。静态租约能保证地址稳定，却不能阻止同一二层网络中的主机手工伪造 `.11` 来获得 wan101。管理 LAN 必须被视为可信网络，或者配合以下至少一种措施：

- 交换机 DHCP snooping 与 IP Source Guard；
- nft 同时匹配经过确认的源 MAC；
- 每个客户端使用独立 VLAN；
- 在接入口执行其他 IP/MAC 绑定和反欺骗。

## 调试计数器

```sh
nft list chain inet fw4 multiwan_policy_prerouting
```

当 `192.168.1.13` 访问外网时，对应 `.13 → wan103` 的 packets/bytes 应增长。如果为 0：

1. 确认客户端源地址确实是 `.13`。
2. 确认三层入接口是 `br-lan`。
3. 确认客户端流量经过路由器而非同网段二层直通。

计数增长只能证明规则被命中；它还可能包含访问路由器本机的包，不能单独证明 WAN 网关和互联网可达。应同时运行绑定接口 ping 或实际外网请求。

## 修改规则的安全流程

```sh
cp -a /etc/nftables.d/90-multiwan.nft /root/90-multiwan.nft.bak
vi /etc/nftables.d/90-multiwan.nft
fw4 check
/etc/init.d/firewall reload
nft list chain inet fw4 multiwan_policy_prerouting
```

若只改变同名 base chain 的 hook/priority，`fw4 check` 可能因运行中同名链声明不同而拒绝。迁移版使用独立链名 `multiwan_policy_prerouting`，避免从旧 raw 链切换时发生该冲突。

## 不要混用 PBR

PBR/mwan3 也会写 mark、RPDB 和 nftables。只能选择一套策略所有者。当前 `/etc/config/pbr` 只是残留，安装器将 `enabled` 设为 0。

## IPv6 与 flow offloading

规则明确限制 `meta nfproto ipv4`。IPv6 目前不做 22 路策略，不能假设会自动跟随 IPv4。当前 flow offloading 未启用；以后启用软件或硬件 offload 必须重新验证首包分类、回包和接口切换。
