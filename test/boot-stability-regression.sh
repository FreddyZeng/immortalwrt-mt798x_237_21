#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PROJ_ROOT="$(CDPATH= cd -- "$ROOT/.." && pwd)"

HNAT_HOOK="$ROOT/target/linux/mediatek/files-5.4/drivers/net/ethernet/mediatek/mtk_hnat/hnat_nf_hook.c"
BCM_FC="$ROOT/target/linux/generic/pending-5.4/682-add-bcm-fullconenat-support.patch"
HNAT_PSKB="$ROOT/target/linux/mediatek/patches-5.4/1001-mtkhnat-ipv6-fix-pskb-expand-head-limitation.patch"
HNAT_ENHANCE="$ROOT/target/linux/mediatek/patches-5.4/999-2903-mtkhnat-enhance.patch"
CAKE_POLICY="$ROOT/target/linux/mediatek/patches-5.4/9999998-eqos-cake-priority-policy.patch"
TURBOACC="$ROOT/package/mtk/applications/luci-app-turboacc-mtk/root/etc/init.d/turboacc"
EQOS_INIT="$ROOT/package/mtk/applications/luci-app-eqos-mtk/root/etc/init.d/eqos"
EQOS_BIN="$ROOT/package/mtk/applications/luci-app-eqos-mtk/root/usr/sbin/eqos"
LOADBALANCE="$ROOT/package/mtk/applications/luci-app-eqos-mtk/root/lib/functions/eqos-wan.sh"
DHCP_MARK="$ROOT/package/mtk/applications/luci-app-eqos-mtk/root/lib/functions/eqos-dhcp.sh"
EQOS_POLICY="$ROOT/package/mtk/applications/luci-app-eqos-mtk/root/lib/functions/eqos-policy.sh"
V2RAY_GEO_MK="$ROOT/package/v2ray-geodata/Makefile"
BOOT_DIAG_SH="$ROOT/files/usr/bin/boot-net-diag.sh"
BOOT_DIAG_INIT="$ROOT/files/etc/init.d/boot-net-diag"
BOOT_DIAG_UCI="$ROOT/files/etc/uci-defaults/99-enable-boot-net-diag"
SSR_WATCHDOG="$ROOT/files/root/ssr_watchdog.sh"

MOSDNS_FEED="${PACKAGES_FEED:-$PROJ_ROOT/packages}"
SSR_FEED="${SSR_FEED:-$PROJ_ROOT/luci}"

MOSDNS_INIT="$MOSDNS_FEED/mosdns/luci-app-mosdns/root/etc/init.d/mosdns"
MOSDNS_HOTPLUG="$MOSDNS_FEED/mosdns/luci-app-mosdns/root/etc/hotplug.d/iface/99-mosdns"
MOSDNS_SH="$MOSDNS_FEED/mosdns/luci-app-mosdns/root/usr/share/mosdns/mosdns.sh"

SSR_INIT="$SSR_FEED/applications/luci-app-ssr-plus/root/etc/init.d/shadowsocksr"
SSR_RULES="$SSR_FEED/applications/luci-app-ssr-plus/root/usr/bin/ssr-rules"
SSR_MONITOR="$SSR_FEED/applications/luci-app-ssr-plus/root/usr/bin/ssr-monitor"
SSR_HOTPLUG="$SSR_FEED/applications/luci-app-ssr-plus/root/etc/hotplug.d/iface/99-shadowsocksr"
SSR_GEN_LUA="$SSR_FEED/applications/luci-app-ssr-plus/root/usr/share/shadowsocksr/gen_config.lua"
SSR_GFW="$SSR_FEED/applications/luci-app-ssr-plus/root/usr/share/shadowsocksr/gfw2ipset.sh"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

contains() {
	grep -Fq -- "$1" "$2" || fail "$3"
}

absent() {
	if grep -Fq -- "$1" "$2"; then
		fail "$3"
	fi
}

