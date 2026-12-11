# br-lan TC soft rate limiting (Mode A: parallel dual-channel).
# Direct traffic continues using MediaTek HNAT hardware Q31/Q63 while
# proxy (SSR+ TPROXY/REDIRECT) and non-HNAT software paths are shaped
# per-IP on br-lan (download) and ifb4eqos (upload).
# Called with the EQOS service lock held.

: "${EQOS_STATE:=/var/run/eqos}"
EQOS_IFB_DEV="ifb4eqos"
EQOS_IFB_ALIAS="eqos:upload"
EQOS_TC_INGRESS_BLOCK=578370
: "${EQOS_NET_SYSFS:=/sys/class/net}"
EQOS_TC_STATE="$EQOS_STATE/tc-active"

eqos_tc_log() {
	if type log_debug >/dev/null 2>&1; then
		log_debug "$*"
	else
		logger -p daemon.debug -t eqos-tc "$*" 2>/dev/null || true
	fi
}

eqos_tc_valid_dev_name() {
	case "$1" in
		""|*[!a-zA-Z0-9_.:-]*) return 1 ;;
		*) return 0 ;;
	esac
}

eqos_tc_lan_dev() {
	local dev="${EQOS_LAN_DEV:-}"
	if [ -z "$dev" ]; then
		if command -v ubus >/dev/null 2>&1 && command -v jsonfilter >/dev/null 2>&1; then
			dev="$(ubus call network.interface.lan status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)"
		fi
	fi
	if [ -z "$dev" ] && command -v uci >/dev/null 2>&1; then
		dev="$(uci -q get network.lan.device 2>/dev/null)"
		[ -n "$dev" ] || dev="$(uci -q get network.lan.ifname 2>/dev/null | awk '{print $1}')"
	fi
	eqos_tc_valid_dev_name "$dev" || dev="br-lan"
	if ip link show dev "$dev" >/dev/null 2>&1; then
		printf '%s\n' "$dev"
		return 0
	fi
	if [ "$dev" != "br-lan" ] && ip link show dev br-lan >/dev/null 2>&1; then
		printf '%s\n' "br-lan"
		return 0
	fi
	return 1
}

eqos_tc_dev_mtu() {
	local dev="$1" mtu=""
	if [ -r "/sys/class/net/$dev/mtu" ]; then
		read -r mtu < "/sys/class/net/$dev/mtu" 2>/dev/null || mtu=""
	fi
	if [ -z "$mtu" ]; then
		mtu="$(ip link show dev "$dev" 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "mtu") { print $(i + 1); exit }}')"
	fi
	case "$mtu" in
		""|*[!0-9]*) return 1 ;;
	esac
	[ "$mtu" -ge 68 ] || return 1
	printf '%s\n' "$mtu"
}

eqos_tc_iface_devs() {
	local iface="$1" dev=""
	eqos_tc_valid_dev_name "$iface" || return 0
	if command -v ubus >/dev/null 2>&1 && command -v jsonfilter >/dev/null 2>&1; then
		ubus call "network.interface.$iface" status 2>/dev/null |
			jsonfilter -e '@.l3_device' -e '@.device' 2>/dev/null |
			while read -r dev; do
				eqos_tc_valid_dev_name "$dev" && printf '%s\n' "$dev"
			done
	fi
	if command -v uci >/dev/null 2>&1; then
		dev="$(uci -q get "network.$iface.device" 2>/dev/null)"
		eqos_tc_valid_dev_name "$dev" && printf '%s\n' "$dev"
		for dev in $(uci -q get "network.$iface.ifname" 2>/dev/null); do
			eqos_tc_valid_dev_name "$dev" && printf '%s\n' "$dev"
		done
	fi
}

