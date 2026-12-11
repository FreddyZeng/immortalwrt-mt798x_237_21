#!/bin/sh
# ═══════════════════════════════════════════════════════════════════════════
#  OpenWrt MT798x 开机全链路网络/代理/DNS/SQM/HNAT 诊断采集与自愈脚本
#
#  日志文件:
#    - 实时事件 & 开机快照: /var/log/boot_net_diag.log
#    - 上次开机持久化快照:  /etc/boot_net_diag.last.log  (重启不丢失)
#    - 故障现场保留日志:    /var/log/boot_net_diag_fail.log & /etc/boot_net_diag.fail.log
#    - 一键导出打包报告:    /usr/bin/boot-net-diag.sh dump -> /tmp/net-diag-report.txt
# ═══════════════════════════════════════════════════════════════════════════

DIAG_LOG="${BOOT_DIAG_LOG:-/var/log/boot_net_diag.log}"
PERSIST_LOG="${BOOT_DIAG_PERSIST_LOG:-/etc/boot_net_diag.last.log}"
FAIL_LOG="${BOOT_DIAG_FAIL_LOG:-/var/log/boot_net_diag_fail.log}"
PERSIST_FAIL_LOG="${BOOT_DIAG_PERSIST_FAIL_LOG:-/etc/boot_net_diag.fail.log}"
REPORT_FILE="${BOOT_DIAG_REPORT_FILE:-/tmp/net-diag-report.txt}"
LOG_MAX_BYTES="${BOOT_DIAG_LOG_MAX_BYTES:-131072}"

[ -r "${MOSDNS_HEALTH_SH:-/lib/functions/mosdns-health.sh}" ] && . "${MOSDNS_HEALTH_SH:-/lib/functions/mosdns-health.sh}"

mkdir -p "$(dirname "$DIAG_LOG")" "$(dirname "$FAIL_LOG")" 2>/dev/null

uptime_str() {
	awk '{print $1}' /proc/uptime 2>/dev/null || echo "0"
}

rotate_log_if_needed() {
	local target="$1" size
	case "$target" in
		"$DIAG_LOG"|"$FAIL_LOG") ;;
		*) return 0 ;;
	esac
	[ -f "$target" ] || return 0
	size="$(wc -c < "$target" 2>/dev/null | tr -d ' \t\r\n')"
	case "$size" in
		""|*[!0-9]*) return 0 ;;
	esac
	if [ "$size" -gt "$LOG_MAX_BYTES" ]; then
		mv -f "$target" "${target}.prev" 2>/dev/null || : > "$target"
	fi
}

log_to() {
	local target="$1"
	shift
	rotate_log_if_needed "$target"
	echo "[$(date '+%Y-%m-%d %H:%M:%S')][+$(uptime_str)s] $*" >> "$target" 2>/dev/null
}

