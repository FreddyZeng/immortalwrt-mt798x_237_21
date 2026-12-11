# Publish an entire validated explicit VIP/limit policy in a single write.
eqos_prepare_ipv4_policy() {
	awk '
		$1 != "-" { kind[$1]=$4 }
		END { for (ip in kind) {
			if (kind[ip]=="vip") print "v:" ip
			if (kind[ip]=="limited") print "l:" ip
		} }
	' "$1" > "$EQOS_STATE/ipv4-policy" || return 1
	if [ "$(wc -l < "$EQOS_STATE/ipv4-policy")" -gt 256 ] ||
	   [ "$(wc -c < "$EQOS_STATE/ipv4-policy")" -ge 4096 ]; then
		log_debug "IPv4 priority policy exceeds the kernel parameter limit"
		return 1
	fi
}

eqos_publish_ipv4_policy() {
	local param="${EQOS_IPV4_POLICY_PARAM:-/sys/module/mtk_eqos_policy/parameters/ipv4_devices}"
	[ -e "$param" ] || return 0
	# A zero-length write never invokes a sysfs store callback.
	[ -s "$EQOS_STATE/ipv4-policy" ] || echo > "$EQOS_STATE/ipv4-policy"
	dd if="$EQOS_STATE/ipv4-policy" of="$param" bs=4096 2>/dev/null
}

eqos_wan_devs() {
	local iface dev
	(
		ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}'
		for iface in wan wan6; do
			dev="$(ubus call "network.interface.$iface" status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)"
			[ -n "$dev" ] && echo "$dev"
		done
		for iface in $(uci -q get eqos.config.interface 2>/dev/null | tr ',' ' '); do
			dev="$(ubus call "network.interface.$iface" status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)"
			[ -n "$dev" ] && echo "$dev"
		done
	) | awk 'NF && $0 ~ /^[a-zA-Z0-9_.:-]+$/ && !seen[$0]++'
}

eqos_enrich_client_macs() {
	local clients="$1" leasefile neigh_file enriched
	[ -r "$clients" ] || return 0
	leasefile="$(uci -q get 'dhcp.@dnsmasq[0].leasefile' 2>/dev/null)"
	[ -n "$leasefile" ] || leasefile=/tmp/dhcp.leases
	[ -r "$leasefile" ] || leasefile=/dev/null

	neigh_file="$EQOS_STATE/client-neigh"
	enriched="$EQOS_STATE/clients-enriched"
	ip neigh show 2>/dev/null > "$neigh_file" || : > "$neigh_file"

	awk '
		function valid_unicast_mac(m, c) {
			m = tolower(m)
			if (length(m) != 17) return 0
			if (m !~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/) return 0
			if (m == "00:00:00:00:00:00") return 0
			c = substr(m, 2, 1)
			if (c ~ /[13579bdf]/) return 0
			return 1
		}
		FILENAME == ARGV[1] {
			if (FNR == 1) next
			if ($3 == "0x0") next
			m = tolower($4)
			if (valid_unicast_mac(m) && !ip2mac[$1]) ip2mac[$1] = m
			next
		}
		FILENAME == ARGV[2] {
			state = $NF
			if (state == "FAILED" || state == "INCOMPLETE") next
			m = ""
			for (i = 2; i < NF; i++) {
				if ($i == "lladdr") { m = tolower($(i + 1)); break }
			}
			if (valid_unicast_mac(m) && !ip2mac[$1]) ip2mac[$1] = m
			next
		}
		FILENAME == ARGV[3] {
			m = tolower($2)
			if (valid_unicast_mac(m) && !ip2mac[$3]) ip2mac[$3] = m
			next
		}
		{
			ip = $1; mac = $5
			if (ip != "-" && mac == "-" && ip2mac[ip] != "")
				$5 = ip2mac[ip]
			print $1, $2, $3, $4, $5, $6
		}
	' "$([ -r "${EQOS_ARP_FILE:-/proc/net/arp}" ] && echo "${EQOS_ARP_FILE:-/proc/net/arp}" || echo /dev/null)" \
	  "$neigh_file" \
	  "$leasefile" \
	  "$clients" > "$enriched" || { rm -f "$neigh_file" "$enriched"; return 1; }
	rm -f "$neigh_file"
	mv -f "$enriched" "$clients" || { rm -f "$enriched"; return 1; }
}

