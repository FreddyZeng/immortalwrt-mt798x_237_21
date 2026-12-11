#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$ROOT/package/mtk/applications/luci-app-eqos-mtk/root/lib/functions/eqos-wan.sh"
. "$ROOT/package/mtk/applications/luci-app-eqos-mtk/root/lib/functions/eqos-policy.sh"
. "$ROOT/files/lib/functions/mosdns-health.sh"

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
EQOS_STATE="$test_dir"
export TEST_RULES="$test_dir/rules"
export TEST_ATTACHED="$test_dir/attached"
export TEST_RESTORE_CALLS="$test_dir/restore-calls"
export TEST_RESTORE_FAIL="$test_dir/restore-fail"
export PATH="$test_dir:$PATH"

cat > "$test_dir/iptables-restore" <<'RESTORE'
#!/bin/sh
set -eu
for arg in "$@"; do
	case "$arg" in
		--wait=[0-9]*|--noflush|-n) ;;
		*)
			echo "FAIL: invalid iptables-restore option [$arg] for OpenWrt 21.02 iptables 1.8.7" >&2
			exit 2
			;;
	esac
done
printf '%s\n' "$*" >> "$TEST_RESTORE_CALLS"
if [ -f "$TEST_RESTORE_FAIL" ]; then
	cat >/dev/null
	exit 1
fi
buf="$(cat)"
printf '%s\n' "$buf" >> "$TEST_RULES"
if printf '%s\n' "$buf" | grep -Fqx -- '-A PREROUTING -i br-lan -j eqos_wan'; then
	: > "$TEST_ATTACHED"
fi
if printf '%s\n' "$buf" | grep -Fqx -- '-D PREROUTING -i br-lan -j eqos_wan'; then
	if [ ! -f "$TEST_ATTACHED" ]; then
		echo "FAIL: attempted -D PREROUTING when eqos_wan was not attached" >&2
		exit 1
	fi
	rm -f "$TEST_ATTACHED"
fi
RESTORE
chmod +x "$test_dir/iptables-restore"

log_debug() { :; }
iptables() {
	case "$*" in
		"-t mangle -C PREROUTING -i br-lan -j eqos_wan")
			[ -f "$TEST_ATTACHED" ]
			return $?
			;;
	esac
	return 1
}
eqos_wan_device() { echo "$1"; }

ip() {
	case "$*" in
		"-4 route show default dev pppoe-wan")
			echo "default dev pppoe-wan scope link" ;;
		"-4 route show default dev pppoe-wan2")
			echo "default via 203.0.113.2 dev pppoe-wan2 proto static" ;;
		"-4 route show default dev missing")
			[ ! -f "$test_dir/route-discovery-fail" ] || return 7
			return 0 ;;
		"-4 rule show pref 24021 table 210")
			[ ! -f "$test_dir/rule-query-fail" ] || return 5
			[ ! -f "$test_dir/rule-del-fail" ] ||
				echo '24021: from all fwmark 0x2000000/0xf000000 lookup 210'
			;;
		"-4 rule show pref "*)
			return 0 ;;
		"-4 -N route show table all exact default proto static")
			[ ! -f "$test_dir/route-query-fail" ] || return 5
			[ ! -f "$test_dir/route-del-fail" ] ||
				echo 'default via 203.0.113.2 dev pppoe-wan2 table 210 proto static'
			;;
		"-4 route del default via 203.0.113.2 dev pppoe-wan2 proto static table 210")
			echo "$*" >> "$test_dir/calls"
			[ ! -f "$test_dir/route-del-fail" ]
			;;
		"-4 rule del "*)
			echo "$*" >> "$test_dir/calls"
			return 1 ;; # last deletion for this allocation
		*)
			echo "$*" >> "$test_dir/calls" ;;
	esac
}

assert() {
	if ! grep -Fqx -- "$1" "$2"; then
		echo "FAIL: expected [$1] in $(basename "$2")" >&2
		exit 1
	fi
}

# 1. Single-WAN no-op: must NOT call iptables-restore when disabled and detached
printf '%s\n' '192.0.2.8 0 0 regular - 1' > "$test_dir/clients"
: > "$TEST_RULES"
: > "$TEST_RESTORE_CALLS"
loadbalance "" "$test_dir/clients"
[ ! -s "$TEST_RESTORE_CALLS" ] || { echo "FAIL: single-WAN no-op should not call iptables-restore" >&2; exit 1; }

