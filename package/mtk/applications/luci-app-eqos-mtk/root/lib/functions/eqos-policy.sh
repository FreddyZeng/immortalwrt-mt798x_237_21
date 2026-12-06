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
	local param="/sys/module/mtk_eqos_policy/parameters/ipv4_devices"
	[ -e "$param" ] || return 0
	# A zero-length write never invokes a sysfs store callback.
	[ -s "$EQOS_STATE/ipv4-policy" ] || echo > "$EQOS_STATE/ipv4-policy"
	dd if="$EQOS_STATE/ipv4-policy" of="$param" bs=4096 2>/dev/null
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
	local file="/sys/kernel/debug/hnat/invalidate_ipv4" input="$EQOS_STATE/foe-prefixes"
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

eqos_ipv4_rules() {
	local clients="$1" smart="$2" enable="$3" effective="$EQOS_STATE/ipv4-clients"
	local ip dl up mac binding kind mark hash jump=""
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
			echo '-A eqos -i br-lan -j DSCP --set-dscp 2'
			echo '-A eqos -o br-lan -j DSCP --set-dscp 34'
			while read -r ip dl up kind mac binding; do
				[ "$ip" != "-" ] && [ "$kind" = regular ] || continue
				hash="$(printf '%s' "$ip" | md5sum | cut -c1-8)"
				mark=$((0x$hash % 29 + 2))
				echo "-A eqos -s $ip/32 -j DSCP --set-dscp $mark"
				echo "-A eqos -d $ip/32 -j DSCP --set-dscp $((mark + 32))"
			done < "$effective"
			[ "$smart" != 1 ] || echo '-A eqos -j eqos_dhcp'
			echo '-A eqos -p udp -m length --length :300 -s 192.168.109.0/24 -j DSCP --set-dscp 1'
			echo '-A eqos -p udp -m length --length :300 -d 192.168.109.0/24 -j DSCP --set-dscp 33'
			echo '-A eqos -s 192.168.0.0/16 -m u32 --u32 "0xc&0xff00=0x6e00:0x7700 && 0xc&0xff=0x0a:0x27" -j DSCP --set-dscp 0'
			echo '-A eqos -d 192.168.0.0/16 -m u32 --u32 "0x10&0xff00=0x6e00:0x7700 && 0x10&0xff=0x0a:0x27" -j DSCP --set-dscp 32'
			while read -r ip dl up kind mac binding; do
				[ "$ip" != "-" ] || continue
				case "$kind" in
					vip) mark=0 ;;
					limited) mark=31 ;;
					*) continue ;;
				esac
				echo "-A eqos -s $ip/32 -j DSCP --set-dscp $mark"
				echo "-A eqos -d $ip/32 -j DSCP --set-dscp $((mark + 32))"
			done < "$effective"
		fi
		echo 'COMMIT'
	) | iptables-restore --wait=10 --noflush
}