eqos_changed_macs() {
	awk '
		function valid_unicast_mac(m, c) {
			m = tolower(m)
			if (length(m) != 17) return 0
			if (m !~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/) return 0
			if (m == "00:00:00:00:00:00") return 0
			c = substr(m, 2, 1)
			if (c ~ /[13579bdf]/) return 0
			return 1
		}
		FILENAME == ARGV[1] {
			m = tolower($5)
			if (valid_unicast_mac(m)) old[m] = $2 ":" $3 ":" $4
			next
		}
		{
			m = tolower($5)
			if (valid_unicast_mac(m)) new[m] = $2 ":" $3 ":" $4
		}
		END {
			for (m in old) if (old[m] != new[m]) print m
			for (m in new) if (!(m in old)) print m
		}
	' "$1" "$2"
}

eqos_rebind_macs() {
	local file="${EQOS_HNAT_DEBUGFS:-/sys/kernel/debug/hnat}/invalidate_mac"
	local input="$EQOS_STATE/foe-macs" batch="$EQOS_STATE/foe-mac-batch" line
	[ -w "$file" ] || return 0
	printf '%s\n' "$1" | awk '
		{
			m = tolower($0)
			if (length(m) == 17 && m ~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/ &&
			    m != "00:00:00:00:00:00" && substr(m, 2, 1) !~ /[13579bdf]/ &&
			    !seen[m]++)
				print m
		}
	' | awk '
		{
			printf "%s%s", (count ? " " : ""), $0
			count++
			if (count == 128) { printf "\n"; count = 0 }
		}
		END { if (count) printf "\n" }
	' > "$input" || return 1
	while read -r line; do
		[ -n "$line" ] || continue
		printf '%s\n' "$line" > "$batch" || return 1
		dd if="$batch" of="$file" bs=4096 2>/dev/null || return 1
	done < "$input"
	rm -f "$input" "$batch"
}

