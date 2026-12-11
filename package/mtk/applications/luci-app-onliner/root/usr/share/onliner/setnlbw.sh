#!/bin/sh
PATH="/usr/sbin:/usr/bin:/sbin:/bin"
LOCK="/var/lock/onsetnlbw.lock"
STATE="/var/run/onsetnlbw"
PENDING="$STATE.restore"
NLBWMON="/etc/init.d/nlbwmon"
UCI_STATE="/var/state"

[ -x "$NLBWMON" ] || exit 0

mkdir -p /var/lock /var/run || exit 1
# fd 8 guards heartbeat consumption and the entire closing handoff.
# fd 9 spans the session. Contenders never wait for fd 9 while holding fd 8.
# A request arriving after cleanup always contends for ownership again.
# Coalesce pulses while an earlier request is waiting for a closing
# session. At most one worker may block on the gate.
exec 7>"$LOCK.wait"
flock -xn 7 || exit 0
exec 8>"$LOCK.gate"
flock -x 8 || exit 1
exec 7>&-
exec 9>"$LOCK"
flock -xn 9 || {
	[ -f "$STATE" ] || { [ -f "$PENDING" ]; exit $?; }
	echo "1" > "$STATE"
	exit $?
}

log_debug() {
	logger -t onliner -p daemon.debug "refresh op=$$ $*" 2>/dev/null || true
}

section='nlbwmon.@nlbwmon[0]'
override=0

# Reuse nlbwmon's own command and trigger builder under its procd lock.
# Only this subshell's config changes. No writer owns /var/state exclusively.
session_reload() (
	onliner_action="$1"
	initscript="$NLBWMON"
	. /lib/functions.sh
	. "$initscript"
	. /lib/functions/procd.sh
	# A normal reload or stop can win while we wait for the procd lock.
	if [ "$onliner_action" != activate ]; then
		current="$(running_interval)" || {
			if [ "$onliner_action" = restore ] && confirmed_stopped; then
				log_debug "phase=restore result=skipped reason=stopped"
				exit 3
			fi
			log_debug "phase=$onliner_action result=unconfirmed reason=not_running_or_unreadable"
			exit 2
		}
		if [ "$onliner_action" = heartbeat ] && [ "$current" = 2s ]; then
			exit 0
		fi
	fi
	if [ "$onliner_action" = restore ]; then
		uci -q -P "$UCI_STATE" get "$section" >/dev/null || {
			rc=$?
			log_debug "phase=config result=failed action=restore rc=$rc"
			exit 1
		}
	fi
	service_data() { :; }
	quick_interval() { config_set "$1" refresh_interval 2s; }
	config_load() {
		if [ "$1" != nlbwmon ] || [ "$onliner_action" = restore ]; then
			# The init callback can ignore config_load's return status.
			# Abort the entire set operation if this read fails.
			uci_load "$@" || {
				log_debug "phase=config result=failed action=$onliner_action rc=$?"
				exit 1
			}
			return 0
		fi
		uci_load "$@" || exit $?
		config_foreach quick_interval nlbwmon
	}
	procd_open_service nlbwmon "$initscript"
	rc=0
	start_service || rc=$?
	if [ "$rc" = 0 ]; then
		PROCD_LAST_UBUS_RC=
		procd_close_service set || rc=$?
		[ -z "$PROCD_LAST_UBUS_RC" ] || rc="$PROCD_LAST_UBUS_RC"
	fi
	# Keep exit 3 exclusive to a successful query for an absent service.
	if [ "$onliner_action" = restore ] && [ "$rc" = 3 ]; then
		log_debug "phase=restore result=unconfirmed reason=service_update rc=$rc"
		rc=1
	fi
	exit "$rc"
)

current_interval() {
	local value
	value="$(uci -q -P "$UCI_STATE" get "$section.refresh_interval")" || {
		uci -q -P "$UCI_STATE" get "$section" >/dev/null || return 1
		value=30s
	}
	printf '%s\n' "${value:-30s}"
}

# Return an interval only for a live nlbwmon instance, never from procd's
# desired command alone.
running_interval() {
	local pid
	pid="$(ubus -t 2 call service list '{"name":"nlbwmon"}' 2>/dev/null |
		jsonfilter -e '@.nlbwmon.instances.instance1.pid' 2>/dev/null)"
	case "$pid" in ''|*[!0-9]*) return 1 ;; esac
	tr '\000' '\n' 2>/dev/null < "/proc/$pid/cmdline" |
		awk '
			NR == 1 && $0 != "/usr/sbin/nlbwmon" { exit 1 }
			prev == "-r" { interval = $0 }
			{ prev = $0 }
			END { if (interval == "") exit 1; print interval }
		'
}

