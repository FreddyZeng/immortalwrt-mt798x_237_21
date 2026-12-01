# QoS Hardening PRD

<!-- FID: F-QOS01 -->

## 1. 核心需求
<!-- CID: C-FQOS01-01 | commit: pending | 日期: 2026-05-02 -->
重构 MT798x HNAT 硬件流控的数据路径，实现精准的物理端口分流、消除内网子网猜测、修复编译语法错误，并保证关闭 QoS 后的安全降级。

## 2. 确定性 DSCP QoS 架构需求
<!-- CID: C-FQOS01-10 | BID: B-013 | commit: pending | 日期: 2026-05-06 -->

> **核心原则**：QoS 标记通过 iptables FORWARD 链 `DSCP --set-dscp` 完成，HNAT 绑定时读取 IPv4 DSCP 和有效 VIP 身份。合法的 DSCP 0 对应 Q0。QoS 分类独立于多 WAN 的连接标记。

### 2a. 队列布局（DSCP-to-QID 确定性映射）

| DSCP | QID | 调度器 | 优先级 | 说明 |
|------|-----|--------|--------|------|
| 0    | Q0  | sch0 SP | 最高 | VIP 设备上传 |
| 1    | Q1  | sch0 SP | 次高 | 109 游戏 UDP≤300B 上传 |
| 2-30 | Q2-Q30 | sch2 WRR | 普通 | per-user 上传（确定性哈希槽） |
| 31   | Q31 | sch2 WRR BE | 最低 | 限速设备上传 |
| 32   | Q32 | sch1 SP | 最高 | VIP 设备下载 |
| 33   | Q33 | sch1 SP | 次高 | 109 游戏 UDP≤300B 下载 |
| 34-62| Q34-Q62 | sch3 WRR | 普通 | per-user 下载（确定性哈希槽） |
| 63   | Q63 | sch3 WRR BE | 最低 | 限速设备下载 |

### 2b. IPv4 FORWARD 分类顺序

FORWARD 跳转到 EQOS 专属链。链内依次应用默认队列、普通设备、DHCP、109 小 UDP、静态 VIP、显式 VIP 或限速。显式配置同 IP 时最后一行决定分类。同一设备同时设为 VIP 并填写限速时沿用 VIP 分支。

### 2c. IPv6 QoS 路径

- iptables FORWARD: `DSCP --set-dscp 0`（故意），让 HNAT 从 `skb->mark` 读 QID
- ip6tables eqos chain: MAC 规则 `-j MARK --set-mark <wrr_id|31>`（HEAD 插入）
- ebtables nat eqos chain: `-j mark --mark-set <wrr_dl|63>`（下载方向 MAC → mark）
- IPv6 fallback: `--mark 0 → mark=2/34`，在 `config_foreach parse_device` 之后追加（TAIL）

### 2d. 限速设备硬件 shaper

- Q31/Q63 通过 `/sys/kernel/debug/hnat/qdma_txq31` 和 `qdma_txq63` 配置 `max_rate` shaper
- `max_rate = max(所有限速设备的 up)` 取最大值写入 Q31，dl 同理
- 多设备共享 Q31/Q63，WRR BE 调度确保拥塞时让位给 VIP 和普通 WRR

### 2e. 透明代理与硬件绑定

- EQOS 保留已存在的包标记。SSR Plus 在后端、监听和路由就绪之后才接管 UDP。
- 内核在 mangle PREROUTING 后检查当前包的 TProxy 标记。在锁内核对 IPv4 五元组和 BIND 状态。
- 成功应用配置后，按受影响地址和协议刷新旧硬件条目。旧 keepalive 保留已绑定的 HQoS 队列。

### 2f. CAKE SQM

- `diffserv8` 将 Tin 7 留给静态和显式 IPv4 VIP，109 网段的 UDP IP 包长度不超过 300 字节时进入 Tin 6。
- NAT 前后的分类使用同一份已发布 IPv4 优先级配置。其他模式保留原生分类。DSCP wash、fwmark 与 RTT 参数继续生效。

## 3. 多 WAN 兼容需求
<!-- CID: C-FQOS01-11 | BID: B-014 -->

- 接口列表为空时禁用多 WAN 策略。删除接口、替换网关和移除绑定后，收回对应规则和路由。
- 路由包标记沿用 20/21/22 等值。生效的路由表分别为 200/210/220 等。连接标记绑定到对应的路由身份。
- EQOS 在规则提交前准备对应的策略路由，支持以设备为出口的点对点默认路由。
- DHCP 租约与服务启停共享规则写入锁。lease 的新增、更新和删除均从当前租约文件重新计算。

## 4. 宽基线回归需求
<!-- CID: C-FQOS01-07 | BID: B-010 | commit: pending | 日期: 2026-05-03 -->
- IPv6 的 EQOS 跳转与逐设备规则由同一服务事务管理。DHCP 仅更新专属子链。
- Software tc 模式不得写入旧 `MARK 0x99` 规则；旧 MARK 只能被清理，不能作为新规则安装。
- LuCI 包安装树不得携带旧版 `eqos_origin` 运行脚本。

## 5. 构建与预安装稳定性需求
<!-- CID: C-FQOS01-08 | BID: B-011 | commit: pending | 日期: 2026-05-03 -->
- MT7986 内核配置与 N60 PRO 构建配置新增项必须保持 `CONFIG_SYMBOL=value` 纯值格式，说明文字只能写在独立注释行。
- 预安装脚本必须区分目录不存在、目录为空、存在 ipk、安装失败四种状态；仅在存在 ipk 且 `opkg install` 成功后清理 `/etc/pre_install`。

## 6. 多 WAN 生命周期触发需求
<!-- CID: C-FQOS01-09 | BID: B-012 | commit: pending | 日期: 2026-05-03 -->
- 接口 up trigger 必须覆盖 `eqos.config.interface` 中配置的全部 WAN 接口；未配置时必须覆盖 `wan..wan8`。
- `sqm` 联动 trigger 必须在 `/etc/init.d/sqm` 存在且可执行时注册，避免无 sqm 镜像出现无效 trigger 动作。