eqos_sync_vip_macs() {
	local clients="${1:-/dev/null}" ipv6="${2:-0}"
	local param="${EQOS_VIP_MACS_PARAM:-/sys/module/mtk_eqos_policy/parameters/vip_macs}"
	local leasefile neigh_file mac_file param_file prev_file changed_macs mac
	leasefile="$(uci -q get 'dhcp.@dnsmasq[0].leasefile' 2>/dev/null)"
	[ -n "$leasefile" ] || leasefile=/tmp/dhcp.leases
	[ -r "$leasefile" ] || leasefile=/dev/null

	neigh_file="$EQOS_STATE/vip-neigh"
	mac_file="$EQOS_STATE/vip-macs"
	param_file="$EQOS_STATE/vip-macs-param"
	prev_file="$EQOS_STATE/vip-macs-applied"
	ip neigh show 2>/dev/null > "$neigh_file" || : > "$neigh_file"

	awk '
		function valid_unicast_mac(m, c) {
			m = tolower(m)
			if (length(m) != 17) return 0
			if (m !~ /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/) return 0
			if (m == "00:00:00:00:00:00") return 0
			c = substr(m, 2, 1)
			if (c ~ /[13579bdf]/) return 0
			return 1
		}
		function is_static_vip_ip(ip, p, n) {
			n = split(ip, p, ".")
			if (n != 4) return 0
			if (p[1] != 192 || p[2] != 168) return 0
			if (p[3] !~ /^[0-9]+$/ || p[4] !~ /^[0-9]+$/) return 0
			if (p[3] + 0 < 110 || p[3] + 0 > 119) return 0
			if (p[4] + 0 < 10 || p[4] + 0 > 39) return 0
			return 1
		}
		function consider_ip_mac(ip, mac) {
			mac = tolower(mac)
			if (!valid_unicast_mac(mac)) return
			if (limited_ip[ip]) {
				limited_mac[mac] = 1
				return
			}
			if (limited_mac[mac]) return
			if (vip_ip[ip] || is_static_vip_ip(ip)) {
				vip_mac[mac] = 1
			}
		}
		FILENAME == ARGV[1] {
			ip = $1; kind = $4; mac = tolower($5)
			if (kind == "limited") {
				if (ip != "-") limited_ip[ip] = 1
				if (valid_unicast_mac(mac)) limited_mac[mac] = 1
			} else if (kind == "vip") {
				if (ip != "-") vip_ip[ip] = 1
				if (valid_unicast_mac(mac)) vip_mac[mac] = 1
			}
			next
		}
		FILENAME == ARGV[2] {
			# /proc/net/arp: IP HWtype Flags HWaddr Mask Device
			if (FNR == 1) next
			if ($3 == "0x0") next
			consider_ip_mac($1, $4)
			next
		}
		FILENAME == ARGV[3] {
			# ip neigh show: IP dev DEV lladdr MAC STATE
			state = $NF
			if (state == "FAILED" || state == "INCOMPLETE") next
			mac = ""
			for (i = 2; i < NF; i++) {
				if ($i == "lladdr") { mac = $(i + 1); break }
			}
			if (mac != "") consider_ip_mac($1, mac)
			next
		}
		FILENAME == ARGV[4] {
			# dhcp.leases: expiry MAC IP hostname clientid
			consider_ip_mac($3, $2)
			next
		}
		END {
			for (m in vip_mac) {
				if (!limited_mac[m]) print m
			}
		}
	' "$clients" \
	  "$([ -r "${EQOS_ARP_FILE:-/proc/net/arp}" ] && echo "${EQOS_ARP_FILE:-/proc/net/arp}" || echo /dev/null)" \
	  "$neigh_file" \
	  "$leasefile" | sort -u | head -n 128 > "$mac_file" || return 1
	rm -f "$neigh_file"

	if [ -e "$param" ]; then
		if [ -s "$mac_file" ]; then
			awk 'BEGIN { sep = "" } { printf "%s%s", sep, $0; sep = "," } END { printf "\n" }' \
				"$mac_file" > "$param_file" || return 1
		else
			echo > "$param_file" || return 1
		fi
		dd if="$param_file" of="$param" bs=4096 2>/dev/null || return 1
		rm -f "$param_file"
	fi

	if [ "$ipv6" = 1 ]; then
		if (unset -f ip6tables 2>/dev/null; command -v ip6tables >/dev/null 2>&1) &&
		   command -v ip6tables-restore >/dev/null 2>&1; then
			(
				echo '*mangle'
				echo ':eqos_vip - [0:0]'
				echo '-F eqos_vip'
				while read -r mac; do
					[ -n "$mac" ] || continue
					echo "-A eqos_vip -m mac --mac-source $mac -j MARK --set-xmark 0/0x3f"
					echo "-A eqos_vip -m mac --mac-source $mac -j MARK --set-xmark 0x10000000/0x10000000"
					echo "-A eqos_vip -m mac --mac-source $mac -j CONNMARK --set-xmark 0x10000000/0x10000000"
				done < "$mac_file"
				echo 'COMMIT'
			) | ip6tables-restore --wait=10 --noflush || return 1
		fi
		if (unset -f ebtables 2>/dev/null; command -v ebtables >/dev/null 2>&1); then
			ebtables -t nat -N eqos_vip 2>/dev/null || true
			ebtables -t nat -F eqos_vip || return 1
			while read -r mac; do
				[ -n "$mac" ] || continue
				ebtables -t nat -A eqos_vip -p ipv6 -d "$mac" -j mark --mark-and 0xffffffc0 --mark-target CONTINUE || return 1
				ebtables -t nat -A eqos_vip -p ipv6 -d "$mac" -j mark --mark-or 32 --mark-target CONTINUE || return 1
			done < "$mac_file"
		fi
	fi

	changed_macs="$(awk '
		FILENAME == ARGV[1] { old[$1] = 1; next }
		{ new[$1] = 1 }
		END {
			for (m in old) if (!(m in new)) print m
			for (m in new) if (!(m in old)) print m
		}
	' "$([ -r "$prev_file" ] && echo "$prev_file" || echo /dev/null)" "$mac_file")"
	[ -z "$changed_macs" ] || eqos_rebind_macs "$changed_macs" || return 1
	cp -f "$mac_file" "$prev_file" || return 1

	log_debug "VIP MAC table synced (count=$(wc -l < "$mac_file"))"
}

