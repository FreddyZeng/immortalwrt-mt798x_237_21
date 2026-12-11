# N60 Pro 服务恢复及验证

依据用户确认的附件功能缺陷和固件 e4dfdedb2f、packages f8963e0aad、LuCI 58a30e2660。涉及 FLOW-ROUND2-AUDIT-IMMORTALWRT、FLOW-ROUND2-AUDIT-PACKAGES 和 FLOW-ROUND2-AUDIT-LUCI。没有新增产品基线或线上迁移。以下为未提交候选。

## 正常与失败时序

```mermaid
sequenceDiagram
    participant M as MosDNS init
    participant D as dnsmasq init
    participant P as procd
    M->>P: 注册实例并检查结果
    M->>M: 确认监听并发布 pending 与端口
    M->>D: 同步 reload
    D->>P: 生成配置、set、确认匹配模式的进程、signal
    D-->>M: 返回结果
    alt 成功
      M->>M: 清 pending
    else 失败
      M->>M: 恢复仍可用的旧目标或撤销
      M->>D: 重试一次
    end
    M->>D: 停止或直接替换前先解除接管
    alt 解除失败且重试失败
      M->>M: 保留 pending 与旧监听，退出失败
    else 解除成功
      M->>P: 可以停止或提交新实例
    end
```

```mermaid
sequenceDiagram
    participant R as mwan3rtmon
    participant S as mwan3 init
    participant K as 路由及规则
    R->>S: 进入服务锁并核对代次
    R->>K: 仅更新当前代次的自有路由
    S->>S: 等锁，撤销代次，登记待清理
    S->>K: 仅清理登记范围内的协议 242 项
    alt 清理失败
      S->>S: 保留状态，下次 start 先重试
    else 清理完成
      S->>S: 允许启动新代次
    end
    R->>S: 迟到旧事件
    S-->>R: 代次不符，跳过写入
```

## 资源、状态和等待关系

```mermaid
flowchart LR
 M[MosDNS] --> P[redirect 与 pending]
 D[dnsmasq] --> C[首实例临时配置与 resolver 备份]
 P --> D
 W[mwan3] --> T[代次与路由登记]
 U[WeChatPush] --> F[分文件锁与临时下载]
 V[TurboACC 视图] --> R[轮询与当前 DOM]
```

```mermaid
stateDiagram-v2
    [*] --> Inactive
    Inactive --> Applying: 监听就绪
    Applying --> Active: DNS 接管确认
    Applying --> Pending: 接管失败
    Active --> Releasing: stop 或替换
    Releasing --> Inactive: 解除确认
    Releasing --> Pending: 解除失败
    Pending --> Releasing: 停止或恢复重试
```

```mermaid
flowchart LR
 A[procd MosDNS 锁] --> B[mosdns_init 锁]
 B -->|子进程关闭继承的 fd 9 和 1000| C[procd dnsmasq 锁]
 I[mwan3 启停] --> S[procd mwan3 锁]
 E[路由事件] --> S
 W[并发下载] --> F[同一目标文件锁]
```

通过 logread 检查 mwan3、mosdns-init、dnsmasq、wechatpush，开机轨迹在 /var/log/boot_net_diag.log。TurboACC 见浏览器 console.debug。进程回执不能证明一次 DNS 查询成功。协议号 242 需在设备上核对独占。旧版已经删除的用户配置无法自动推断。首次部署需要三个仓库配套。

## 离线回归与实机验收

- 固件执行 python3 -B test/dnsmasq-overlay-regression.py 和 node --test test/turboacc-regression.cjs。保留按域名分流与外部改动，验证 PID 模式、错误回执、卸载视图后迟到响应及 PPE 行数变化。
- packages 执行 python3 -B test/n60-service-regression.py。覆盖启动失败、连续清理失败、跨代次、停止和禁用后直接启动。LuCI 在 applications/luci-app-wechatpush/tests 下执行 n60_luci_regression.py 和 node --test n60_luci_ui_regression.js。验证手动与自动更新、失败保留旧文件、缺失接口与状态回执。
- 实机待验。冷启动和重载后分别核对本机 DNS、LAN 请求与分流。并发 ifdown 和 stop 后检查其他服务路由，恢复后检查残留。对照 LuCI 真机运行时状态和后台日志。当前仅有隔离的宿主证据。

## 区间审计修订 · 2026-12-12

`dnsmasq.init` 按实例计算目标端口，`dns-redirect.sh` 持同一把锁发布和重放 `/var/run/dnsmasq-redirect/ports`。同一入口沿用配置中最后一项优先。IPv4 和可用的 IPv6 NAT 各自使用一次 restore，不保证跨地址族同时成功。失败后保留目标状态以便重新应用。针对实例的停止只清除它的 DHCP 探测记录。

```mermaid
sequenceDiagram
    participant D as dnsmasq 服务锁
    participant P as procd
    participant R as 重定向锁
    participant F as fw3 重放
    D->>P: 提交实例
    P-->>D: 检查回执，失败则不发布新端口
    D->>R: 成功时原子替换清单并逐族应用
    F->>R: 获锁后重读当前清单
    D->>R: 停止前先撤销目标重定向，失败则回滚并返回
    D->>P: 删除目标实例
    alt 回执失败且实例仍运行
        D->>R: 还原旧清单并返回失败
    else 已确认实例消失
        D->>D: 完成对应清理
    else 查询失败或实例状态不确定
        D->>D: 保持撤销并报告失败，等待重试
    end
```

```mermaid
flowchart LR
    E[EQoS 服务锁 fd 8] --> H[bind_rate 锁 fd 7]
    T[TurboACC 应用锁 fd 9] --> H
    H --> V[锁内读取和更新 UCI 与运行值]
    S[sysctl] --> B[套接字缓冲区锁]
    Q[mtkhqos] --> B
    I[LAN 事件和配置重载] --> W[startwapp 锁]
    W --> P[检查进程和分阶段启动]
```

各进程内的描述符编号仅表示锁的持有顺序。HNAT 锁在防火墙重载前释放。检测到其他 UCI 暂存时 EQoS 不提交，运行值写入失败由下一次服务应用重试。外部写入者若不参与同一把锁，仍可能交错。WAPP 的回滚只覆盖本次拉起的进程，不能保证还原驱动状态。

mwan3helper 在修改规则和集合前记录意图，发布 MARK 后先记 `committed` 再清理。若内核已接受 MARK、提交记录还未写成，且此时进程中止，又有独立重载清除了 MARK 注释，下一轮无法单从现有记录判断发布结果。Onliner 的心跳和恢复意图分别保存，退避期间不允许第二个所有者接手。进程被强制结束后需要下一次请求接续恢复。
