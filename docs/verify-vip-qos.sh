#!/bin/sh
# QoS 深度验证脚本 v3 — 匹配新队列设计
# 在路由器上运行: sh /root/verify-vip-qos.sh
#
# ═══════════════════════════════════════════════════════
#  IPv4 队列分配规则（完整定义）
# ═══════════════════════════════════════════════════════
#
# ┌─────────────────────────────────────────────────────┐
# │  SP 专属队列（Strict Priority，绝对优先）            │
# ├──────┬──────────────────────────────────────────────┤
# │  Q0  │ VIP 上传  SP EF — 仅限 VIP 设备占用（80% 上限） │
# │  Q32 │ VIP 下载  SP EF — 仅限 VIP 设备占用（80% 上限） │
# │  Q1  │ 游戏上传  SP EF — 109.x UDP（10% 上限，保底 ≥5M）│
# │  Q33 │ 游戏下载  SP EF — 109.x UDP（10% 上限，保底 ≥5M）│
# └──────┴──────────────────────────────────────────────┘
#
# CAKE 协同优先级阈值（diffserv8 / precedence）：
#   Tin 7 (VIP): 80% | Tin 6 (109 游戏小 UDP): 10% | Tin 2 (普通): 90%（三队列饱和保底 ≥10%）
#
# VIP 设备的判定方式（两种，任一满足即为 VIP）：
#   ① 静态 IP 范围（eqos 链 u32 规则，限速设备有最终覆盖规则）：
#        192.168.11x.10-39（第三段 110-119，第四段 10-39）
#        第四段 10-39 = VIP，即 .10-.39 → Q0/Q32
#        第四段  1-9  = WRR 普通流量（不在 VIP 范围）
#        第四段 40-254= 普通流量，DHCP 下发范围
#   ② 动态标记（eqos add comment=64 或 comment=vip）：
#        任何 DHCP 动态 IP（.40-.254）或手动 IP 均可
#        在 LuCI 中标记 comment=64 成为 VIP → Q0/Q32
#
# ┌─────────────────────────────────────────────────────┐
# │  WRR 普通流量队列（per-user 隔离，BE）              │
# ├─────────────────────────────────────────────────────┤
# │  Q2-Q29  │ 上传  WRR BE  — sch2，28 个用户槽位      │
# │  Q34-Q61 │ 下载  WRR BE  — sch3，28 个用户槽位      │
# │  Q62     │ 本地  SP  不限速 — sch1 (Samba/SSH/LuCI) │
# │                                                     │
# │ 以下流量进入 WRR 普通槽（不管是 DHCP 还是手动 IP）: │
# │  · 109.x 子网默认流量（TCP 及排除端口的 UDP，如 443/80）│
# │  · .1-.9   手动指定 IP（非 VIP 范围）              │
# │  · .40-.254 DHCP 下发 IP（未被 VIP/限速标记）      │
# │  · 其他子网普通设备（未在 LuCI 配置限速或 VIP）     │
# └─────────────────────────────────────────────────────┘
#
# ┌─────────────────────────────────────────────────────┐
# │  限速设备队列（所有限速设备共享，CS1 Bulk）         │
# ├─────────────────────────────────────────────────────┤
# │  Q31 │ 限速上传  WRR CS1 — sch2                    │
# │  Q63 │ 限速下载  WRR CS1 — sch3                    │
# │                                                     │
# │ 触发条件：eqos add 时 dl>0 或 up>0（支持单向限速，   │
# │   0 速率方向仍走 per-user WRR 槽不误继承限速上限）  │
# │ 硬件实现：Q31/Q63 的 max_rate shaper 设置为         │
# │   所有限速设备中 up/dl 的最大值（kbps）。           │
# │ 软路径协同：lan_tc_enabled=1 时启用 Mode A br-lan / │
# │   ifb4eqos 按 IP+MAC 独立 TC 软限速覆盖 IPv4/IPv6。 │
# │ 状态文件：/tmp/rl_max_rates "<max_dl> <max_up>"     │
# │          eqos 链末尾应用显式设备覆盖               │
# └─────────────────────────────────────────────────────┘
#
# 109.x 子网游戏加速（eqos 链 Plan B 静态规则）：
#   192.168.109.0/24 UDP → Q1/Q33 SP EF（排除 QUIC/HTTP3 等 game_udp_exclude_ports）
#   显式限速设备会被后续精确 IP 规则按方向覆盖回 Q31/Q63 或 WRR
#   其余 109.x 流量（TCP、被排除端口 UDP）→ WRR 普通槽 Q2-29/Q34-61
#
# ═══════════════════════════════════════════════════════
#  IPv6 队列分配规则（完整定义）
# ═══════════════════════════════════════════════════════
#
# IPv6 流量按 MAC + 正交 mark bit28 (0x10000000) 识别，分为 3 类：
#
#  类型 1 — VIP 流量（SP 队列 Q0/Q32 + CAKE Tin 7）：
#    · ip6tables eqos_vip -m mac --mac-source → MARK=0/0x3f + MARK/CONNMARK=0x10000000/0x10000000
#    · ebtables eqos_vip -p ipv6 -d MAC → mark=32
#    · WAN/VLAN/PPPoE/IFB CAKE 与 CPU-TX 通过 skb->mark/ct->mark & 0x10000000 及 vip_macs 识别
#
#  类型 2 — 普通流量 WRR：
#    · ip6tables -m mac --mac-source → MARK=wrr_id (2-29)
#    · ebtables -p ipv6 -d MAC → mark=wrr_dl (34-61)
#    · 未知 IPv6 设备兜底 → Q2/Q34 WRR
#
#  类型 3 — 限速流量（LuCI 配置限速设备，IP 规则自动通过 ARP/neigh/DHCP 反查 MAC）：
#    · ip6tables -m mac --mac-source → MARK=31/0x3f 且清零 0x10000000
#    · ebtables -p ipv6 -d MAC → mark=63
#    · br-lan / ifb4eqos TC 同步按 ether dst/src MAC 限速
#
#   注：IPv6 的 ip6tables FORWARD set-dscp 0 是故意设置的（dscp=0 让 HNAT 从
#   skb->mark 读 QID，dscp≠0 会覆盖 skb->mark，破坏 per-device MAC 隔离）。
#
# ═══════════════════════════════════════════════════════
#  硬件队列 ID → 调度器映射
# ═══════════════════════════════════════════════════════
#
#   Q0        : VIP 上传   SP  EF   (sch0, 80% 上限)
#   Q1        : 游戏上传   SP  EF   (sch0, 109.x UDP Plan B, 10% 上限, 保底 ≥5M)
#   Q2-Q29    : 普通上传  WRR BE    (sch2, 28 个 per-user hash 槽; Q30 保留在 sch2)
#   Q31       : 限速上传  WRR CS1   (sch2, 所有限速设备共享)
#   Q32       : VIP 下载   SP  EF   (sch1, 80% 上限)
#   Q33       : 游戏下载   SP  EF   (sch1, 109.x UDP Plan B, 10% 上限, 保底 ≥5M)
#   Q34-Q61   : 普通下载  WRR BE    (sch3, 28 个 per-user hash 槽)
#   Q62       : 本地 LAN   SP  不限速 (sch1, 路由器<->LAN Samba/SSH/LuCI/ARP)
#   Q63       : 限速下载  WRR CS1   (sch3, 所有限速设备共享)

