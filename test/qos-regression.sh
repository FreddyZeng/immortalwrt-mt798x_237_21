#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
EQOS="$ROOT/package/mtk/applications/luci-app-eqos-mtk/root"
HNAT="$ROOT/target/linux/mediatek/files-5.4/drivers/net/ethernet/mediatek/mtk_hnat/hnat_nf_hook.c"
CAKE="$ROOT/target/linux/mediatek/patches-5.4/9999998-eqos-cake-priority-policy.patch"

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
	"$EQOS"/lib/functions/eqos-*.sh "$ROOT/docs/verify-vip-qos.sh"; do
	sh -n "$path"
	absent '-F PREROUTING' "$path"
	absent '/etc/init.d/dnsmasq restart' "$path"
	absent 'iptables-restore -w 10' "$path"
	absent 'iptables-restore -w10' "$path"
	absent 'ip6tables-restore -w10' "$path"
done

[ -x "$EQOS/etc/hotplug.d/dhcp/99-eqos" ]
contains 'flock -xn 8' "$EQOS/etc/init.d/eqos"
contains '[ -n "$interfaces" ] || exit 0' "$EQOS/etc/hotplug.d/iface/10-eqos"
absent 'wan7,wan8' "$EQOS/etc/hotplug.d/iface/10-eqos"
contains 'add|update|remove)' "$EQOS/etc/hotplug.d/dhcp/99-eqos"
contains 'explicit_ip[$3] || explicit_mac[mac]' "$EQOS/lib/functions/eqos-dhcp.sh"
contains '0x$hex % 29 + 2' "$EQOS/lib/functions/eqos-dhcp.sh"
contains '--mark-set "$((mark + 32))"' "$EQOS/lib/functions/eqos-dhcp.sh"
contains 'iptables-restore --wait=10 --noflush' "$EQOS/lib/functions/eqos-dhcp.sh"
contains 'ip6tables-restore --wait=10 --noflush' "$EQOS/lib/functions/eqos-dhcp.sh"
contains '-m mark ! --mark 0 -j RETURN' "$EQOS/lib/functions/eqos-wan.sh"
contains 'iptables-restore --wait=10 --noflush' "$EQOS/lib/functions/eqos-wan.sh"

contains 'vip) mark=0' "$EQOS/lib/functions/eqos-policy.sh"
contains 'limited) mark=31' "$EQOS/lib/functions/eqos-policy.sh"
contains '192.168.109.0/24 -j DSCP --set-dscp 33' "$EQOS/lib/functions/eqos-policy.sh"
contains 'ipv4_devices' "$EQOS/lib/functions/eqos-policy.sh"
contains 'invalidate_ipv4' "$EQOS/lib/functions/eqos-policy.sh"
contains 'iptables-restore --wait=10 --noflush' "$EQOS/lib/functions/eqos-policy.sh"
contains '[ "$cur_dl" -gt "$max_dl" ]' "$EQOS/usr/sbin/eqos"
contains '[ "$cur_up" -gt "$max_up" ]' "$EQOS/usr/sbin/eqos"
contains 'cleanup_ipv6_mac_rules "$macaddr"' "$EQOS/usr/sbin/eqos"
contains '-i br-lan -m mark --mark 0 -j MARK --set-mark 2' "$EQOS/etc/init.d/eqos"
contains '--mark 0 -j mark --mark-set 34' "$EQOS/etc/init.d/eqos"

contains 'mtk_eqos_ipv4_class(htonl(entry.ipv4_hnapt.sip)) == MTK_EQOS_VIP' "$HNAT"
contains 'hnat_keepalive_matches(skb, entry)' "$HNAT"
contains 'hnat_ipv4_policy_current(skb, entry)' "$HNAT"
contains 'q->tin_cnt > 1 && tin == q->tin_order[q->tin_cnt - 1]' "$CAKE"
contains 'ntohs(iph->tot_len) <= 300' "$CAKE"
contains '+					      us_to_ns(q->interval));' "$CAKE"

sh "$ROOT/test/test-route-lookup.sh"
echo "PASS: QoS source and route regression checks"