# 1. Shell syntax checks (POSIX ash compatible)
for f in "$TURBOACC" "$EQOS_INIT" "$EQOS_BIN" "$DHCP_MARK" "$EQOS_POLICY" \
         "$BOOT_DIAG_SH" "$BOOT_DIAG_INIT" "$BOOT_DIAG_UCI" "$SSR_WATCHDOG"; do
	sh -n "$f" || fail "syntax error in $f"
done
sh -n "$LOADBALANCE" || fail "syntax error in $LOADBALANCE"

# 2. Executable permissions on new scripts
[ -x "$BOOT_DIAG_SH" ] || fail "$BOOT_DIAG_SH must be executable"
[ -x "$BOOT_DIAG_INIT" ] || fail "$BOOT_DIAG_INIT must be executable"
[ -x "$BOOT_DIAG_UCI" ] || fail "$BOOT_DIAG_UCI must be executable"

# 3. HNAT tproxy protection hardening
contains 'IS_SPACE_AVAILABLE_HEAD(skb)' "$HNAT_HOOK" "HNAT tproxy hook must check headroom before reading/writing skb_hnat fields"
contains 'skb_hnat_alg(skb) = 1;' "$HNAT_HOOK" "HNAT tproxy hook must set skb_hnat_alg=1"
contains 'skb_hnat_ppe(skb) >= CFG_PPE_NUM' "$HNAT_HOOK" "HNAT tproxy hook must bounds-check ppe/entry"
contains 'entry->bfib1.udp != (tuple->dst.protonum == IPPROTO_UDP)' "$HNAT_HOOK" "HNAT tproxy Tier-2 must verify L4 protocol"
contains 'hnat_ipv4_tuple_matches(entry, &tuple)' "$HNAT_HOOK" "HNAT tproxy Tier-2 must match IPv4 tuple before evicting"
contains 'spin_lock_bh(&hnat_priv->entry_lock);' "$HNAT_HOOK" "HNAT tproxy hook must lock entry_lock with _bh"

# 4. Broadcom Fullcone NAT & HNAT kernel patch hardening
contains 'u_int32_t newport, lo, hi, start;' "$BCM_FC" "Broadcom Fullcone port loop must use u_int32_t with wrap-around to prevent u16 wrap infinite loop"
contains 'tuple.src.u3.ip != newsrc' "$BCM_FC" "Broadcom Fullcone must skip router-local outbound UDP"
contains 'spin_lock_bh(&bcm_nat_lock);' "$BCM_FC" "Broadcom Fullcone bcm_nat_help must serialize bcm_nat_setup_expect with bcm_nat_lock"
contains 'if (skb_headroom(skb) >= FOE_INFO_LEN)' "$HNAT_PSKB" "1001 pskb_expand_head patch must guard 16B HNAT headroom copy"
contains 'IS_SPACE_AVAILABLE_HEAD(skb) &&' "$HNAT_ENHANCE" "999-2903 xtables HNAT hook must validate headroom before reading skb_hnat_reason"
contains 'is_magic_tag_valid(skb) &&' "$HNAT_ENHANCE" "999-2903 xtables HNAT hook must validate magic_tag before reading skb_hnat_reason"

# 5. CAKE resolves the network namespace through the attached qdisc.
contains 'dev_net(qdisc_dev(sch))' "$CAKE_POLICY" "CAKE must derive the network namespace from the qdisc"

# 6. TurboACC boot firewall storm fix
absent '/etc/init.d/firewall restart' "$TURBOACC" "turboacc must not unconditionally restart firewall at boot"
contains 'firewall reload failed' "$TURBOACC" "turboacc must emit boot diagnostic log"
contains 'flock -xn 9' "$TURBOACC" "turboacc must use bounded BusyBox-compatible flock -xn loop"