PASS=0; FAIL=0
ok()   { echo "  ✅  $*"; PASS=$((PASS+1)); }
fail() { echo "  ❌  $*"; FAIL=$((FAIL+1)); }
info() { echo "  ℹ️   $*"; }
sep()  { echo ""; echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"; }

iptables() {
    command iptables -w 10 "$@"
}

echo "╔════════════════════════════════════════════════╗"
echo "║   QoS 深度验证 v3  (新布局: SP/WRR/EF/BE/CS1)  ║"
echo "╚════════════════════════════════════════════════╝"

HNAT_DBG="${EQOS_HNAT_DEBUGFS:-/sys/kernel/debug/hnat}"
QDMA="$HNAT_DBG"

# ─────────────────────────────────────────────────────
sep
echo "【1】QDMA 调度器配置验证"
echo "  期望: sch0/sch1=SP（VIP/游戏 上传/下载）, sch2/sch3=WRR（普通+限速）"
sep

for SCH in 0 1 2 3; do
    F="$QDMA/qdma_sch${SCH}"
    [ -f "$F" ] || { fail "qdma_sch${SCH} 不存在"; continue; }
    VAL=$(cat "$F")
    case $SCH in
        0|1) MODE="sp"
             echo "$VAL" | grep -qi "sp" && ok "sch${SCH} = SP ✓  ($VAL)" \
                                          || fail "sch${SCH} 期望 SP, 实际: $VAL" ;;
        2|3) MODE="wrr"
             echo "$VAL" | grep -qi "wrr" && ok "sch${SCH} = WRR ✓ ($VAL)" \
                                           || fail "sch${SCH} 期望 WRR, 实际: $VAL" ;;
    esac
done

# ─────────────────────────────────────────────────────
sep
echo "【2】关键 QDMA 队列绑定验证"
echo "  格式: <sch_id> <xxx> <xxx> <xxx> <xxx> <weight> <resv>"
sep

check_queue() {
    local qid=$1 expect_sch=$2 label=$3
    local F="$QDMA/qdma_txq${qid}"
    [ -f "$F" ] || { fail "qdma_txq${qid} 不存在"; return; }
    local VAL=$(cat "$F")
    # qdma_txq 输出为多行格式，scheduler id 在 "scheduler: N" 行
    local SCH=$(echo "$VAL" | grep -i 'scheduler:' | grep -oE '[0-9]+' | head -1)
    SCH=${SCH:-"?"}
    [ "$SCH" = "$expect_sch" ] \
        && ok "Q${qid} (${label}): sch=${SCH} ✓" \
        || fail "Q${qid} (${label}): 期望 sch=${expect_sch}, 实际 sch=${SCH}"
}

check_queue 0  0 "VIP 上传 SP (80% cap)"
check_queue 1  0 "游戏 上传 SP (10% cap, min 5M)"
check_queue 31 2 "限速 上传 WRR (CS1)"
check_queue 32 1 "VIP 下载 SP (80% cap)"
check_queue 33 1 "游戏 下载 SP (10% cap, min 5M)"
check_queue 62 1 "本地 LAN SP (不限速)"
check_queue 63 3 "限速 下载 WRR (CS1)"

if [ -f "$QDMA/qdma_txq62" ]; then
    Q62_MAX_EN="$(awk '$1 == "max" { print $2; exit }' "$QDMA/qdma_txq62" 2>/dev/null)"
    if [ "${Q62_MAX_EN:-0}" = "0" ]; then
        ok "Q62 (本地 LAN SP): max_en=0 不限速 ✓"
    else
        fail "Q62 (本地 LAN SP): 期望 max_en=0 不限速, 实际 max_en=${Q62_MAX_EN}"
    fi
fi

# ── Q0/Q32 (80%) 与 Q1/Q33 (10%, 保底 5M) 防饿死上限验证 ──
# 匹配 hnat_debugfs.c 7-bit mantissa 量化规则: while (rate > 127) { rate /= 10; exp++; }
quantize_qdma_rate() {
    local rate="$1" exp=0
    while [ "$rate" -gt 127 ]; do
        rate=$((rate / 10))
        exp=$((exp + 1))
    done
    while [ "$exp" -gt 0 ]; do
        rate=$((rate * 10))
        exp=$((exp - 1))
    done
    echo "$rate"
}

