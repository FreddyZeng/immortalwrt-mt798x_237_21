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