# 2. Multi-WAN attach + binding
loadbalance pppoe-wan,pppoe-wan2 "$test_dir/clients"
assert "-4 route replace default dev pppoe-wan proto static table 200" "$test_dir/calls"
assert "-4 route replace default via 203.0.113.2 dev pppoe-wan2 proto static table 210" "$test_dir/calls"
assert "-A PREROUTING -i br-lan -j eqos_wan" "$TEST_RULES"
assert "-A eqos_wan -m mark --mark 0/0x0f000000 -s 192.0.2.8/32 -j MARK --set-xmark 0x02000000/0x0f000000" "$TEST_RULES"
[ -f "$TEST_ATTACHED" ]

touch "$test_dir/route-discovery-fail"
if loadbalance pppoe-wan,missing "$test_dir/clients"; then
	echo "FAIL: rejected FIB query was interpreted as a removed WAN" >&2
	exit 1
fi
grep -q ' 210 ' "$test_dir/wan-routes"
[ -f "$TEST_ATTACHED" ]
rm -f "$test_dir/route-discovery-fail"

# A01. Two failed deletions preserve the previous plan. A successful retry clears slot 210.
touch "$test_dir/route-del-fail"
for attempt in 1 2; do
	if loadbalance pppoe-wan,missing "$test_dir/clients"; then
		echo "FAIL: WAN removal acknowledged a surviving route on attempt $attempt" >&2
		exit 1
	fi
	grep -q ' 210 ' "$test_dir/wan-routes"
	[ ! -f "$TEST_ATTACHED" ]
done
touch "$test_dir/route-query-fail"
if eqos_wan_rollback "$test_dir/wan-routes"; then
	echo "FAIL: WAN rollback acknowledged a failed FIB dump" >&2
	exit 1
fi
grep -q ' 210 ' "$test_dir/wan-routes"
rm -f "$test_dir/route-query-fail" "$test_dir/route-del-fail"

for fault in rule-query-fail rule-del-fail; do
	touch "$test_dir/$fault"
	if eqos_wan_rollback "$test_dir/wan-routes"; then
		echo "FAIL: WAN rollback acknowledged fault $fault" >&2
		exit 1
	fi
	grep -q ' 210 ' "$test_dir/wan-routes"
	rm -f "$test_dir/$fault"
done

# 3. Remove one WAN: must detach (-D PREROUTING) then re-attach (-A PREROUTING)
loadbalance pppoe-wan,missing "$test_dir/clients"
assert "-4 route del default via 203.0.113.2 dev pppoe-wan2 proto static table 210" "$test_dir/calls"
assert "-D PREROUTING -i br-lan -j eqos_wan" "$TEST_RULES"
[ "$(wc -l < "$test_dir/wan-routes")" -eq 1 ]
[ -f "$TEST_ATTACHED" ]

# 4. Rollback when iptables-restore fails: routes still cleaned, state preserved, returns non-zero
: > "$test_dir/calls"
: > "$TEST_RESTORE_FAIL"
if eqos_wan_rollback "$test_dir/wan-routes"; then
	echo "FAIL: eqos_wan_rollback must fail when iptables-restore fails" >&2
	exit 1
fi
assert "-4 route del default dev pppoe-wan proto static table 200" "$test_dir/calls"
[ -s "$test_dir/wan-routes" ] || { echo "FAIL: wan-routes must remain non-empty when iptables detach failed" >&2; exit 1; }
rm -f "$TEST_RESTORE_FAIL"

# 5. Rollback succeeds: detaches chain, cleans routes, clears state
eqos_wan_rollback "$test_dir/wan-routes"
[ ! -s "$test_dir/wan-routes" ]
[ ! -f "$TEST_ATTACHED" ]

# 6. Re-enable then disable cleanly via loadbalance ""
loadbalance pppoe-wan "$test_dir/clients"
[ -f "$TEST_ATTACHED" ]
: > "$test_dir/calls"
loadbalance "" "$test_dir/clients"
[ ! -s "$test_dir/wan-routes" ]
[ ! -f "$TEST_ATTACHED" ]
assert "-4 route del default dev pppoe-wan proto static table 200" "$test_dir/calls"

# 7. eqos-policy.sh 256-entry kernel parameter cap
: > "$test_dir/clients-256"
i=1
while [ "$i" -le 256 ]; do
	printf '10.0.%d.%d 0 0 vip - -\n' $((i / 256)) $((i % 256)) >> "$test_dir/clients-256"
	i=$((i + 1))
done
eqos_prepare_ipv4_policy "$test_dir/clients-256"
[ "$(wc -l < "$test_dir/ipv4-policy")" -eq 256 ]

