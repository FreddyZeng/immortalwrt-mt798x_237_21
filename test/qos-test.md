# QoS Hardening Tests

<!-- FID: F-QOS01 -->

## 1. 编译性测试
<!-- CID: C-FQOS01-01 | commit: pending | 日期: 2026-05-02 -->
- 修复 `IS_IPV4_DSLITE` 的 `else` 无 `if` 的编译错误。
- 保证无语法警告。

## 2. QoS 回归静态测试
<!-- CID: C-FQOS01-02 | BID: B-001 | commit: pending | 日期: 2026-05-02 -->

### 2a. 脚本语法检查

```sh
sh -n package/mtk/applications/luci-app-eqos-mtk/root/usr/sbin/eqos
sh -n package/mtk/applications/luci-app-eqos-mtk/root/etc/init.d/eqos
sh -n package/mtk/applications/luci-app-eqos-mtk/root/lib/functions/eqos-wan.sh
sh -n package/mtk/applications/luci-app-eqos-mtk/root/lib/functions/eqos-dhcp.sh
sh test/qos-regression.sh
```

### 2b. 当前队列布局（DSCP-to-QID 确定性映射）

**上传方向（sch0=SP Q0-Q1，sch2=WRR Q2-Q30，Q31=限速）**

| DSCP | QID | 调度器 | 说明 |
|------|-----|--------|------|
| 0    | Q0  | sch0 SP | VIP 上传（最高优先） |
| 1    | Q1  | sch0 SP | 109 游戏 UDP 上传 |
| 2-30 | Q2-Q30 | sch2 WRR | 普通 per-user 上传 |
| 31   | Q31 | sch2 WRR+限速 | 限速设备上传 |

**下载方向（sch1=SP Q32-Q33，sch3=WRR Q34-Q62，Q63=限速）**

| DSCP | QID | 调度器 | 说明 |
|------|-----|--------|------|
| 32   | Q32 | sch1 SP | VIP 下载（最高优先） |
| 33   | Q33 | sch1 SP | 109 游戏 UDP 下载 |
| 34-62 | Q34-Q62 | sch3 WRR | 普通 per-user 下载 |
| 63   | Q63 | sch3 WRR+限速 | 限速设备下载 |

**IPv4 默认（无 per-device 规则的普通设备）**：DSCP=2（上传 Q2）和 DSCP=34（下载 Q34）

**IPv6 默认（无 MAC 规则的设备）**：ip6tables eqos `--mark 0 → mark=2`（上传），ebtables eqos `--mark 0 → mark=34`（下载）

### 2c. 分类验收

- IPv4 静态和手动 VIP 两方向都进入专属队列。以 DSCP 0 且路由 mark 非零的上传为对照。
- CAKE `diffserv8` 验证 Tin 7 与 Tin 6。109 UDP 用 299、300、301 字节对照，并验证 TCP、默认 Voice、wash、fwmark 和显式 RTT。
- 两台设备配置 10 与 100 Mbit/s。检查 Q31/Q63 各方向共享最大速率，删除最大值设备后重新计算。

## 3. 多 WAN 路由切换与失败

执行 `sh test/test-route-lookup.sh`，验证独立网关、默认设备路由、缩减列表和禁用。目标系统还要验证换网关、移除设备绑定、故障发布回滚，以及已存在 TProxy 标记时保留软件接管。

## 4. DHCP 订阅与更新

从冷启动检查 dnsmasq 使用已预装的 DHCP hook。重复触发租约、回收地址和重分配 MAC，确认只保留当前租约对应的规则。

### 4a. EQoS 故障恢复与 mwan3helper 定向验收

运行 `python3 test/eqos-recovery-regression.py`。宿主夹具覆盖 TC 资源被替换、查询失败、删除失败、DHCP 连续回滚失败后恢复、默认和自定义 UDP 端口、分片和缺失 UDP 头，以及 mwan3helper 在 start 和 reload 时的失败传播。

N60 Pro 固件通过 CI 构建后，在设备上核对以下结果。