eqos_tc_fw_zone_items() {
	local mode="$1"
	command -v uci >/dev/null 2>&1 || return 0
	uci -q show firewall 2>/dev/null | awk -v mode="$mode" -v sq="'" '
		function emit_list(prefix, raw, parts, n, i, tok) {
			n = split(raw, parts, /[ \t]+/)
			for (i = 1; i <= n; i++) {
				tok = parts[i]
				if (tok ~ /^[a-zA-Z0-9_.:-]+$/ && !seen[prefix ":" tok]++)
					print prefix ":" tok
			}
		}
		{
			eq = index($0, "=")
			if (eq <= 1) next
			lhs = substr($0, 1, eq - 1)
			rhs = substr($0, eq + 1)
			gsub(sq, "", rhs)
			gsub(/"/, "", rhs)
			if (substr(lhs, 1, 9) != "firewall.") next
			rest = substr(lhs, 10)
			dot = index(rest, ".")
			if (dot == 0) {
				if (rhs == "zone") is_zone[rest] = 1
				next
			}
			sec = substr(rest, 1, dot - 1)
			opt = substr(rest, dot + 1)
			if (opt == "name") zname[sec] = rhs
			else if (opt == "network") znet[sec] = znet[sec] " " rhs
			else if (opt == "device") zdev[sec] = zdev[sec] " " rhs
		}
		END {
			for (sec in is_zone) {
				if (mode == "lan" && zname[sec] == "lan") {
					emit_list("net", znet[sec])
					emit_list("dev", zdev[sec])
				} else if (mode == "wan" && zname[sec] ~ /^wan/) {
					emit_list("net", znet[sec])
					emit_list("dev", zdev[sec])
				}
			}
		}
	'
}

eqos_tc_wan_excluded_devs() {
	local iface item kind val
	{
		ip -4 route show default 2>/dev/null | awk '{
			for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)
		}'
		if [ -r "$EQOS_STATE/wan-routes" ]; then
			awk 'NF >= 4 && $4 != "-" { print $4 }' "$EQOS_STATE/wan-routes"
		fi
		if command -v uci >/dev/null 2>&1; then
			for iface in $(uci -q get eqos.config.interface 2>/dev/null | tr ',' ' '); do
				eqos_tc_valid_dev_name "$iface" && printf '%s\n' "$iface"
				eqos_tc_iface_devs "$iface"
			done
		fi
		for item in $(eqos_tc_fw_zone_items wan); do
			kind="${item%%:*}"
			val="${item#*:}"
			if [ "$kind" = "dev" ]; then
				eqos_tc_valid_dev_name "$val" && printf '%s\n' "$val"
			elif [ "$kind" = "net" ]; then
				eqos_tc_valid_dev_name "$val" && printf '%s\n' "$val"
				eqos_tc_iface_devs "$val"
			fi
		done
	} | awk 'NF && $0 ~ /^[a-zA-Z0-9_.:-]+$/ && !seen[$0]++'
}

eqos_tc_is_excluded_dev() {
	local dev="$1" excluded_list="$2" ex
	case "$dev" in
		""|lo|wan|wan*|br-wan|br-wan*|eth1|eth1*|pppoe*|wwan*|tun*|tap*|zt*|tailscale*|wg*|ifb*)
			return 0 ;;
	esac
	for ex in $excluded_list; do
		[ "$dev" = "$ex" ] && return 0
	done
	return 1
}

eqos_tc_dev_subnets() {
	local dev="$1" all_routes="${2:-}" subnets=""
	subnets="$(
		{
			ip -4 route show dev "$dev" proto kernel scope link 2>/dev/null
			if [ -n "$all_routes" ]; then
				printf '%s\n' "$all_routes" | awk -v d="$dev" '{
					for (i = 2; i < NF; i++) {
						if ($i == "dev" && $(i + 1) == d) { print $1; break }
					}
				}'
			fi
		} | awk '
			function valid_cidr(c, parts, ip_p, n, i, plen) {
				if (split(c, parts, "/") != 2) return 0
				if (parts[2] !~ /^[0-9]+$/) return 0
				plen = parts[2] + 0
				if (plen < 1 || plen > 32) return 0
				n = split(parts[1], ip_p, ".")
				if (n != 4) return 0
				for (i = 1; i <= 4; i++) {
					if (ip_p[i] !~ /^[0-9]+$/ || ip_p[i] + 0 > 255) return 0
				}
				return 1
			}
			valid_cidr($1) && !seen[$1]++ { print $1 }
		'
	)"
	if [ -z "$subnets" ]; then
		subnets="$(ip -o -4 addr show dev "$dev" scope global 2>/dev/null | awk '
			function norm_cidr(c, parts, ip_p, n, i, k, plen, bits, step, out) {
				if (split(c, parts, "/") != 2) return ""
				if (parts[2] !~ /^[0-9]+$/) return ""
				plen = parts[2] + 0
				if (plen < 1 || plen > 32) return ""
				n = split(parts[1], ip_p, ".")
				if (n != 4) return ""
				bits = plen
				out = ""
				for (i = 1; i <= 4; i++) {
					if (ip_p[i] !~ /^[0-9]+$/ || ip_p[i] + 0 > 255) return ""
					if (bits >= 8) {
						ip_p[i] = ip_p[i] + 0
						bits -= 8
					} else if (bits <= 0) {
						ip_p[i] = 0
					} else {
						step = 1
						for (k = 0; k < 8 - bits; k++) step *= 2
						ip_p[i] = int((ip_p[i] + 0) / step) * step
						bits = 0
					}
					out = (i == 1) ? ip_p[i] : out "." ip_p[i]
				}
				return out "/" plen
			}
			$3 == "inet" {
				cidr = norm_cidr($4)
				if (cidr != "" && !seen[cidr]++) print cidr
			}
		')"
	fi
	[ -z "$subnets" ] || printf '%s\n' "$subnets"
}

