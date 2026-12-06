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
	local port
	port="$(mosdns_dns_port)"
	netstat -lunp 2>/dev/null | awk -v port="$port" '
		$1 ~ /^udp/ && $4 ~ (":" port "$") && $NF ~ /^[0-9]+\/mosdns$/ { found=1 }
		END { exit !found }
	'
}

mosdns_recover() (
	# Reuse the inherited procd lock descriptor in the service's restart.
	mkdir -p /var/lock
	exec 1000>/var/lock/procd_mosdns.lock
	flock -xn 1000 || return 0
	[ "$(uci -q get mosdns.config.enabled)" = 1 ] || return 0
	mosdns_dns_ready && return 0
	logger -t mosdns-init "recovery: DNS socket is missing on :$(mosdns_dns_port)"
	/etc/init.d/mosdns restart
)
