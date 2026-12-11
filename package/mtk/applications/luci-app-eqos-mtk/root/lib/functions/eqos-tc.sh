# br-lan TC soft rate limiting (Mode A: parallel dual-channel).
# Direct traffic continues using MediaTek HNAT hardware Q31/Q63 while
# proxy (SSR+ TPROXY/REDIRECT) and non-HNAT software paths are shaped
# per-IP on br-lan (download) and ifb4eqos (upload).
# Called with the EQOS service lock held.

: "${EQOS_STATE:=/var/run/eqos}"
EQOS_IFB_DEV="ifb4eqos"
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

eqos_tc_lan_subnets() {
	local dev="$1" subnets=""
	subnets="$(ip -4 route show dev "$dev" proto kernel scope link 2>/dev/null | awk '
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
	')"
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

eqos_tc_write_state() {
	local lan_dev="$1" has_dl="$2" has_ul="$3" dl_count="$4" ul_count="$5"
	mkdir -p "$EQOS_STATE" || return 1
	cat > "$EQOS_TC_STATE.tmp" <<EOF || { rm -f "$EQOS_TC_STATE.tmp"; return 1; }
lan_dev=$lan_dev
has_dl=$has_dl
has_ul=$has_ul
dl_count=$dl_count
ul_count=$ul_count
EOF
	mv -f "$EQOS_TC_STATE.tmp" "$EQOS_TC_STATE" || { rm -f "$EQOS_TC_STATE.tmp"; return 1; }
}

eqos_tc_stop() {
	local state_lan_dev="" state_has_dl="" state_has_ul="" cur_lan_dev=""

	if [ -r "$EQOS_TC_STATE" ]; then
		state_lan_dev="$(awk -F= '$1 == "lan_dev" { print $2; exit }' "$EQOS_TC_STATE")"
		state_has_dl="$(awk -F= '$1 == "has_dl" { print $2; exit }' "$EQOS_TC_STATE")"
		state_has_ul="$(awk -F= '$1 == "has_ul" { print $2; exit }' "$EQOS_TC_STATE")"
		if eqos_tc_valid_dev_name "$state_lan_dev" && ip link show dev "$state_lan_dev" >/dev/null 2>&1; then
			if [ "$state_has_dl" != "0" ]; then
				tc qdisc del dev "$state_lan_dev" root 2>/dev/null || true
			fi
			if [ "$state_has_ul" != "0" ]; then
				tc qdisc del dev "$state_lan_dev" ingress 2>/dev/null || true
			fi
		fi
	elif ip link show dev "$EQOS_IFB_DEV" >/dev/null 2>&1; then
		cur_lan_dev="$(eqos_tc_lan_dev 2>/dev/null || true)"
		if [ -n "$cur_lan_dev" ] &&
		   tc filter show dev "$cur_lan_dev" parent ffff: 2>/dev/null | grep -qF "$EQOS_IFB_DEV"; then
			tc qdisc del dev "$cur_lan_dev" ingress 2>/dev/null || true
		fi
	fi

	if ip link show dev "$EQOS_IFB_DEV" >/dev/null 2>&1; then
		tc qdisc del dev "$EQOS_IFB_DEV" root 2>/dev/null || true
		ip link del dev "$EQOS_IFB_DEV" 2>/dev/null || true
	fi

	rm -f "$EQOS_TC_STATE" "$EQOS_TC_STATE.tmp" "$EQOS_STATE/tc-entries" "$EQOS_STATE/tc-batch"
	return 0
}

eqos_tc_apply() {
	local clients="${1:-/dev/null}" lan_tc_enabled="${2:-1}"
	local entries="$EQOS_STATE/tc-entries" batch="$EQOS_STATE/tc-batch"
	local lan_dev mtu subnets cidr bypass
	local has_dl=0 has_ul=0 dl_count=0 ul_count=0
	local idx cid ip dl up

	# Always tear down previous eqos TC state first for idempotent reloads.
	eqos_tc_stop

	if [ "$lan_tc_enabled" != "1" ]; then
		return 0
	fi
	[ -r "$clients" ] || return 0

	mkdir -p "$EQOS_STATE" || return 1

	# Parse space-separated clients file written by init.d/eqos:
	#   ip download upload kind mac binding
	# Deduplicate by IPv4 (last row wins), skip non-IPv4 and non-limited rows.
	awk '
		function valid_ipv4(ip, p, n, i) {
			n = split(ip, p, ".")
			if (n != 4) return 0
			for (i = 1; i <= 4; i++) {
				if (p[i] !~ /^[0-9]+$/ || p[i] + 0 > 255) return 0
			}
			return 1
		}
		{
			ip = $1; dl = $2; up = $3; kind = $4
			if (ip == "-" || !valid_ipv4(ip)) next
			if (dl !~ /^[0-9]+$/) dl = 0
			if (up !~ /^[0-9]+$/) up = 0
			rows[ip] = (kind == "limited") ? (ip " " (dl + 0) " " (up + 0)) : ""
			order[ip] = NR
		}
		END {
			for (ip in rows) {
				if (rows[ip] != "") print order[ip], rows[ip]
			}
		}
	' "$clients" | sort -n | cut -d' ' -f2- > "$entries" || {
		rm -f "$entries"
		return 1
	}

	while read -r ip dl up; do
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

	# 1. Download direction (egress on br-lan root HTB) - attached only when has_dl=1.
	if [ "$has_dl" = 1 ]; then
		if ! tc qdisc add dev "$lan_dev" root handle 1: htb default 1 r2q 100; then
			eqos_tc_log "failed to attach root HTB on $lan_dev"
			eqos_tc_stop
			return 1
		fi
		# Record root ownership immediately so any later failure rolls it back cleanly.
		eqos_tc_write_state "$lan_dev" 1 0 0 0 || {
			tc qdisc del dev "$lan_dev" root 2>/dev/null || true
			eqos_tc_stop
			return 1
		}

		{
			printf 'class add dev %s parent 1: classid 1:1 htb rate 2500mbit ceil 2500mbit quantum 60000\n' "$lan_dev"
			printf 'qdisc add dev %s parent 1:1 handle 2: fq_codel\n' "$lan_dev"
			for cidr in $subnets; do
				printf 'filter add dev %s parent 1: protocol ip prio 1 u32 match ip src %s flowid 1:1\n' "$lan_dev" "$cidr"
			done
			for bypass in 224.0.0.0/4 255.255.255.255/32 169.254.0.0/16; do
				printf 'filter add dev %s parent 1: protocol ip prio 1 u32 match ip dst %s flowid 1:1\n' "$lan_dev" "$bypass"
			done
			idx=16
			while read -r ip dl up; do
				[ -n "$ip" ] && [ "$dl" -gt 0 ] || continue
				cid="$(printf '%x' "$idx")"
				idx=$((idx + 1))
				printf 'class add dev %s parent 1: classid 1:%s htb rate %skbit ceil %skbit quantum 1514\n' "$lan_dev" "$cid" "$dl" "$dl"
				printf 'qdisc add dev %s parent 1:%s handle %s: fq_codel\n' "$lan_dev" "$cid" "$cid"
				printf 'filter add dev %s parent 1: protocol ip prio 2 u32 match ip dst %s/32 flowid 1:%s\n' "$lan_dev" "$ip" "$cid"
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
		if ! ip link add name "$EQOS_IFB_DEV" type ifb 2>/dev/null; then
			if command -v modprobe >/dev/null 2>&1; then
				modprobe ifb 2>/dev/null || true
			fi
			if ! ip link add name "$EQOS_IFB_DEV" type ifb; then
				eqos_tc_log "failed to create $EQOS_IFB_DEV"
				eqos_tc_stop
				return 1
			fi
		fi

		mtu="$(eqos_tc_dev_mtu "$lan_dev" 2>/dev/null || true)"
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
			printf 'qdisc add dev %s root handle 1: htb default 1 r2q 100\n' "$EQOS_IFB_DEV"
			printf 'class add dev %s parent 1: classid 1:1 htb rate 2500mbit ceil 2500mbit quantum 60000\n' "$EQOS_IFB_DEV"
			printf 'qdisc add dev %s parent 1:1 handle 2: fq_codel\n' "$EQOS_IFB_DEV"
			idx=16
			while read -r ip dl up; do
				[ -n "$ip" ] && [ "$up" -gt 0 ] || continue
				cid="$(printf '%x' "$idx")"
				idx=$((idx + 1))
				printf 'class add dev %s parent 1: classid 1:%s htb rate %skbit ceil %skbit quantum 1514\n' "$EQOS_IFB_DEV" "$cid" "$up" "$up"
				printf 'qdisc add dev %s parent 1:%s handle %s: fq_codel\n' "$EQOS_IFB_DEV" "$cid" "$cid"
				printf 'filter add dev %s parent 1: protocol ip prio 1 u32 match ip src %s/32 flowid 1:%s\n' "$EQOS_IFB_DEV" "$ip" "$cid"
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

		if ! tc qdisc add dev "$lan_dev" handle ffff: ingress; then
			eqos_tc_log "failed to attach ingress qdisc on $lan_dev"
			eqos_tc_stop
			return 1
		fi
		# Record ingress ownership immediately before populating ingress filters.
		eqos_tc_write_state "$lan_dev" "$has_dl" 1 0 0 || {
			tc qdisc del dev "$lan_dev" ingress 2>/dev/null || true
			eqos_tc_stop
			return 1
		}

		{
			for cidr in $subnets; do
				printf 'filter add dev %s parent ffff: protocol ip prio 1 u32 match ip dst %s action ok\n' "$lan_dev" "$cidr"
			done
			for bypass in 224.0.0.0/4 255.255.255.255/32 169.254.0.0/16; do
				printf 'filter add dev %s parent ffff: protocol ip prio 1 u32 match ip dst %s action ok\n' "$lan_dev" "$bypass"
			done
			while read -r ip dl up; do
				[ -n "$ip" ] && [ "$up" -gt 0 ] || continue
				printf 'filter add dev %s parent ffff: protocol ip prio 2 u32 match ip src %s/32 action mirred egress redirect dev %s\n' "$lan_dev" "$ip" "$EQOS_IFB_DEV"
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