check_sp_cap() {
    local qid="$1" expect_kbps="$2" label="$3"
    local F="$QDMA/qdma_txq${qid}"
    [ -f "$F" ] || return 0
    local max_line max_en max_rate q_expect
    max_line="$(awk '$1 == "max" { print $2, $3 }' "$F" 2>/dev/null)"
    max_en="${max_line%% *}"; max_en="${max_en:-0}"
    max_rate="${max_line#* }"; [ "$max_rate" = "$max_line" ] && max_rate=0
    q_expect="$(quantize_qdma_rate "$expect_kbps")"
    if [ "$max_en" = "1" ] && [ "$max_rate" -eq "$q_expect" ] 2>/dev/null; then
        ok "Q${qid} (${label}): max_rate=${max_rate}kbps (期望量化=${q_expect}kbps, 原始=${expect_kbps}kbps) ✓"
    else
        fail "Q${qid} (${label}): 期望 max_en=1 rate=${q_expect}kbps (原始=${expect_kbps}kbps), 实际 en=${max_en} rate=${max_rate}kbps"
    fi
}

CFG_DL="$(uci -q get eqos.config.download 2>/dev/null | sed 's/^[ 	]*//; s/[ 	]*$//')"
CFG_UP="$(uci -q get eqos.config.upload 2>/dev/null | sed 's/^[ 	]*//; s/[ 	]*$//')"
case "$CFG_UP" in ""|*[!0-9]*) CFG_UP=0 ;; esac
case "$CFG_DL" in ""|*[!0-9]*) CFG_DL=0 ;; esac
CFG_UP="$(printf '%s' "$CFG_UP" | sed 's/^0*\([0-9]\)/\1/')"
CFG_DL="$(printf '%s' "$CFG_DL" | sed 's/^0*\([0-9]\)/\1/')"
if [ "$CFG_UP" -gt 0 ]; then
    EXP_UP_TOT=$((CFG_UP * 1000))
    EXP_VIP_UP=$((CFG_UP * 800))
    EXP_GAME_UP=$((CFG_UP * 100))
    [ "$EXP_GAME_UP" -lt 5000 ] && EXP_GAME_UP=5000
    [ "$EXP_GAME_UP" -gt "$EXP_UP_TOT" ] && EXP_GAME_UP="$EXP_UP_TOT"
    check_sp_cap 0 "$EXP_VIP_UP" "VIP 上传 80% 上限"
    check_sp_cap 1 "$EXP_GAME_UP" "游戏 上传 10% 上限"
fi
if [ "$CFG_DL" -gt 0 ]; then
    EXP_DL_TOT=$((CFG_DL * 1000))
    EXP_VIP_DL=$((CFG_DL * 800))
    EXP_GAME_DL=$((CFG_DL * 100))
    [ "$EXP_GAME_DL" -lt 5000 ] && EXP_GAME_DL=5000
    [ "$EXP_GAME_DL" -gt "$EXP_DL_TOT" ] && EXP_GAME_DL="$EXP_DL_TOT"
    check_sp_cap 32 "$EXP_VIP_DL" "VIP 下载 80% 上限"
    check_sp_cap 33 "$EXP_GAME_DL" "游戏 下载 10% 上限"
fi

