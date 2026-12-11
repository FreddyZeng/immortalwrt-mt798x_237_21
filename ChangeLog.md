# ChangeLog

## 2026-12-12 · N60 Pro 区间审计修复（未发布）

- 本次处理 `015af9e3..e4dfdedb` 审计的 A01–A15 和候选 B01–B02。EQoS 确认路由及规则已清理后才注销，mwan3helper 提前记录回滚意图，Onliner 在页面关闭后继续恢复。TurboACC 复核实时 NAT，与 EQoS 共同串行化 HNAT 参数更新。
- dnsmasq 按实例发布重定向清单，定向停止保留其他实例并清除相应 DHCP 探测缓存。SSR 区分查询失败、链缺失与真实探测。预安装只在安装成功后清理。地理数据按版本和哈希进入下载缓存。
- AirConnect 隔离旧回执和轮询。N60 Pro 检查 MAC 并识别 WAN 队列。WAPP 和套接字缓冲区更新各有独立的锁。开机采样使用单调时间，持久日志上限为 48 KiB。
- 恢复时序见 [服务恢复](design/n60-service-recovery.md) 和 [QoS 架构](design/qos-architecture.md)，验证入口见 [回归清单](test/qos-test.md)。本轮无新增产品基线或实现提交，固件构建和设备验收待执行。

## 2026-12-12 · N60 Pro 服务启停与状态回执（未发布）

- 固件以 e4dfdedb2f 为基线。需同时使用 packages f8963e0aad 和 LuCI 58a30e2660 上对应的未提交修复。仅更新固件会缺少 MosDNS 发布端与 mwan3 清理修复。
- MosDNS 使用运行时文件传递端口，dnsmasq 在首个实例生成配置时保留按域名分流，恢复时核对本机解析文件归属。procd 保留 ubus 调用结果供同步重载检查。TurboACC 在视图销毁后停止轮询，拒绝迟到响应，查询失败保留已知状态。
- 配套 packages 修改 mwan3 清理范围、停止联动和失败重试，LuCI 修正 WeChatPush 更新及 mwan3 空接口处理。时序与验证入口见 [服务恢复说明](design/n60-service-recovery.md)。CI 和设备验证待办，当前没有发布或提交。


## 2026-12-12 · N60 Pro 构建与 EQoS 恢复

- TC 通过专用 HTB handle、ingress block 和 IFB alias 核对资源归属。查询或删除失败保留清理状态，DHCP 下次触发时持锁重试回滚，成功后再应用新策略。WAN 准备再次失败时保留重配意图，显式停止和配置禁用先记录停止意图，后续 DHCP 仅重试清理，旧重配请求删除成功后才撤销停止标记。TC 旁路和限速分别为 IPv4、IPv6 分配独立优先级。
- IPv4 Game UDP 在 CPU、CAKE 与防火墙共用 UCI 排除端口。分片不提升优先级，CPU 和 CAKE 同时排除缺少完整 UDP 头的包。
- mwan3helper 改用独立表 12900，避免与第十个 WAN 的表 290 冲突。自有 mangle 链用一次 iptables-restore 发布，MARK 下发失败返回非零。默认路由或策略规则失败时停止本轮并向调用者返回错误。替换前保存默认路由。MARK 或规则失败时核对归属后回滚，最多两轮。停止失败会阻止重启。每次配置操作读一次快照，读取失败保留运行状态。
- `eqos-init` 和 `mwan3helper` 记录操作 PID、处理阶段、结果与错误码。验证入口为 `python3 test/eqos-recovery-regression.py` 和 `sh test/qos-regression.sh`。
- Onliner 只在本次 nlbwmon 启动请求中设置 2 秒刷新，保留用户暂存和共享运行态。恢复阶段保护信号清理，核对最新配置和进程参数，每批最多三轮恢复，失败后退避重试，已停服务保持停止。回归入口为 `test/onliner-regression.py`。
- C1–C6 对应 `design/qos-architecture.md` 与 `test/qos-test.md` 第 4a、4b 节。mwan3helper 完整填充 cn 后再切换，精确撤销本次规则并在下轮发布前处理未完成的回滚。Onliner 将心跳、退出和接管串行化，活跃期间核对刷新间隔。EQoS 停止标记读取失败时保留原状态，禁止 DHCP 自动重启。
- 依据提交区间 `c4834ecd..e4dfdedb` 与本轮审计中的编译日志和回归证据。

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