# Ubus returns an empty object for an absent service. A failed query or
# an instance in transition is ambiguous and must keep the restore request.
confirmed_stopped() {
	local reply
	reply="$(ubus -t 2 call service list '{"name":"nlbwmon"}' 2>/dev/null)" || return $?
	[ "$(printf '%s' "$reply" | tr -d '[:space:]')" = '{}' ]
}

verify_interval() {
	local phase="$1" expected="$2" actual attempt=0 limit="$3"
	while [ "$attempt" -lt "$limit" ]; do
		attempt=$((attempt + 1))
		if actual="$(running_interval)" && [ "$actual" = "$expected" ]; then
			log_debug "phase=verify action=$phase result=ok attempt=$attempt"
			return 0
		fi
		[ "$attempt" -ge "$limit" ] || sleep 1
	done
	log_debug "phase=verify action=$phase result=failed reason=interval_unconfirmed attempts=$attempt"
	return 1
}

# A user may edit the interval before or after the init script reads it.
# Bound retries and require the daemon and both effective reads to agree.
restore_interval() {
	local round=0 expected latest rc
	while [ "$round" -lt 3 ]; do
		round=$((round + 1))
		rc=0
		session_reload restore || rc=$?
		[ "$rc" != 3 ] || return 0
		if [ "$rc" = 0 ]; then
			if expected="$(current_interval)" && verify_interval restore "$expected" 2 &&
			   latest="$(current_interval)" && [ "$latest" = "$expected" ]; then
				return 0
			else
				rc=$?
			fi
		fi
		log_debug "phase=restore round=$round result=unconfirmed rc=$rc"
		[ "$round" -ge 3 ] || sleep 1
	done
	return "$rc"
}

# A normal dhcp/system reload rebuilds the command from user configuration.
# Reapply only when a running daemon is observed at a different interval.
maintain_interval() {
	local current round=0
	current="$(running_interval)" || return 0
	[ "$current" != 2s ] || return 0
	while [ "$round" -lt 2 ]; do
		round=$((round + 1))
		if session_reload heartbeat && verify_interval heartbeat 2s 3; then
			log_debug "phase=heartbeat result=repaired round=$round"
			return 0
		fi
		log_debug "phase=heartbeat result=unconfirmed round=$round"
	done
	return 1
}

# fd 9 retains the only recovery owner across the retry delay. Drop fd 8
# between batches so later requests can observe/coalesce with recovery.
finish() {
	local rc="$?" delay=5
	trap '' HUP INT TERM
	trap - EXIT
	flock -x 8 || { log_debug "phase=handoff result=failed"; exit 1; }
	rm -f "$STATE" || { log_debug "phase=handoff result=failed reason=heartbeat_cleanup"; exit 1; }
	if [ "$override" = 1 ]; then
		while ! restore_interval; do
			log_debug "phase=restore result=retry_pending delay=$delay"
			flock -u 8 || exit 1
			# Explicit termination during backoff leaves a durable request
			# for the next invocation and closes all session descriptors.
			trap 'exit 129' HUP
			trap 'exit 130' INT
			trap 'exit 143' TERM
			sleep "$delay" 7>&- 8>&- 9>&-
			trap '' HUP INT TERM
			flock -x 8 || exit 1
			[ "$delay" -ge 30 ] || delay=$((delay + 5))
		done
		if ! rm -f "$PENDING"; then
			log_debug "phase=restore result=failed reason=state_cleanup"
			exit 1
		fi
		log_debug "phase=restore result=ok"
	fi
	exit "$rc"
}
trap finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -f "$PENDING" ]; then
	override=1
	log_debug "phase=restore result=resume"
	exit 0
fi

uci -q -P "$UCI_STATE" get "$section" >/dev/null || {
	log_debug "phase=config result=failed"
	rm -f "$STATE"
	exit 1
}

# Publish recovery intent before changing the daemon. It is distinct from
# the heartbeat and survives termination and failed restore attempts.
(umask 077; : > "$PENDING") || exit 1
override=1
echo "1" > "$STATE" || exit 1
flock -u 8 || exit 1
log_debug "phase=override result=started"
session_reload activate && verify_interval activate 2s 6 || {
	rc=$?
	log_debug "phase=reload result=failed rc=$rc"
	exit "$rc"
}
log_debug "phase=override result=active"

while true; do
	sleep 12
	flock -x 8 || exit 1
	watchdog="$(cat "$STATE" 2>/dev/null || echo 0)"
	if [ "$watchdog" = "0" ]; then
		log_debug "phase=handoff result=closing"
		exit 0
	fi
	echo "0" > "$STATE" || exit 1
	flock -u 8 || exit 1
	maintain_interval || exit 1
done
