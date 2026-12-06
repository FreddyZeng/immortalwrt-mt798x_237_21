# Rebuild only the chains owned by the DHCP classifier. The caller holds
# eqos_init.lock and supplies the applied (not newly edited) device policy.

eqos_dhcp_rules() {
	local clients="$1" ipv6="$2" leasefile leases pairs ip mac mark hex dhcp_previous
	leasefile="$(uci -q get 'dhcp.@dnsmasq[0].leasefile')"
	[ -n "$leasefile" ] || leasefile=/tmp/dhcp.leases
	[ -r "$leasefile" ] || leasefile=/dev/null
	leases="$EQOS_STATE/dhcp-leases"
	pairs="$EQOS_STATE/dhcp-pairs"

	awk '
		function ipv4(ip, parts, n, i) {
			n = split(ip, parts, ".")
			if (n != 4) return 0
			for (i = 1; i <= n; i++)
				if (parts[i] !~ /^[0-9]+$/ || parts[i] > 255) return 0
			return 1
		}
		FILENAME == ARGV[1] { explicit_ip[$1]=1; explicit_mac[$5]=1; next }
		{
			mac=tolower($2)
			if (!ipv4($3) || length(mac) != 17 ||
			    mac !~ /^([0-9a-f][0-9a-f]:)+[0-9a-f][0-9a-f]$/ ||
			    explicit_ip[$3] || explicit_mac[mac]) next
			addresses[$3]=mac
		}
		END { for (ip in addresses) print ip, addresses[ip] }
	' "$clients" "$leasefile" > "$leases" || return 1

	while read -r ip mac; do
		hex="$(echo "$mac" | tr -d :)"
		mark=$((0x$hex % 29 + 2))
		printf '%s %s %s\n' "$ip" "$mac" "$mark"
	done < "$leases" > "$pairs" || return 1

	local rule_cnt dhcp_jump=""
	if ! iptables -t mangle -C eqos -j eqos_dhcp 2>/dev/null; then
		rule_cnt="$(iptables -t mangle -S eqos 2>/dev/null | grep -c '^-A eqos ' || true)"
		if [ "${rule_cnt:-0}" -ge 2 ]; then
			dhcp_jump='-I eqos 3 -j eqos_dhcp'
		else
			dhcp_jump='-A eqos -j eqos_dhcp'
		fi
	fi

	(
		echo '*mangle'
		echo ':eqos_dhcp - [0:0]'
		echo '-F eqos_dhcp'
		[ -z "$dhcp_jump" ] || echo "$dhcp_jump"
		while read -r ip mac mark; do
			echo "-A eqos_dhcp -s $ip/32 -j DSCP --set-dscp $mark"
			echo "-A eqos_dhcp -d $ip/32 -j DSCP --set-dscp $((mark + 32))"
		done < "$pairs"
		echo 'COMMIT'
	) | iptables-restore --wait=10 --noflush || return 1

	if [ "$ipv6" = 1 ]; then
		(
			echo '*mangle'
			echo ':eqos_dhcp - [0:0]'
			echo '-F eqos_dhcp'
			ip6tables -t mangle -C eqos -j eqos_dhcp 2>/dev/null || echo '-I eqos 1 -j eqos_dhcp'
			while read -r ip mac mark; do
				echo "-A eqos_dhcp -m mac --mac-source $mac -j MARK --set-mark $mark"
			done < "$pairs"
			echo 'COMMIT'
		) | ip6tables-restore --wait=10 --noflush || return 1
		ebtables -t nat -N eqos_dhcp 2>/dev/null || true
		ebtables -t nat -F eqos_dhcp || return 1
		while read -r ip mac mark; do
			ebtables -t nat -A eqos_dhcp -p ipv6 -d "$mac" -j mark --mark-set "$((mark + 32))" || return 1
		done < "$pairs"
		while ebtables -t nat -D eqos -p ipv6 -j eqos_dhcp 2>/dev/null; do :; done
		ebtables -t nat -I eqos 1 -p ipv6 -j eqos_dhcp || return 1
	fi

	dhcp_previous="$EQOS_STATE/dhcp-applied"
	[ -f "$dhcp_previous" ] || dhcp_previous=/dev/null
	eqos_rebind_ipv4 "$(eqos_changed_addrs "$dhcp_previous" "$pairs")" || return 1
	mv -f "$pairs" "$EQOS_STATE/dhcp-applied" || return 1
	log_debug "DHCP policy applied (leases=$(wc -l < "$EQOS_STATE/dhcp-applied"))"
}