- TC 安装成功后，在本地网络测试中分别观察 HTB 的 `e051:`、ingress block `578370` 和 IFB 所有权。删除遇到错误时，检查下一次 DHCP 事件重试后再发布规则。
- 在 109 子网以普通 UDP、默认排除端口、自定义端口与分片对照 CPU 队列和 CAKE tin。
- mwan3helper 已工作时切换到无效网关并 reload，确认返回失败且表 12900 的旧默认路由仍在。恢复配置后核对路由及标记重新可用。与第十个 WAN 的表 290 交换启停顺序，检查另一服务的路由不变。
- 检查下载、上传、双向及有无 MAC 的 TC 批次。旁路 IPv4/IPv6 优先级为 1/2，限速或重定向为 3/4。同链同优先级只能使用一种协议。
- 回滚完成后令 WAN 准备失败，检查下一次 DHCP 恢复。另测显式停止期间清理失败，确认后续 DHCP 只清理，显式重新启用才恢复。
- 分别令四条 MARK 规则下发失败，检查 start 和 reload 的非零退出码与旧链，再核对默认模式的两条规则。重复 reload 后只保留一个跳转，停止时保留其他 mangle 规则。

- A1、A2 模拟停止标记落盘后中断、删除旧请求失败、配置禁用时 TC 清理失败。连续触发两次 DHCP，核对无自动启动且故障解除后完成清理。
- A3、A4、A8 核对首次 cn 填充、MARK 拒绝后旧网关与原有规则、外部改写、两轮回滚失败、删除错误阻断 restart、配置读取失败与明确禁用。持续失败时保留原错误码并记录尚未恢复的状态。

- C1–C3 断言集合首次创建与交换、读入失败、MARK 失败、规则新增后连续查询失败、精确撤销、外部换网关及下一轮恢复。模拟恢复目录预检失败、原网关恢复失败后写回失败、旧集合读取失败、恢复后删除与写回同时失败。另测首次写入失败禁止替换、提交后删除与检查点写回双失败并再次读取规则失败，确保新网关与已发布 MARK 保持一致。故障消失后核对原网关、其他优先级、完整集合及暂存清理。
- C6 在清理与 DHCP 两个入口模拟停止标记短读并报错。故障解除后再次触发 DHCP，确认不启动队列且仍可完成清理。

### 4b. Onliner UCI 运行态回归

将 `ONLINER_TEST_UCI` 指向隔离宿主的 UCI 可执行文件，运行 `python3 -B test/onliner-regression.py`。使用真实 UCI 分别存放持久配置、用户暂存和运行态。确认面板打开时按 2 秒刷新，超时后恢复最新有效配置，用户在打开前和打开期间的暂存内容均保留。A5–A7 检查已有及并发写入的 90s 运行态逐字节保留，服务读取前后变更到 48s 均恢复一致。分别在启用和恢复的屏障处发送 TERM，断言心跳清除。模拟 procd 吞错、旧 PID 延迟切换、短暂和持续失败，检查实际 reload 次数、进程参数和返回码。设备上先查 CI manifest 中的 nlbwmon，再比对实际进程的刷新间隔与用户最新配置。

C4、C5 需要 Lua 和 Python fcntl。检查普通重载后的间隔修复、已停服务不会被退出流程重启、无主心跳重建会话、关闭交接期间最多一个等待者。实际 procd 长时间持锁仍可能延迟交接。

日志入口为 `logread | grep -E 'eqos-init|eqos-tc|mwan3helper|onliner'`。按 `op` 关联同轮操作，重点观察 `tc_install`、`phase=reapply`、`policy_stop`、`phase=mark_publish`、`phase=rollback`、`phase=detach`、`phase=verify`、`phase=restore`、`phase=read_intent`、`phase=cn_publish`、`phase=journal`、`phase=rollback_rule`、`phase=recover`、`phase=heartbeat` 和 `phase=handoff`。宿主测试使用网络和进程替身，真实内核与 procd 行为留给 N60 Pro 验证。

