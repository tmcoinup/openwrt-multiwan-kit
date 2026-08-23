# 04. 健康检查与防抖状态机

## 为什么必须检查可达性

802.1Q 子接口继承 trunk 父接口 carrier。远端 access 口断开时：

```text
wan@eth0       LOWER_UP
wan101@wan     LOWER_UP
wan103@wan     LOWER_UP
```

netifd 看不到 VLAN 101 独立的 link-down，udhcpc 会把 12 小时租约继续挂在接口上。因此必须主动绑定接口探测网关。

## 并发模型

procd 注册 22 个独立实例：

```text
wan101 worker
wan102 worker
...
wan122 worker
main-route manager
```

每个 worker 的 ping 最长约 2 秒；它们并发运行，不会按 22 个接口串行等待。编号 `% 7` 产生固定错峰，避免同一秒突发。

健康、无 IP 和 main 管理器的稳定轮询间隔均为 10 秒；故障可疑状态仍以 2 秒快速复核。一次 `ubus | jsonfilter` 同时提取 7 个状态字段，稳定状态不反复写文件。现场从优化前约 164 fork/s 降到独立采样的 11–28 fork/s，整机 CPU busy 约 1%。

## 状态

| 状态 | 含义 | 是否重启 |
|---|---|---|
| INIT | worker 刚启动 | 否 |
| UNKNOWN | ubus/JSON 读取异常 | 否，失败关闭 |
| LINK_DOWN | 父链路无 carrier | 否，交给 netifd |
| NO_IP | 无 DHCP 地址或网关 | 否，持续 discover |
| WARMUP | 地址/网关刚变化 | 否，等待 5 秒 |
| HEALTHY | 连续两次成功 | 否，解除旧故障锁 |
| SUSPECT | 探测失败未达阈值 | 否，2 秒后复核 |
| RESTARTING | 连续三次失败且复核失败 | 仅重启当前接口一次 |
| RECOVERING | 已 down/up，等待 DHCP | 否 |
| LOCKED | 本故障周期已经重启过 | 否，防止风暴 |

## 探测命令

固件没有 `arping` 和 `timeout`，使用 BusyBox 自带超时的接口绑定 ping：

```sh
ping -4 -I wan103 -c 1 -W 1 -w 2 -q 192.168.30.1
```

必须指定 `-I wan103`。裸 ping 会在重叠网段中选择 main 路由，无法证明 VLAN 103 是否可达。

## 重启保护

- 连续三次失败才执行动作。
- 达到阈值后再额外复核一次。
- `/var/run/multiwan-health/locks/restart.lock` 保证同一时刻最多重启一个接口。
- down 前先把 `restart_used=1` 原子写入 `/var/run/multiwan-health/wanNNN.state`。
- procd 即使拉起崩溃 worker，也不会在同一故障周期重复重启。
- 无 IP 时永远不重启，udhcpc 自己保持 discover。
- 只有新地址连续两次探测成功，才允许未来新的故障周期再重启一次。
- procd `term_timeout` 为 15 秒，正常 reload 时有足够时间结束 10 秒 sleep，并在 down/up 事务中执行补偿 up。

## 日志

只记录状态变化：

```sh
logread | grep multiwan-health
```

示例：

```text
接口=wan103 状态=WARMUP->SUSPECT 原因=绑定wan103探测网关失败
接口=wan103 状态=SUSPECT->RESTARTING 动作=仅重启wan103
接口=wan103 状态=RESTARTING->RECOVERING 动作=等待DHCP重新获取地址
```

## 状态文件

```sh
cat /var/run/multiwan-health/wan101.state
```

格式：

```text
HEALTHY|wan101,192.168.30.152/24,192.168.30.1|0|2|0|13
```

字段依次为状态、地址指纹、失败次数、成功次数、本周期重启锁、循环次数。成功次数达到恢复阈值后钳制为 2；固定分隔解析，不使用 `eval`。