# 7. EQOS lock & xtables -w / --wait=10 (BusyBox 1.33.2 & iptables 1.8.7 compatible)
contains 'command iptables -w 10' "$EQOS_INIT" "eqos init must wait on xtables lock"
contains 'command ip6tables -w 10' "$EQOS_BIN" "eqos bin must wait on xtables lock"
contains 'iptables-restore --wait=10 --noflush' "$LOADBALANCE" "loadbalance must wait on xtables lock using --wait=10"
contains 'iptables-restore --wait=10 --noflush' "$DHCP_MARK" "dhcp_mark must wait on xtables lock using --wait=10"
contains 'ip6tables-restore --wait=10 --noflush' "$DHCP_MARK" "dhcp_mark must wait on ip6tables xtables lock using --wait=10"
contains 'iptables-restore --wait=10 --noflush' "$EQOS_POLICY" "eqos-policy must wait on xtables lock using --wait=10"
absent 'iptables-restore -w10' "$LOADBALANCE" "loadbalance must NOT use invalid -w10 option on iptables 1.8.7"
absent 'iptables-restore -w10' "$DHCP_MARK" "dhcp_mark must NOT use invalid -w10 option on iptables 1.8.7"
absent 'ip6tables-restore -w10' "$DHCP_MARK" "dhcp_mark must NOT use invalid -w10 option on ip6tables 1.8.7"
absent 'iptables-restore -w10' "$EQOS_POLICY" "eqos-policy must NOT use invalid -w10 option on iptables 1.8.7"
contains 'EQOS_LOCK:=/var/lock/eqos_init.lock' "$EQOS_INIT" "eqos init must serialize with flock"
contains 'flock -xn 8' "$EQOS_INIT" "eqos init must use BusyBox-compatible flock -xn loop"
absent 'flock -w' "$EQOS_INIT" "eqos init must NOT use unsupported BusyBox flock -w"

# 8. Pinned downloads and offline cache verification.
for kind in GEOIP GEOSITE; do
	grep -Eq "^${kind}_HASH:=[a-f0-9]{64}$" "$V2RAY_GEO_MK" || fail "missing pinned $kind checksum"
done
absent 'latest/download' "$V2RAY_GEO_MK" "geodata must use a pinned release"
absent 'curl ' "$V2RAY_GEO_MK" "geodata must use the download cache"
contains '| sha256sum -c -' "$V2RAY_GEO_MK" "v2ray-geodata Makefile must verify checksums with sha256sum -c -"
absent '$$(sha256sum' "$V2RAY_GEO_MK" "v2ray-geodata Makefile must not rely on Make eval double-expanded \$\$(sha256sum)"
absent 'PKG_LICENSE_FILES:=LICENSE' "$V2RAY_GEO_MK" "v2ray-geodata Makefile must not reference nonexistent LICENSE file"

# 9. Cross-repo checks against the feeds selected for this build.
[ -f "$MOSDNS_INIT" ] || fail "packages feed missing; set PACKAGES_FEED"
[ -f "$SSR_INIT" ] || fail "LuCI feed missing; set SSR_FEED"
if [ -f "$MOSDNS_INIT" ]; then
	for f in "$MOSDNS_INIT" "$MOSDNS_HOTPLUG" "$MOSDNS_SH"; do
		sh -n "$f" || fail "syntax error in $f"
	done
	contains 'MOSDNS_LOCK=/var/lock/mosdns_init.lock' "$MOSDNS_INIT" "mosdns init must serialize with flock"
	contains 'flock -xn 9' "$MOSDNS_INIT" "mosdns init must use BusyBox-compatible flock -xn loop"
	absent 'flock -w' "$MOSDNS_INIT" "mosdns init must NOT use unsupported BusyBox flock -w"
	absent '&>' "$MOSDNS_INIT" "mosdns init must not contain bashism &>"
	contains 'procd_set_param respawn 3600 5 10' "$MOSDNS_INIT" "mosdns respawn should tolerate transient boot retries"
	contains 'stage_dir="/var/mosdns/.stage.$$"' "$MOSDNS_SH" "mosdns v2dat_dump must use atomic staging directory"
	absent 'rm -f /var/mosdns/geo*.txt' "$MOSDNS_SH" "mosdns v2dat_dump must not rm live geo*.txt before unpacking"
	contains 'skip non-wan ifup' "$MOSDNS_HOTPLUG" "99-mosdns must filter non-WAN interfaces"
