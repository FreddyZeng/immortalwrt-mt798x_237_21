# Worktree TODO — `fix/three-repo-audit-p1p2`

- **Worktree**: `/Users/freddyzeng/worktree/immortalwrt-mt798x_237/fix-three-repo-audit-p1p2`
- **Worktree Key**: `wt-fix-three-repo-audit-p1p2-228590ccdd8c`
- **Mainline**: `openwrt-21.02` (`c585aaf312bf6daba90c0991408c4d221482b7b1`)
- **Flow ID**: `FLOW-AUDIT-P1P2-IMMORTALWRT`

## 任务闭环清单

- [x] **[P1-1] `luci-app-eqos-mtk` TC 失败优雅降级 + 孤儿 `br-lan root 1: htb` 精准回收**：`init.d/eqos` 不因 `eqos_tc_apply` 失败触发 `stop_locked`；`eqos-tc.sh` 通过 `eqos_tc_is_owned_root()` 严格校验 eqos 专属特征（`r2q 100 default (0x)?1` 或 `class 1:1` 2500Mbit/10000Mbit/10Gbit），保留 SQM `cake` 与无关 HTB（Mock 1a-1d/2a/5b-5d 通过）。
- [x] **[P1-2] `eqos-tc.sh` 严格 `tc-active` 状态解析与原子写入**：`state_has_dl`/`state_has_ul` 改为严格 `= "1"` 判定，0 字节/截断/损坏状态文件不跳过孤儿清理；`eqos_tc_write_state` 改用 `$EQOS_TC_STATE.tmp.$$` + `mv -f` 原子落盘（Mock 1a-1d/1h 通过）。
- [x] **[P1-3 + P2-3] 多子网/别名接口热插拔与无用 `lan ifupdate` 抑抖**：`eqos_tc_lan_subnets()` 收集 `br-lan`、防火墙 `lan` 区及非 WAN `br-*`/`br-lan.*` 子网并严格排除 `wan.41`/默认路由/`wan-routes`/VPN；`10-eqos` 匹配 `lan`/同设备别名/非 WAN `br-*`/防火墙 `lan` 区并在无限速设备且 `clients` 已就绪时跳过无意义重载（Mock 1e-1f/3a-3e 通过）。
- [x] **[P1-4 + P2-9] 全局带宽空白/空格归一化与临时文件清理**：`init.d/eqos` 对全局 `download`/`upload` 去首尾空白并将空值归一化为 `0`；`eqos_cleanup_temp_files()` 在 `stop_locked`、失败路径、应用完成与 `dhcp_reconcile()` 后统一清理临时文件（Mock 2b/2d/6 通过）。
- [x] **[P1-5] `ip6tables` / `ebtables` 缺失防护**：`eqos-dhcp.sh` 与 `usr/sbin/eqos` 使用 `(unset -f ...; command -v ...)` 绕过同名包装函数真检测二进制是否存在（Mock 2c 通过）。
- [x] **[P1-6 + P2-9] `luci-app-eqos-mtk/Makefile` 与 `po/zh_Hans/eqos.po`**：`LUCI_DEPENDS` 以 `+iptables-mod-conntrack-extra` 替换冗余 `+iptables-mod-extra`，补充 `Package/$(PKG_NAME)/conffiles` 声明 `/etc/config/eqos`；补全 `VIP MAC` 译文并通过真 `po2lmo` 编译（3356 字节 `.lmo`）及 27/27 字符串对齐校验。
- [x] **[P1-7] `dnsmasq.init` 修复 iptables 1.8.7 恢复参数**：将两处 `$restore_cmd -w 5 --noflush` 改为 `--wait=5 --noflush`（Suite 4 与 `qos-regression.sh` 通过）。
- [x] **[P1-8] `uhttpd` CGI 透传 `HTTP_IF_NONE_MATCH`**：新增 `package/network/services/uhttpd/patches/001-cgi-export-http-if-none-match.patch`，经 `gpatch --fuzz=0` 对上游 `15346de8` `proc.c` 实现 0 fuzz / 0 offset 洁净合入。
- [x] **[P2-1] CAKE 补丁 Tin 6 10% 防饿死阈值**：`9999998-eqos-cake-priority-policy.patch` 在 `cake_config_precedence()` 与 `cake_config_diffserv8()` 均显式设置 `i == 6` 为 `q->rate_bps / 10`（Tin 7=80% + Tin 6=10% = 90%，保底 Tin 2 ≥10%）；全序列 `393..9999998` 经 `gpatch --fuzz=0` 对 `linux-5.4.255` 实现 0 fuzz / 0 offset 验证。
- [x] **[P2-7] Jumbo MTU HTB `quantum`/`mtu`/`burst`/`cburst`**：按 `lan_dev` MTU 推导 `quantum = max(mtu+14, 1514)`，`mtu > 1500` 时传递 `mtu $((mtu+100))` 与 `burst/cburst = rate + rate/4 + htb_mtu`（实测 `dl=10/up=5, mtu=9000` 生成 `burst 9112/9106 >= htb_mtu 9100`）。
- [x] **[P2-8] `hnat_debugfs.c` `invalidate_ipv4` 写缓冲上限对齐**：将 `hnat_invalidate_ipv4_write` 输入上限由 `count >= PAGE_SIZE` 调整为 `count > 2 * PAGE_SIZE` 以对齐 256 前缀表（保留 `hnat_eqos_stats_write` 为 `PAGE_SIZE`）。
- [x] **[P2-9 + 独立红队复审修复] 验证与回归脚本全面对齐并通过**：更新 `docs/verify-vip-qos.sh`（Plan B 109 UDP、单向限速、7-bit mantissa 量化 `quantize_qdma_rate` 与去前导零）、`test/qos-regression.sh`、`test/test-route-lookup.sh`、`test/boot-stability-regression.sh`；`sh -n` 10/10、`qos-regression.sh`、`boot-stability-regression.sh`（三仓 worktree 联动）、`verify-vip-qos.sh`（36/36，含 `download=0940 -> 750000`）与 `git diff --check` 全绿。