cp "$test_dir/clients-256" "$test_dir/clients-257"
printf '10.0.1.1 0 0 limited - -\n' >> "$test_dir/clients-257"
if eqos_prepare_ipv4_policy "$test_dir/clients-257"; then
	echo "FAIL: eqos_prepare_ipv4_policy must reject >256 entries" >&2
	exit 1
fi

# 8. mosdns-health.sh single-quoted, double-quoted, and tab-indented YAML parsing
uci() {
	case "$3" in
		mosdns.config.listen_port) echo "5335" ;;
		mosdns.config.configfile) echo "$test_dir/mosdns.yaml" ;;
	esac
}
printf "plugins:\n  - tag: main\n    args:\n      listen: ':5353'\n" > "$test_dir/mosdns.yaml"
[ "$(mosdns_dns_port)" = "5353" ] || { echo "FAIL: single-quoted YAML listen parse failed" >&2; exit 1; }
printf 'plugins:\n\tlisten: "127.0.0.1:5354"\n' > "$test_dir/mosdns.yaml"
[ "$(mosdns_dns_port)" = "5354" ] || { echo "FAIL: tab+double-quoted YAML listen parse failed" >&2; exit 1; }
printf "plugins:\n  listen: :5355\n" > "$test_dir/mosdns.yaml"
[ "$(mosdns_dns_port)" = "5355" ] || { echo "FAIL: unquoted YAML listen parse failed" >&2; exit 1; }
printf 'plugins:\n  listen: "[2001:4860::1]:5353"\n' > "$test_dir/mosdns.yaml"
[ "$(mosdns_dns_port)" = "5353" ] || { echo "FAIL: IPv6 literal YAML listen parse failed" >&2; exit 1; }
printf 'plugins:\n  listen: "[2001:4860::1]:5353" # comment 9999\n' > "$test_dir/mosdns.yaml"
[ "$(mosdns_dns_port)" = "5353" ] || { echo "FAIL: IPv6 literal + inline comment YAML listen parse failed" >&2; exit 1; }
printf "plugins:\n  listen: '[::]:5356'\n" > "$test_dir/mosdns.yaml"
[ "$(mosdns_dns_port)" = "5356" ] || { echo "FAIL: single-quoted IPv6 wildcard YAML listen parse failed" >&2; exit 1; }

# 9. turboacc firewall_nat_applied(): fullcone=2 -> 0 / 2 -> 1 stale detection & third-party MASQUERADE tolerance
eval "$(sed -n '/^nat_modes()/,/^}/p; /^firewall_nat_applied()/,/^}/p' "$ROOT/package/mtk/applications/luci-app-turboacc-mtk/root/etc/init.d/turboacc")"
cat > "$test_dir/fw3" <<'FW3EOF'
#!/bin/sh
cat "$TEST_FW3_OUT"
FW3EOF
cat > "$test_dir/iptables-save" <<'IPTEOF'
#!/bin/sh
cat "$TEST_IPTSAVE_OUT"
IPTEOF
chmod +x "$test_dir/fw3" "$test_dir/iptables-save"
export TEST_FW3_OUT="$test_dir/fw3.out"
export TEST_IPTSAVE_OUT="$test_dir/iptsave.out"

# 9a. fullcone=2 -> 0: stale MASQUERADE --mode fullcone MUST FAIL even when a plain MASQUERADE exists
printf '%s\n' 'iptables -t nat -A zone_wan_postrouting -j MASQUERADE' > "$TEST_FW3_OUT"
printf '%s\n%s\n' '-A zone_wan_postrouting -j MASQUERADE --mode fullcone' '-A zone_wan_postrouting -s 10.9.0.0/24 -j MASQUERADE' > "$TEST_IPTSAVE_OUT"
if firewall_nat_applied 9>/dev/null; then
	echo "FAIL: turboacc must reject stale MASQUERADE --mode fullcone on 2->0 transition" >&2
	exit 1
fi

# 9b. fullcone=2 -> 1: stale MASQUERADE --mode fullcone alongside FULLCONENAT MUST FAIL
printf '%s\n' 'iptables -t nat -A zone_wan_postrouting -j FULLCONENAT' > "$TEST_FW3_OUT"
printf '%s\n%s\n' '-A zone_wan_postrouting -j FULLCONENAT' '-A zone_wan_postrouting -j MASQUERADE --mode fullcone' > "$TEST_IPTSAVE_OUT"
if firewall_nat_applied 9>/dev/null; then
	echo "FAIL: turboacc must reject stale MASQUERADE --mode fullcone on 2->1 transition" >&2
	exit 1
fi

