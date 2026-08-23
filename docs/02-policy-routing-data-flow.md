# 02. 策略路由数据流

## 正向流量

以 `192.168.1.13 → wan103` 为例：

```text
192.168.1.13 发包
  ↓ 从 br-lan 进入路由器
nft prerouting 设置 meta mark 低 8 位为 0x67
  ↓
RPDB priority 103 命中 fwmark 0x67/0xff
  ↓ lookup table wan103
表中正常路由存在：选择 wan103
  ↓
firewall4 lan→wan forwarding 放行
  ↓
WAN zone masquerade 使用 wan103 当前 DHCP 地址做源 NAT
```

## 回包

```text
回包从 wan103 进入
  ↓
conntrack lookup（priority -200）识别已有连接
  ↓
multiwan mangle（-150）不匹配 WAN 入接口，不恢复 ct mark
  ↓
dstnat（-100）执行反向 SNAT/DNAT
  ↓
main 表命中 192.168.1.0/24 或 192.168.103.0/24
  ↓
firewall established 放行，返回 br-lan 或 lan103
```

这里刻意不保存连接 mark。如果给 WAN 回包恢复 `0x67`，它会再次查表 wan103，而该表主要包含 WAN 默认路由，可能把回包重新送回 WAN。

## 离线流量

如果 `wan103` 离线：

```text
mark 0x67 → priority 103 lookup wan103
  → 表内 unreachable default → 返回不可达
```

如果表在 reload 瞬间完全为空，则继续到 priority 1103 terminal unreachable；它同样不会落入 main，因此 `.13` 不会偷偷改走 wan101。

## 内部目的地址

分类链最前面的 `multiwan_internal_v4` 包含管理 LAN 和 22 个业务 LAN。去往这些网段的包先 `return`，不设置 WAN mark，再由 main 路由和 firewall 决定允许或拒绝。这样 `lan101 → 192.168.102.x` 不会被 wan101 的 default 错送到上游。

`return` 不代表放行，只是结束本套 mark 链；firewall4 的 input/forward 规则仍会继续执行。发往路由器自身地址的包还会由 RPDB priority 0 的 local 表优先接管，因此 DHCP、DNS、LuCI 的本机路由不依赖 WAN 表。

## 路由器自身流量

路由器本机发起的 dnsmasq 上游查询、NTP、apk 等不经过 LAN prerouting 分类。`main-route.sh` 从 HEALTHY worker 中选择一个出口，为 main 表建立单一默认路由。

这也意味着：客户端把路由器当 DNS 时，dnsmasq 的上游查询走当前主健康 WAN，而不是继承客户端的专属 WAN。若业务要求 DNS 也严格一客一线，应让客户端直接使用外部 DNS，或为每组客户端部署独立 DNS 实例。
