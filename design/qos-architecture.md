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
| 1    | EQOS 109 上传规则 | Q1 | sch0 SP | 109.x 未分片 UDP，排除配置端口 |
| 2-30 | eqos chain WRR per-user | Q2-Q30 | sch2 WRR | 哈希槽 `MD5(ip) % 29 + 2` |
| 31   | EQOS 链显式设备覆盖 | Q31 | sch2 WRR BE | 显式限速设备上传 |
| 32   | EQOS 静态 u32 或显式设备 | Q32 | sch1 SP | VIP 下载 |
| 33   | EQOS 109 下载规则 | Q33 | sch1 SP | 109.x 未分片 UDP，排除配置端口 |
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

防火墙、CPU 和 CAKE 使用同一份 UDP 排除端口。用户态先规范化 UCI 端口列表，再用一次 sysfs 写入替换内核端口表。CPU 和 CAKE 拒绝为分片或读取不到完整 UDP 头的包提升优先级。CAKE 另保留原有 300 字节和非 GSO 限制。参数写入由内核参数锁串行，数据面通过 RCU 读取整份端口表。

```mermaid
sequenceDiagram
    participant D as DHCP 事件
    participant E as EQOS 服务 fd 8
    participant T as TC 和 RTNL
    participant K as 防火墙与内核分类

    D->>E: 取得锁并检查 installing 和 reapply
    alt 显式停止或配置禁用遗留
        E->>T: 只重试清理，禁止自动启动
        E->>E: 清理成功后先删除 reapply，最后删除 installing
    else 上次回滚未完成
        E->>E: 先保存 reapply
        E->>T: 核验 HTB handle、ingress block 和 IFB alias 后清理
        alt 查询或删除失败
            E-->>D: 保留重试状态，释放锁并返回失败
        else 清理成功
            E->>K: 按最新配置与租约重配
        end
    else 只剩 reapply
        E->>K: 重试 WAN 准备和安装
    else 无遗留状态
        E->>K: 更新租约分类
    end
```

`installing` 标识尚需清理的安装，内容为 `stop` 时只允许 DHCP 重试清理。显式 start 或 reload 可以重新申请安装。`reapply` 独立于清理状态，WAN 准备再失败也保留。成功应用、确认禁用或显式停止后清除此标志。服务持有 fd 8 直到处理结束。TC 在同一链上以 1、2 处理 IPv4、IPv6 旁路，以 3、4 处理 IPv4、IPv6 限速或重定向。

显式停止和配置禁用通过同目录重命名发布停止意图。即使旧重配请求仍在，停止标记优先。清理或删除旧请求失败后保留停止标记。清理结束和 DHCP 重试都要读完标记并检查读取结果。读取出错或内容未知时返回错误，保留标记，禁止自动安装。

mwan3helper 使用表 12900，EQoS 第十个 WAN 使用表 290。服务锁下读取一次配置，读取失败直接返回。restart 在 stop 失败时终止。mangle 自有链用一次 `iptables-restore --wait=10 --noflush` 发布。路由和 ipset 分步生效，跨进程的查询与写入之间仍有时间窗口。

```mermaid
sequenceDiagram
    participant H as mwan3helper
    participant R as 路由和策略规则
    participant M as mangle
    H->>H: 预检运行目录，先恢复上轮记录，未恢复则返回
    H->>R: 落盘原网关和计划新增的优先级，失败则不替换
    H->>R: 替换网关，按优先级新增并核对，回读失败也按身份撤销
    H->>H: 记录临时集合与恢复方式，留存旧集合快照，再切换 cn
    H->>M: 提交 MARK 批次及本次唯一注释
    alt 失败
        H->>H: 撤销新建集合或恢复旧 cn，重试时从保留的备份复制
        H->>R: 只撤销新增优先级，记录旧网关，核对网关和设备后恢复前态
        R-->>H: 最多两轮，确认删除后只核对，未完成则保留恢复记录
    else 成功
        H->>H: 先写 committed，再清除临时集合和恢复记录
    end
```

恢复记录位于 `/var/run/mwan3helper.rollback`。先在同目录写临时文件并重命名。上次恢复后发现其他进程换入新网关时停止覆盖。恢复时删除记录和写回检查点都失败，旧记录仍引用原备份，下一次可再次复制恢复。若 MARK 成功后两项也都失败，下一轮核对自有链内的唯一注释，确认提交后保留网关。读取失败暂停，不猜测。运行目录全程不可用或中途丢失、进程被强杀、设备重启及外部并发改写无法由单服务锁提供事务保证。

Onliner 的 Lua 入口只提交刷新请求。fd 7 合并退出窗口里的重复等待者，fd 8 串行化心跳与交接。请求持 fd 8 时只尝试非阻塞获得 fd 9，已有会话时更新心跳并退出。所有者持有 fd 9，在子 shell 中加载 nlbwmon 自身的服务定义和 procd 锁。仅将内存中的刷新间隔改为 2 秒，用户暂存和共享运行态只读。验证从 ubus 取 instance1 的 PID，核对进程命令与 `-r`。启用最多检查六次。退出时先移除心跳。恢复失败则保留独立的 `.restore` 请求，由同一所有者继续重试。退避期间收到终止信号会退出并保留请求。下一次调用先恢复，再由后续请求开始新会话。

```mermaid
sequenceDiagram
    participant O as Onliner
    participant N as nlbwmon
    participant U as 有效配置
    O->>O: 取得会话锁，登记退出恢复并发布心跳
    O->>N: 私有启动参数 2s
    N-->>O: 核对实际进程
    loop 每 12 秒检查活跃心跳
        O->>N: 实际间隔发生变化时在服务锁内复核，最多两轮恢复 2s
    end
    O->>O: 持有交接锁，关闭时最多保留一个等待请求
    loop 超时、信号或启用失败后，每批最多三轮
        O->>N: 服务锁内确认实例仍运行，按最新配置重建，已停则不重启
        O->>U: 读取有效值
        O->>N: 最多两次核对实际进程
        O->>U: 再读有效值，一致后结束重试
    end
    alt 恢复未确认
        O->>O: 保留 fd 9 和恢复意图，释放 fd 8，退避 5 至 30 秒
        O->>O: 再取 fd 8，按最新配置开始下一批
    else 恢复已确认或服务确定已停
        O->>O: 移除恢复意图，退出后释放锁
    end
```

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
