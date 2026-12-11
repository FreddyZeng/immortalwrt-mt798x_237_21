#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
EQOS="$ROOT/package/mtk/applications/luci-app-eqos-mtk/root"
HNAT="$ROOT/target/linux/mediatek/files-5.4/drivers/net/ethernet/mediatek/mtk_hnat/hnat_nf_hook.c"
HNAT_C="$ROOT/target/linux/mediatek/files-5.4/drivers/net/ethernet/mediatek/mtk_hnat/hnat.c"
HNAT_DBG="$ROOT/target/linux/mediatek/files-5.4/drivers/net/ethernet/mediatek/mtk_hnat/hnat_debugfs.c"
ETH_SOC="$ROOT/target/linux/mediatek/files-5.4/drivers/net/ethernet/mediatek/mtk_eth_soc.c"
EQOS_POLICY_C="$ROOT/target/linux/mediatek/files-5.4/net/core/mtk_eqos_policy.c"
CAKE="$ROOT/target/linux/mediatek/patches-5.4/9999998-eqos-cake-priority-policy.patch"
MTKHQOS="$ROOT/package/mtk/applications/mtkhqos_util/files/mtkhqos"
MWAN3HELPER="$ROOT/package/mtk/applications/luci-app-mwan3helper-chinaroute/root/etc/init.d/mwan3helper"
SETNLBW="$ROOT/package/mtk/applications/luci-app-onliner/root/usr/share/onliner/setnlbw.sh"
BOOT_DIAG="$ROOT/files/usr/bin/boot-net-diag.sh"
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
	"$EQOS/etc/uci-defaults/luci-eqos" "$EQOS/usr/share/eqos/firewall.include" \
	"$EQOS"/lib/functions/eqos-*.sh "$ROOT/docs/verify-vip-qos.sh" \
	"$MTKHQOS" "$SETNLBW" "$BOOT_DIAG" "$DNSMASQ_INIT"; do
	sh -n "$path"
	absent '-F PREROUTING' "$path"
	absent '/etc/init.d/dnsmasq restart' "$path"
	absent 'iptables-restore -w 10' "$path"
	absent 'iptables-restore -w10' "$path"
	absent 'ip6tables-restore -w10' "$path"
done
sh -n "$MWAN3HELPER"

[ -x "$EQOS/etc/hotplug.d/dhcp/99-eqos" ]
[ -x "$EQOS/usr/share/eqos/firewall.include" ]
contains 'flock -xn 8' "$EQOS/etc/init.d/eqos"
absent 'eqos_tc_apply "$clients" "$lan_tc_enabled" || return 1' "$EQOS/etc/init.d/eqos"
contains 'if ! eqos_tc_apply "$clients" "$lan_tc_enabled"; then' "$EQOS/etc/init.d/eqos"
contains 'cur_wan_devs="$(eqos_wan_devs | sort)"' "$EQOS/etc/hotplug.d/iface/10-eqos"
contains 'eqos_tc_is_lan_hotplug' "$EQOS/etc/hotplug.d/iface/10-eqos"
contains 'eqos_tc_clients_has_limited' "$EQOS/etc/hotplug.d/iface/10-eqos"
absent 'wan7,wan8' "$EQOS/etc/hotplug.d/iface/10-eqos"
contains 'add|update|remove)' "$EQOS/etc/hotplug.d/dhcp/99-eqos"
contains 'explicit_ip[$3] || explicit_mac[mac]' "$EQOS/lib/functions/eqos-dhcp.sh"
contains '0x$hex % 28 + 2' "$EQOS/lib/functions/eqos-dhcp.sh"
contains 'eqos_rebind_macs' "$EQOS/lib/functions/eqos-dhcp.sh"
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
contains '-A eqos -s 192.168.109.0/24 -p udp -m u32 --u32 "4&0x3fff=0" -j DSCP --set-dscp 1' "$EQOS/lib/functions/eqos-policy.sh"
contains '-A eqos -d 192.168.109.0/24 -p udp -m u32 --u32 "4&0x3fff=0" -j DSCP --set-dscp 33' "$EQOS/lib/functions/eqos-policy.sh"
contains '0x10000000/0x10000000' "$EQOS/lib/functions/eqos-policy.sh"
contains 'invalidate_mac' "$EQOS/lib/functions/eqos-policy.sh"
contains 'eqos_enrich_client_macs' "$EQOS/lib/functions/eqos-policy.sh"
contains 'ipv4_devices' "$EQOS/lib/functions/eqos-policy.sh"
contains 'invalidate_ipv4' "$EQOS/lib/functions/eqos-policy.sh"
contains 'iptables-restore --wait=10 --noflush' "$EQOS/lib/functions/eqos-policy.sh"
contains 'EQOS_TC_STATE.tmp.$$' "$EQOS/lib/functions/eqos-tc.sh"
contains 'root handle e051: htb' "$EQOS/lib/functions/eqos-tc.sh"
contains 'ingress_block "$EQOS_TC_INGRESS_BLOCK" ingress' "$EQOS/lib/functions/eqos-tc.sh"
contains 'protocol ipv6 prio 4 u32 match ether dst' "$EQOS/lib/functions/eqos-tc.sh"
contains 'protocol ipv6 prio 4 u32 match ether src' "$EQOS/lib/functions/eqos-tc.sh"
contains '[ "$cur_dl" -gt "$max_dl" ]' "$EQOS/usr/sbin/eqos"
contains '[ "$cur_up" -gt "$max_up" ]' "$EQOS/usr/sbin/eqos"
contains 'vip_up=$((up_rate * 800))' "$EQOS/usr/sbin/eqos"
contains 'game_up=$((up_rate * 100))' "$EQOS/usr/sbin/eqos"
contains 'vip_dl=$((dl_rate * 800))' "$EQOS/usr/sbin/eqos"
contains 'game_dl=$((dl_rate * 100))' "$EQOS/usr/sbin/eqos"
contains 'echo 1 0 0 0 0 0 4 > "$HNAT_DEBUGFS/qdma_txq62"' "$EQOS/usr/sbin/eqos"
contains 'qos_active_param' "$EQOS/usr/sbin/eqos"
contains 'eqos_bind_rate 30 || rc=1' "$EQOS/usr/sbin/eqos"
contains 'firewall.eqos=include' "$EQOS/usr/sbin/eqos"
contains 'cleanup_ipv6_mac_rules "$macaddr"' "$EQOS/usr/sbin/eqos"
contains 'command -v ip6tables' "$EQOS/usr/sbin/eqos"
contains 'command -v ebtables' "$EQOS/usr/sbin/eqos"
contains '-i br-lan -j CONNMARK --set-xmark 0/0x10000000' "$EQOS/etc/init.d/eqos"
contains '-i br-lan -m mark --mark 0/0x3f -j MARK --set-xmark 2/0x3f' "$EQOS/etc/init.d/eqos"
contains '--mark 0/0x3f -j mark --mark-or 34 --mark-target CONTINUE' "$EQOS/etc/init.d/eqos"
contains 'set firewall.eqos.reload=' "$EQOS/etc/uci-defaults/luci-eqos"

