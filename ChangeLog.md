# ChangeLog

## 2026-12-01 · SSR 启用和 VIP 调度

固件基线 `a0f69bdadd17b0d798717a8c9521528a5060ab3c`。LuCI 修复提交 `4cfebb97ae0b2d4303149cb871e9286ddc6181d6`，基线 `011a41e74b48fbda65a82a6486c521dcd0a405b4`。

- SSR 按 TCP、DNS、UDP 的实际依赖发布规则。UDP 应用失败撤销本插件的接管。热插拔、DNS 辅助进程和 watchdog 在服务锁内检查当前状态。
- EQOS 使用自有链与有效路由代次管理多 WAN。预装 DHCP hook 重建租约分类。Q31/Q63 各方向以配置最大值为共享上限。
- CAKE 通过同一份 IPv4 策略识别静态和手动 VIP。Tin 7 与 Tin 6 的专用分类适用于 diffserv8。HNAT 在绑定时识别 Q0，按变更范围刷新旧条目。
- 开机诊断采证后重新检查 MosDNS 与代理。TurboACC 以实际 NAT 结果确认应用。

规格使用 [QoS Hardening](PRD/qos-hardening.md) 中的 F-QOS01。实现时序见 [QoS 架构](design/qos-architecture.md)，检查点见 [QoS 验收](test/qos-test.md)。

本地构建采用上述 LuCI 提交。独立构建目录的 `feeds.conf` 中可用下列条目指向已检出的本地 feed。

```text
src-link luci /Volumes/E2T/project/luci
```

运行 `sh test/qos-regression.sh`，并以实际选用的 `SSR_FEED` 和 `PACKAGES_FEED` 运行 `sh test/boot-stability-regression.sh`。目标 Linux 为 5.4.255，已回放补丁并编译 CAKE、IPv4 策略和两个 HNAT ARM64 对象。实机验收覆盖冷启动、UDP 接管、客户端 DNS 和真实队列调度。
