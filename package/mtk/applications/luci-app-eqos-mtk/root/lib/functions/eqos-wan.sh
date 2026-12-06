# Called with the EQOS service lock held.
# Uses disjoint mark bits 24-27 (0x0f000000) so mwan3 (0x3f00), ssr-rules
# (0x4000/0x8000), tailscale (0xff0000), and eqos IPv6 (0x3f) never collide.

EQOS_WAN_MARK_MASK="0x0f000000"
EQOS_WAN_MAIN_PREF="23999"

eqos_wan_device() {
	local dev
	dev="$(ubus call "network.interface.$1" status 2>/dev/null | jsonfilter -e '@.l3_device')"
	echo "${dev:-$1}"
}

eqos_wan_rules() {
	local plan="$1" clients="$2" jump="" index mark table dev gateway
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
			# Preserve any existing eqos_wan mark in bits 24-27.
			echo "-A $wan_chain -m mark ! --mark 0/$EQOS_WAN_MARK_MASK -j RETURN"
			while read -r index mark table dev gateway; do
				[ -n "$primary" ] || primary="$mark"
				remaining=$((remaining + 1))
				echo "-A $wan_chain -m connmark --mark $mark/$EQOS_WAN_MARK_MASK -j CONNMARK --restore-mark --nfmask $EQOS_WAN_MARK_MASK --ctmask $EQOS_WAN_MARK_MASK"
			done < "$plan"
			echo "-A $wan_chain -m mark ! --mark 0/$EQOS_WAN_MARK_MASK -j RETURN"
			echo "-A $wan_chain -m conntrack ! --ctstate NEW -j RETURN"
			echo "-A $wan_chain -m connmark ! --mark 0/$EQOS_WAN_MARK_MASK -j RETURN"
			while read -r addr dl up kind mac binding; do
				[ "$addr" != "-" ] && [ "$binding" != "-" ] || continue
				mark="$(awk -v idx="$binding" '$1 == idx {print $2; exit}' "$plan")"
				[ -z "$mark" ] || echo "-A $wan_chain -m mark --mark 0/$EQOS_WAN_MARK_MASK -s $addr/32 -j MARK --set-xmark $mark/$EQOS_WAN_MARK_MASK"
			done < "$clients"
			while read -r index mark table dev gateway; do
				[ "$gateway" = "-" ] || echo "-A $wan_chain -m mark --mark 0/$EQOS_WAN_MARK_MASK -d $gateway/24 -j MARK --set-xmark $mark/$EQOS_WAN_MARK_MASK"
			done < "$plan"
			for proto in tcp udp; do
				echo "-A $wan_chain -m mark --mark 0/$EQOS_WAN_MARK_MASK -p $proto --dport 443 -j MARK --set-xmark $primary/$EQOS_WAN_MARK_MASK"
			done
			while read -r index mark table dev gateway; do
				echo "-A $wan_chain -m mark --mark 0/$EQOS_WAN_MARK_MASK -m statistic --mode nth --every $remaining --packet 0 -j MARK --set-xmark $mark/$EQOS_WAN_MARK_MASK"
				remaining=$((remaining - 1))
				echo "-A $wan_chain -m mark --mark $mark/$EQOS_WAN_MARK_MASK -m connmark --mark 0/$EQOS_WAN_MARK_MASK -j CONNMARK --set-xmark $mark/$EQOS_WAN_MARK_MASK"
			done < "$plan"
		fi
		echo 'COMMIT'
	) | iptables-restore --wait=10 --noflush
}

eqos_forget_main_suppress() {
	while ip -4 rule del pref "$EQOS_WAN_MAIN_PREF" lookup main suppress_prefixlength 0 2>/dev/null; do :; done
	return 0
}

eqos_forget_wan() {
	local index="$1" mark="$2" table="$3"
	local pref=$((24020 + index))
	# The preference is allocated by this service for its own policy rules.
	while ip -4 rule del pref "$pref" fwmark "$mark/$EQOS_WAN_MARK_MASK" table "$table" 2>/dev/null; do :; done
	# Clean up any legacy unmasked rule on live upgrade.
	while ip -4 rule del pref "$pref" fwmark "$((20 + index))" table "$table" 2>/dev/null; do :; done
	ip -4 route del default proto static table "$table" 2>/dev/null
	return 0
}