eqos_tc_lan_subnets() {
	local dev="$1" excluded_devs="" all_routes="" cand_devs="" subnets=""
	local item kind val d
	excluded_devs="$(eqos_tc_wan_excluded_devs)"
	all_routes="$(ip -4 route show proto kernel scope link 2>/dev/null || true)"

	cand_devs="$(
		{
			eqos_tc_valid_dev_name "$dev" && printf '%s\n' "$dev"
			for item in $(eqos_tc_fw_zone_items lan); do
				kind="${item%%:*}"
				val="${item#*:}"
				if [ "$kind" = "dev" ]; then
					eqos_tc_valid_dev_name "$val" && printf '%s\n' "$val"
				elif [ "$kind" = "net" ]; then
					eqos_tc_iface_devs "$val"
				fi
			done
			printf '%s\n' "$all_routes" | awk -v base="$dev" '{
				for (i = 2; i < NF; i++) {
					if ($i == "dev") {
						d = $(i + 1)
						if (substr(d, 1, 3) == "br-" || (base != "" && substr(d, 1, length(base) + 1) == base "."))
							print d
						break
					}
				}
			}'
		} | awk 'NF && !seen[$0]++'
	)"

	subnets="$(
		for d in $cand_devs; do
			eqos_tc_valid_dev_name "$d" || continue
			eqos_tc_is_excluded_dev "$d" "$excluded_devs" && continue
			eqos_tc_dev_subnets "$d" "$all_routes"
		done | awk 'NF && !seen[$0]++'
	)"

	if [ -z "$subnets" ]; then
		logger -p daemon.warn -t eqos-tc "no LAN IPv4 subnets found for $dev (early boot?); LAN-to-LAN bypass skipped until interface update" 2>/dev/null || true
		return 0
	fi
	printf '%s\n' "$subnets"
}

eqos_tc_is_lan_hotplug() {
	local iface="$1" dev="$2" excluded_devs="" lan_dev="" item kind val
	excluded_devs="$(eqos_tc_wan_excluded_devs)"
	if [ -n "$dev" ] && eqos_tc_is_excluded_dev "$dev" "$excluded_devs"; then
		return 1
	fi
	if [ "$iface" != "lan" ] && eqos_tc_is_excluded_dev "$iface" "$excluded_devs"; then
		return 1
	fi
	if [ "$iface" = "lan" ]; then
		return 0
	fi
	lan_dev="$(eqos_tc_lan_dev 2>/dev/null || true)"
	if [ -n "$dev" ] && [ -n "$lan_dev" ] && [ "$dev" = "$lan_dev" ]; then
		return 0
	fi
	if [ -n "$dev" ]; then
		case "$dev" in
			br-*) return 0 ;;
		esac
		if [ -n "$lan_dev" ]; then
			case "$dev" in
				"$lan_dev".*) return 0 ;;
			esac
		fi
	fi
	for item in $(eqos_tc_fw_zone_items lan); do
		kind="${item%%:*}"
		val="${item#*:}"
		if [ "$kind" = "net" ] && [ -n "$iface" ] && [ "$iface" = "$val" ]; then
			return 0
		fi
		if [ "$kind" = "dev" ] && [ -n "$dev" ] && [ "$dev" = "$val" ]; then
			return 0
		fi
	done
	return 1
}

eqos_tc_dev_subnets6() {
	local dev="$1"
	ip -6 route show dev "$dev" proto kernel 2>/dev/null | awk '
		$1 ~ /^[0-9a-fA-F:]+\/[0-9]+$/ {
			split($1, p, "/")
			plen = p[2] + 0
			low = tolower(p[1])
			if (plen >= 1 && plen <= 128 && low !~ /^fe[89ab]/ && low !~ /^f[cd]/ && low !~ /^ff/ && !seen[$1]++)
				print $1
		}
	'
}