# ── Q31/Q63 硬件 max_rate shaper 验证 ──
RL_MAX_FILE="${EQOS_RL_MAX_FILE:-/tmp/rl_max_rates}"
if [ -f "$RL_MAX_FILE" ]; then
    read RL_MAX_DL RL_MAX_UP < "$RL_MAX_FILE" 2>/dev/null
    RL_MAX_DL=${RL_MAX_DL:-0}; RL_MAX_UP=${RL_MAX_UP:-0}
    info "限速状态文件: max_dl=${RL_MAX_DL}kbps  max_up=${RL_MAX_UP}kbps"

    # 读取 Q31/Q63 当前 max_rate（qdma_txq 表格行格式: "max <en> <rate> <weight>"）
    Q31_MAX="$(awk '$1 == "max" { print $2, $3 }' "$QDMA/qdma_txq31" 2>/dev/null)"
    Q31_MAX_EN=${Q31_MAX%% *}; Q31_MAX_EN=${Q31_MAX_EN:-0}
    Q31_MAX_RATE=${Q31_MAX#* }; [ "$Q31_MAX_RATE" = "$Q31_MAX" ] && Q31_MAX_RATE=0
    Q63_MAX="$(awk '$1 == "max" { print $2, $3 }' "$QDMA/qdma_txq63" 2>/dev/null)"
    Q63_MAX_EN=${Q63_MAX%% *}; Q63_MAX_EN=${Q63_MAX_EN:-0}
    Q63_MAX_RATE=${Q63_MAX#* }; [ "$Q63_MAX_RATE" = "$Q63_MAX" ] && Q63_MAX_RATE=0

    if [ "${RL_MAX_UP:-0}" -gt 0 ]; then
        if [ "${Q31_MAX_EN:-0}" = "1" ]; then
            if [ -n "$Q31_MAX_RATE" ] && [ "$Q31_MAX_RATE" -ge "$RL_MAX_UP" ] 2>/dev/null; then
                ok "Q31 max_rate shaper 已启用，rate=${Q31_MAX_RATE}kbps ≥ max_up=${RL_MAX_UP}kbps ✓"
            else
                fail "Q31 max_rate shaper 已启用但 rate=${Q31_MAX_RATE}kbps < 期望 max_up=${RL_MAX_UP}kbps"
            fi
        else
            fail "Q31 max_rate shaper 未启用，但 rl_max_file 中 max_up=${RL_MAX_UP}kbps"
        fi
    else
        info "无上传限速设备，Q31 max_rate shaper 应为禁用"
    fi

    if [ "${RL_MAX_DL:-0}" -gt 0 ]; then
        if [ "${Q63_MAX_EN:-0}" = "1" ]; then
            if [ -n "$Q63_MAX_RATE" ] && [ "$Q63_MAX_RATE" -ge "$RL_MAX_DL" ] 2>/dev/null; then
                ok "Q63 max_rate shaper 已启用，rate=${Q63_MAX_RATE}kbps ≥ max_dl=${RL_MAX_DL}kbps ✓"
            else
                fail "Q63 max_rate shaper 已启用但 rate=${Q63_MAX_RATE}kbps < 期望 max_dl=${RL_MAX_DL}kbps"
            fi
        else
            fail "Q63 max_rate shaper 未启用，但 rl_max_file 中 max_dl=${RL_MAX_DL}kbps"
        fi
    else
        info "无下载限速设备，Q63 max_rate shaper 应为禁用"
    fi
else
    info "限速状态文件不存在（无限速设备配置，或 eqos 未启动）"
    info "Q31/Q63 max_rate shaper 应处于禁用状态"
fi

# Q2-29/Q34-61 调度器抽查（无条件）
# 新架构：start_queues 始终将这些队列绑定到 sch2/sch3，Q62 保留在 sch1 作本地不限速队列，
# 无论 smarthqos 是否开启。smarthqos 只决定是否有 per-device HNAT 条目。
info "验证 WRR 普通槽 Q2-29 → sch2，Q34-61 → sch3（无条件）"
for q in 2 5 15 29; do
    check_queue $q 2 "WRR 普通槽 上传 Q${q}"
done
for q in 34 40 55 61; do
    check_queue $q 3 "WRR 普通槽 下载 Q${q}"
done

SMART_ENABLED=$(uci -q get eqos.config.smarthqos 2>/dev/null)
if [ "${SMART_ENABLED:-0}" = "1" ]; then
    info "smarthqos=ON：eqos-dhcp.sh 为 DHCP 普通设备直接安装 DSCP/MAC mark 规则，HNAT 条目应分布在 Q2-29/Q34-61"
else
    info "smarthqos=OFF：无 per-device HNAT 条目，但队列调度器已正确初始化"
fi

# ─────────────────────────────────────────────────────
sep
echo "【3】iptables eqos 链静态规则验证"
echo "  FORWARD 跳转至 eqos 链，规则以当前内核结果为准"
sep

check_forward_rule() {
    local desc="$1"
    shift
    if iptables -t mangle -C eqos "$@" 2>/dev/null; then
        ok "eqos: $desc"
    else
        fail "eqos 规则缺失: $desc"
    fi
}

if iptables -t mangle -C FORWARD -j eqos 2>/dev/null; then
    ok "FORWARD 跳转到 eqos"
else
    fail "FORWARD 缺少 eqos 跳转"
fi

check_forward_rule "109.x 游戏上传 UDP (Plan B) → DSCP=1" \
    -s 192.168.109.0/24 -p udp -j DSCP --set-dscp 1
check_forward_rule "109.x 游戏下载 UDP (Plan B) → DSCP=33" \
    -d 192.168.109.0/24 -p udp -j DSCP --set-dscp 33

GAME_EXCL_RAW="$(uci -q get eqos.config.game_udp_exclude_ports 2>/dev/null || echo '443 80')"
case "$(printf '%s' "$GAME_EXCL_RAW" | sed 's/^[ 	]*//; s/[ 	]*$//' | tr 'A-Z' 'a-z')" in
    none) GAME_EXCL_RAW="" ;;
esac
for excl_port in $(printf '%s\n' "$GAME_EXCL_RAW" | tr ',' ' '); do
    case "$excl_port" in
        ""|*[!0-9]*) continue ;;
    esac
    [ "$excl_port" -ge 1 ] && [ "$excl_port" -le 65535 ] || continue
    check_forward_rule "109.x 排除端口 UDP dport=${excl_port} → WRR DSCP=2" \
        -s 192.168.109.0/24 -p udp --dport "$excl_port" -j DSCP --set-dscp 2
    check_forward_rule "109.x 排除端口 UDP sport=${excl_port} → WRR DSCP=34" \
        -d 192.168.109.0/24 -p udp --sport "$excl_port" -j DSCP --set-dscp 34
done

check_forward_rule "静态VIP 上传 u32 → DSCP=0" \
    -s 192.168.0.0/16 \
    -m u32 --u32 "0xc&0xff00=0x6e00:0x7700 && 0xc&0xff=0x0a:0x27" \
    -j DSCP --set-dscp 0
check_forward_rule "静态VIP 下载 u32 → DSCP=32" \
    -d 192.168.0.0/16 \
    -m u32 --u32 "0x10&0xff00=0x6e00:0x7700 && 0x10&0xff=0x0a:0x27" \
    -j DSCP --set-dscp 32

RL_FORWARD_COUNT=0
EXPECT_RL_UP=0
EXPECT_RL_DN=0
UCI_RL_LOADED=0
check_rate_limit_forward_override() {
    local cfg="$1"
    local ip dl up enabled comment comment_norm

    config_get_bool enabled "$cfg" enabled 1
    [ "$enabled" = 1 ] || return 0
    config_get comment "$cfg" comment
    comment_norm="$(printf '%s' "$comment" | sed 's/^[ 	]*//; s/[ 	]*$//' | tr 'A-Z' 'a-z')"
    case "$comment_norm" in vip|64) return 0 ;; esac
    config_get ip "$cfg" ip
    config_get dl "$cfg" download 0
    config_get up "$cfg" upload 0
    ip="$(printf '%s' "$ip" | sed 's/^[ 	]*//; s/[ 	]*$//')"
    dl="$(printf '%s' "$dl" | sed 's/^[ 	]*//; s/[ 	]*$//')"
    up="$(printf '%s' "$up" | sed 's/^[ 	]*//; s/[ 	]*$//')"
    [ -n "$ip" ] || return 0
    case "${dl:-0}" in *[!0-9]*) dl=0 ;; esac
    case "${up:-0}" in *[!0-9]*) up=0 ;; esac
    dl="$(printf '%s' "${dl:-0}" | sed 's/^0*\([0-9]\)/\1/')"
    up="$(printf '%s' "${up:-0}" | sed 's/^0*\([0-9]\)/\1/')"
    [ "${dl:-0}" -gt 0 ] || [ "${up:-0}" -gt 0 ] || return 0

    RL_FORWARD_COUNT=$((RL_FORWARD_COUNT + 1))
    if [ "${up:-0}" -gt 0 ]; then
        EXPECT_RL_UP=$((EXPECT_RL_UP + 1))
        check_forward_rule "限速最终覆盖 上传 ${ip} → DSCP=31" \
            -s "$ip" -j DSCP --set-dscp 31
    else
        info "单向限速 ${ip}: 上传=0（走 per-user WRR 槽，不进 Q31）"
    fi
    if [ "${dl:-0}" -gt 0 ]; then
        EXPECT_RL_DN=$((EXPECT_RL_DN + 1))
        check_forward_rule "限速最终覆盖 下载 ${ip} → DSCP=63" \
            -d "$ip" -j DSCP --set-dscp 63
    else
        info "单向限速 ${ip}: 下载=0（走 per-user WRR 槽，不进 Q63）"
    fi
}

