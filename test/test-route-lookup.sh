#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$ROOT/package/mtk/applications/luci-app-eqos-mtk/root/lib/functions/eqos-wan.sh"

test_dir="$(mktemp -d)"
trap 'rm -f "$test_dir/iptables-restore" "$test_dir/calls" "$test_dir/rules" "$test_dir/wan-routes" "$test_dir/wan-next" "$test_dir/wan-serial" "$test_dir/ipv4-clients" "$test_dir/clients"; rmdir "$test_dir"' EXIT
EQOS_STATE="$test_dir"
export TEST_RULES="$test_dir/rules"
export PATH="$test_dir:$PATH"

cat > "$test_dir/iptables-restore" <<'RESTORE'
#!/bin/sh
cat >> "$TEST_RULES"
RESTORE
chmod +x "$test_dir/iptables-restore"

log_debug() { :; }
iptables() { return 1; }
eqos_wan_device() { echo "$1"; }

ip() {
	case "$*" in
		"-4 route show default dev pppoe-wan")
			echo "default dev pppoe-wan scope link" ;;
		"-4 route show default dev pppoe-wan2")
			echo "default via 203.0.113.2 dev pppoe-wan2 proto static" ;;
		"-4 route show default dev missing")
			return 0 ;;
		"-4 rule show pref "*)
			return 0 ;;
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

printf '%s\n' '192.0.2.8 0 0 regular - 1' > "$test_dir/clients"
: > "$TEST_RULES"
loadbalance pppoe-wan,pppoe-wan2 "$test_dir/clients"
assert "-4 route replace default dev pppoe-wan proto static table 200" "$test_dir/calls"
assert "-4 route replace default via 203.0.113.2 dev pppoe-wan2 proto static table 210" "$test_dir/calls"
assert "-A eqos_wan -m mark --mark 0 -s 192.0.2.8/32 -j MARK --set-mark 21" "$TEST_RULES"

loadbalance pppoe-wan,missing "$test_dir/clients"
assert "-4 route del default proto static table 210" "$test_dir/calls"
[ "$(wc -l < "$test_dir/wan-routes")" -eq 1 ]

loadbalance "" "$test_dir/clients"
[ ! -s "$test_dir/wan-routes" ]
assert "-4 route del default proto static table 200" "$test_dir/calls"
echo "PASS: WAN route, gateway, binding, removal and disabled configuration"