eqos_tc_lan_subnets6() {
	local dev="$1" excluded_devs="" cand_devs="" item kind val d
	excluded_devs="$(eqos_tc_wan_excluded_devs)"
	cand_devs="$(
		{
			eqos_tc_valid_dev_name "$dev" && printf '%s\n' "$dev"
			for item in $(eqos_tc_fw_zone_items lan); do
				kind="${item%%:*}"
				val="${item#*:}"
				if [ "$kind" = "dev" ]; then
					eqos_tc_valid_dev_name "$val" && printf '%s\n' "$val"
				elif [ "$kind" = "net" ]; then
					eqos_tc_iface_devs "$val"
				fi
			done
		} | awk 'NF && !seen[$0]++'
	)"
	for d in $cand_devs; do
		eqos_tc_valid_dev_name "$d" || continue
		eqos_tc_is_excluded_dev "$d" "$excluded_devs" && continue
		eqos_tc_dev_subnets6 "$d"
	done | awk 'NF && !seen[$0]++'
}

eqos_tc_clients_has_limited() {
	local clients_file="${1:-$EQOS_STATE/clients}"
	[ -r "$clients_file" ] || return 1
	awk '($1 != "-" || $5 != "-") && $4 == "limited" && ($2 + 0 > 0 || $3 + 0 > 0) { found = 1; exit } END { exit !found }' "$clients_file"
}

# Returns 0 for our qdisc, 1 for absent/foreign, and 2 for a failed query.
eqos_tc_qdisc_owned() {
	local kind="$1" dev="$2" qdisc_out pattern
	eqos_tc_valid_dev_name "$dev" || return 1
	[ -d "$EQOS_NET_SYSFS/$dev" ] || return 1
	qdisc_out="$(tc qdisc show dev "$dev" 2>/dev/null)" || return 2
	case "$kind" in
		root) pattern='^qdisc htb e051: root( |$)' ;;
		ingress) pattern="^qdisc ingress ffff: .*ingress_block $EQOS_TC_INGRESS_BLOCK( |$)" ;;
	esac
	printf '%s\n' "$qdisc_out" | grep -Eq "$pattern"
}

eqos_tc_delete_owned_qdisc() {
	local kind="$1" dev="$2" rc=0
	eqos_tc_qdisc_owned "$kind" "$dev" || rc=$?
	case "$rc" in
		1) return 0 ;;
		0)
			case "$kind" in
				root) set -- root handle e051: htb ;;
				ingress) set -- ingress_block "$EQOS_TC_INGRESS_BLOCK" ingress ;;
			esac
			# RTNL validates the handle/kind and, for ingress, the block ID.
			if tc qdisc del dev "$dev" "$@" 2>/dev/null; then
				eqos_tc_log "tc_cleanup op=$$ kind=$kind dev=$dev result=removed"
				return 0
			fi
			rc=0
			eqos_tc_qdisc_owned "$kind" "$dev" || rc=$?
			if [ "$rc" = 1 ]; then
				eqos_tc_log "tc_cleanup op=$$ kind=$kind dev=$dev result=ownership_changed"
				return 0
			fi
			;;
	esac
	eqos_tc_log "tc_cleanup op=$$ kind=$kind dev=$dev result=failed query_rc=$rc"
	return 1
}

eqos_tc_has_orphan_qdisc() {
	local dev
	dev="$(eqos_tc_lan_dev 2>/dev/null)" || return 1
	eqos_tc_qdisc_owned root "$dev" || eqos_tc_qdisc_owned ingress "$dev"
}

eqos_tc_delete_owned_ifb() {
	local alias
	[ -d "$EQOS_NET_SYSFS/$EQOS_IFB_DEV" ] || return 0
	if ! alias="$(cat "$EQOS_NET_SYSFS/$EQOS_IFB_DEV/ifalias" 2>/dev/null)"; then
		eqos_tc_log "tc_cleanup op=$$ kind=ifb result=query_failed"
		return 1
	fi
	if [ "$alias" != "$EQOS_IFB_ALIAS" ]; then
		eqos_tc_log "tc_cleanup op=$$ kind=ifb result=foreign"
		return 0
	fi
	if ip link del dev "$EQOS_IFB_DEV" alias "$EQOS_IFB_ALIAS" 2>/dev/null; then
		eqos_tc_log "tc_cleanup op=$$ kind=ifb result=removed"
		return 0
	fi
	[ ! -d "$EQOS_NET_SYSFS/$EQOS_IFB_DEV" ] && return 0
	if alias="$(cat "$EQOS_NET_SYSFS/$EQOS_IFB_DEV/ifalias" 2>/dev/null)" &&
	   [ "$alias" != "$EQOS_IFB_ALIAS" ]; then
		eqos_tc_log "tc_cleanup op=$$ kind=ifb result=ownership_changed"
		return 0
	fi
	eqos_tc_log "tc_cleanup op=$$ kind=ifb result=failed"
	return 1
}