collect_snapshot() {
	local tag="${1:-manual}"
	local out="${2:-$DIAG_LOG}"
	local listen_port global_srv host cached_ip http_code

	rotate_log_if_needed "$out"
	listen_port="$(type mosdns_dns_port >/dev/null 2>&1 && mosdns_dns_port || echo 5335)"
	global_srv="$(uci -q get shadowsocksr.@global[0].global_server)"

	{
		echo "=================================================================="
		echo "[SNAPSHOT:${tag}] time=$(date '+%Y-%m-%d %H:%M:%S') uptime=$(uptime_str)s"
		echo "=================================================================="

		echo "--- [1] Time / NTP / Memory / Conntrack ---"
		echo "date: $(date '+%Y-%m-%d %H:%M:%S %Z') (year=$(date '+%Y'))"
		echo "ntpd: $(busybox ps -w 2>/dev/null | grep ntpd | grep -v grep || echo NONE)"
		echo "mem: $(free -m 2>/dev/null | awk '/Mem/{printf "total=%sMB used=%sMB free=%sMB", $2,$3,$4}')"
		echo "conntrack: $(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo '?')/$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo '?')"

		echo "--- [2] WAN / Routes / Policy Rules ---"
		ip -4 route show 2>/dev/null | head -n 20
		echo "ip rule:"
		ip rule show 2>/dev/null
		echo "ip route table 100:"
		ip route show table 100 2>/dev/null
		echo "wan status:"
		ubus call network.interface.wan status 2>/dev/null | grep -E '"up"|"l3_device"|"address"|"dns-server"|"uptime"' | head -n 20

		echo "--- [3] MosDNS (enabled=$(uci -q get mosdns.config.enabled) port=${listen_port}) ---"
		echo "pid: $(pidof mosdns 2>/dev/null || echo NONE)"
		echo "sockets:"
		netstat -tulnp 2>/dev/null | grep -E "mosdns|:${listen_port} |:53 " || true
		echo "geo files:"
		ls -lh /var/mosdns/geo*.txt /usr/share/v2ray/geo*.dat 2>/dev/null || echo "missing"
		echo "mosdns.log tail (20 lines):"
		tail -n 20 /var/log/mosdns.log 2>/dev/null || echo "no /var/log/mosdns.log"
		echo "dns probe via mosdns (127.0.0.1#${listen_port}):"
		nslookup baidu.com "127.0.0.1#${listen_port}" 2>&1 | head -n 8 || true
		nslookup www.google.com "127.0.0.1#${listen_port}" 2>&1 | head -n 8 || true

		echo "--- [4] dnsmasq ---"
		echo "pid: $(pidof dnsmasq 2>/dev/null || echo NONE)"
		uci -q show dhcp.@dnsmasq[0] 2>/dev/null | grep -E "server|noresolv|cachesize|rebind|resolvfile|confdir"
		ls -lh /tmp/dnsmasq.d/ /tmp/dnsmasq.d/dnsmasq-ssrplus.d/ 2>/dev/null | head -n 25
		echo "dns probe via dnsmasq (127.0.0.1):"
		nslookup www.google.com 127.0.0.1 2>&1 | head -n 8 || true

		echo "--- [5] ShadowSocksR Plus+ (global_server=${global_srv:-nil}) ---"
		if [ -n "$global_srv" ] && [ "$global_srv" != "nil" ]; then
			host="$(uci -q get shadowsocksr.${global_srv}.server)"
			cached_ip="$(uci -q get shadowsocksr.${global_srv}.ip)"
			echo "node: type=$(uci -q get shadowsocksr.${global_srv}.type) proto=$(uci -q get shadowsocksr.${global_srv}.v2ray_protocol) host=${host} port=$(uci -q get shadowsocksr.${global_srv}.server_port) cached_ip=${cached_ip}"
			echo "live resolve (119.29.29.29):"
			nslookup "$host" 119.29.29.29 2>&1 | head -n 8 || true
		fi
		echo "proxy processes:"
		busybox ps -w 2>/dev/null | grep -v grep | grep -E "ssr-retcp|ssr-reudp|ssr-monitor|ssr-switch|xray|v2ray|trojan|hysteria|tuic|dns2" || echo "NONE"
		echo "iptables nat PREROUTING/OUTPUT/SS_SPEC_WAN_AC:"
		iptables -w 5 -t nat -S PREROUTING 2>/dev/null | head -n 15
		iptables -w 5 -t nat -S OUTPUT 2>/dev/null | head -n 10
		iptables -w 5 -t nat -S SS_SPEC_WAN_AC 2>/dev/null | head -n 20
		echo "iptables mangle PREROUTING/SS_SPEC_TPROXY:"
		iptables -w 5 -t mangle -S PREROUTING 2>/dev/null | head -n 15
		iptables -w 5 -t mangle -S SS_SPEC_TPROXY 2>/dev/null | head -n 20
		echo "ipset summary:"
		for s in china gfwlist ss_spec_wan_ac ss_spec_lan_ac whitelist blacklist; do
			cnt=$(ipset list "$s" 2>/dev/null | awk '/Number of entries:/{print $4}')
			[ -n "$cnt" ] && echo "  ipset $s: $cnt entries"
		done
		echo "shadowsocksr.include lines: $(wc -l < /var/etc/shadowsocksr.include 2>/dev/null || echo 0)"
		echo "ssrplus.log tail (25 lines):"
		tail -n 25 /var/log/ssrplus.log 2>/dev/null || echo "no /var/log/ssrplus.log"
		echo "xray_error.log tail (25 lines):"
		tail -n 25 /var/log/xray_error.log 2>/dev/null || echo "no /var/log/xray_error.log"

		echo "--- [6] Connectivity Checks ---"
		if ping -c 2 -W 3 119.29.29.29 >/dev/null 2>&1; then
			echo "ping 119.29.29.29: OK"
		else
			echo "ping 119.29.29.29: FAIL"
		fi
		if command -v curl >/dev/null 2>&1; then
			http_code="$(curl -fsS -m 4 -o /dev/null -w '%{http_code}' http://www.baidu.com 2>/dev/null)" && \
				echo "http baidu: OK (HTTP ${http_code})" || echo "http baidu: FAIL"
		elif command -v uclient-fetch >/dev/null 2>&1; then
			uclient-fetch -q -T 4 --spider http://www.baidu.com >/dev/null 2>&1 && \
				echo "http baidu: OK" || echo "http baidu: FAIL"
		fi
		if [ -n "$global_srv" ] && [ "$global_srv" != "nil" ]; then
			if ! ssr_proxy_output_active; then
				echo "ssr-check google(proxy): SKIP (nat OUTPUT has no _SS_SPEC_RULE_)"
			elif [ -x /usr/bin/ssr-check ]; then
				/usr/bin/ssr-check www.google.com 80 5 1 >/dev/null 2>&1 && echo "ssr-check google(proxy): OK" || echo "ssr-check google(proxy): FAIL"
			fi
		fi

		echo "--- [7] SQM / CAKE / TC ---"
		uci -q show sqm 2>/dev/null | head -n 30 || echo "no sqm config"
		tc -s qdisc show 2>/dev/null | grep -E "^qdisc |Sent |dropped |overlimits" | head -n 30

		echo "--- [8] TurboACC / HNAT / Fullcone / BBR / EQOS ---"
		uci -q show turboacc 2>/dev/null
		echo "tcp_congestion_control: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
		echo "firewall.fullcone: $(uci -q get firewall.@defaults[0].fullcone)"
		echo "zone_wan_postrouting:"
		iptables -w 5 -t nat -S zone_wan_postrouting 2>/dev/null | head -n 10
		if [ -d /sys/kernel/debug/hnat ]; then
			echo "hnat hook_toggle: $(cat /sys/kernel/debug/hnat/hook_toggle 2>/dev/null)"
			echo "hnat qos_toggle: $(cat /sys/kernel/debug/hnat/qos_toggle 2>/dev/null)"
			if [ -r /sys/kernel/debug/hnat/hnat_stats ]; then
				echo "hnat_stats:"
				cat /sys/kernel/debug/hnat/hnat_stats 2>/dev/null
			elif [ -r /sys/kernel/debug/hnat/all_entry ]; then
				echo "hnat bound entries: $(awk '/BIND/{c++} END{print c+0}' /sys/kernel/debug/hnat/all_entry 2>/dev/null)"
			else
				echo "hnat bound entries: ?"
			fi
		fi
		echo "eqos enabled: $(uci -q get eqos.config.enabled)"
		echo "iptables mangle FORWARD:"
		iptables -w 5 -t mangle -S FORWARD 2>/dev/null | head -n 15
		echo "iptables mangle eqos summary: $(iptables -w 5 -t mangle -S eqos 2>/dev/null | wc -l) lines"
		iptables -w 5 -t mangle -S eqos 2>/dev/null | head -n 20
		echo "dmesg network/hnat/cake/oom tail (20 lines):"
		dmesg 2>/dev/null | grep -iE "hnat|tproxy|cake|bcm_nat|fullcone|oom|killed|segfault|xtables" | tail -n 20 || true
		echo ""
	} >> "$out" 2>&1
}