if [ -r /lib/functions.sh ]; then
    . /lib/functions.sh
    config_load eqos
    UCI_RL_LOADED=1
    config_foreach check_rate_limit_forward_override device
    [ "$RL_FORWARD_COUNT" -gt 0 ] \
        && ok "限速设备 eqos 最终覆盖规则已检查：${RL_FORWARD_COUNT} 个设备（上传限速=${EXPECT_RL_UP}，下载限速=${EXPECT_RL_DN}）" \
        || info "未配置限速设备，跳过 eqos 最终覆盖检查"
else
    info "/lib/functions.sh 不存在，跳过限速设备 eqos 最终覆盖检查"
fi

# ─────────────────────────────────────────────────────
sep
echo "【4】iptables eqos 链 per-device 规则清单"
sep

echo "  eqos 链中的 DSCP 规则:"
iptables -t mangle -L eqos -v -n 2>/dev/null | grep DSCP | while read line; do
    DSCP=$(echo "$line" | grep -oE 'set 0x[0-9a-f]+' | awk '{print $2}')
    VAL=$(printf "%d" "$DSCP" 2>/dev/null)
    case "$VAL" in
        0)  TAG="VIP 上传 → Q0 SP EF" ;;
        32) TAG="VIP 下载 → Q32 SP EF" ;;
        31) TAG="限速 上传 → Q31 WRR CS1" ;;
        63) TAG="限速 下载 → Q63 WRR CS1" ;;
        1)  TAG="游戏上传 → Q1 SP EF" ;;
        33) TAG="游戏下载 → Q33 SP EF" ;;
        62) TAG="本地 LAN → Q62 SP 不限速" ;;
        *)
            if [ "$VAL" -ge 2 ] && [ "$VAL" -le 29 ] 2>/dev/null; then
                TAG="WRR 普通槽 上传 Q${VAL} WRR BE"
            elif [ "$VAL" -ge 34 ] && [ "$VAL" -le 61 ] 2>/dev/null; then
                TAG="WRR 普通槽 下载 Q${VAL} WRR BE"
            else
                TAG="未知 DSCP=${VAL}"
            fi ;;
    esac
    PKTS=$(echo "$line" | awk '{print $1}')
    echo "    DSCP=${VAL} (${TAG})  pkts=${PKTS}"
done

# ─────────────────────────────────────────────────────
sep
echo "【5】HNAT 条目 qid 分布统计"
sep

HNAT_FILE="$HNAT_DBG/hnat_entry"
if [ ! -f "$HNAT_FILE" ]; then
    info "hnat_entry 不存在，跳过"