## 5. 宽基线链顺序与遗留脚本回归测试
<!-- CID: C-FQOS01-07 | BID: B-010 | commit: pending | 日期: 2026-05-03 -->
- `init.d/eqos` 不得在 `/usr/sbin/eqos start` 后对 ip6tables eqos 链进行额外 flush（`ip6tables -F eqos` 在 `start_service` 中执行一次，之后 config_foreach 写入 per-device 规则，最后写入 IPv6 fallback）。
- IPv6 per-device MAC MARK 规则（WRR/限速）必须用 `-I eqos 1`（HEAD 插入），IPv6 fallback `--mark 0` 规则必须用 `-A eqos`（TAIL 追加）。这保证 per-device 规则先于 fallback 执行，且 fallback 的 `--mark 0` 条件不覆盖已设置的 wrr_id。
- 不得存在旧 `MARK --set-xmark 0x99/0xFF` 规则（检查历史残留）。
- `root/usr/sbin` 不得安装 `eqos_origin` 旧脚本。

## 6. 构建配置与预安装脚本回归测试
<!-- CID: C-FQOS01-08 | BID: B-011 | commit: pending | 日期: 2026-05-03 -->
- `target/linux/mediatek/mt7986/config-5.4` 与 `n60_pro_config_full_new` 不得出现 `CONFIG_*=y/m` 后跟行内注释的配置行。
- `install_all_files` 必须通过 `sh -n`，必须先检查 `/etc/pre_install` 目录和 `*.ipk` 是否存在，且 `opkg install` 失败时必须返回非零并保留目录。

## 7. 多 WAN 与 SSR 恢复旅程

- 默认 WAN 与已配置 WAN 始终触发相应的重查。核对 `ifup`、路由更新和 `ifdown`。
- 冷启动分别延迟 WAN、时钟和 MosDNS。确认开机诊断采证后复核服务，已恢复的服务继续运行。
- 在 TCP 与 DNS 已工作时切换 SSR UDP。覆盖同主节点、独立节点、未监听、策略路由失败、显式接口缺失和监听进程退出。失败后从客户端核对 TCP 与 DNS。
- 应用前建立普通直连、VIP 和将被代理的连接。切换后分别核对 FOE、QDMA 队列、CAKE tin 和 TProxy 包计数。验证旧 keepalive 遇到复用槽位时保持新条目。
- 将 TurboACC 防火墙提交故障注入一次，再以相同配置重试。校验实际 NAT 规则后才能结束。

## 8. 2026-12-12 区间审计定向回归

从固件工作树执行，仅使用隔离的宿主夹具。真实 UCI 用例需将 `ONLINER_TEST_UCI` 指向与项目版本匹配的宿主 CLI。核对跳过项，避免将缺少 UCI 误报为通过。

- A01、A03、A13 和 B01–B02。`sh test/qos-regression.sh`、`python3 -B test/eqos-recovery-regression.py`、`python3 -B test/wan-bind-rate-regression.py -v`、`python3 -B test/onliner-regression.py -v`。核对第十个 WAN 与 helper 互不影响、连续失败后登记仍在、发布中断可恢复、页面关闭后退避恢复以及两个写入顺序下的最终值。
- A02、A04–A07、A14–A15。`python3 -B test/n60-runtime-regression.py` 和 `python3 -B test/dnsmasq-overlay-regression.py`。核对双实例停止、重放与拒绝回执、DHCP 缓存两值、查询失败和恢复失败、无安装包和清理失败、离线复用、长行上限、发布失败与慢采样。
- A08–A12。`node --test test/airconnect-regression.cjs` 和 `python3 -B test/board-regression.py -v`。核对重挂后旧响应无效、异常 Factory、物理 WAN 队列、WAPP 竞争与启动失败、缓冲区高值保留。
- CI 核对实际拉取的固件和 feed 版本、dnsmasq 新脚本是否装入、地理数据下载缓存及校验、目标内核、world 退出码和 N60 Pro 镜像。实机核对 `logread` 中的 `eqos-init`、`mwan3helper`、`onliner`、`dnsmasq`、`turboacc`、`startwapp`、`mtkhqos_util`、`boot-net-diag`，对照真实路由、DNS 解析、进程、RPS、PPE 与 LuCI 页面。没有实机证据时不核销 C7、C8 和 Q62。
