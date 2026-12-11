# Worktree TODO 闭环台账 — 第二轮深度审计缺陷修复（QDMA/HNAT/CAKE/FullCone 与网络组件）

- **worktreeKey**: wt-fix-round2-deep-audit-47a109b84b8a
- **worktreeRoot**: /Users/freddyzeng/worktree/immortalwrt-mt798x_237/fix-round2-deep-audit
- **repoKey**: immortalwrt-mt798x-237-aafbe0dd578e
- **routeId**: fix-round2-deep-audit
- **flowId**: FLOW-ROUND2-AUDIT-IMMORTALWRT
- **title**: 第二轮深度审计缺陷修复（QDMA/HNAT/CAKE/FullCone 与网络组件）
- **branchOrHead**: fix/round2-deep-audit
- **planSource**: 第二轮全仓深度审计 P0/P1/P2 缺陷清单及独立红队复审结论（83ec0705）
- **baselineCommit**: 8bd3c887c3f9ffcd942de1c64627e47cd6d7af54
- **handoffRef**: 无（独立 worktree 闭环交付）
- **createdAt**: 2026-12-11T18:52:43+08:00
- **updatedAt**: 2026-12-11T18:53:30+08:00

## 规划路径与目标

- **本次目标**：在隔离 worktree 中完整修复 `immortalwrt-mt798x_237` 第二轮全仓深度审计确认的全部 P0、P1 及关键 P2 缺陷，涵盖 MT7986 CPU-TX QDMA 方向倒置与本地不限速队列 `Q62`、`pskb_expand_head` 越界拷贝、BCM FullCone 锁竞争与 HNAT 非对称卸载、IPv6 VIP/限速/MAC 失效闭环、实时包 DSCP 清洗与 CAKE Tin 5 降级/量子重配、单 WAN 冷启动热插拔与防火墙重载、以及 `mtkhqos`/`mwan3helper`/`boot-net-diag`/`setnlbw`/`v2ray-geodata` 与 `mtk_hnat` P2 缺陷。
- **执行路径拆解**：① 建立隔离 worktree 并配置 `worktree-commit-guard` → ② 实施内核 C 与 4 份内核补丁修复并基于真实 `linux-5.4.255` 源码执行 `gpatch --fuzz=0` 验证 → ③ 实施 EQoS 及周边包脚本修复并同步 LuCI i18n/验证脚本/回归脚本 → ④ 执行 C ABI/逻辑单测、模拟运行测试、`po2lmo` 与全套回归测试 → ⑤ 吸收独立红队复审（`83ec0705`）全部 4 项 P2 建议并复验 → ⑥ 严格按 §27+§32 执行主干同步、TODO 闭环、9 字段提交与四重门禁核验后合入推送。
- **范围边界与完成定义**：严格限定于本 worktree（不触碰主线工作区），保留 `package/v2ray-geodata/Makefile` 实时最新 geoip/geosite 下载逻辑；所有内核补丁 `gpatch --fuzz=0` 零偏移通过、C 单测/模拟运行测试/`po2lmo`/`qos-regression.sh`/`boot-stability-regression.sh` 全绿、独立红队复审 0 P0 / 0 P1 且 4 项 P2 清零、`worktree_commit_guard.py check-pre-merge --fetch` 四重门禁通过。

## 任务闭环追踪表

