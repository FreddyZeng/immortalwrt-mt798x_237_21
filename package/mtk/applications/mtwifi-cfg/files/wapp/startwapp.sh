#!/bin/sh

is_int() {
	case "$1" in
		''|'-') return 1 ;;
		-*)
			case "${1#-}" in
				*[!0-9]*) return 1 ;;
			esac
			return 0
			;;
		*[!0-9]*) return 1 ;;
		*) return 0 ;;
	esac
}

# LAN hotplug and mtwifi_cfg share this lock through process startup.
wapp_log() {
	logger -t startwapp -p "$1" "pid=$$ $2"
}

if ! mkdir -p /var/lock || ! { exec 9>/var/lock/startwapp.lock; } || ! flock -w 15 9; then
	wapp_log daemon.err "phase=lock result=failed"
	exit 1
fi

wapp_running() {
	pidof bs20 >/dev/null 2>&1 || pidof wapp >/dev/null 2>&1
}

stop_wapp() {
	killall bs20 2>/dev/null
	killall wapp 2>/dev/null
	local attempt=0
	while wapp_running; do
		if [ "$attempt" -ge 5 ]; then
			wapp_log daemon.err "phase=stop result=timeout"
			return 1
		fi
		sleep 1
		attempt=$((attempt + 1))
	done
}

wait_wapp_daemon() {
	local daemon="$1" attempt=0
	until pidof "$daemon" >/dev/null 2>&1; do
		if [ "$attempt" -ge 3 ]; then
			wapp_log daemon.err "phase=start result=failed daemon=$daemon"
			if stop_wapp; then
				wapp_log daemon.debug "phase=process_cleanup result=ok daemon=$daemon"
			else
				wapp_log daemon.err "phase=process_cleanup result=failed daemon=$daemon"
			fi
			return 1
		fi
		sleep 1
		attempt=$((attempt + 1))
	done
	wapp_log daemon.debug "phase=start result=observed daemon=$daemon"
}

reset_wapp_mbo() {
	local iface="$1" enabled="$2" rc=0
	wappctrl "$iface" mbo reset_default || rc=$?
	[ "$enabled" = 1 ] || return 0
	if [ "$rc" = 0 ]; then
		wapp_log daemon.debug "phase=mbo_reset result=ok iface=$iface"
	else
		wapp_log daemon.warning "phase=mbo_reset result=failed iface=$iface rc=$rc"
	fi
}

was_running=0
if wapp_running; then
	was_running=1
	stop_wapp || exit 1
fi

br0_mac=""
[ -r /sys/class/net/br-lan/address ] && br0_mac=$(cat /sys/class/net/br-lan/address)
ctrlr_al_mac=$br0_mac
agent_al_mac=$br0_mac
ra0=0
rax0=0

if [ -n "$br0_mac" ] && [ -f /etc/map/1905d.cfg ]; then
	sed -i "s/map_controller_alid=.*/map_controller_alid=${ctrlr_al_mac}/g" /etc/map/1905d.cfg
	sed -i "s/map_agent_alid=.*/map_agent_alid=${agent_al_mac}/g" /etc/map/1905d.cfg
fi

ra0_7981="$(uci -q get wireless.MT7981_1_1.bandsteering)"
ra0_7986="$(uci -q get wireless.MT7986_1_1.bandsteering)"
if [ "$ra0_7981" = "1" ] || [ "$ra0_7986" = "1" ]; then
	ra0=1
	rax0=1
fi

ra0_7981="$(uci -q get wireless.MT7981_1_1.ieee80211r)"
ra0_7986="$(uci -q get wireless.MT7986_1_1.ieee80211r)"
if [ "$ra0_7981" = "1" ] || [ "$ra0_7986" = "1" ]; then
	ra0=1
fi

ra0_7981="$(uci -q get wireless.default_MT7981_1_1.steeringthresold)"
ra0_7986="$(uci -q get wireless.default_MT7986_1_1.steeringthresold)"
if { is_int "$ra0_7981" && [ "$ra0_7981" -lt 0 ]; } ||
   { is_int "$ra0_7986" && [ "$ra0_7986" -lt 0 ]; }; then
	ra0=1