eqos_clear_vip_macs() {
	local param="${EQOS_VIP_MACS_PARAM:-/sys/module/mtk_eqos_policy/parameters/vip_macs}"
	local prev_file="$EQOS_STATE/vip-macs-applied"
	if [ -s "$prev_file" ]; then
		eqos_rebind_macs "$(cat "$prev_file")" || true
	fi
	rm -f "$EQOS_STATE/vip-macs" "$EQOS_STATE/vip-macs-param" "$EQOS_STATE/vip-neigh" "$prev_file"
	if [ -e "$param" ]; then
		printf '\n' | dd of="$param" bs=4096 2>/dev/null || true
	fi
}

eqos_lan_prefixes() {
	ip -o -4 addr show dev br-lan scope global 2>/dev/null | awk '$3 == "inet" {print $4}'
	# The static rules also apply to these subnets on other LAN devices.
	local subnet
	for subnet in $(seq 109 119); do
		echo "192.168.$subnet.0/24"
	done
}

eqos_changed_addrs() {
	awk '
		FILENAME == ARGV[1] && $1 != "-" { old[$1]=$0; next }
		$1 != "-" { new[$1]=$0 }
		END {
			for (ip in old) if (old[ip] != new[ip]) print ip "/32"
			for (ip in new) if (!(ip in old)) print ip "/32"
		}
	' "$1" "$2"
}

eqos_rebind_ipv4() {
	local file="${EQOS_HNAT_DEBUGFS:-/sys/kernel/debug/hnat}/invalidate_ipv4" input="$EQOS_STATE/foe-prefixes"
	[ -w "$file" ] || return 0
	printf '%s\n' "$1" | awk 'NF && !seen[$0]++' | awk '
		BEGIN { printf "all" }
		{ printf " %s", $0 }
		NR % 128 == 0 { printf "\nall" }
		END { printf "\n" }
	' > "$input" || return 1
	local scope
	while read -r scope; do
		[ "$scope" != "all" ] || continue
		printf '%s\n' "$scope" > "$EQOS_STATE/foe-batch" || return 1
		dd if="$EQOS_STATE/foe-batch" of="$file" bs=4096 2>/dev/null || return 1
	done < "$input"
}

eqos_normalize_game_udp_ports() {
	awk '
		{
			n = split($0, parts, /[, \t\r]+/)
			for (i = 1; i <= n; i++) {
				tok = parts[i]
				if (tok !~ /^[0-9]+$/) continue
				sub(/^0+/, "", tok)
				if (length(tok) == 0 || length(tok) > 5) continue
				p = tok + 0
				if (p > 65535 || seen[p]++) continue
				printf "%s%d", count++ ? " " : "", p
			}
		}
		END { print "" }
	'
}

eqos_publish_game_udp_ports() {
	local ports="$1" mode="${2:-required}" rc
	local param="${EQOS_GAME_UDP_PARAM:-/sys/module/mtk_eqos_policy/parameters/game_udp_exclude_ports}"
	local input="$EQOS_STATE/game-udp-ports"

	# One sysfs write replaces the whole policy, including an explicit empty list.
	[ -e "$param" ] || {
		[ "$mode" != optional ] || return 0
		log_debug "game_udp_policy op=$$ result=failed reason=parameter_missing"
		return 1
	}
	printf '%s\n' "$ports" > "$input" || return 1
	if dd if="$input" of="$param" bs=4096 2>/dev/null; then
		log_debug "game_udp_policy op=$$ result=published ports=$(wc -w < "$input" | awk '{print $1}')"
	else
		rc=$?
		log_debug "game_udp_policy op=$$ result=failed rc=$rc"
		return "$rc"
	fi
}

