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
		mark=$((0x$hex % 28 + 2))
		printf '%s %s %s\n' "$ip" "$mac" "$mark"
	done < "$leases" > "$pairs" || return 1

	local insert_pos dhcp_jump=""
	if ! iptables -t mangle -C eqos -j eqos_dhcp 2>/dev/null; then
		insert_pos="$(iptables -t mangle -S eqos 2>/dev/null | awk '
			/^-A eqos / { n++; if ($0 ~ /192\.168\.109\.0\/24/) { print n; found=1; exit } }
			END { if (!found) print 0 }
		')"
		if [ "${insert_pos:-0}" -ge 1 ]; then
			dhcp_jump="-I eqos $insert_pos -j eqos_dhcp"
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
		if (unset -f ip6tables 2>/dev/null; command -v ip6tables >/dev/null 2>&1) &&
		   command -v ip6tables-restore >/dev/null 2>&1; then
			local v6_cnt v6_jump=""
			if ! ip6tables -t mangle -C eqos -j eqos_dhcp 2>/dev/null; then
				v6_cnt="$(ip6tables -t mangle -S eqos 2>/dev/null | grep -c '^-A eqos ' || true)"
				if [ "${v6_cnt:-0}" -ge 5 ]; then
					v6_jump='-I eqos 6 -j eqos_dhcp'
				else
					v6_jump='-A eqos -j eqos_dhcp'
				fi
			fi
			(
				echo '*mangle'
				echo ':eqos_dhcp - [0:0]'
				echo '-F eqos_dhcp'
				[ -z "$v6_jump" ] || echo "$v6_jump"
				while read -r ip mac mark; do
					echo "-A eqos_dhcp -m mac --mac-source $mac -j MARK --set-xmark $mark/0x3f"
				done < "$pairs"
				echo 'COMMIT'
			) | ip6tables-restore --wait=10 --noflush || return 1
		fi
		if (unset -f ebtables 2>/dev/null; command -v ebtables >/dev/null 2>&1); then
			ebtables -t nat -N eqos_dhcp 2>/dev/null || true
			ebtables -t nat -F eqos_dhcp || return 1
			while read -r ip mac mark; do
				ebtables -t nat -A eqos_dhcp -p ipv6 -d "$mac" -j mark --mark-and 0xffffffc0 --mark-target CONTINUE || return 1
				ebtables -t nat -A eqos_dhcp -p ipv6 -d "$mac" -j mark --mark-or "$((mark + 32))" --mark-target CONTINUE || return 1
			done < "$pairs"
			if ! ebtables -t nat -L eqos 2>/dev/null | grep -qE -- '-j eqos_dhcp( |$)'; then
				ebtables -t nat -I eqos 2 -p ipv6 -j eqos_dhcp 2>/dev/null ||
					ebtables -t nat -A eqos -p ipv6 -j eqos_dhcp || return 1
			fi
		fi
	fi

	dhcp_previous="$EQOS_STATE/dhcp-applied"
	[ -f "$dhcp_previous" ] || dhcp_previous=/dev/null
	eqos_rebind_ipv4 "$(eqos_changed_addrs "$dhcp_previous" "$pairs")" || return 1
	if [ "$ipv6" = 1 ]; then
		eqos_rebind_macs "$(awk '
			FILENAME == ARGV[1] { old[$2] = $3; next }
			{ new[$2] = $3 }
			END {
				for (m in old) if (old[m] != new[m]) print m
				for (m in new) if (!(m in old)) print m
			}
		' "$dhcp_previous" "$pairs")" || return 1
	fi
	mv -f "$pairs" "$EQOS_STATE/dhcp-applied" || return 1
	log_debug "DHCP policy applied (leases=$(wc -l < "$EQOS_STATE/dhcp-applied"))"
}