fi

ra0_7981="$(uci -q get wireless.default_MT7981_1_1.disabled)"
ra0_7986="$(uci -q get wireless.default_MT7986_1_1.disabled)"
if [ "$ra0_7981" = "1" ] || [ "$ra0_7986" = "1" ]; then
	ra0=0
	rax0=0
fi

rax0_7981="$(uci -q get wireless.MT7981_1_2.ieee80211r)"
rax0_7986="$(uci -q get wireless.MT7986_1_2.ieee80211r)"
if [ "$rax0_7981" = "1" ] || [ "$rax0_7986" = "1" ]; then
	rax0=1
fi

rax0_7981="$(uci -q get wireless.default_MT7981_1_2.steeringthresold)"
rax0_7986="$(uci -q get wireless.default_MT7986_1_2.steeringthresold)"
if { is_int "$rax0_7981" && [ "$rax0_7981" -lt 0 ]; } ||
   { is_int "$rax0_7986" && [ "$rax0_7986" -lt 0 ]; }; then
	rax0=1
fi

rax0_7981="$(uci -q get wireless.default_MT7981_1_2.disabled)"
rax0_7986="$(uci -q get wireless.default_MT7986_1_2.disabled)"
if [ "$rax0_7981" = "1" ] || [ "$rax0_7986" = "1" ]; then
	rax0=0
fi

if [ "$was_running" -eq 1 ] || [ "$rax0" -eq 1 ] || [ "$ra0" -eq 1 ]; then
	sleep 2
fi

if [ "$rax0" -eq 1 ] && [ "$ra0" -eq 1 ]; then
	wapp -d1 -v2 -cra0 -crax0 >/dev/null 2>&1 9>&- &
elif [ "$ra0" -eq 1 ] && [ "$rax0" -eq 0 ]; then
	wapp -d1 -v2 -cra0 >/dev/null 2>&1 9>&- &
elif [ "$rax0" -eq 1 ] && [ "$ra0" -eq 0 ]; then
	wapp -d1 -v2 -crax0 >/dev/null 2>&1 9>&- &
fi

if [ "$rax0" -eq 1 ] || [ "$ra0" -eq 1 ]; then
	sleep 1
	wait_wapp_daemon wapp || exit 1
	iwpriv ra0 set mapR2Enable=0
	iwpriv ra0 set mapTSEnable=0
	iwpriv ra0 set mapR3Enable=0
	iwpriv ra0 set DppEnable=0
	iwpriv rax0 set mapR2Enable=0
	iwpriv rax0 set mapTSEnable=0
	iwpriv rax0 set mapR3Enable=0
	iwpriv rax0 set DppEnable=0
	iwpriv ra0 set mapEnable=2
	iwpriv rax0 set mapEnable=2
	bs20 >/dev/null 2>&1 9>&- &
	wait_wapp_daemon bs20 || exit 1
	reset_wapp_mbo rax0 "$rax0"
	reset_wapp_mbo ra0 "$ra0"

	rax0_7981="$(uci -q get wireless.default_MT7981_1_2.steeringbssid)"
	rax0_7986="$(uci -q get wireless.default_MT7986_1_2.steeringbssid)"
	if [ -n "$rax0_7981" ]; then
		/sbin/setbssid rax0 "$rax0_7981"
	fi
	if [ -n "$rax0_7986" ]; then
		/sbin/setbssid rax0 "$rax0_7986"
	fi

	ra0_7981="$(uci -q get wireless.default_MT7981_1_1.steeringbssid)"
	ra0_7986="$(uci -q get wireless.default_MT7986_1_1.steeringbssid)"
	if [ -n "$ra0_7981" ]; then
		/sbin/setbssid ra0 "$ra0_7981"
	fi
	if [ -n "$ra0_7986" ]; then
		/sbin/setbssid ra0 "$ra0_7986"
	fi
fi
exit 0