ssr_proxy_output_active() {
	iptables -w 5 -t nat -S OUTPUT 2>/dev/null | grep -q "_SS_SPEC_RULE_"
}

persist_tail() {
	local src="$1" dst="$2" tmp="$2.tmp.$$" size phase
	# Bound the copy even if a writer appends between wc and tail.
	if ! size="$(wc -c < "$src")"; then
		phase=size
	elif ! tail -c 49152 "$src" > "$tmp"; then
		phase=copy
	elif [ "$size" -gt 49152 ] && ! sed '1d' "$tmp" > "$tmp.lines"; then
		phase=trim
	elif [ "$size" -gt 49152 ] && [ -s "$tmp.lines" ] && ! mv -f "$tmp.lines" "$tmp"; then
		phase=trim
	elif ! mv -f "$tmp" "$dst"; then
		phase=publish
	else
		rm -f "$tmp.lines"
		return 0
	fi
	rm -f "$tmp" "$tmp.lines"
	logger -t boot-net-diag "persist failed op=$$ phase=$phase"
	return 1
}

check_and_self_heal() {
	local mosdns_en global_srv wan_ok=0 mosdns_ok=1 ssr_ok=1 wait_i
	mosdns_en="$(uci -q get mosdns.config.enabled)"
	global_srv="$(uci -q get 'shadowsocksr.@global[0].global_server')"

	if ping -c 2 -W 3 119.29.29.29 >/dev/null 2>&1; then
		wan_ok=1
	fi

	if [ -e /var/run/mosdns.redirect.pending ] || { [ "$mosdns_en" = "1" ] && ! mosdns_dns_ready; }; then
		mosdns_ok=0
	fi

	if [ -n "$global_srv" ] && [ "$global_srv" != "nil" ] && [ "$wan_ok" -eq 1 ]; then
		local rules
		if ! rules="$(iptables -w 5 -t nat -S PREROUTING 2>/dev/null)"; then
			log_to "$DIAG_LOG" "[boot-watch] PREROUTING query failed, skipping SSR recovery"
		elif ! printf '%s\n' "$rules" | grep -q "SS_SPEC_WAN_AC"; then
			ssr_ok=0
		elif ssr_proxy_output_active && [ -x /usr/bin/ssr-check ]; then
			if ! /usr/bin/ssr-check www.google.com 80 5 1 >/dev/null 2>&1; then
				sleep 3
				/usr/bin/ssr-check www.google.com 80 5 1 >/dev/null 2>&1 || ssr_ok=0
			fi
		fi
	fi

	log_to "$DIAG_LOG" "[boot-watch] healthcheck: wan_ok=$wan_ok mosdns_ok=$mosdns_ok ssr_ok=$ssr_ok"

	if [ "$mosdns_ok" -eq 0 ] || [ "$ssr_ok" -eq 0 ]; then
		log_to "$DIAG_LOG" "[boot-watch] preserving failure snapshot"
		rotate_log_if_needed "$FAIL_LOG"
		cp -f "$DIAG_LOG" "$FAIL_LOG" 2>/dev/null || true
		collect_snapshot "boot-fail-before-heal" "$FAIL_LOG"
		persist_tail "$FAIL_LOG" "$PERSIST_FAIL_LOG"

		if [ "$mosdns_ok" -eq 0 ]; then
			mosdns_recover 9>&- || log_to "$DIAG_LOG" "[boot-watch] MosDNS recovery failed"
			wait_i=0
			while [ "$mosdns_en" = 1 ] && [ "$wait_i" -lt 5 ]; do
				mosdns_dns_ready && break
				wait_i=$((wait_i + 1))
				sleep 1
			done
		fi
		if [ "$ssr_ok" -eq 0 ]; then
			/etc/init.d/shadowsocksr recover watchdog >/dev/null 2>&1 9>&- ||
				log_to "$DIAG_LOG" "[boot-watch] SSR recovery deferred or failed"
		fi
		sleep 5
		collect_snapshot "boot-after-heal" "$DIAG_LOG"
	fi
}