else
    # 用 wc -l 代替 grep -c，避免 grep -c 无匹配时 exit=1 触发 || echo 0
    # 造成变量含 "0\n0"（两个0，中间换行），引发格式错乱
    TOTAL_ALL=$(grep -c "=>" "$HNAT_FILE" 2>/dev/null | tr -d ' \n'; echo)
    TOTAL_ALL=${TOTAL_ALL:-0}
    TOTAL=$(grep "state=BIND" "$HNAT_FILE" 2>/dev/null | wc -l | tr -d ' \n')
    TOTAL=${TOTAL:-0}
    info "HNAT 条目: 全部=$TOTAL_ALL（含UNBIND），BIND活跃=$TOTAL"
    echo ""
    echo "  ╔══════════════════════════════════════════════════════════════════╗"
    echo "  ║                《四类队列分布总览》                               ║"
    echo "  ╠══════════════════╦═══════════╦══════════════════════════╦══════╣"
    echo "  ║ 类别             ║ 队列      ║ 用途                     ║ 条目 ║"
    echo "  ╠══════════════════╬═══════════╬══════════════════════════╬══════╣"

    # hnat_entry 格式: ...info2=0xHEXVAL...  qid 在 bits 0-6
    # shell 算术做 hex→dec，避免依赖 awk strtonum
    _qids=$(grep "state=BIND" "$HNAT_FILE" 2>/dev/null | \
        grep -oE 'info2=0x[0-9a-fA-F]+' | \
        sed 's/info2=0x//' | \
        while read hex; do
            val=$(( 0x$hex & 0x7f ))
            echo "$val"
        done)

    # NF 守卫：跳过空行（_qids 为空时 echo "" 会产生一条空记录）
    # set -- 赋值位置参数，ash 兼容，代替 <<< here-string
    set -- $(echo "$_qids" | awk '
    NF {
        qid = $1 + 0
        if      (qid == 0)               c0++
        else if (qid == 1)               c1++
        else if (qid >= 2  && qid <= 29) cup++
        else if (qid == 31)              c31++
        else if (qid == 32)              c32++
        else if (qid == 33)              c33++
        else if (qid >= 34 && qid <= 61) cdn++
        else if (qid == 62)              c62++
        else if (qid == 63)              c63++
        else                             unk++
    }
    END { printf "%d %d %d %d %d %d %d %d %d %d\n",
            c0+0,c32+0,c1+0,c33+0,cup+0,cdn+0,c31+0,c63+0,c62+0,unk+0 }')
    C0=${1:-0}; C32=${2:-0}; C1=${3:-0}; C33=${4:-0}
    CNT_UP=${5:-0}; CNT_DN=${6:-0}
    C31=${7:-0}; C63=${8:-0}; C62=${9:-0}; UNK=${10:-0}

    printf "  ║ %-16s ║ %-9s ║ %-24s ║ %4d ║\n" "VIP" "Q0"  "VIP 上传 SP EF"  "$C0"
    printf "  ║ %-16s ║ %-9s ║ %-24s ║ %4d ║\n" ""   "Q32" "VIP 下载 SP EF"  "$C32"
    echo "  ╠══════════════════╬═══════════╬══════════════════════════╬══════╣"
    printf "  ║ %-16s ║ %-9s ║ %-24s ║ %4d ║\n" "游戏(109.x)" "Q1"  "游戏上传 109 UDP Plan B" "$C1"
    printf "  ║ %-16s ║ %-9s ║ %-24s ║ %4d ║\n" ""             "Q33" "游戏下载 109 UDP Plan B" "$C33"
    echo "  ╠══════════════════╬═══════════╬══════════════════════════╬══════╣"
    printf "  ║ %-16s ║ %-9s ║ %-24s ║ %4d ║\n" "WRR普通" "Q2-29"  "WRR 普通上传 BE" "$CNT_UP"
    printf "  ║ %-16s ║ %-9s ║ %-24s ║ %4d ║\n" ""       "Q34-61" "WRR 普通下载 BE" "$CNT_DN"
    echo "  ╠══════════════════╬═══════════╬══════════════════════════╬══════╣"
    printf "  ║ %-16s ║ %-9s ║ %-24s ║ %4d ║\n" "本地LAN" "Q62" "本地 LAN SP 不限速" "$C62"
    echo "  ╠══════════════════╬═══════════╬══════════════════════════╬══════╣"
    printf "  ║ %-16s ║ %-9s ║ %-24s ║ %4d ║\n" "限速" "Q31" "限速上传 WRR CS1" "$C31"
    printf "  ║ %-16s ║ %-9s ║ %-24s ║ %4d ║\n" ""     "Q63" "限速下载 WRR CS1" "$C63"
    echo "  ╠══════════════════╬═══════════╬══════════════════════════╬══════╣"

    VIP_T=$((C0  + C32)); GAME_T=$((C1 + C33))
    WRR_T=$((CNT_UP + CNT_DN)); RATE_T=$((C31 + C63))
    printf "  ║ %-16s ║ %-9s ║ VIP=%-3d 游戏=%-3d WRR=%-3d 本地=%-3d 限速=%-3d ║\n" \
        "分类合计" "总=$TOTAL" "$VIP_T" "$GAME_T" "$WRR_T" "$C62" "$RATE_T"
    if [ "${UNK:-0}" -ne 0 ]; then
        printf "  ║ %-16s ║ %-9s ║ %-24s ║ %4d ║\n" "⚠️ 未分类" "(其他qid)" "保留或越界qid" "$UNK"
    fi
    echo "  ╚══════════════════╩═══════════╩══════════════════════════╩══════╝"

    # ── 分项展开：WRR per-slot 分布 ──
    echo ""
    echo "  ┌── WRR 普通上传槽位分布（Q2-Q29，per-user）"
    UP_SLOTS=$(echo "$_qids" | awk '$1>=2 && $1<=29 {print $1}' | sort -n | uniq -c)
    if [ -n "$UP_SLOTS" ]; then
        echo "$UP_SLOTS" | while read cnt q; do
            printf "  │  Q%-2d: %3d\n" "$q" "$cnt"
        done
    else
        echo "  │  (无上传条目)"
    fi
    echo "  └──"

    echo ""
    echo "  ┌── WRR 普通下载槽位分布（Q34-Q61，per-user）"
    DN_SLOTS=$(echo "$_qids" | awk '$1>=34 && $1<=61 {print $1}' | sort -n | uniq -c)
    if [ -n "$DN_SLOTS" ]; then
        echo "$DN_SLOTS" | while read cnt q; do
            printf "  │  Q%-2d: %3d\n" "$q" "$cnt"
        done
    else
        echo "  │  (无下载条目)"
    fi
    echo "  └──"


    # ── 限速队列健康检查（硬件 max_rate shaper 版）──
    echo ""
    sep
    echo "  《限速队列健康检查》"
    sep

    # 1. 检查 eqos 链中 DSCP=31/63 规则数（支持单向限速：分别核对上传/下载方向）
    RL_RULES_UP=$(iptables -t mangle -L eqos -n 2>/dev/null | grep -c 'DSCP set 0x1f')
    RL_RULES_DN=$(iptables -t mangle -L eqos -n 2>/dev/null | grep -c 'DSCP set 0x3f')
    RL_RULES_UP=$(echo "$RL_RULES_UP" | tr -d '\n\r'); RL_RULES_UP=${RL_RULES_UP:-0}
    RL_RULES_DN=$(echo "$RL_RULES_DN" | tr -d '\n\r'); RL_RULES_DN=${RL_RULES_DN:-0}

    if [ "$UCI_RL_LOADED" = 1 ]; then
        if [ "$RL_RULES_UP" -eq "$EXPECT_RL_UP" ] && [ "$RL_RULES_DN" -eq "$EXPECT_RL_DN" ]; then
            if [ "$RL_RULES_UP" -eq 0 ] && [ "$RL_RULES_DN" -eq 0 ]; then
                info "eqos 链无限速规则（无限速设备配置）"
            else
                ok "eqos 链限速规则与配置一致：DSCP=31 ($RL_RULES_UP/$EXPECT_RL_UP 条)，DSCP=63 ($RL_RULES_DN/$EXPECT_RL_DN 条)"
            fi
        else
            fail "eqos 链限速规则与配置不一致：DSCP=31 实际=$RL_RULES_UP 期望=$EXPECT_RL_UP，DSCP=63 实际=$RL_RULES_DN 期望=$EXPECT_RL_DN"
        fi
    elif [ "$RL_RULES_UP" -gt 0 ] || [ "$RL_RULES_DN" -gt 0 ]; then
        ok "eqos 链已安装限速规则：DSCP=31=$RL_RULES_UP 条，DSCP=63=$RL_RULES_DN 条（允许单向限速）"
    else
        info "eqos 链无限速规则（无限速设备配置）"
    fi

    # 2. 验证 rl_max_file 状态与限速规则一致性（兼容单向限速）
    RL_MAX_FILE="${EQOS_RL_MAX_FILE:-/tmp/rl_max_rates}"
    if [ -f "$RL_MAX_FILE" ]; then
        read CHK_DL CHK_UP < "$RL_MAX_FILE" 2>/dev/null
        CHK_DL=${CHK_DL:-0}; CHK_UP=${CHK_UP:-0}
        info "rl_max_file: max_dl=${CHK_DL}kbps  max_up=${CHK_UP}kbps"
        if { [ "$RL_RULES_UP" -gt 0 ] && [ "$CHK_UP" -eq 0 ]; } ||
           { [ "$RL_RULES_DN" -gt 0 ] && [ "$CHK_DL" -eq 0 ]; }; then
            fail "有限速规则但 rl_max_file 对应方向速率为 0（up_rules=$RL_RULES_UP max_up=$CHK_UP dn_rules=$RL_RULES_DN max_dl=$CHK_DL）"
        elif [ "$RL_RULES_UP" -gt 0 ] || [ "$RL_RULES_DN" -gt 0 ]; then
            ok "rl_max_file 与 eqos 限速规则一致（max_dl=${CHK_DL}k max_up=${CHK_UP}k）"
        fi
    else
        [ "$RL_RULES_UP" -gt 0 ] || [ "$RL_RULES_DN" -gt 0 ] \
            && fail "eqos 链有限速规则但 rl_max_file 不存在 — max_rate shaper 状态丢失" \
            || info "rl_max_file 不存在（无限速设备或 eqos 未启动）"
    fi

    # 3. Q31/Q63 HNAT 条目数报告
    [ "$C31" -gt 0 ] || [ "$C63" -gt 0 ] \
        && info "Q31/Q63 HNAT 条目：上传=$C31 下载=$C63（限速设备已建 HNAT 表）" \
        || info "Q31/Q63 无 HNAT 条目（限速设备未通信或 HNAT 未建表）"

    # 4. Q31/Q63 条目分布提示（单向限速场景允许单侧为 0）
    if [ "$C31" -gt 0 ] && [ "$C63" -gt 0 ]; then
        DIFF=$(( C31 - C63 ))
        [ "$DIFF" -lt 0 ] && DIFF=$(( 0 - DIFF ))
        info "Q31/Q63 双向均有活跃条目（上传=$C31 下载=$C63 差值=$DIFF）"
    fi
fi

# ─────────────────────────────────────────────────────
sep
echo "【6】全部 QDMA 队列包计数（当前快照）"
sep
echo "  上传 Q0-Q31:"
echo "  QID   | 类别   | 用途                       | sch | 包数       | 丢包"
echo "  ------|--------|----------------------------|-----|------------|-----"
for q in $(seq 0 31); do
    F="$QDMA/qdma_txq${q}"
    [ -f "$F" ] || continue
    PKTS=$(grep -i "packet count" "$F" | awk '{print $NF}'); PKTS=${PKTS:-0}
    DROP=$(grep -i "drop"         "$F" | awk '{print $NF}'); DROP=${DROP:-0}
    SCH=$(grep -i 'scheduler:' "$F" | grep -oE '[0-9]+' | head -1); SCH=${SCH:-"?"}
    case $q in
        0)  CAT="VIP";  LBL="VIP 上传 SP EF"              ;;
        1)  CAT="游戏"; LBL="游戏 109 UDP 上传 SP EF"   ;;
        30) CAT="保留"; LBL="保留 上传 WRR (sch2)"       ;;
        31) CAT="限速"; LBL="限速设备 上传 WRR CS1(共享)" ;;
        *)  CAT="WRR";  LBL="WRR 普通上传 BE"             ;;
    esac
    [ "$PKTS" != "0" ] && FLAG="◀" || FLAG=""
    printf "  Q%-4s | %-6s | %-26s | %-3s | %-10s | %s %s\n" \
        "$q" "$CAT" "$LBL" "$SCH" "$PKTS" "$DROP" "$FLAG"