eqos_tc_write_state() {
	local lan_dev="$1" has_dl="$2" has_ul="$3" dl_count="$4" ul_count="$5"
	local tmp_state="$EQOS_TC_STATE.tmp.$$"
	mkdir -p "$EQOS_STATE" || return 1
	cat > "$tmp_state" <<EOF || { rm -f "$tmp_state"; return 1; }
lan_dev=$lan_dev
has_dl=$has_dl
has_ul=$has_ul
dl_count=$dl_count
ul_count=$ul_count
EOF
	mv -f "$tmp_state" "$EQOS_TC_STATE" || { rm -f "$tmp_state"; return 1; }
}

eqos_tc_stop() {
	local state_lan_dev="" cur_lan_dev="" target_dev rc=0

	if [ -e "$EQOS_TC_STATE" ]; then
		state_lan_dev="$(awk -F= '$1 == "lan_dev" { print $2; exit }' "$EQOS_TC_STATE")" || return 1
	fi
	cur_lan_dev="$(eqos_tc_lan_dev 2>/dev/null || true)"
	for target_dev in "$state_lan_dev" "$cur_lan_dev"; do
		eqos_tc_valid_dev_name "$target_dev" || continue
		eqos_tc_delete_owned_qdisc ingress "$target_dev" || rc=1
		eqos_tc_delete_owned_qdisc root "$target_dev" || rc=1
		[ "$target_dev" != "$cur_lan_dev" ] || break
	done

	# Retain the redirect target and retry state if ingress could not be detached.
	[ "$rc" = 0 ] || return "$rc"
	eqos_tc_delete_owned_ifb || return 1
	rm -f "$EQOS_TC_STATE" "$EQOS_TC_STATE.tmp" "$EQOS_TC_STATE.tmp".* "$EQOS_STATE/tc-entries" "$EQOS_STATE/tc-batch"
}

