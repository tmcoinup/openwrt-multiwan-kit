# OpenWrt 22 路 VLAN 多 WAN 配置包

本目录保存当前路由器的可迁移实现、事故前后快照、测试、一键配置脚本和详细中文教程。目标拓扑为：交换机 1–22 口分别属于 VLAN 101–122，交换机 23 口以 trunk 连接 OpenWrt 的物理 `wan` 口。

## 已实现功能

- `wan101–wan122`：物理 `wan` 上的 802.1Q DHCP 客户端。
- `lan101–lan122`：`br-lan` 上的 802.1Q 静态网关，地址为 `192.168.ID.1/24`。
- `lan101 → wan101`，一直到 `lan122 → wan122`。
- `192.168.1.11 → wan101`，一直到 `192.168.1.32 → wan122`。
- 每个 WAN 使用独立 `ip4table`，不再把 22 个重叠的 `192.168.30.0/24` 放入 main。
- 每张表的高 metric `unreachable default` 加第二级 terminal RPDB rule，双重阻止离线流量回落 main 串线。
- 内部 `192.168.1.0/24`、`192.168.101.0/24–192.168.122.0/24` 不设置 WAN mark，继续由 main/firewall 处理。
- 22 个 procd worker 异步健康检查；连续三次失败只重启对应接口一次。
- 独立主路由管理器为路由器自身流量选择编号最小的健康 WAN。
- firewall4/nftables 负责入口分类，WAN zone 的 masquerade 负责动态地址 NAT。

## 目录

```text
openwrt-multiwan-kit/
├── README.md
├── docs/                         # 架构、nftables、安装、迁移和排错教程
├── files/                        # 最终安装到 OpenWrt 的文件
├── scripts/
│   ├── provision-new-device.sh  # 新设备一键生成全部接口、设备和转发
│   ├── install.sh               # 已有 wan101–122 的设备升级
│   ├── verify.sh                # 完整运行态验收
│   ├── backup.sh                # 手工备份
│   └── rollback.sh              # 回滚
├── tests/                        # BusyBox ash 状态机、fresh UCI 行为与安全测试
└── snapshots/                    # 当前设备安装前/安装后的精确配置快照
```

## 新设备快速开始

1. 先配置 WAN 交换机：1–22 口 access/PVID 分别为 VLAN 101–122，23 口 tagged/trunk 允许 VLAN 101–122。
2. 把整个目录复制到新 OpenWrt 的 `/root/openwrt-multiwan-kit`。
3. 确认 WAN trunk 父设备仍叫 `wan`、LAN VLAN 父设备仍叫 `br-lan`；若使用 `lan101–122`，还要单独配置 LAN 侧 tagged 物理路径。
4. 执行：

```sh
cd /root/openwrt-multiwan-kit
sh scripts/provision-new-device.sh
sleep 30
sh scripts/verify.sh
```

父设备名不同可在同一条命令中覆盖：

```sh
MW_WAN_PARENT='eth1' MW_LAN_PARENT='br-lan' \
    sh scripts/provision-new-device.sh
```

## 已配置设备升级

```sh
cd /root/openwrt-multiwan-kit
sh scripts/install.sh
sleep 30
sh scripts/verify.sh
```

## 当前设备结果

- 本次最终部署前备份：`/root/multiwan-backups/20260712-124209`；`latest` 指向最近一次完整备份。
- `wan101` 健康时，表 101 同时存在直连、DHCP 默认和不可达护栏。
- `wan103` 离线后旧 IP 已自动清除，表 103 只保留不可达护栏。
- main 表最多只有一个健康 WAN 的直连和默认路由。
- 完整 `verify.sh` 已通过。
- 优化前约 164 fork/s；最终独立采样约 11–28 fork/s，整机 CPU busy 约 1%。

## 单文件 500 行说明

本项目编写的每个脚本和配置模板非注释代码均不超过 500 行。OpenWrt 运行时的 `/etc/config/network` 是 UCI 的集中式系统配置；22 组 WAN 设备、22 组 LAN 设备、44 个接口和 22 条规则会使它超过 500 行，无法按任意文件拆分而仍由 netifd 原生读取。项目通过一键生成脚本拆分维护逻辑，并在 `snapshots` 中保留生成后的完整文件；这是唯一的结构性例外。

## 重要限制

- 当前健康探测使用绑定接口的网关 ICMP，因为目标固件没有 `arping`，且网关已验证会响应 ping。
- 当前方案仅处理 IPv4；IPv6、多 WAN DNS 绑定和硬件 flow offloading 需要单独设计与复测。
- 不要同时启用 PBR/mwan3 和本套 fwmark 方案。当前残留 PBR 配置已设为 disabled。
- 交换机 access 口断线不会改变 trunk 的 carrier，这正是必须做三层健康检查的原因。
- `192.168.1.11–32` 是按源 IP 分类，不是身份认证；可信 LAN 之外必须配合 IP Source Guard、IP/MAC 规则或独立 VLAN。
- 一键脚本把 `lan101–122` 加入指定 LAN zone，会继承该 zone 的 input/forward 安全策略；默认 LAN zone 常允许访问路由器管理服务。

详细说明从 [拓扑与地址规划](docs/00-topology-and-address-plan.md) 开始阅读，nftables 重点见 [firewall4 与 nftables](docs/03-firewall4-and-nftables.md)。
# openwrt-multiwan-kit