# A03. Identical chain/target/mode with a different source is not an ACK.
printf '%s\n' 'iptables -t nat -A zone_wan_postrouting -s 192.0.2.0/24 -j MASQUERADE' > "$TEST_FW3_OUT"
printf '%s\n' '-A zone_wan_postrouting -s 198.51.100.0/24 -j MASQUERADE' > "$TEST_IPTSAVE_OUT"
if firewall_nat_applied 9>/dev/null; then
	echo "FAIL: turboacc acknowledged a different NAT source scope" >&2
	exit 1
fi

# fw3 prints dotted masks, while iptables-save prints CIDR prefixes.
printf '%s\n' 'iptables -t nat -A zone_wan_postrouting ! -s 192.0.2.0/255.255.255.0 -d 198.51.100.1/255.255.255.255 -j MASQUERADE' > "$TEST_FW3_OUT"
printf '%s\n' '-A zone_wan_postrouting ! -s 192.0.2.0/24 -d 198.51.100.1/32 -j MASQUERADE' > "$TEST_IPTSAVE_OUT"
firewall_nat_applied 9>/dev/null

printf '%s\n' 'iptables -t nat -A zone_wan_postrouting -s 192.0.2.0/24 -j FULLCONENAT' > "$TEST_FW3_OUT"
printf '%s\n' '-A zone_wan_postrouting -j MASQUERADE' '-A zone_wan_postrouting -s 192.0.2.0/24 -j FULLCONENAT' > "$TEST_IPTSAVE_OUT"
if firewall_nat_applied 9>/dev/null; then
	echo "FAIL: catch-all MASQUERADE shadowed fw3 FULLCONENAT but returned success" >&2
	exit 1
fi

# 9c. fullcone=2 applied + third-party plain MASQUERADE MUST PASS
printf '%s\n' 'iptables -t nat -A zone_wan_postrouting -j MASQUERADE --mode fullcone' > "$TEST_FW3_OUT"
printf '%s\n%s\n' '-A zone_wan_postrouting -j MASQUERADE --mode fullcone' '-A zone_docker_postrouting -j MASQUERADE' > "$TEST_IPTSAVE_OUT"
firewall_nat_applied 9>/dev/null || { echo "FAIL: turboacc should tolerate third-party plain MASQUERADE" >&2; exit 1; }

# A03. Even with identical UCI and no pending file, repair runtime drift.
sed -e "s|/var/lock|$test_dir/turbo-lock|g" \
	-e "s|/var/run|$test_dir/turbo-run|g" \
	-e "s|/etc/init.d/firewall|$test_dir/firewall|g" \
	"$ROOT/package/mtk/applications/luci-app-turboacc-mtk/root/etc/init.d/turboacc" > "$test_dir/turbo-init"
. "$test_dir/turbo-init"
config_load() { :; }
config_get() {
	case "$1" in
		fullcone) fullcone=2 ;;
		tcpcca) tcpcca=cubic ;;
		fastpath) fastpath= ;;
	esac
}
flock() { :; }
sysctl() { :; }
logger() { :; }
lsmod() { :; }
uci() {
	case "$2" in
		get) echo 2 ;;
		*) printf '%s\n' "$*" >> "$test_dir/turbo-uci-writes" ;;
	esac
}
cat > "$test_dir/firewall" <<'FWEVENT'
#!/bin/sh
printf '%s\n' "$1" >> "$TEST_IPTSAVE_OUT.reloads"
[ -f "$TEST_IPTSAVE_OUT.allow-reload" ] || exit 7
sed 's/^iptables -t nat //' "$TEST_FW3_OUT" > "$TEST_IPTSAVE_OUT"
FWEVENT
chmod +x "$test_dir/firewall"
printf '%s\n' '-A zone_wan_postrouting -j MASQUERADE' > "$TEST_IPTSAVE_OUT"
for attempt in 1 2; do
	if start; then
		echo "FAIL: TurboACC start acknowledged unverified runtime drift" >&2
		exit 1
	fi
	[ -f "$test_dir/turbo-run/turboacc-firewall.pending" ]
done
touch "$TEST_IPTSAVE_OUT.allow-reload"
start
[ ! -f "$test_dir/turbo-run/turboacc-firewall.pending" ]
[ ! -f "$test_dir/turbo-uci-writes" ]
[ "$(wc -l < "$TEST_IPTSAVE_OUT.reloads")" -eq 3 ]
start
[ "$(wc -l < "$TEST_IPTSAVE_OUT.reloads")" -eq 3 ]

echo "PASS: WAN route, rollback, iptables-restore 1.8.7 CLI, 256-cap, mosdns YAML/IPv6, and turboacc fullcone=2 checks"
