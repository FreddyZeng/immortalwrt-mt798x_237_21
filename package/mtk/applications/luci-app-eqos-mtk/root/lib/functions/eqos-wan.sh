# Called with the EQOS service lock held.

eqos_wan_device() {
	local dev
	dev="$(ubus call "network.interface.$1" status 2>/dev/null | jsonfilter -e '@.l3_device')"
	echo "${dev:-$1}"
}

eqos_wan_rules() {
	local plan="$1" clients="$2" jump="" index mark table dev gateway ctmark
	local remaining=0 primary="" addr dl up kind mac binding proto
	local wan_chain="eqos_wan"

	if iptables -t mangle -C PREROUTING -i br-lan -j "$wan_chain" 2>/dev/null; then
		[ -s "$plan" ] || jump="-D PREROUTING -i br-lan -j $wan_chain"
	else
		[ ! -s "$plan" ] || jump="-A PREROUTING -i br-lan -j $wan_chain"
	fi

	(
		echo '*mangle'
		echo ":$wan_chain - [0:0]"
		echo "-F $wan_chain"
		[ -z "$jump" ] || echo "$jump"
		if [ -s "$plan" ]; then
			# Do not steal a packet or connection mark from another service.
			echo "-A $wan_chain -m mark ! --mark 0 -j RETURN"
			while read -r index mark table dev gateway ctmark; do
				[ -n "$primary" ] || primary="$mark"
				remaining=$((remaining + 1))
				echo "-A $wan_chain -m connmark --mark $ctmark -j MARK --set-mark $mark"
			done < "$plan"
			echo "-A $wan_chain -m conntrack ! --ctstate NEW -j RETURN"
			echo "-A $wan_chain -m connmark ! --mark 0 -j RETURN"
			while read -r addr dl up kind mac binding; do
				[ "$addr" != "-" ] && [ "$binding" != "-" ] || continue
				mark="$(awk -v idx="$binding" '$1 == idx {print $2; exit}' "$plan")"
				[ -z "$mark" ] || echo "-A $wan_chain -m mark --mark 0 -s $addr/32 -j MARK --set-mark $mark"
			done < "$clients"
			while read -r index mark table dev gateway ctmark; do
				[ "$gateway" = "-" ] || echo "-A $wan_chain -m mark --mark 0 -d $gateway/24 -j MARK --set-mark $mark"
			done < "$plan"
			for proto in tcp udp; do
				echo "-A $wan_chain -m mark --mark 0 -p $proto --dport 443 -j MARK --set-mark $primary"
			done
			while read -r index mark table dev gateway ctmark; do
				echo "-A $wan_chain -m mark --mark 0 -m statistic --mode nth --every $remaining --packet 0 -j MARK --set-mark $mark"
				remaining=$((remaining - 1))
				echo "-A $wan_chain -m mark --mark $mark -m connmark --mark 0 -j CONNMARK --set-mark $ctmark"
			done < "$plan"
		fi
		echo 'COMMIT'
	) | iptables-restore --wait=10 --noflush
}

eqos_forget_wan() {
	local mark="$1" table="$2"
	# The preference is allocated by this service for its own policy rules.
	while ip -4 rule del pref "$((24000 + mark))" fwmark "$mark" table "$table" 2>/dev/null; do :; done
	ip -4 route del default proto static table "$table" 2>/dev/null
	return 0
}

eqos_wan_rollback() {
	local state="$1" index mark table dev gateway ctmark rc=0
	eqos_wan_rules /dev/null /dev/null || rc=1
	while read -r index mark table dev gateway ctmark; do
		eqos_forget_wan "$mark" "$table"
	done < "$state"
	[ "$rc" != 0 ] || : > "$state"
	return "$rc"
}

loadbalance() {
	local interfaces="$1" clients="$2"
	local state="$EQOS_STATE/wan-routes" plan="$EQOS_STATE/wan-next"
	local index=0 iface dev route gateway mark table ctmark changed=0
	local serial=0 serial_file="$EQOS_STATE/wan-serial"

	[ -f "$state" ] || : > "$state" || return 1
	: > "$plan" || return 1
	[ ! -f "$serial_file" ] || read -r serial < "$serial_file"
	for iface in $(echo "$interfaces" | tr ',' ' '); do
		dev="$(eqos_wan_device "$iface")"
		case "$dev" in
			""|*[!a-zA-Z0-9_.:-]*) index=$((index + 1)); continue ;;
		esac
		route="$(ip -4 route show default dev "$dev" 2>/dev/null | awk '$1 == "default" {print; exit}')"
		if [ -n "$route" ]; then
			gateway="$(echo "$route" | awk '{for(i=2;i<NF;i++) if ($i=="via") { print $(i+1); exit }}')"
			[ -n "$gateway" ] || gateway=-
			mark="2$index"
			table="2${index}0"
			ctmark="$(awk -v mark="$mark" -v dev="$dev" -v gw="$gateway" \
				'$2 == mark && $4 == dev && $5 == gw {print $6; exit}' "$state")"
			if [ -z "$ctmark" ]; then
				# Preserve established connmarks only for an unchanged
				# route. A recycled slot must not restore an old ISP.
				serial=$((serial + 1))
				ctmark=$((0x40000000 + serial))
				echo "$serial" > "$serial_file" || return 1
			fi
			printf '%s %s %s %s %s %s\n' "$index" "$mark" "$table" "$dev" "$gateway" "$ctmark" >> "$plan" || return 1
		fi
		index=$((index + 1))
	done

	if ! cmp -s "$state" "$plan"; then
		# Detach the old classifier before removing or replacing its routes.
		# Main-table routing remains available while the new policy is prepared.
		eqos_wan_rules /dev/null /dev/null || return 1
		while read -r index mark table dev gateway ctmark; do
			grep -qxF "$index $mark $table $dev $gateway $ctmark" "$plan" ||
				eqos_forget_wan "$mark" "$table"
		done < "$state"
		changed=1
	fi

	if [ ! -s "$plan" ] && [ "$changed" = 0 ] &&
	   ! iptables -t mangle -C PREROUTING -i br-lan -j eqos_wan 2>/dev/null; then
		wan_policy_changed=0
		return 0
	fi

	# Record ownership before writing routes so a failed apply can clean both.
	cp "$plan" "$state" || return 1
	while read -r index mark table dev gateway ctmark; do
		if [ "$gateway" = "-" ]; then
			set -- dev "$dev"
		else
			set -- via "$gateway" dev "$dev"
		fi
		if ! ip -4 route replace default "$@" proto static table "$table" ||
		   { ! ip -4 rule show pref "$((24000 + mark))" | grep -Eq "fwmark $(printf '0x%x' "$mark") lookup $table( |$)" &&
		     ! ip -4 rule add pref "$((24000 + mark))" fwmark "$mark" table "$table"; }; then
			log_debug "WAN apply failed for slot=$index, detaching EQOS routing"
			eqos_wan_rollback "$state" || log_debug "WAN rollback needs retry"
			return 1
		fi
	done < "$plan"

	if ! eqos_wan_rules "$plan" "$clients"; then
		log_debug "WAN rules commit failed, detaching EQOS routing"
		eqos_wan_rollback "$state" || log_debug "WAN rollback needs retry"
		return 1
	fi
	wan_policy_changed="$changed"
	log_debug "WAN policy applied (routes_changed=$changed active=$(wc -l < "$state"))"
}