done

echo ""
echo "  下载 Q32-Q63:"
echo "  QID   | 类别   | 用途                       | sch | 包数       | 丢包"
echo "  ------|--------|----------------------------|-----|------------|-----"
for q in $(seq 32 63); do
    F="$QDMA/qdma_txq${q}"
    [ -f "$F" ] || continue
    PKTS=$(grep -i "packet count" "$F" | awk '{print $NF}'); PKTS=${PKTS:-0}
    DROP=$(grep -i "drop"         "$F" | awk '{print $NF}'); DROP=${DROP:-0}
    SCH=$(grep -i 'scheduler:' "$F" | grep -oE '[0-9]+' | head -1); SCH=${SCH:-"?"}
    case $q in
        32) CAT="VIP";  LBL="VIP 下载 SP EF"              ;;
        33) CAT="游戏"; LBL="游戏 109 UDP 下载 SP EF"   ;;
        62) CAT="本地"; LBL="本地 LAN SP 不限速(sch1)"   ;;
        63) CAT="限速"; LBL="限速设备 下载 WRR CS1(共享)" ;;
        *)  CAT="WRR";  LBL="WRR 普通下载 BE"             ;;
    esac
    [ "$PKTS" != "0" ] && FLAG="◀" || FLAG=""
    printf "  Q%-4s | %-6s | %-26s | %-3s | %-10s | %s %s\n" \
        "$q" "$CAT" "$LBL" "$SCH" "$PKTS" "$DROP" "$FLAG"
done


# ─────────────────────────────────────────────────────
sep
echo "【7】实时队列速率采样（3秒间隔）"
sep

# ── iptables 包计数器速率采样（不受 QDMA MIB 重置影响）──────
# iptables 计数器只在链被 flush（eqos stop）时归零，远比 QDMA MIB 稳定。
# HNAT CPU 路径下（BIND=0）计数完整；HNAT BIND 激活时会偏低但仍有参考价值。

