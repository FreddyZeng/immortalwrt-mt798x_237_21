#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
EQOS="$ROOT/package/mtk/applications/luci-app-eqos-mtk/root"
HNAT="$ROOT/target/linux/mediatek/files-5.4/drivers/net/ethernet/mediatek/mtk_hnat/hnat_nf_hook.c"
HNAT_DBG="$ROOT/target/linux/mediatek/files-5.4/drivers/net/ethernet/mediatek/mtk_hnat/hnat_debugfs.c"
CAKE="$ROOT/target/linux/mediatek/patches-5.4/9999998-eqos-cake-priority-policy.patch"
DNSMASQ_INIT="$ROOT/package/network/services/dnsmasq/files/dnsmasq.init"
UHTTPD_PATCH="$ROOT/package/network/services/uhttpd/patches/001-cgi-export-http-if-none-match.patch"

contains() {
	grep -Fq -- "$1" "$2" || { echo "FAIL: expected [$1] in $2" >&2; exit 1; }
}

absent() {
	if grep -Fq -- "$1" "$2"; then
		echo "FAIL: unexpected [$1] in $2" >&2
		exit 1
	fi
}

for path in "$EQOS/usr/sbin/eqos" "$EQOS/etc/init.d/eqos" \
	"$EQOS/etc/hotplug.d/iface/10-eqos" "$EQOS/etc/hotplug.d/dhcp/99-eqos" \
	"$EQOS"/lib/functions/eqos-*.sh "$ROOT/docs/verify-vip-qos.sh" "$DNSMASQ_INIT"; do
	sh -n "$path"
	absent '-F PREROUTING' "$path"
	absent '/etc/init.d/dnsmasq restart' "$path"
	absent 'iptables-restore -w 10' "$path"
	absent 'iptables-restore -w10' "$path"
	absent 'ip6tables-restore -w10' "$path"
done

[ -x "$EQOS/etc/hotplug.d/dhcp/99-eqos" ]
contains 'flock -xn 8' "$EQOS/etc/init.d/eqos"
absent 'eqos_tc_apply "$clients" "$lan_tc_enabled" || return 1' "$EQOS/etc/init.d/eqos"
contains 'if ! eqos_tc_apply "$clients" "$lan_tc_enabled"; then' "$EQOS/etc/init.d/eqos"
contains '[ -n "$interfaces" ] || exit 0' "$EQOS/etc/hotplug.d/iface/10-eqos"
contains 'eqos_tc_is_lan_hotplug' "$EQOS/etc/hotplug.d/iface/10-eqos"
contains 'eqos_tc_clients_has_limited' "$EQOS/etc/hotplug.d/iface/10-eqos"
absent 'wan7,wan8' "$EQOS/etc/hotplug.d/iface/10-eqos"
contains 'add|update|remove)' "$EQOS/etc/hotplug.d/dhcp/99-eqos"
contains 'explicit_ip[$3] || explicit_mac[mac]' "$EQOS/lib/functions/eqos-dhcp.sh"
contains '0x$hex % 29 + 2' "$EQOS/lib/functions/eqos-dhcp.sh"
contains '--mark-and 0xffffffc0' "$EQOS/lib/functions/eqos-dhcp.sh"
contains '--mark-or "$((mark + 32))"' "$EQOS/lib/functions/eqos-dhcp.sh"
contains 'command -v ip6tables' "$EQOS/lib/functions/eqos-dhcp.sh"
contains 'command -v ebtables' "$EQOS/lib/functions/eqos-dhcp.sh"
contains 'iptables-restore --wait=10 --noflush' "$EQOS/lib/functions/eqos-dhcp.sh"
contains 'ip6tables-restore --wait=10 --noflush' "$EQOS/lib/functions/eqos-dhcp.sh"
contains '-m mark ! --mark 0/$EQOS_WAN_MARK_MASK -j RETURN' "$EQOS/lib/functions/eqos-wan.sh"
contains 'iptables-restore --wait=10 --noflush' "$EQOS/lib/functions/eqos-wan.sh"

