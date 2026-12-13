mosdns_dns_port() {
	local config port custom_port

	port="$(uci -q get mosdns.config.listen_port)"
	config="$(uci -q get mosdns.config.configfile)"
	if [ -n "$config" ] && [ "$config" != "/var/etc/mosdns.json" ] && [ -r "$config" ]; then
		custom_port="$(awk '
			/^[[:space:]]+listen:/ {
				line = $0
				sub(/#.*/, "", line)
				n = split(line, f, /[:"'\'' \t]+/)
				for (i = n; i >= 2; i--) {
					if (f[i] ~ /^[0-9]+$/ && f[i] > 0) {
						print f[i]
						exit
					}
				}
			}
		' "$config")"
		[ -z "$custom_port" ] || port="$custom_port"
	fi
	[ -n "$port" ] || port=5335
	echo "$port"
}

mosdns_dns_ready() {
	local port redirect
	port="$(mosdns_dns_port)"
	redirect="$(uci -q get mosdns.config.redirect)"
	[ ! -e /var/run/mosdns.redirect.pending ] || return 1
	if [ "$redirect" = 1 ]; then
		[ "$(cat /var/run/mosdns.redirect 2>/dev/null)" = "$port" ] || return 1
	fi
	netstat -lunp 2>/dev/null | awk -v port="$port" -v redirect="$redirect" '
		$1 ~ /^udp/ && $4 ~ (":" port "$") && $NF ~ /^[0-9]+\/mosdns$/ {
			if (redirect != 1 || $4 ~ /^(127\.0\.0\.1|0\.0\.0\.0|::|\[::\]|\*):/) found=1
		}
		END { exit !found }
	'
}

mosdns_recover() (
	# Reuse the inherited procd lock descriptor in the service's restart.
	mkdir -p /var/lock
	exec 1000>/var/lock/procd_mosdns.lock
	flock -xn 1000 || return 0
	local mosdns_enabled
	mosdns_enabled="$(uci -q get mosdns.config.enabled)"
	# A completed explicit stop has an empty marker. An interrupted stop
	# still owns the listener until both dnsmasq and procd acknowledge it.
	if [ -e /var/run/mosdns.stopped ] || [ "$mosdns_enabled" = 0 ]; then
		[ -s /var/run/mosdns.stopped ] || [ -e /var/run/mosdns.redirect.pending ] || return 0
		logger -t mosdns-init "recovery: retrying pending stop"
		/etc/init.d/mosdns stop
		return $?
	fi
	[ "$mosdns_enabled" = 1 ] || return 0
	mosdns_dns_ready && return 0
	logger -t mosdns-init "recovery: listener or redirect is not ready on :$(mosdns_dns_port)"
	/etc/init.d/mosdns restart
)