eqos_tc_apply() {
	local clients="${1:-/dev/null}" lan_tc_enabled="${2:-1}"
	local entries="$EQOS_STATE/tc-entries" batch="$EQOS_STATE/tc-batch"
	local neigh_file="$EQOS_STATE/tc-neigh" leasefile
	local lan_dev mtu subnets subnets6 cidr bypass
	local quantum root_quantum htb_mtu burst
	local has_dl=0 has_ul=0 dl_count=0 ul_count=0
	local idx cid ip dl up mac

	# Tear down previous EQoS TC state before installing another policy.
	eqos_tc_stop || return 1

	if [ "$lan_tc_enabled" != "1" ]; then
		return 0
	fi
	[ -r "$clients" ] || return 0

	mkdir -p "$EQOS_STATE" || return 1

	leasefile=""
	if command -v uci >/dev/null 2>&1; then
		leasefile="$(uci -q get 'dhcp.@dnsmasq[0].leasefile' 2>/dev/null || true)"
	fi
	[ -n "$leasefile" ] || leasefile=/tmp/dhcp.leases
	[ -r "$leasefile" ] || leasefile=/dev/null
	ip neigh show 2>/dev/null > "$neigh_file" || : > "$neigh_file"

	# Parse space-separated clients file written by init.d/eqos:
	#   ip download upload kind mac binding
	# Deduplicate by IPv4 (or MAC for MAC-only rows; last row wins), skip non-limited rows,
	# and resolve missing MACs from ARP/neigh/DHCP so IPv6 flows are shaped per-device too.
	awk '
		function valid_ipv4(ip, p, n, i) {
			n = split(ip, p, ".")
			if (n != 4) return 0
			for (i = 1; i <= 4; i++) {
				if (p[i] !~ /^[0-9]+$/ || p[i] + 0 > 255) return 0
			}
			return 1
		}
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
			ip = $1; dl = $2; up = $3; kind = $4; mac = tolower($5)
			if (!valid_unicast_mac(mac)) mac = "-"
			if (ip != "-" && valid_ipv4(ip)) {
				if (mac == "-" && ip2mac[ip] != "") mac = ip2mac[ip]
				key = "ip:" ip
			} else if (mac != "-") {
				ip = "-"
				key = "mac:" mac
			} else {
				next
			}
			if (dl !~ /^[0-9]+$/) dl = 0
			if (up !~ /^[0-9]+$/) up = 0
			rows[key] = (kind == "limited") ? (ip " " (dl + 0) " " (up + 0) " " mac) : ""
			order[key] = NR
		}
		END {
			for (k in rows) {
				if (rows[k] != "") print order[k], rows[k]
			}
		}
	' "$([ -r "${EQOS_ARP_FILE:-/proc/net/arp}" ] && echo "${EQOS_ARP_FILE:-/proc/net/arp}" || echo /dev/null)" \
	  "$neigh_file" \
	  "$leasefile" \
	  "$clients" | sort -n | cut -d' ' -f2- > "$entries" || {
		rm -f "$entries" "$neigh_file"
		return 1
	}
	rm -f "$neigh_file"

	while read -r ip dl up mac; do
		[ -n "$ip" ] || continue
		if [ "$dl" -gt 0 ]; then
			has_dl=1
			dl_count=$((dl_count + 1))
		fi
		if [ "$up" -gt 0 ]; then
			has_ul=1
			ul_count=$((ul_count + 1))
		fi
	done < "$entries"

	# Zero rate-limited devices -> zero qdisc / zero IFB overhead.
	if [ "$has_dl" = 0 ] && [ "$has_ul" = 0 ]; then
		rm -f "$entries"
		return 0
	fi

	# Class IDs start at 0x10 (16) and must remain below 0xffff (ingress handle).
	if [ "$dl_count" -gt 4079 ] || [ "$ul_count" -gt 4079 ]; then
		eqos_tc_log "too many rate-limited devices for br-lan TC (dl=$dl_count ul=$ul_count)"
		rm -f "$entries"
		return 1
	fi

	if ! command -v tc >/dev/null 2>&1; then
		eqos_tc_log "tc command not found, cannot enable br-lan TC"
		rm -f "$entries"
		return 1
	fi

	lan_dev="$(eqos_tc_lan_dev)" || {
		eqos_tc_log "LAN device not found, cannot enable br-lan TC"
		rm -f "$entries"
		return 1
	}
	subnets="$(eqos_tc_lan_subnets "$lan_dev")"
	subnets6="$(eqos_tc_lan_subnets6 "$lan_dev")"
	mtu="$(eqos_tc_dev_mtu "$lan_dev" 2>/dev/null || true)"
	quantum=1514
	htb_mtu=""
	if [ -n "$mtu" ]; then
		quantum=$((mtu + 14))
		[ "$quantum" -lt 1514 ] && quantum=1514
		if [ "$mtu" -gt 1500 ]; then
			htb_mtu=$((mtu + 100))
		fi
	fi
	root_quantum=60000
	[ "$quantum" -gt "$root_quantum" ] && root_quantum="$quantum"

	# Record the target before touching TC, including for a partial installation.
	eqos_tc_write_state "$lan_dev" "$has_dl" "$has_ul" 0 0 || return 1

	# Each chain priority belongs to one protocol. Bypasses precede limits.
	eqos_tc_log "tc_install op=$$ dev=$lan_dev bypass_v4=1 bypass_v6=2 limit_v4=3 limit_v6=4 dl=$dl_count ul=$ul_count"
	# 1. Download direction (egress on br-lan root HTB) - attached only when has_dl=1.
	if [ "$has_dl" = 1 ]; then
		if ! tc qdisc add dev "$lan_dev" root handle e051: htb default 1 r2q 100; then
			eqos_tc_log "failed to attach root HTB on $lan_dev"
			eqos_tc_stop
			return 1
		fi
		{
			if [ -n "$htb_mtu" ]; then
				printf 'class add dev %s parent e051: classid e051:1 htb rate 2500mbit ceil 2500mbit mtu %s quantum %s\n' "$lan_dev" "$htb_mtu" "$root_quantum"
			else
				printf 'class add dev %s parent e051: classid e051:1 htb rate 2500mbit ceil 2500mbit quantum %s\n' "$lan_dev" "$root_quantum"
			fi
			printf 'qdisc add dev %s parent e051:1 handle 2: fq_codel\n' "$lan_dev"
			for cidr in $subnets; do
				printf 'filter add dev %s parent e051: protocol ip prio 1 u32 match ip src %s flowid e051:1\n' "$lan_dev" "$cidr"
			done
			for bypass in 224.0.0.0/4 255.255.255.255/32 169.254.0.0/16; do
				printf 'filter add dev %s parent e051: protocol ip prio 1 u32 match ip dst %s flowid e051:1\n' "$lan_dev" "$bypass"
			done
			for bypass in fe80::/10 fc00::/7 $subnets6; do
				printf 'filter add dev %s parent e051: protocol ipv6 prio 2 u32 match ip6 src %s flowid e051:1\n' "$lan_dev" "$bypass"
			done
			for bypass in ff00::/8 fe80::/10; do
				printf 'filter add dev %s parent e051: protocol ipv6 prio 2 u32 match ip6 dst %s flowid e051:1\n' "$lan_dev" "$bypass"
			done
			idx=16
			while read -r ip dl up mac; do
				[ -n "$ip" ] && [ "$dl" -gt 0 ] || continue
				cid="$(printf '%x' "$idx")"
				idx=$((idx + 1))
				if [ -n "$htb_mtu" ]; then
					burst=$((dl + dl / 4 + htb_mtu))
					printf 'class add dev %s parent e051: classid e051:%s htb rate %skbit ceil %skbit mtu %s burst %s cburst %s quantum %s\n' "$lan_dev" "$cid" "$dl" "$dl" "$htb_mtu" "$burst" "$burst" "$quantum"
				else
					printf 'class add dev %s parent e051: classid e051:%s htb rate %skbit ceil %skbit quantum %s\n' "$lan_dev" "$cid" "$dl" "$dl" "$quantum"
				fi
				printf 'qdisc add dev %s parent e051:%s handle %s: fq_codel\n' "$lan_dev" "$cid" "$cid"
				if [ "$ip" != "-" ]; then
					printf 'filter add dev %s parent e051: protocol ip prio 3 u32 match ip dst %s/32 flowid e051:%s\n' "$lan_dev" "$ip" "$cid"
				fi
				if [ -n "$mac" ] && [ "$mac" != "-" ]; then
					printf 'filter add dev %s parent e051: protocol ipv6 prio 4 u32 match ether dst %s flowid e051:%s\n' "$lan_dev" "$mac" "$cid"
				fi
			done < "$entries"
		} > "$batch" || {
			eqos_tc_stop
			return 1
		}

		if ! tc -batch - < "$batch"; then
			eqos_tc_log "failed to apply download HTB rules on $lan_dev"
			eqos_tc_stop
			return 1
		fi
	fi

	# 2. Upload direction (ifb4eqos HTB + selective br-lan ingress mirred) - only when has_ul=1.
	if [ "$has_ul" = 1 ]; then
		if ! ip link add name "$EQOS_IFB_DEV" alias "$EQOS_IFB_ALIAS" type ifb 2>/dev/null; then
			if command -v modprobe >/dev/null 2>&1; then
				modprobe ifb 2>/dev/null || true
			fi
			if ! ip link add name "$EQOS_IFB_DEV" alias "$EQOS_IFB_ALIAS" type ifb; then
				eqos_tc_log "failed to create $EQOS_IFB_DEV"
				eqos_tc_stop
				return 1
			fi
		fi

		if [ -n "$mtu" ]; then
			if ! ip link set dev "$EQOS_IFB_DEV" mtu "$mtu"; then
				eqos_tc_log "failed to sync MTU=$mtu on $EQOS_IFB_DEV"
				eqos_tc_stop
				return 1
			fi
		fi

		if ! ip link set dev "$EQOS_IFB_DEV" up; then
			eqos_tc_log "failed to bring up $EQOS_IFB_DEV"
			eqos_tc_stop
			return 1
		fi

		# Build complete HTB tree + filters on ifb4eqos BEFORE enabling ingress redirect.
		{
			printf 'qdisc add dev %s root handle e051: htb default 1 r2q 100\n' "$EQOS_IFB_DEV"
			if [ -n "$htb_mtu" ]; then
				printf 'class add dev %s parent e051: classid e051:1 htb rate 2500mbit ceil 2500mbit mtu %s quantum %s\n' "$EQOS_IFB_DEV" "$htb_mtu" "$root_quantum"
			else
				printf 'class add dev %s parent e051: classid e051:1 htb rate 2500mbit ceil 2500mbit quantum %s\n' "$EQOS_IFB_DEV" "$root_quantum"
			fi
			printf 'qdisc add dev %s parent e051:1 handle 2: fq_codel\n' "$EQOS_IFB_DEV"
			idx=16
			while read -r ip dl up mac; do
				[ -n "$ip" ] && [ "$up" -gt 0 ] || continue
				cid="$(printf '%x' "$idx")"
				idx=$((idx + 1))
				if [ -n "$htb_mtu" ]; then
					burst=$((up + up / 4 + htb_mtu))
					printf 'class add dev %s parent e051: classid e051:%s htb rate %skbit ceil %skbit mtu %s burst %s cburst %s quantum %s\n' "$EQOS_IFB_DEV" "$cid" "$up" "$up" "$htb_mtu" "$burst" "$burst" "$quantum"
				else
					printf 'class add dev %s parent e051: classid e051:%s htb rate %skbit ceil %skbit quantum %s\n' "$EQOS_IFB_DEV" "$cid" "$up" "$up" "$quantum"
				fi
				printf 'qdisc add dev %s parent e051:%s handle %s: fq_codel\n' "$EQOS_IFB_DEV" "$cid" "$cid"
				if [ "$ip" != "-" ]; then
					printf 'filter add dev %s parent e051: protocol ip prio 3 u32 match ip src %s/32 flowid e051:%s\n' "$EQOS_IFB_DEV" "$ip" "$cid"
				fi
				if [ -n "$mac" ] && [ "$mac" != "-" ]; then
					printf 'filter add dev %s parent e051: protocol ipv6 prio 4 u32 match ether src %s flowid e051:%s\n' "$EQOS_IFB_DEV" "$mac" "$cid"
				fi
			done < "$entries"
		} > "$batch" || {
			eqos_tc_stop
			return 1
		}

		if ! tc -batch - < "$batch"; then
			eqos_tc_log "failed to apply upload HTB rules on $EQOS_IFB_DEV"
			eqos_tc_stop
			return 1
		fi

		if ! tc qdisc add dev "$lan_dev" ingress_block "$EQOS_TC_INGRESS_BLOCK" ingress; then
			eqos_tc_log "failed to attach ingress qdisc on $lan_dev"
			eqos_tc_stop
			return 1
		fi
		{
			for cidr in $subnets; do
				printf 'filter add block %s protocol ip prio 1 u32 match ip dst %s action ok\n' "$EQOS_TC_INGRESS_BLOCK" "$cidr"
			done
			for bypass in 224.0.0.0/4 255.255.255.255/32 169.254.0.0/16; do
				printf 'filter add block %s protocol ip prio 1 u32 match ip dst %s action ok\n' "$EQOS_TC_INGRESS_BLOCK" "$bypass"
			done
			for bypass in fe80::/10 fc00::/7 ff00::/8 $subnets6; do
				printf 'filter add block %s protocol ipv6 prio 2 u32 match ip6 dst %s action ok\n' "$EQOS_TC_INGRESS_BLOCK" "$bypass"
			done
			while read -r ip dl up mac; do
				[ -n "$ip" ] && [ "$up" -gt 0 ] || continue
				if [ "$ip" != "-" ]; then
					printf 'filter add block %s protocol ip prio 3 u32 match ip src %s/32 action mirred egress redirect dev %s\n' "$EQOS_TC_INGRESS_BLOCK" "$ip" "$EQOS_IFB_DEV"
				fi
				if [ -n "$mac" ] && [ "$mac" != "-" ]; then
					printf 'filter add block %s protocol ipv6 prio 4 u32 match ether src %s action mirred egress redirect dev %s\n' "$EQOS_TC_INGRESS_BLOCK" "$mac" "$EQOS_IFB_DEV"
				fi
			done < "$entries"
		} > "$batch" || {
			eqos_tc_stop
			return 1
		}

		if ! tc -batch - < "$batch"; then
			eqos_tc_log "failed to apply ingress redirect filters on $lan_dev"
			eqos_tc_stop
			return 1
		fi
	fi

	rm -f "$entries" "$batch"
	eqos_tc_write_state "$lan_dev" "$has_dl" "$has_ul" "$dl_count" "$ul_count" || {
		eqos_tc_stop
		return 1
	}
	eqos_tc_log "br-lan TC applied (dev=$lan_dev dl=$dl_count ul=$ul_count)"
	return 0
}
