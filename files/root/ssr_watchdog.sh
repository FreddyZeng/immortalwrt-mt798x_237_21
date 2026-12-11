#!/bin/sh

# === 配置区域 ===
# 基础网络检测目标
BASE_PING_HOST="119.29.29.29"

# 目标检测配置
HOST="www.google.com"
PORT="80"
TIMEOUT="5"    # 超时时间 5秒
TYPE="1"       # 重试次数（ssr-check 第4参数为重试次数，是否走代理由 nat OUTPUT _SS_SPEC_RULE_ 决定）
MAX_FAIL="5"   # 【保持原设】SSR检测最大失败次数恢复为 5
# ================

# === 步骤 1: 基础网络连通性检查 ===
# 逻辑：检测 119.29.29.29，发送 3 个包 (-c 3)
# 如果 3 个包全部丢失 (Ping不通)，脚本直接退出，不执行后续操作。
if ! ping -c 3 -W 5 $BASE_PING_HOST > /dev/null 2>&1; then
    # 可以在这里加日志，或者直接退出
    # echo "Network down, skipping SSR check."
    exit 0
fi

GLOBAL_SRV="$(uci -q get 'shadowsocksr.@global[0].global_server')"
if [ -z "$GLOBAL_SRV" ] || [ "$GLOBAL_SRV" = "nil" ]; then
    exit 0
fi

# === 步骤 2: SSR 代理可用性检查 ===
# 只有 119.29.29.29 能 Ping 通，才会走到这里

# A failed table read gives no evidence about chain membership.
read_chain() {
    local rules rc
    rules="$(iptables -w 5 -t nat -S "$1" 2>/dev/null)" || {
        rc=$?
        logger -t ssr-watchdog "phase=query chain=$1 rc=$rc recovery=skipped"
        exit "$rc"
    }
    RULES="$rules"
}

FAIL_COUNT=0
read_chain PREROUTING
if ! printf '%s\n' "$RULES" | grep -q 'SS_SPEC_WAN_AC'; then
    reason=missing_chain
else
    read_chain OUTPUT
    printf '%s\n' "$RULES" | grep -q '_SS_SPEC_RULE_' || exit 0
    reason=probe_failed
    while [ "$FAIL_COUNT" -lt "$MAX_FAIL" ]; do
        /usr/bin/ssr-check "$HOST" "$PORT" "$TIMEOUT" "$TYPE" && exit 0
        FAIL_COUNT=$((FAIL_COUNT + 1))
        [ "$FAIL_COUNT" -ge "$MAX_FAIL" ] || sleep 2
    done
fi

echo "[$(date)] SSR recovery reason=$reason failed_probes=$FAIL_COUNT" >> /var/log/ssr_watchdog.log
logger -t ssr-watchdog "op=$$ phase=recovery reason=$reason failed_probes=$FAIL_COUNT"
[ -x /usr/bin/boot-net-diag.sh ] && /usr/bin/boot-net-diag.sh snapshot "watchdog-fail" /var/log/boot_net_diag_fail.log >/dev/null 2>&1

. /lib/functions/mosdns-health.sh
dns_rc=0 ssr_rc=0
mosdns_recover || dns_rc=$?
WAIT_I=0
while [ "$WAIT_I" -lt 5 ]; do
    mosdns_dns_ready && break
    WAIT_I=$((WAIT_I + 1))
    sleep 1
done
/etc/init.d/shadowsocksr recover watchdog || ssr_rc=$?
logger -t ssr-watchdog "op=$$ phase=complete dns_rc=$dns_rc ssr_rc=$ssr_rc"
[ "$ssr_rc" = 0 ] || exit "$ssr_rc"
exit "$dns_rc"