| 任务ID | 任务项 | 所属阶段/路径 | 状态 | 依赖/前置 | 验收标准 | 真实证据 / 原因与解除条件 | 更新时间 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| T-01 | 修复 MT7986 CPU-TX QDMA Q0/Q32 方向倒置并预留本地不限速队列 Q62 | 阶段1-内核与EQoS | 已完成 | 无 | `mtk_eqos_select_cpu_tx_qid()` 区分 GMAC1/GMAC2 并保留非 EQoS 默认行为；WRR 同步 28 槽 Q2-Q29/Q34-Q61 且 Q62 在 sch1 不限速 | 已改 `mtk_eqos.h`/`mtk_eqos_policy.c`/`mtk_eth_soc.c`/`hnat_debugfs.c`/`usr/sbin/eqos`/`init.d/eqos`/`eqos-policy.sh`/`eqos-dhcp.sh`；C 逻辑单测 27 项全绿（含 DSA+VLAN+PPPoE）及 EQoS E1 模拟运行验证 `qdma_txq62=1 0 0 0 0 0 4`、`qos_active` 1/0 切换通过 | 2026-12-11T18:53:30+08:00 |
| T-02 | 修复 `1001` `pskb_expand_head` headroom 越界拷贝与 `682` BCM FullCone 锁保护及 HNAT 非对称卸载 | 阶段1-内核补丁 | 已完成 | 无 | `1001` 加 `skb_headroom(skb) >= FOE_INFO_LEN`；`682` `bcm_nat_help()` 加 `spin_lock_bh(&bcm_nat_lock)`；`hnat_nf_hook.c` 去 `fn &&` 并安全豁免 `BCM-NAT`；`gpatch --fuzz=0` 通过 | 已实测 `gpatch -p1 --fuzz=0 --batch` 对 `linux-5.4.255` 0 fuzz/0 offset 通过；核实 `bcm_nat_setup_expect()` 全原子且 `ipv4_confirm` 先于 HNAT hook 触发 keepalive 续期 | 2026-12-11T18:53:30+08:00 |
| T-03 | 修复 IPv6 VIP 正交标记 `0x10000000`、实时包 DSCP 清洗与 CAKE Tin 5 降级及 `tin_quantum` 重配 | 阶段2-QoS与CAKE | 已完成 | T-01 | IPv6 VIP 在 `ip6tables` 设 `0x10000000` MARK+CONNMARK 且 CAKE/HNAT 识别；`hnat_eqos_clean_skb_dscp()` 清洗实时包防 Wi-Fi AC_VO 泄露；CAKE 非 VIP EF/CS6/CS7 及大包 109 UDP 降 Tin 5，`tin_quantum=4096/512/1024` | 全套 11 份 `sch_cake.c` 补丁 `gpatch --fuzz=0` 通过（`9999998` 0 fuzz/0 offset）；C 单测验证 `diffserv8`/`diffserv4`/`diffserv3` 降级与 `hnat_eqos_clean_dscp` 全绿；EQoS E2/E3 模拟测试确认 `0x10000000` 标记与限速清零正确 | 2026-12-11T18:53:30+08:00 |
| T-04 | 修复单 WAN 冷启动热插拔、防火墙重载 include、`turboacc.bind_rate` 恢复与 IPv6 限速/MAC FOE 失效 | 阶段2-EQoS服务 | 已完成 | T-01, T-03 | `10-eqos` 追踪 `wan-devs` 变化重载；新增 `firewall.include` 并登记 `firewall.eqos`；`eqos stop` 恢复 `bind_rate` 5->30；IP-only 限速自动反查 MAC 联动 `ip6tables`/`ebtables`/`eqos-tc.sh` `u32 ether` 与 `/sys/kernel/debug/hnat/invalidate_mac` | EQoS E1-E5 模拟运行测试全绿（验证 ARP/neigh MAC 反查、`u32 match ether dst/src`、`invalidate_mac`、`firewall.include`、`10-eqos` 冷启动防重复重载及 `bind_rate` 幂等恢复） | 2026-12-11T18:53:30+08:00 |
| T-05 | 修复 `mtkhqos`、`mwan3helper`、`boot-net-diag.sh`、`setnlbw.sh`、`v2ray-geodata/Makefile` 与 `mtk_hnat`/`999-2903` P2 缺陷 | 阶段3-周边包与内核P2 | 已完成 | T-02 | `mtkhqos` 不缩减缓冲区；`mwan3helper` 禁用跳过 `genipset.sh` 并改 `0x20000000`/table 290/条件重启 dnsmasq；`boot-net-diag.sh` >128KB 轮转；`setnlbw.sh` 改 `uci revert`；`v2ray-geodata` 仅删 `PKG_LICENSE_FILES`；`hnat.c`/`hnat_debugfs.c`/`hnat_nf_hook.c`/`999-2903` 全修 | 模拟测试 A-D 全绿；`999-2903` `gpatch --fuzz=0` 0 offset 通过且 `struct hnat_desc` 与 `nf_hnat_mtk.h` 逐位一致；`v2ray-geodata/Makefile` 仅删 1 行 | 2026-12-11T18:53:30+08:00 |
| T-06 | 更新验收与回归脚本并吸收独立红队复审（`83ec0705`）全部 4 项 P2 优化 | 阶段4-回归与红队收口 | 已完成 | T-01..T-05 | 同步 `verify-vip-qos.sh`/`qos-regression.sh`/`boot-stability-regression.sh` 及 4 项红队 P2（`qid<=29`、LuCI `Rate-Limited CS1` 1:1 `msgid` + `po2lmo`、`verify-vip-qos.sh` 合计含 `本地=$C62`、`hnat.c` `put_unaligned_be32/16`） | `po2lmo` 编译 `eqos.lmo`（3356B）通过；15 份脚本 `sh -n` 全过；`qos-regression.sh` 与跨 worktree `boot-stability-regression.sh` 全绿；`git diff --check` 洁净；`/tmp` 已清空 | 2026-12-11T18:53:30+08:00 |

## 路径变更与追加记录

| 时间 | 变更类型 | 涉及任务ID | 变更原因 |
| --- | --- | --- | --- |
| 2026-12-11T18:52:43+08:00 | 初始化 | ALL | 规划路径落盘建立本 worktree 隔离 TODO 台账 |
| 2026-12-11T18:53:30+08:00 | 闭环收口 | T-01..T-06 | 全部修复、独立红队复审（0 P0 / 0 P1 + 4 P2 清理）与跨仓回归验证已全绿通过 |

## 闭环审计摘要

- **状态统计**：待执行 `0` | 进行中 `0` | 待验证 `0` | 验证失败 `0` | 待审核 `0` | 受阻 `0` | 已冻结 `0` | 已完成 `6` | 已取消 `0`
- **最近一次 `todo_guard.py audit` 结果**：`python3 ~/.gemini/skills/project-todo/scripts/todo_guard.py audit --route fix-round2-deep-audit --strict-closed` -> `[PASS] total=6 open=0`（2026-12-11T18:54:00+08:00）