eqos_wan_rollback() {
	local state="$1" index mark table dev gateway rc=0
	eqos_wan_rules /dev/null /dev/null || rc=1
	while read -r index mark table dev gateway; do
		[ -n "$index" ] || continue
		eqos_forget_wan "$index" "$mark" "$table"
	done < "$state"
	eqos_forget_main_suppress
	[ "$rc" != 0 ] || : > "$state"
	return "$rc"
}

loadbalance() {
	local interfaces="$1" clients="$2"
	local state="$EQOS_STATE/wan-routes" plan="$EQOS_STATE/wan-next"
	local index=0 iface dev route gateway mark mark_hex pref table changed=0

	[ -f "$state" ] || : > "$state" || return 1
	: > "$plan" || return 1
	for iface in $(echo "$interfaces" | tr ',' ' '); do
		if [ "$index" -ge 15 ]; then
			log_debug "WAN loadbalance limit (15 interfaces) reached, ignoring $iface"
			break
		fi
		dev="$(eqos_wan_device "$iface")"
		case "$dev" in
			""|*[!a-zA-Z0-9_.:-]*) index=$((index + 1)); continue ;;
		esac
		route="$(ip -4 route show default dev "$dev" 2>/dev/null | awk '$1 == "default" {print; exit}')"
		if [ -n "$route" ]; then
			gateway="$(echo "$route" | awk '{for(i=2;i<NF;i++) if ($i=="via") { print $(i+1); exit }}')"
			[ -n "$gateway" ] || gateway=-
			mark="$(printf '0x%08x' "$(((index + 1) << 24))")"
			table="2${index}0"
			printf '%s %s %s %s %s\n' "$index" "$mark" "$table" "$dev" "$gateway" >> "$plan" || return 1
		fi
		index=$((index + 1))
	done

	if ! cmp -s "$state" "$plan"; then
		# Detach the old classifier before removing or replacing its routes.
		# Main-table routing remains available while the new policy is prepared.
		eqos_wan_rules /dev/null /dev/null || return 1
		while read -r index mark table dev gateway; do
			[ -n "$index" ] || continue
			grep -qxF "$index $mark $table $dev $gateway" "$plan" ||
				eqos_forget_wan "$index" "$mark" "$table"
		done < "$state"
		[ -s "$plan" ] || eqos_forget_main_suppress
		changed=1
	fi

	if [ ! -s "$plan" ]; then
		eqos_forget_main_suppress
		if [ "$changed" = 0 ] &&
		   ! iptables -t mangle -C PREROUTING -i br-lan -j eqos_wan 2>/dev/null; then
			wan_policy_changed=0
			return 0
		fi
	fi

	# Record ownership before writing routes so a failed apply can clean both.
	cp "$plan" "$state" || return 1

	if [ -s "$plan" ]; then
		# Ensure LAN/VLAN/Tailscale/ZeroTier/WireGuard/static routes in main
		# resolve BEFORE eqos-wan's default-only tables (pref 24020+).
		if ! ip -4 rule show pref "$EQOS_WAN_MAIN_PREF" | grep -Eq 'lookup main suppress_prefixlength 0( |$)'; then
			if ! ip -4 rule add pref "$EQOS_WAN_MAIN_PREF" lookup main suppress_prefixlength 0; then
				log_debug "WAN main suppress_prefixlength rule failed, detaching EQOS routing"
				eqos_wan_rollback "$state" || log_debug "WAN rollback needs retry"
				return 1
			fi
		fi
	fi

	while read -r index mark table dev gateway; do
		[ -n "$index" ] || continue
		pref=$((24020 + index))
		mark_hex="$(printf '%x' "$mark")"
		if [ "$gateway" = "-" ]; then
			set -- dev "$dev"
		else
			set -- via "$gateway" dev "$dev"
		fi
		if ! ip -4 route replace default "$@" proto static table "$table" ||
		   { ! ip -4 rule show pref "$pref" | grep -Eq "fwmark 0x0*${mark_hex}/0x0*f000000 lookup $table( |$)" &&
		     ! ip -4 rule add pref "$pref" fwmark "$mark/$EQOS_WAN_MARK_MASK" table "$table"; }; then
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
