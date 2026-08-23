# 配置快照说明

## 20260712-before-install

这是健康检查和 ip4table 正式安装前，从目标 OpenWrt 原样复制的相关文件。`network` 的 SHA256 为：

```text
6c975fb04e4246ba2396ce70aa68672c0df296ee0f991059d5121a1710342c66
```

旧 hotplug 的 SHA256：

```text
b7a38bdc0fdccdaa6c9d49b4b6dad5fa5f7134dc432b116401dc0dc0bf7672cb
```

## 20260712-after-install

正式安装、运行态验收和旧 raw 链清理后复制。它是更换相同设备时的参考快照；推荐仍使用一键脚本生成，而不是盲目整文件覆盖，因为不同型号的物理设备名和默认 firewall section 可能不同。

最终快照关键 SHA256：

```text
211aac809935f0b9f2d31c2c002a45174e8bc4f1a25c7c045a1ffb91eccef4c2  etc/config/network
20af317f89bc3ff504ccdb3c20392c1e04d228d479bbed5c63557af792ccf25c  etc/config/firewall
ef581666fd916ab0a513636c8295a9e7dc49229959ac1240a4a6ff84099a3087  etc/nftables.d/90-multiwan.nft
```

复制前的最终运行态：`wan101=HEALTHY, 192.168.30.152/24`；`wan102–122=NO_IP`，wan103 无旧地址；表 101 有直连/default/unreachable，表 102–122 仅 unreachable；main 只有 wan101 的 metric 10 路由。扩展 `verify.sh` 全通过。三次 10 秒性能采样平均 19 fork/s、CPU busy 约 0.7%–1.3%。

## network 超过 500 行的例外

OpenWrt netifd 只从集中式 `/etc/config/network` 读取系统网络 UCI。22 组 WAN、22 组 LAN、设备和规则导致该运行态文件超过 500 行；这是目标系统格式约束，不是项目脚本未拆分。可维护的生成逻辑已经拆到 `scripts/provision-new-device.sh`、nft、health worker、route guard 和 main route manager。
