# 07. 验收与故障排查

## 一键验收

```sh
cd /root/openwrt-multiwan-kit
sh scripts/verify.sh
```

它检查：

- fw4 完整语法；
- 所有 shell 的 BusyBox ash 语法；
- 22 个 worker、1 个 main 管理器和 10 秒稳定轮询配置；
- nft priority、内部目的绕过、44 条逐项映射、ct mark 和旧 raw 链；
- LAN/WAN zone 的全部成员、masquerade、MTU fix、forwarding 和运行态 NAT；
- 22 个 ip4table；
- 22 条 primary fwmark rule 与 22 条 terminal rule，且没有其他 `/0xff` 所有者；
- 22 张表的 unreachable 护栏；PBR/mwan3 未运行；
- 有 IP 接口的绑定网关探测；
- main 最多一个 WAN 默认出口；
- 最近日志是否有本套件错误。

## 事故切换测试

假设当前上游网线在交换机口 1：

```sh
ping -I wan101 -c 2 192.168.30.1
cat /var/run/multiwan-health/wan101.state
```

把网线移到口 3 后观察：

```sh
watch -n 1 'ifstatus wan101; ifstatus wan103'
logread -f | grep multiwan-health
```

预期：

1. wan103 的 udhcpc 获得地址。
2. wan101 进入 SUSPECT。
3. 三次失败并复核失败后，只重启 wan101 一次。
4. wan101 旧 IP 消失并进入 pending。
5. table 101 只剩 unreachable。
6. table 103 有直连、默认和 unreachable。
7. main 切换到 wan103，且仍只有一组 metric 10 直连/default。

## 确认实际活动 VLAN

```sh
for id in $(seq 101 122); do
    (ping -I "wan$id" -c 1 -W 1 -w 2 192.168.30.1 >/dev/null 2>&1 \
        && echo "wan$id UP" || true) &
done
wait
```

这比 LuCI 是否显示 IP 更可靠。LuCI 的 IP 可能是旧租约。

## 表中只有 default

新方案下健康表应有直连：

```sh
ip route show table wan101
```

若缺少 `192.168.30.0/24`：

```sh
uci get network.wan101.ip4table
ifdown wan101
ifup wan101
logread | grep wan101 | tail -n 50
```

不要再运行旧 `/root/multiwan-route.sh`。

## 有 IP 但不通

```sh
ifstatus wan101
ip neigh show dev wan101
ping -I wan101 -c 2 -W 1 -w 3 192.168.30.1
cat /var/run/multiwan-health/wan101.state
```

`FAILED/INCOMPLETE` 表示该 VLAN 当前没有真实网关，即使接口仍显示 `LOWER_UP`。

## 客户端走错 WAN

```sh
nft list chain inet fw4 multiwan_policy_prerouting
ip rule show
ip route show table wan103
```

确认：

- 对应 nft counter 增长；
- mark 十六进制与表一致；
- 表中有真实 DHCP 默认路由；
- 离线表不是空表；同 mark 还有 ID+1000 的 terminal unreachable；
- 对应 LAN/WAN interface 分别在正确 zone，WAN NAT 与 LAN→WAN forwarding 存在。

若目的地址是其他内部 LAN，规则会先从 `multiwan_internal_v4` 返回 main；此时应检查 main 直连路由和 firewall 的跨 zone 策略，而不是 WAN 表。

## 路由器 DNS 不按客户端出口

这是预期行为：dnsmasq 的上游请求由路由器重新产生，走 main 健康出口。若需要严格 DNS 绑定，让客户端直接查询外部 DNS，或配置独立 dnsmasq 实例。

## 日志命令

```sh
logread | grep -E 'multiwan-health|multiwan-route'
logread | grep -E 'RTNETLINK|nft|fw4|netifd'
```

服务只在状态变化时记录，不应每 10 秒刷一条健康日志。

## 全部 WAN 离线

这是合法且失败关闭的状态：wan101–122 都是 NO_IP、每张表只有 unreachable、main 没有 WAN 直连/default。`verify.sh` 不要求此时凭空存在 metric 10 默认路由。至少一条 WAN HEALTHY 后，main 才应出现唯一的 metric 10 出口。

## 固定源 IP 被冒用

`.11–.32` 只按源地址分类。若计数器异常增长，检查 DHCP lease、交换机 DHCP snooping/IP Source Guard，或抓包核对源 MAC。静态租约本身不能阻止主机手工伪造地址。