boot_watch() {
	mkdir -p /var/lock 2>/dev/null
	exec 9>/var/lock/boot_net_diag_watch.lock
	flock -xn 9 || {
		log_to "$DIAG_LOG" "[boot-watch] already running, skipping duplicate instance"
		return 0
	}
	log_to "$DIAG_LOG" "[boot-watch] started (will capture +15s, +45s, +90s snapshots)"
	local start now offset wait_s late rc=0
	start="$(uptime_str)"
	start="${start%%.*}"
	for offset in 15 45 90; do
		now="$(uptime_str)"
		wait_s=$((start + offset - ${now%%.*}))
		if [ "$wait_s" -gt 0 ]; then
			sleep "$wait_s"
		else
			late=$((-wait_s))
			log_to "$DIAG_LOG" "[boot-watch] target=+$offset late_s=$late"
		fi
		collect_snapshot "boot+${offset}s" "$DIAG_LOG"
		[ "$offset" = 15 ] || check_and_self_heal
	done
	log_to "$DIAG_LOG" "[boot-watch] complete, persisting snapshot to $PERSIST_LOG"
	persist_tail "$DIAG_LOG" "$PERSIST_LOG" || rc=$?
	exec 9>&-
	return "$rc"
}

dump_report() {
	: > "$REPORT_FILE"
	echo "### Boot Event & Snapshot Log ($DIAG_LOG) ###" >> "$REPORT_FILE"
	cat "$DIAG_LOG" >> "$REPORT_FILE" 2>/dev/null || echo "(empty)" >> "$REPORT_FILE"
	if [ -s "$FAIL_LOG" ]; then
		echo "### Failure Snapshot ($FAIL_LOG) ###" >> "$REPORT_FILE"
		cat "$FAIL_LOG" >> "$REPORT_FILE" 2>/dev/null
	elif [ -s "$PERSIST_FAIL_LOG" ]; then
		echo "### Persisted Failure Snapshot ($PERSIST_FAIL_LOG) ###" >> "$REPORT_FILE"
		cat "$PERSIST_FAIL_LOG" >> "$REPORT_FILE" 2>/dev/null
	fi
	collect_snapshot "live-dump" "$REPORT_FILE"
	echo "Report written to: $REPORT_FILE"
}

case "${1:-snapshot}" in
	boot-watch)
		boot_watch
		;;
	snapshot)
		collect_snapshot "${2:-manual}" "${3:-$DIAG_LOG}"
		;;
	dump)
		dump_report
		;;
	*)
		echo "Usage: $0 {boot-watch|snapshot [tag] [outfile]|dump}"
		exit 1
		;;
esac
