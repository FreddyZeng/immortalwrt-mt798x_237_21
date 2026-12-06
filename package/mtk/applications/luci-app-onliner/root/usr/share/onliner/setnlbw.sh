#!/bin/sh
PATH="/usr/sbin:/usr/bin:/sbin:/bin"
LOCK="/var/lock/onsetnlbw.lock"
STATE="/var/run/onsetnlbw"

[ -x /etc/init.d/nlbwmon ] || exit 0
uci -q get nlbwmon.@nlbwmon[0] >/dev/null 2>&1 || exit 0

mkdir -p /var/lock /var/run
exec 9>"$LOCK"
flock -xn 9 || {
	echo "1" > "$STATE"
	exit 0
}

echo "1" > "$STATE"
interval="$(uci -q get nlbwmon.@nlbwmon[0].refresh_interval)"
[ -n "$interval" ] || interval="30s"
[ "$interval" != "2s" ] || interval="30s"

uci set nlbwmon.@nlbwmon[0].refresh_interval="2s"
/etc/init.d/nlbwmon reload

while true; do
	sleep 12
	watchdog="$(cat "$STATE" 2>/dev/null || echo 0)"
	if [ "$watchdog" = "0" ]; then
		uci set nlbwmon.@nlbwmon[0].refresh_interval="$interval"
		uci commit nlbwmon
		/etc/init.d/nlbwmon reload
		rm -f "$STATE"
		exit 0
	else
		echo "0" > "$STATE"
	fi
done