_ipt() {
    # 读取指定链中匹配 pattern 的规则包计数之和
    iptables -t mangle -L "$1" -n -v -x 2>/dev/null | \
        grep "$2" | awk '{s+=$1} END{print s+0}'
}
# eqos + eqos_dhcp 上传 WRR 槽：DSCP 2-29 (0x02..0x1d)，排除默认 0.0.0.0/0、VIP(0x00)、游戏(0x01)、限速(0x1f)
_eq_up() {
    {
        iptables -t mangle -L eqos -n -v -x 2>/dev/null
        iptables -t mangle -L eqos_dhcp -n -v -x 2>/dev/null
    } | awk '$1 ~ /^[0-9]+$/ && $8 != "0.0.0.0/0" && /DSCP set 0x(0[2-9a-f]|1[0-9a-d])($|[[:space:]])/ { s += $1 } END { print s + 0 }'
}
# eqos + eqos_dhcp 下载 WRR 槽：DSCP 34-61 (0x22..0x3d)，排除默认 0.0.0.0/0、VIP(0x20)、游戏(0x21)、本地(0x3e)、限速(0x3f)
_eq_dn() {
    {
        iptables -t mangle -L eqos -n -v -x 2>/dev/null
        iptables -t mangle -L eqos_dhcp -n -v -x 2>/dev/null
    } | awk '$1 ~ /^[0-9]+$/ && $9 != "0.0.0.0/0" && /DSCP set 0x(2[2-9a-f]|3[0-9a-d])($|[[:space:]])/ { s += $1 } END { print s + 0 }'
}

# 第一次采样
A_0=$(_ipt  eqos "DSCP set 0x00")   # VIP 上传  (DSCP=0)
A_32=$(_ipt eqos "DSCP set 0x20")   # VIP 下载  (DSCP=32=0x20)
A_1=$(_ipt  eqos "DSCP set 0x01")   # 游戏 上传 (DSCP=1)
A_33=$(_ipt eqos "DSCP set 0x21")   # 游戏 下载 (DSCP=33=0x21)
A_UP=$(_eq_up)                          # WRR 普通上传
A_DN=$(_eq_dn)                          # WRR 普通下载
A_31=$(_ipt eqos "DSCP set 0x1f")      # 限速 上传 (DSCP=31=0x1f)
A_63=$(_ipt eqos "DSCP set 0x3f")      # 限速 下载 (DSCP=63=0x3f)

sleep "${VERIFY_SAMPLE_SLEEP:-3}"

# 第二次采样
B_0=$(_ipt  eqos "DSCP set 0x00")
B_32=$(_ipt eqos "DSCP set 0x20")
B_1=$(_ipt  eqos "DSCP set 0x01")
B_33=$(_ipt eqos "DSCP set 0x21")
B_UP=$(_eq_up)
B_DN=$(_eq_dn)
B_31=$(_ipt eqos "DSCP set 0x1f")
B_63=$(_ipt eqos "DSCP set 0x3f")

# pps 计算；负值（链被 flush）→ 显示 0
_pps() {
    local d=$(( ${2:-0} - ${1:-0} ))
    [ "$d" -lt 0 ] && d=0
    echo $(( d / 3 ))
}

echo "  队列        | 期望流量               | pps（包/秒）"
echo "  ------------|------------------------|-------------"
printf "  Q0  (SP EF) | VIP 上传               | %s\n" "$(_pps $A_0  $B_0)"
printf "  Q1  (SP EF) | 游戏 上传 109 UDP Plan B | %s\n" "$(_pps $A_1  $B_1)"
printf "  Q2-29(WRR)  | smarthqos 上传 BE      | %s\n" "$(_pps $A_UP $B_UP)"
printf "  Q31 (WRR)   | 限速设备 上传 CS1      | %s\n" "$(_pps $A_31 $B_31)"
printf "  Q32 (SP EF) | VIP 下载               | %s\n" "$(_pps $A_32 $B_32)"
printf "  Q33 (SP EF) | 游戏 下载 109 UDP Plan B | %s\n" "$(_pps $A_33 $B_33)"
printf "  Q34-61(WRR) | smarthqos 下载 BE      | %s\n" "$(_pps $A_DN $B_DN)"
printf "  Q63 (WRR)   | 限速设备 下载 CS1      | %s\n" "$(_pps $A_63 $B_63)"

echo ""
echo "  ◀ 基于 iptables 包计数差值（每3秒）"
echo "  期望正常运行: Q0>0 或 Q32>0 (有VIP流量时)"
echo "               Q1>0 或 Q33>0 (有109.x UDP游戏流量时)"
echo "               Q31/Q63 仅限速设备有流量时非零"



# ─────────────────────────────────────────────────────
sep
echo "【8】eqos-dhcp.sh 兼容性检查"
sep

# DHCP 设备使用确定性哈希。子链仅允许普通 WRR 槽。
WRR_RULES=$(iptables -t mangle -L eqos_dhcp -n 2>/dev/null | grep "DSCP set 0x" |
    grep -oE 'set 0x[0-9a-f]+' | while read -r target hex; do printf '%d\n' "$hex"; done)
if [ -n "$WRR_RULES" ]; then
    BAD_WRR=$(echo "$WRR_RULES" | awk '!($1 >= 2 && $1 <= 29) && !($1 >= 34 && $1 <= 61) {bad++} END {print bad+0}')
    [ "$BAD_WRR" -eq 0 ] && ok "DHCP 队列均在 WRR 范围 (Q2-29 / Q34-61)" || fail "DHCP 发现 $BAD_WRR 条越界规则"
else
    info "eqos_dhcp 当前无 WRR 规则"
fi

# ─────────────────────────────────────────────────────
sep
echo "【汇总】"
sep
TOTAL=$((PASS + FAIL))
echo "  通过: $PASS / $TOTAL"
echo "  失败: $FAIL / $TOTAL"
[ "$FAIL" -eq 0 ] \
    && echo "  本次检查全部通过" \
    || echo "  ⚠️  存在 $FAIL 项异常，请对照上方输出排查"
echo ""
[ "$FAIL" -eq 0 ]