eqos_ipv4_rules() {
	local clients="$1" smart="$2" enable="$3"
	local exclude_ports="${4-443 80}"
	local effective="$EQOS_STATE/ipv4-clients"
	local ip dl up mac binding kind mark hash jump="" wdev port field
	# eqos previously replaced a prior row for the same IPv4 address.
	# Render that same effective row in both the kernel and iptables.
	awk '$1 != "-" { rows[$1]=$0; order[$1]=NR }
	     END { for (ip in rows) print order[ip], rows[ip] }' "$clients" |
		sort -n | cut -d' ' -f2- > "$effective" || return 1
	if iptables -t mangle -C FORWARD -j eqos 2>/dev/null; then
		[ "$enable" = 1 ] || jump="-D FORWARD -j eqos"
	else
		[ "$enable" != 1 ] || jump="-A FORWARD -j eqos"
	fi

	(
		echo '*mangle'
		echo ':eqos - [0:0]'
		echo ':eqos_dhcp - [0:0]'
		echo '-F eqos'
		[ "$enable" = 1 ] || echo '-F eqos_dhcp'
		[ -z "$jump" ] || echo "$jump"
		if [ "$enable" = 1 ]; then
			# 1. Default WRR fallback for ALL forwarded traffic so Guest/VLAN/VPN
			# interfaces never leak DSCP=0 into VIP Q0.
			echo '-A eqos -j DSCP --set-dscp 2'
			echo '-A eqos -o br-lan -j DSCP --set-dscp 34'
			for wdev in $(eqos_wan_devs); do
				echo "-A eqos -i $wdev -j DSCP --set-dscp 34"
				echo "-A eqos -o $wdev -j DSCP --set-dscp 2"
			done

			# 2. Per-device WRR slots (explicit regular + DHCP leases).
			while read -r ip dl up kind mac binding; do
				[ "$ip" != "-" ] && [ "$kind" = regular ] || continue
				hash="$(printf '%s' "$ip" | md5sum | cut -c1-8)"
				mark=$((0x$hash % 28 + 2))
				echo "-A eqos -s $ip/32 -j DSCP --set-dscp $mark"
				echo "-A eqos -d $ip/32 -j DSCP --set-dscp $((mark + 32))"
			done < "$effective"
			[ "$smart" != 1 ] || echo '-A eqos -j eqos_dhcp'

			# 3. Game UDP excludes fragmented IPv4 and bulk ports in both directions.
			echo '-A eqos -s 192.168.109.0/24 -p udp -m u32 --u32 "4&0x3fff=0" -j DSCP --set-dscp 1'
			echo '-A eqos -d 192.168.109.0/24 -p udp -m u32 --u32 "4&0x3fff=0" -j DSCP --set-dscp 33'
			for port in $exclude_ports; do
				for field in sport dport; do
					echo "-A eqos -s 192.168.109.0/24 -p udp -m u32 --u32 \"4&0x3fff=0\" --$field $port -j DSCP --set-dscp 2"
					echo "-A eqos -d 192.168.109.0/24 -p udp -m u32 --u32 \"4&0x3fff=0\" --$field $port -j DSCP --set-dscp 34"
				done
			done

			# 4. Static VIP subnet range (192.168.{110-119}.{10-39}).
			echo '-A eqos -s 192.168.0.0/16 -m u32 --u32 "0xc&0xff00=0x6e00:0x7700 && 0xc&0xff=0x0a:0x27" -j DSCP --set-dscp 0'
			echo '-A eqos -d 192.168.0.0/16 -m u32 --u32 "0x10&0xff00=0x6e00:0x7700 && 0x10&0xff=0x0a:0x27" -j DSCP --set-dscp 32'

			# 5. Explicit VIP (comment=vip / 64).
			while read -r ip dl up kind mac binding; do
				[ "$ip" != "-" ] && [ "$kind" = vip ] || continue
				echo "-A eqos -s $ip/32 -j DSCP --set-dscp 0"
				echo "-A eqos -d $ip/32 -j DSCP --set-dscp 32"
			done < "$effective"

			# 6. Explicit rate-limited devices (overrides static VIP and 109).
			# Only place direction(s) with rate > 0 into shared Q31/Q63;
			# a 0-rate direction uses the device's per-user WRR slot so it
			# still overrides static VIP/109 without inheriting another
			# device's Q31/Q63 cap on the unlimited direction.
			while read -r ip dl up kind mac binding; do
				[ "$ip" != "-" ] && [ "$kind" = limited ] || continue
				hash="$(printf '%s' "$ip" | md5sum | cut -c1-8)"
				mark=$((0x$hash % 28 + 2))
				if [ "${up:-0}" -gt 0 ]; then
					echo "-A eqos -s $ip/32 -j DSCP --set-dscp 31"
				else
					echo "-A eqos -s $ip/32 -j DSCP --set-dscp $mark"
				fi
				if [ "${dl:-0}" -gt 0 ]; then
					echo "-A eqos -d $ip/32 -j DSCP --set-dscp 63"
				else
					echo "-A eqos -d $ip/32 -j DSCP --set-dscp $((mark + 32))"
				fi
			done < "$effective"
		fi
		echo 'COMMIT'
	) | iptables-restore --wait=10 --noflush
}