fi

if [ -f "$SSR_INIT" ]; then
	for f in "$SSR_INIT" "$SSR_RULES" "$SSR_MONITOR" "$SSR_HOTPLUG" "$SSR_GFW"; do
		sh -n "$f" || fail "syntax error in $f"
	done
	[ -x "$SSR_HOTPLUG" ] || fail "$SSR_HOTPLUG must be executable"
	contains 'mosdns.config.enabled' "$SSR_INIT" "shadowsocksr wait_for_mosdns must query mosdns.config.enabled"
	absent 'mosdns.mosdns.enabled' "$SSR_INIT" "shadowsocksr must not query nonexistent mosdns.mosdns.enabled"
	contains 'flock -xn 1000' "$SSR_INIT" "shadowsocksr must serialize with BusyBox-compatible flock -xn loop"
	absent 'flock -w' "$SSR_INIT" "shadowsocksr must NOT use unsupported BusyBox flock -w"
	absent 'flock -w' "$SSR_RULES" "ssr-rules must NOT use unsupported BusyBox flock -w"
	absent 'iptables-restore -w 10' "$SSR_RULES" "ssr-rules must NOT pass space-separated arg to iptables-restore -w on musl"
	absent 'iptables-restore -w 10' "$SSR_INIT" "shadowsocksr must NOT pass space-separated arg to iptables-restore -w on musl"
	absent 'iptables-restore -w10' "$SSR_RULES" "ssr-rules must NOT use invalid -w10 option on iptables 1.8.7"
	contains 'iptables-restore --wait=10 -n' "$SSR_RULES" "ssr-rules must use iptables 1.8.7-valid --wait=10 -n"
	contains 'invalidate_ipv4' "$SSR_RULES" "SSR policy activation must refresh affected HNAT IPv4 bindings"
	contains '1000>&-' "$SSR_INIT" "shadowsocksr must close lock FD 1000 before spawning daemons"
	contains 'wait_for_wan_and_time' "$SSR_INIT" "shadowsocksr must wait for WAN/time at boot"
	contains 'boot quick NTP sync' "$SSR_INIT" "shadowsocksr must sync RTC-less clock unconditionally on cold boot"
	absent 'flush_hnat_foe' "$SSR_INIT" "shadowsocksr must preserve unrelated HNAT entries"
	contains 'command iptables -w 10' "$SSR_RULES" "ssr-rules must wait on xtables lock"
	contains '--mark 0x4000/0x4000 -j RETURN' "$SSR_RULES" "ssr-rules must bypass Xray outbound mark 0x4000"
	absent '--dport 443 -j REJECT' "$SSR_RULES" "ssr-rules must not use invalid REJECT target in mangle table"
	absent 'IPT="iptables -w' "$SSR_RULES" "ssr-rules must not double-pass -w via both IPT and iptables() wrapper"
	contains 'mark = 16384' "$SSR_GEN_LUA" "gen_config.lua must set Xray outbound sockopt.mark = 16384"
	contains 'error = "/var/log/xray_error.log"' "$SSR_GEN_LUA" "gen_config.lua must log Xray errors to /var/log/xray_error.log"
	absent 'server=\/&\/127.0.0.1\n' "$SSR_GFW" "gfw2ipset.sh must not emit self-looping server=/domain/127.0.0.1"
fi

echo "PASS: Boot stability, SSR+, MosDNS, HNAT, Fullcone, SQM/CAKE regression checks"
