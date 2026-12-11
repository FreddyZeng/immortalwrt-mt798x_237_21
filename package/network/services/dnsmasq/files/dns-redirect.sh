#!/bin/sh
# fw3 may invoke this more than once, including after a targeted stop.
# Always read the current instance records after acquiring the same lock.

redirect_dir=/var/run/dnsmasq-redirect
exec 8>/var/lock/dnsmasq-redirect.lock
flock -x 8 || exit 1

manifest="$redirect_dir/ports"
if [ "$DNS_REDIRECT_UPDATE" = 1 ]; then
	mkdir -p "$redirect_dir" &&
		printf '%s\n' "$DNS_REDIRECT_PORTS" > "$manifest.$$" &&
		mv -f "$manifest.$$" "$manifest" || {
			rm -f "$manifest.$$"
			logger -t dnsmasq "redirect op=$$ phase=publish result=failed"
			exit 1
		}
fi
[ -e "$manifest" ] || exit 0

# A single restore transaction per family keeps the other instances present.
# Preserve full-start precedence (the last configured redirect wins) even
# when an earlier instance reloads. Never copy unrelated rules into our set.
collect_redirect() {
	local cfg="$1" port="$2" dev proto
	case "$cfg" in ''|*[!a-zA-Z0-9_]*) exit 1 ;; esac
	case "$port" in ''|*[!0-9]*) exit 1 ;; esac
	[ "$port" -gt 0 ] && [ "$port" -le 65535 ] || exit 1
	for dev in $devices; do
		for proto in udp tcp; do
			wanted="-A PREROUTING -i $dev -p $proto -m $proto --dport 53 -m comment --comment DNSMASQ:$cfg -j REDIRECT --to-ports $port
$wanted"
		done
	done
}

apply_redirect() {
	local family="$1" current remove
	current="$("$family-save" -t nat)" || return 1
	remove="$(printf '%s\n' "$current" | awk '
		/^-A PREROUTING / && / --comment ("DNSMASQ:[a-zA-Z0-9_]+"|DNSMASQ:[a-zA-Z0-9_]+)( |$)/ && / -j REDIRECT / {
			sub(/^-A /, "-D "); print
		}')" || return 1
	[ -n "$remove$wanted" ] || return 0
	{
		echo '*nat'
		[ -z "$remove" ] || printf '%s\n' "$remove"
		printf '%s' "$wanted"
		echo COMMIT
	} | "$family-restore" --wait=5 --noflush
}

wanted=
devices="$(
	{
		ubus call network.interface.lan status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null
		uci -q get network.lan.device
		echo br-lan
	} | awk 'NF && $0 ~ /^[a-zA-Z0-9_.:-]+$/ && !seen[$0]++'
)" || exit 1
[ -n "$devices" ] || exit 1
ports="$(cat "$manifest")" || exit 1
while read -r cfg port; do
	[ -n "$cfg" ] || continue
	collect_redirect "$cfg" "$port"
done <<EOF
$ports
EOF

for family in iptables ip6tables; do
	if [ "$family" = ip6tables ]; then
		command -v ip6tables >/dev/null 2>&1 || continue
		# ip6tables can be installed without kmod-ipt-nat6.
		if ! ip6tables -w 5 -t nat -S PREROUTING >/dev/null 2>&1 &&
		   ! grep -qx nat /proc/net/ip6_tables_names 2>/dev/null; then
			logger -t dnsmasq -p daemon.debug "redirect op=$$ family=ip6tables nat unavailable"
			continue
		fi
	fi
	apply_redirect "$family" || {
		logger -t dnsmasq "redirect op=$$ family=$family failed, retaining desired state for retry"
		exit 1
	}
done
if [ -z "$wanted" ]; then
	rm -f "$manifest" || exit 1
fi
logger -t dnsmasq -p daemon.debug "redirect op=$$ result=applied" || :
