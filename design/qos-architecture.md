# QoS Hardening Architecture

<!-- FID: F-QOS01 -->

## 1. 架构重构
<!-- CID: C-FQOS01-01 | commit: pending | 日期: 2026-05-02 -->
- 引入物理方向判定 `get_hqos_direction` 以替代废弃的内网猜测代码。
- 保证 `PPPQ_MODE` 和无 QoS 模式的原始行为隔离，彻底防堵状态机溢出风险。

## 2. 确定性 DSCP-to-QID 映射（唯一准绳）
<!-- CID: C-FQOS01-10 | commit: pending | 日期: 2026-05-06 -->

EQOS 在 FORWARD 的自有链重标 DSCP。HNAT 在绑定时读取 DSCP，使用真实的上传源地址确认 IPv4 VIP 的 Q0。

| DSCP | iptables 规则 | QID | 调度器 | 触发路径 |
|------|--------------|-----|--------|---------|
| 0    | EQOS 静态 u32 或显式设备 | Q0 | sch0 SP | 110-119.10-39 或 comment=64/vip |
| 1    | EQOS 109 上传规则 | Q1 | sch0 SP | 109.x UDP≤300B 上传 |
| 2-30 | eqos chain WRR per-user | Q2-Q30 | sch2 WRR | 哈希槽 `MD5(ip) % 29 + 2` |
| 31   | EQOS 链显式设备覆盖 | Q31 | sch2 WRR BE | 显式限速设备上传 |
| 32   | EQOS 静态 u32 或显式设备 | Q32 | sch1 SP | VIP 下载 |
| 33   | EQOS 109 下载规则 | Q33 | sch1 SP | 109.x UDP≤300B 下载 |
| 34-62| eqos chain WRR per-user | Q34-Q62 | sch3 WRR | 哈希槽 `wrr_id + 32` |
| 63   | EQOS 链显式设备覆盖 | Q63 | sch3 WRR BE | 显式限速设备下载 |

**IPv4 默认（无 per-device 规则）**：DSCP=2（上传 Q2） / DSCP=34（下载 Q34）

**隔离保证**：
- Q0/Q1 和 Q32/Q33 为 SP（Strict Priority），任何情况下抢占 WRR 流量
- Q31/Q63 的显式规则处于 EQOS 分类链末尾。上下行分别取配置速率最大值，整条队列共享该上限。
- HQoS 保留旧 keepalive 对应的绑定。成功应用变更后，按受影响的地址和协议定向重绑。

## 3. QDMA 调度器配置
<!-- CID: C-FQOS01-10 | commit: pending | 日期: 2026-05-06 -->

| 调度器 | 模式 | 队列 | 说明 |
|--------|------|------|------|
| sch0 | SP (Strict Priority) | Q0-Q1 | 上传 VIP+Game |
| sch1 | SP | Q32-Q33 | 下载 VIP+Game |
| sch2 | WRR | Q2-Q30, Q31 | 上传普通+限速 |
| sch3 | WRR | Q34-Q62, Q63 | 下载普通+限速 |

smarthqos=1 时：Q2-Q30 和 Q34-Q62 每个队列配置 min/max rate shaper（per-user 带宽隔离）。

## 4. IPv6 QoS 设计
<!-- CID: C-FQOS01-10 | commit: pending | 日期: 2026-05-06 -->

IPv6 无 DSCP 标记路径（故意 DSCP=0），HNAT 从 `skb->mark` 读 QID：

- **ip6tables eqos chain**（HEAD 插入）: MAC → `MARK --set-mark <wrr_id|31>`（上传）
- **ebtables nat eqos chain**: MAC → `mark --mark-set <wrr_dl|63>`（下载）
- **IPv6 fallback**（TAIL 追加，在 config_foreach 之后）: `--mark 0 → mark=2/34`（未知设备）
- eqos chain 的 per-device MAC 规则在 HEAD 插入，fallback 在 TAIL，确保 per-device 优先

## 5. TProxy/SSR Plus 兼容设计
<!-- CID: C-FQOS01-11 | BID: B-014 | commit: pending | 日期: 2026-05-06 -->

EQOS 拥有 `eqos_wan`，只恢复本次有效路由的连接标记。既有包标记交给原规则处理。SSR UDP 先启动并验证监听，再原子发布自己的 mangle 跳转。内核以当前包的 TProxy 标记与同五元组 BIND 条目作为失效条件。

## 6. 规则所有权和配置发布

EQOS 服务与 DHCP 共用 fd 8。WAN 路由就绪后提交跳转。DHCP 程序从租约文件和成功应用的显式设备清单重建子链。EQOS 一次写入 IPv4 VIP 和限速例外，CAKE 用 RCU 对同一包读取同一代策略。MT7986 的 HNAT 在绑定临界区校验数据包的规则代次。

## 7. 构建配置与预安装脚本边界
<!-- CID: C-FQOS01-08 | BID: B-011 | commit: pending | 日期: 2026-05-03 -->
- `config-5.4` 与 `n60_pro_config_full_new` 的新增 QoS/Netfilter 依赖使用独立注释行解释用途，配置行本身不携带行内注释。
- `install_all_files` 以目录存在性和 glob 结果作为状态机入口，安装失败立即保留现场并返回非零。

## 8. 多 WAN 与恢复时序

接口触发从 EQOS 配置读取实际 WAN。配置为空时检查 `wan` 至 `wan8` 的事件，负载均衡维持禁用。收到路由变化时重新读取当前状态。


```mermaid
sequenceDiagram
    participant U as 配置或租约事件
    participant E as EQOS 服务锁
    participant F as 防火墙和策略路由
    participant K as CAKE 和 HNAT

    U->>E: 保存配置或读取最新租约
    E->>F: 准备自有路由并提交分类链
    alt 规则提交成功
        E->>K: 发布 IPv4 优先级配置
        E->>K: 刷新变更范围的绑定
        K->>K: 在绑定锁内校验数据包代次
    else 路由或规则失败
        E->>F: 撤下部分规则和相关路由
        E-->>U: 记录失败，允许重新应用
    end
```

```mermaid
sequenceDiagram
    participant W as 开机诊断或 LuCI
    participant S as SSR 服务锁
    participant D as 后端和 DNS
    participant R as UDP 策略路由

    W->>S: 启动或复核当前服务
    S->>D: 等待 WAN、时钟和正在使用的 DNS
    S->>D: 验证 TCP，首次提交其 DNS
    S->>D: 验证独立 UDP 监听
    alt UDP 与路由就绪
        S->>R: 提交 UDP 接管，定向刷新旧流
    else UDP 启动或提交失败
        S->>R: 撤下本次 UDP 接管
        S-->>W: 保留 TCP 和 DNS，记录重试
    end
```