contains 'mtk_eqos_select_cpu_tx_qid(skb, mac->id)' "$ETH_SOC"
contains 'mtk_eqos_select_cpu_tx_qid(' "$EQOS_POLICY_C"
contains 'mtk_eqos_qos_is_active(' "$EQOS_POLICY_C"
contains 'mtk_eqos_ipv4_class(htonl(entry.ipv4_hnapt.sip)) ==' "$HNAT"
contains 'bind_non_vip_q0_prevented' "$HNAT"
contains 'hnat_keepalive_matches(skb, entry)' "$HNAT"
contains 'hnat_ipv4_policy_current(skb, entry)' "$HNAT"
contains 'hnat_eqos_clean_skb_dscp(skb);' "$HNAT"
contains 'strcmp(helper->name, "BCM-NAT") != 0' "$HNAT"
absent 'if (fn && !mtk_hnat_accel_type(skb))' "$HNAT"
absent 'HNAT_MAGIC_TAG, hnat_set_alg' "$HNAT"
contains 'HNAT_MAGIC_TAG, hnat_set_tag' "$HNAT"
contains 'hnat_priv->foe_etry_num' "$HNAT_C"
contains 'count > 2 * PAGE_SIZE' "$HNAT_DBG"
contains 'hnat_invalidate_mac_write' "$HNAT_DBG"
contains 'spin_lock(&h->qdma_lock);' "$HNAT_DBG"
contains 'MTK_EQOS_IPV6_VIP_MARK' "$CAKE"
contains 'q->tin_cnt >= 4' "$CAKE"
contains '+			b->tin_quantum = 4096;' "$CAKE"
contains '+			b->tin_quantum = 512;' "$CAKE"
contains 'ntohs(iph->tot_len) <= 300' "$CAKE"
contains '+				cake_set_rate(b, q->rate_bps * 4 / 5, mtu, us_to_ns(q->target),' "$CAKE"
contains '+				cake_set_rate(b, q->rate_bps / 10, mtu, us_to_ns(q->target),' "$CAKE"
contains '+					      us_to_ns(q->interval));' "$CAKE"

contains '-lt 1035876' "$MTKHQOS"
contains 'MWAN3HELPER_MARK="0x20000000/0x20000000"' "$MWAN3HELPER"
contains 'MWAN3HELPER_TABLE="12900"' "$MWAN3HELPER"
contains 'command iptables -w 10' "$MWAN3HELPER"
contains 'iptables-restore --wait=10 --noflush' "$MWAN3HELPER"
absent '-F PREROUTING' "$MWAN3HELPER"
absent 'ip rule del table 200' "$MWAN3HELPER"
absent 'uci revert nlbwmon' "$SETNLBW"
absent 'uci commit nlbwmon' "$SETNLBW"
contains 'rotate_log_if_needed' "$BOOT_DIAG"

absent 'restore_cmd" -w 5' "$DNSMASQ_INIT"
contains '--wait=5 --noflush' "$ROOT/package/network/services/dnsmasq/files/dns-redirect.sh"
contains 'sync_redirects "$instance"' "$DNSMASQ_INIT"
contains 'HTTP_IF_NONE_MATCH' "$UHTTPD_PATCH"

sh "$ROOT/test/test-route-lookup.sh"
echo "PASS: QoS source and route regression checks"