contains '[ "$kind" = vip ]' "$EQOS/lib/functions/eqos-policy.sh"
contains 'echo "-A eqos -s $ip/32 -j DSCP --set-dscp 31"' "$EQOS/lib/functions/eqos-policy.sh"
contains 'echo "-A eqos -d $ip/32 -j DSCP --set-dscp 63"' "$EQOS/lib/functions/eqos-policy.sh"
contains '-A eqos -s 192.168.109.0/24 -p udp -j DSCP --set-dscp 1' "$EQOS/lib/functions/eqos-policy.sh"
contains '-A eqos -d 192.168.109.0/24 -p udp -j DSCP --set-dscp 33' "$EQOS/lib/functions/eqos-policy.sh"
contains 'ipv4_devices' "$EQOS/lib/functions/eqos-policy.sh"
contains 'invalidate_ipv4' "$EQOS/lib/functions/eqos-policy.sh"
contains 'iptables-restore --wait=10 --noflush' "$EQOS/lib/functions/eqos-policy.sh"
contains '[ "$state_has_dl" = "1" ]' "$EQOS/lib/functions/eqos-tc.sh"
contains '[ "$state_has_ul" = "1" ]' "$EQOS/lib/functions/eqos-tc.sh"
contains 'EQOS_TC_STATE.tmp.$$' "$EQOS/lib/functions/eqos-tc.sh"
contains 'eqos_tc_is_owned_root' "$EQOS/lib/functions/eqos-tc.sh"
contains '[ "$cur_dl" -gt "$max_dl" ]' "$EQOS/usr/sbin/eqos"
contains '[ "$cur_up" -gt "$max_up" ]' "$EQOS/usr/sbin/eqos"
contains 'vip_up=$((up_rate * 800))' "$EQOS/usr/sbin/eqos"
contains 'game_up=$((up_rate * 100))' "$EQOS/usr/sbin/eqos"
contains 'vip_dl=$((dl_rate * 800))' "$EQOS/usr/sbin/eqos"
contains 'game_dl=$((dl_rate * 100))' "$EQOS/usr/sbin/eqos"
contains 'cleanup_ipv6_mac_rules "$macaddr"' "$EQOS/usr/sbin/eqos"
contains 'command -v ip6tables' "$EQOS/usr/sbin/eqos"
contains 'command -v ebtables' "$EQOS/usr/sbin/eqos"
contains '-i br-lan -m mark --mark 0/0x3f -j MARK --set-xmark 2/0x3f' "$EQOS/etc/init.d/eqos"
contains '--mark 0/0x3f -j mark --mark-or 34 --mark-target CONTINUE' "$EQOS/etc/init.d/eqos"

contains 'mtk_eqos_ipv4_class(htonl(entry.ipv4_hnapt.sip)) ==' "$HNAT"
contains 'bind_non_vip_q0_prevented' "$HNAT"
contains 'hnat_keepalive_matches(skb, entry)' "$HNAT"
contains 'hnat_ipv4_policy_current(skb, entry)' "$HNAT"
contains 'count > 2 * PAGE_SIZE' "$HNAT_DBG"
contains 'q->tin_cnt > 1 && tin == q->tin_order[q->tin_cnt - 1]' "$CAKE"
contains 'ntohs(iph->tot_len) <= 300' "$CAKE"
contains '+				cake_set_rate(b, q->rate_bps * 4 / 5, mtu, us_to_ns(q->target),' "$CAKE"
contains '+				cake_set_rate(b, q->rate_bps / 10, mtu, us_to_ns(q->target),' "$CAKE"
contains '+					      us_to_ns(q->interval));' "$CAKE"

absent 'restore_cmd" -w 5' "$DNSMASQ_INIT"
contains '--wait=5 --noflush' "$DNSMASQ_INIT"
contains 'HTTP_IF_NONE_MATCH' "$UHTTPD_PATCH"

sh "$ROOT/test/test-route-lookup.sh"
echo "PASS: QoS source and route regression checks"
