# 09. 更换新设备检查清单

## 硬件与基础系统

- [ ] 新设备已刷入支持 DSA、firewall4、nftables、procd 的 OpenWrt。
- [ ] LAN 管理地址已设置，SSH 可用。
- [ ] 确认物理 WAN 设备名。
- [ ] 确认 LAN trunk 父设备名。
- [ ] `br-lan` 实际承载 `192.168.1.0/24`，DHCP 动态池不覆盖 `.11–.32`。
- [ ] 确认已有 LAN/WAN firewall zone 名不同；记录其 input/forward 策略。
- [ ] `uci ubus ip nft fw4 jsonfilter flock logger` 与 dnsmasq 均可用。
- [ ] 系统时间正确。

## 交换机

- [ ] 端口 1–22 的 PVID 分别为 101–122。
- [ ] 端口 1–22 对应 VLAN 为 untagged/access。
- [ ] 端口 23 允许 VLAN 101–122 tagged。
- [ ] 不需要的 native VLAN 已禁用或明确记录。
- [ ] 保存交换机配置并导出备份。
- [ ] 若使用 `lan101–122`，另行确认 LAN 侧 DSA/交换机 tagged 101–122 物理路径；不要把 WAN 23 口拓扑误当作 LAN trunk。

## OpenWrt 一键配置

- [ ] 上传完整 `openwrt-multiwan-kit`。
- [ ] 检查 `provision-new-device.sh` 默认父设备。
- [ ] 执行一键脚本。
- [ ] 等待至少 30 秒。
- [ ] 执行 `verify.sh`，全部通过。
- [ ] 保存脚本输出的原始变更前备份路径；确认 `.multiwan-backup-v1` 存在。

## 客户端

- [ ] 为需要固定出口的设备配置 `.11–.32` 静态 IP 或 DHCP 静态租约。
- [ ] 用 DHCP snooping/IP Source Guard、IP+MAC 或独立 VLAN 处理源 IP 伪造风险。
- [ ] 默认网关和 DNS 指向 `192.168.1.1`，或按 DNS 严格绑定需求调整。
- [ ] 逐个验证 `.11 → wan101` 到 `.32 → wan122`。

## 故障切换

- [ ] 从交换机口 1 移到口 3，旧 IP 在阈值后自动消失。
- [ ] 新 WAN DHCP 地址进入正确 ip4table。
- [ ] 旧表只剩 unreachable，不会回落 main。
- [ ] 对应 ID+1000 terminal RPDB rule 仍在，reload 空表窗口也不会回落 main。
- [ ] main 自动选择一个健康出口。
- [ ] 同一故障周期没有重复 down/up。

## 安全与扩展

- [ ] PBR/mwan3 保持禁用。
- [ ] 明确业务 VLAN 是否允许访问 LuCI/SSH/跨 VLAN；需要隔离时拆分 firewall zone，并显式允许 DHCP/DNS。
- [ ] 确认其他软件不占用 mark 最低 8 位、table 101–122、priority 101–122/1101–1122 或 metric 10。
- [ ] IPv6 若启用，单独设计并验证 `ip6table` 和 nft IPv6 分类。
- [ ] 开启 flow offloading 前重新完成全套测试。
- [ ] 保存 `/root/multiwan-backups` 到另一台机器。
