#!/usr/bin/env python3
"""Run the Onliner watchdog against a host UCI CLI and isolated config directories."""

import fcntl
import os
import sys
from pathlib import Path
import select
import signal
import shlex
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
ONLINER = ROOT / "package/mtk/applications/luci-app-onliner/root/usr/share/onliner/setnlbw.sh"


class OnlinerTests(unittest.TestCase):
    def setUp(self):
        uci = os.environ.get("ONLINER_TEST_UCI") or shutil.which("uci")
        if not uci:
            self.fail("Set ONLINER_TEST_UCI to an isolated host UCI executable")
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / "bin"
        for path in (self.bin, self.root / "config", self.root / "staging", self.root / "runtime"):
            path.mkdir()
        self.config = self.root / "config/nlbwmon"
        self.config.write_text(
            "config nlbwmon\n"
            "\toption refresh_interval '30s'\n"
            "\toption database_limit '10000'\n"
        )
        self.env = dict(os.environ, FIXTURE=str(self.root))
        self.env.pop("LOAD_STATE", None)
        self.fake("uci", f'exec {shlex.quote(uci)} -c "$FIXTURE/config" -t "$FIXTURE/staging" "$@"\n')
        self.fake("flock", "exit 0\n")
        self.fake("logger", 'echo "$*" >> "$FIXTURE/log"\n')
        self.fake("ubus", 'if [ -f "$FIXTURE/stopped" ]; then echo "{}"; else echo 123; fi\n')
        self.fake("jsonfilter", 'cat\n')
        (self.root / "proc/123").mkdir(parents=True)
        (self.root / "proc/123/cmdline").write_bytes(b"/usr/sbin/nlbwmon\0-r\0" + b"30s\0")
        self.fake("sleep", r"""
if [ "$1" = 5 ] && [ "$EVENT" = persistent ]; then
    touch "$FIXTURE/after_backoff"
fi
if [ "$1" = 1 ] && [ -f "$FIXTURE/pending" ]; then
    mv "$FIXTURE/pending" "$FIXTURE/proc/123/cmdline"
fi
[ "$1" = 12 ] || exit 0
if [ ! -f "$FIXTURE/during" ]; then
    uci set 'nlbwmon.@nlbwmon[0].database_limit=30000' || exit 4
    uci set 'nlbwmon.@nlbwmon[0].refresh_interval=15s' || exit 4
    if [ "$EVENT" = runtime ]; then
        uci -P "$FIXTURE/runtime" set 'nlbwmon.@nlbwmon[0].refresh_interval=90s' || exit 5
        cp "$FIXTURE/runtime/nlbwmon" "$FIXTURE/writer"
    fi
    cp "$FIXTURE/staging/nlbwmon" "$FIXTURE/during"
fi
""")
        rc = (ROOT / "package/base-files/files/etc/rc.common").read_text()
        start = rc[rc.index("\trc_procd()"):rc.index("\n\ttrace()")]
        reload = rc[rc.index("\treload()"):rc.index("\n\trunning()")]
        self.fake("nlbwmon", start + reload + r"""
procd_open_service() { :; }
start_service() {
    if [ -n "$initscript" ] && [ "$onliner_action" != restore ]; then
        config_load nlbwmon
    else
        if [ "$EVENT" = before_read ]; then uci set 'nlbwmon.@nlbwmon[0].refresh_interval=48s'; fi
        wanted=$(uci -P "$FIXTURE/runtime" get 'nlbwmon.@nlbwmon[0].refresh_interval')
        if [ "$EVENT" = after_read ]; then uci set 'nlbwmon.@nlbwmon[0].refresh_interval=48s'; fi
    fi
    echo "$wanted" >> "$FIXTURE/reloads"
    if [ "$FAIL_FIRST_RELOAD" = 1 ] && [ "$wanted" = 2s ]; then return 7; fi
}
fake_close() {
    n=$(awk 'END {print NR}' "$FIXTURE/reloads")
    if [ "$n" -eq "$LOST_RELOAD" ] || { [ "$EVENT" = persistent ] && [ "$n" -ge 2 ] && [ ! -f "$FIXTURE/after_backoff" ]; }; then
        echo "close=7" >> "$FIXTURE/log"
        return 7
    fi
    printf '%s\000' /usr/sbin/nlbwmon -r "$wanted" > "$FIXTURE/proc/123/cmdline"
    if [ "$EVENT" = "signal_$n" ]; then
        echo BARRIER
        read -r resume
    fi
    if [ "$DELAYED" = 1 ]; then
        mv "$FIXTURE/proc/123/cmdline" "$FIXTURE/pending"
        printf '%s\000' /usr/sbin/nlbwmon -r 60s > "$FIXTURE/proc/123/cmdline"
    fi
}
procd_close_service() { fake_close; }
if [ -n "$initscript" ]; then return 0; fi
if [ "$FAIL_FIRST_RELOAD" = 1 ] && [ ! -f "$FIXTURE/reloads" ]; then
    start_service
    exit 7
fi
reload
rc=$?
echo "reload=$rc" >> "$FIXTURE/log"
exit "$rc"
""")

        self.fake("functions.sh", r"""
uci_load() { wanted=$(uci -P "$FIXTURE/runtime" get 'nlbwmon.@nlbwmon[0].refresh_interval'); }
config_foreach() { "$1" cfg1; }
config_set() { [ "$2" = refresh_interval ] || exit 5; wanted="$3"; }
""")
        self.fake("procd.sh", r"""
# The real procd wrapper returns the status of restoring the JSON namespace.
procd_close_service() {
    fake_close
    echo "wrapper=0" >> "$FIXTURE/log"
}
""")

    def fake(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + body)
        path.chmod(0o700)

    def uci(self, *args):
        return subprocess.check_output([str(self.bin / "uci"), *args], env=self.env, text=True)

    def rendered_script(self):
        script = ONLINER.read_text().replace(
            'PATH="/usr/sbin:/usr/bin:/sbin:/bin"',
            'PATH="$FIXTURE/bin:/usr/sbin:/usr/bin:/sbin:/bin"',
        ).replace(
            "/var/lock/onsetnlbw.lock", "$FIXTURE/lock",
        ).replace(
            "/var/run/onsetnlbw", "$FIXTURE/watchdog",
        ).replace(
            "/etc/init.d/nlbwmon", "$FIXTURE/bin/nlbwmon",
        ).replace(
            "/var/state", "$FIXTURE/runtime",
        ).replace(
            "/proc/", "$FIXTURE/proc/",
        ).replace(
            'mkdir -p /var/lock /var/run',
            'mkdir -p "$FIXTURE"',
        )
        script = script.replace("/lib/functions.sh", "$FIXTURE/bin/functions.sh")
        script = script.replace("/lib/functions/procd.sh", "$FIXTURE/bin/procd.sh")
        return script

    def run_onliner(self, fail_first_reload=False, lost_reload=0):
        script = self.rendered_script()
        if self.env.get("EVENT", "").startswith("signal_"):
            with subprocess.Popen(["/bin/sh", "-c", script], text=True, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  env=dict(self.env, LOST_RELOAD="0")) as proc:
                try:
                    self.assertTrue(select.select([proc.stdout], [], [], 8)[0])
                    self.assertEqual(proc.stdout.readline().strip(), "BARRIER")
                    proc.send_signal(signal.SIGTERM)
                finally:
                    proc.communicate("resume\n", timeout=10)
                return proc
        return subprocess.run(
            ["/bin/sh", "-s"],
            input=script,
            text=True,
            capture_output=True,
            env=dict(self.env, LOST_RELOAD=str(lost_reload), FAIL_FIRST_RELOAD="1" if fail_first_reload else "0"),
            timeout=15,
        )

    def test_timeout_preserves_pending_changes_and_restores_latest_refresh(self):
        self.uci("set", "nlbwmon.@nlbwmon[0].commit_interval=48h")
        self.uci("set", "nlbwmon.@nlbwmon[0].refresh_interval=45s")
        baseline = self.config.read_bytes()
        run = self.run_onliner()
        self.assertEqual(run.returncode, 0, run.stderr)
        # The saved staging snapshot includes the edit made after quick refresh started.
        self.assertEqual(self.uci("get", "nlbwmon.@nlbwmon[0].commit_interval").strip(), "48h")
        self.assertEqual(self.uci("get", "nlbwmon.@nlbwmon[0].database_limit").strip(), "30000")
        self.assertEqual(self.uci("get", "nlbwmon.@nlbwmon[0].refresh_interval").strip(), "15s")
        staging = (self.root / "staging/nlbwmon").read_bytes()
        self.assertEqual(staging, (self.root / "during").read_bytes())
        self.assertNotIn(b"'2s'", staging)
        self.assertEqual(self.config.read_bytes(), baseline)
        self.assertEqual((self.root / "reloads").read_text().splitlines(), ["2s", "15s"])
        self.assertFalse((self.root / "watchdog").exists())
        self.assertEqual(
            self.uci("-P", str(self.root / "runtime"), "get", "nlbwmon.@nlbwmon[0].refresh_interval").strip(),
            "15s",
        )

    def assert_interval(self, value):
        args = (self.root / "proc/123/cmdline").read_bytes().split(b"\0")
        self.assertEqual(args[args.index(b"-r") + 1], value.encode())

    def test_stop_during_active_session_is_not_restarted_by_timeout(self):
        self.fake("sleep", r"""
[ "$1" = 12 ] || exit 0
if [ -f "$FIXTURE/proc/123/cmdline" ]; then
    mv "$FIXTURE/proc/123/cmdline" "$FIXTURE/stopped"
fi
""")
        run = self.run_onliner()
        self.assertEqual((self.root / "reloads").read_text().splitlines(), ["2s"])
        self.assertFalse((self.root / "proc/123/cmdline").exists())
        self.assertFalse((self.root / "watchdog").exists())
        self.assertEqual(run.returncode, 0)
        self.assertIn("reason=stopped", (self.root / "log").read_text())

    def test_heartbeat_repairs_normal_reload_and_restores_latest(self):
        self.check_heartbeat(0, ["2s", "48s", "2s", "48s"])

    def test_heartbeat_retries_lost_repair(self):
        self.check_heartbeat(3, ["2s", "48s", "2s", "2s", "48s"])
        self.assertIn("phase=heartbeat result=repaired round=2", (self.root / "log").read_text())

    def check_heartbeat(self, lost, expected):
        self.fake("sleep", r"""
[ "$1" = 12 ] || exit 0
if [ ! -f "$FIXTURE/reload-event" ]; then
    touch "$FIXTURE/reload-event"
    uci set 'nlbwmon.@nlbwmon[0].refresh_interval=48s' || exit 5
    "$FIXTURE/bin/nlbwmon" reload || exit 6
    echo 1 > "$FIXTURE/watchdog"
else
    cp "$FIXTURE/proc/123/cmdline" "$FIXTURE/observed"
fi
""")
        run = self.run_onliner(lost_reload=lost)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn(b"-r\0002s\000", (self.root / "observed").read_bytes())
        self.assertEqual((self.root / "reloads").read_text().splitlines(), expected)
        self.assert_interval("48s")
        self.assertIn("phase=heartbeat result=repaired", (self.root / "log").read_text())

    def real_flock(self):
        self.fake("flock", "exec " + shlex.quote(sys.executable) + """ -c '
import fcntl, sys
if "-x" in sys.argv and sys.argv[-1] == "8" and __import__("os").getenv("WAIT_PROBE"):
    print("WAIT", flush=True)
op = fcntl.LOCK_UN if "-u" in sys.argv else fcntl.LOCK_EX
if "-xn" in sys.argv: op |= fcntl.LOCK_NB
try: fcntl.flock(int(sys.argv[-1]), op)
except BlockingIOError: sys.exit(1)
' "$@"
""")

    def test_handoff_renews_only_live_owner_and_reclaims_stale_file(self):
        self.real_flock()
        state = self.root / "watchdog"
        with (self.root / "lock").open("w") as owner:
            fcntl.flock(owner, fcntl.LOCK_EX)
            self.assertNotEqual(self.run_onliner().returncode, 0)
            self.assertFalse(state.exists())
            state.write_text("0\n")
            pulse = self.run_onliner()
            self.assertEqual(pulse.returncode, 0, pulse.stderr)
            self.assertEqual(state.read_text(), "1\n")
            self.assertFalse((self.root / "reloads").exists())
        run = self.run_onliner()
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse(state.exists())
        self.assertEqual((self.root / "reloads").read_text().splitlines(), ["2s", "15s"])

    def test_only_one_waiter_queues_during_handoff(self):
        self.real_flock()
        script = ["/bin/sh", "-c", self.rendered_script()]
        with (self.root / "lock.gate").open("w") as gate:
            fcntl.flock(gate, fcntl.LOCK_EX)
            with subprocess.Popen(script, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  text=True, env=dict(self.env, WAIT_PROBE="1", LOST_RELOAD="0")) as first:
                try:
                    self.assertTrue(select.select([first.stdout], [], [], 8)[0])
                    self.assertEqual(first.stdout.readline().strip(), "WAIT")
                    pulse = subprocess.run(script, env=self.env, capture_output=True, timeout=3)
                    self.assertEqual(pulse.returncode, 0)
                    self.assertFalse((self.root / "reloads").exists())
                finally:
                    fcntl.flock(gate, fcntl.LOCK_UN)
                    _, err = first.communicate(timeout=12)
                self.assertEqual(first.returncode, 0, err)
        self.assertEqual((self.root / "reloads").read_text().splitlines(), ["2s", "15s"])

    def test_expiry_excludes_renewal_until_owner_closes(self):
        self.real_flock()
        with subprocess.Popen(["/bin/sh", "-c", self.rendered_script()], text=True,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=dict(self.env, EVENT="signal_2", LOST_RELOAD="0")) as proc:
            try:
                self.assertTrue(select.select([proc.stdout], [], [], 10)[0])
                self.assertEqual(proc.stdout.readline().strip(), "BARRIER")
                with (self.root / "lock.gate").open("w") as gate:
                    with self.assertRaises(BlockingIOError):
                        fcntl.flock(gate, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                _, err = proc.communicate("resume\n", timeout=10)
            self.assertEqual(proc.returncode, 0, err)
        self.assertFalse((self.root / "watchdog").exists())
        self.assertEqual(self.run_onliner().returncode, 0)
        self.assertEqual((self.root / "reloads").read_text().splitlines(), ["2s", "15s"] * 2)

    def test_lua_never_recreates_a_dead_owners_heartbeat(self):
        lua = shutil.which("lua")
        self.assertTrue(lua, "lua is required to exercise the Onliner controller")
        body = (ONLINER.parents[4] / "luasrc/controller/onliner.lua").read_text()
        body = body[body.index("function set_nlbw()"):]
        script = r"""
local writes, launches = 0, 0
local nixio = {fs={access=function() return true end,
                   writefile=function() writes=writes+1 end}}
local sys = {call=function(cmd)
    assert(cmd:find("setnlbw.sh",1,true))
    launches=launches+1
end}
luci = {http={prepare_content=function() end, write=function() end}}
""" + body + """
for n=1,4 do set_nlbw() end
assert(writes==0 and launches==4, "writes="..writes.." launches="..launches)
"""
        run = subprocess.run([lua, "-"], input=script, text=True, capture_output=True)
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_restore_observes_change_before_read(self):
        self.env["EVENT"] = "before_read"
        self.assertEqual(self.run_onliner().returncode, 0)
        self.assert_interval("48s")

    def test_restore_retries_change_after_read(self):
        self.env["EVENT"] = "after_read"
        self.assertEqual(self.run_onliner().returncode, 0)
        self.assert_interval("48s")

    def test_preexisting_runtime_is_preserved(self):
        self.uci("-P", str(self.root / "runtime"), "set", "nlbwmon.@nlbwmon[0].refresh_interval=90s")
        runtime = self.root / "runtime/nlbwmon"
        before = runtime.read_bytes()
        self.assertEqual(self.run_onliner().returncode, 0)
        self.assertEqual(runtime.read_bytes(), before)
        self.assert_interval("90s")

    def test_concurrent_runtime_is_preserved(self):
        self.env["EVENT"] = "runtime"
        self.assertEqual(self.run_onliner().returncode, 0)
        self.assertEqual((self.root / "runtime/nlbwmon").read_bytes(), (self.root / "writer").read_bytes())
        self.assert_interval("90s")

    def test_transient_restore_failure_reissues_reload(self):
        self.assertEqual(self.run_onliner(lost_reload=2).returncode, 0)
        self.assertEqual((self.root / "reloads").read_text().splitlines(), ["2s", "15s", "15s"])
        self.assert_interval("15s")

    def test_term_during_restore_does_not_leave_watchdog(self):
        self.env["EVENT"] = "signal_2"
        self.run_onliner()
        self.assertFalse((self.root / "watchdog").exists())
        self.assert_interval("15s")

    def test_term_during_activation_runs_cleanup(self):
        self.env["EVENT"] = "signal_1"
        self.assertEqual(self.run_onliner().returncode, 143)
        self.assertFalse((self.root / "watchdog").exists())
        self.assert_interval("30s")

    def test_stale_process_is_not_accepted_before_replacement(self):
        self.env["DELAYED"] = "1"
        run = self.run_onliner()
        log = (self.root / "log").read_text()
        self.assertEqual(run.returncode, 0, log)
        for phase in ("activate", "restore"):
            self.assertIn(f"phase=verify action={phase} result=ok attempt=2", log)
        self.assertNotIn("attempt=1", log)

    def test_hidden_activation_failure_is_detected_and_reverted(self):
        run = self.run_onliner(lost_reload=1)
        log = (self.root / "log").read_text()
        self.assertIn("close=7\nwrapper=0", log)
        self.assertNotEqual(run.returncode, 0, log)
        self.assertNotIn("result=active", log)
        self.assertIn("phase=restore result=ok", log)
        self.assertEqual((self.root / "reloads").read_text().splitlines(), ["2s", "30s"])
        self.assertFalse((self.root / "watchdog").exists())

    def test_hidden_restore_failure_retries_beyond_first_batch(self):
        self.env["EVENT"] = "persistent"
        run = self.run_onliner(lost_reload=2)
        log = (self.root / "log").read_text()
        self.assertIn("close=7\nwrapper=0", log)
        self.assertEqual(run.returncode, 0, log)
        self.assertIn("phase=restore result=retry_pending delay=5", log)
        self.assertIn("phase=restore result=ok", log)
        self.assertFalse((self.root / "watchdog.restore").exists())
        self.assertFalse((self.root / "watchdog").exists())
        self.assertEqual(self.uci("-P", str(self.root / "runtime"), "get",
                                  "nlbwmon.@nlbwmon[0].refresh_interval").strip(), "15s")

    def test_failed_reload_clears_runtime_override_and_preserves_pending_changes(self):
        self.uci("set", "nlbwmon.@nlbwmon[0].refresh_interval=45s")
        staging = (self.root / "staging/nlbwmon").read_bytes()
        run = self.run_onliner(fail_first_reload=True)
        self.assertEqual(run.returncode, 7, run.stderr)
        self.assertEqual((self.root / "staging/nlbwmon").read_bytes(), staging)
        self.assertEqual((self.root / "reloads").read_text().splitlines(), ["2s", "45s"])
        self.assertFalse((self.root / "watchdog").exists())
        self.assertFalse((self.root / "during").exists())


class RecoveryWithoutUci(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.pid = self.root / "proc/123"
        self.pid.mkdir(parents=True)
        self.env = dict(os.environ, FIXTURE=str(self.root))
        self.env.pop("LOAD_STATE", None)
        self.fake("uci", 'case "$*" in *.refresh_interval) echo 45s ;; esac')
        self.fake("flock", "exit 0")
        self.fake("logger", 'echo "$*" >> "$FIXTURE/log"')
        self.fake("ubus", r'''
if [ -e "$FIXTURE/stopped" ]; then echo '{}'; else echo 123; fi
''')
        self.fake("jsonfilter", "cat")
        self.fake("nlbwmon", r'''
start_service() { config_load nlbwmon; }
''')
        self.fake("functions.sh", r'''
uci_load() { :; }
config_foreach() { "$1" cfg1; }
config_set() { :; }
''')
        self.fake("procd.sh", r'''
procd_open_service() { :; }
procd_close_service() {
    echo "$onliner_action" >> "$FIXTURE/reloads"
    interval=2s
    if [ "$onliner_action" = restore ]; then
        [ -f "$FIXTURE/backoff" ] || return "${RESTORE_RC:-7}"
        interval=45s
    fi
    printf '%s\000' /usr/sbin/nlbwmon -r "$interval" > "$FIXTURE/proc/123/cmdline"
}
''')
        self.fake("sleep", r'''
if [ "$1" = 5 ]; then
    [ -f "$FIXTURE/watchdog.restore" ] || exit 9
    [ ! -f "$FIXTURE/watchdog" ] || exit 10
    touch "$FIXTURE/backoff"
fi
''')

    fake = OnlinerTests.fake
    rendered_script = OnlinerTests.rendered_script

    def run_script(self):
        result = subprocess.run(["/bin/sh", "-c", self.rendered_script()],
                                env=self.env, capture_output=True, text=True, timeout=12)
        self.assertEqual(result.returncode, 0, result.stderr)
        return (self.root / "log").read_text()

    def test_continues_retry_without_browser_after_restore_batch(self):
        log = self.run_script()
        self.assertIn("phase=restore result=retry_pending delay=5", log)
        self.assertIn("phase=restore result=ok", log)
        self.assertEqual((self.root / "reloads").read_text().splitlines(),
                         ["activate", "restore", "restore", "restore", "restore"])
        self.assertTrue((self.pid / "cmdline").read_bytes().endswith(b"45s\0"))
        self.assertFalse((self.root / "watchdog.restore").exists())

    def test_interrupted_owner_retries_unreadable_configuration_without_empty_set(self):
        (self.root / "watchdog.restore").touch()
        (self.pid / "cmdline").write_bytes(b"/usr/sbin/nlbwmon\0-r\0" + b"2s\0")
        self.fake("uci", r'''
[ -e "$FIXTURE/backoff" ] || exit 8
case "$*" in *.refresh_interval) echo 45s ;; esac
''')
        self.fake("functions.sh", r'''
uci_load() { uci get nlbwmon >/dev/null; }
''')
        # A real init callback can ignore config_load's error.
        self.fake("nlbwmon", "start_service() { config_load nlbwmon; :; }")
        log = self.run_script()
        self.assertIn("phase=restore result=resume", log)
        self.assertIn("phase=config result=failed action=restore rc=8", log)
        self.assertIn("phase=restore result=retry_pending delay=5", log)
        self.assertEqual((self.root / "reloads").read_text().splitlines(), ["restore"])
        self.assertTrue((self.pid / "cmdline").read_bytes().endswith(b"45s\0"))
        self.assertFalse((self.root / "watchdog.restore").exists())

    def test_interrupted_owner_retries_when_service_status_is_unconfirmed(self):
        (self.root / "watchdog.restore").touch()
        (self.pid / "cmdline").write_bytes(b"/usr/sbin/nlbwmon\0-r\0" + b"2s\0")
        self.fake("ubus", '[ -e "$FIXTURE/backoff" ] || exit 5\nprintf "%s\\n" 123')
        log = self.run_script()
        self.assertIn("phase=restore result=unconfirmed reason=not_running_or_unreadable", log)
        self.assertIn("phase=restore result=retry_pending delay=5", log)
        self.assertNotIn("reason=stopped", log)
        self.assertEqual((self.root / "reloads").read_text().splitlines(), ["restore"])
        self.assertFalse((self.root / "watchdog.restore").exists())

    def test_update_returning_three_is_not_a_confirmed_manual_stop(self):
        self.env["RESTORE_RC"] = "3"
        log = self.run_script()
        self.assertIn("reason=service_update rc=3", log)
        self.assertIn("phase=restore result=retry_pending delay=5", log)
        self.assertTrue((self.pid / "cmdline").read_bytes().endswith(b"45s\0"))

    def test_parallel_heartbeat_cannot_start_override_during_recovery(self):
        flock = self.bin / "flock"
        flock.write_text(f"#!{sys.executable}\n" + r'''
import fcntl
import sys
mode, fd = sys.argv[1:]
flags = (fcntl.LOCK_SH if mode == "-s" else
         fcntl.LOCK_UN if mode == "-u" else fcntl.LOCK_EX)
if "n" in mode:
    flags |= fcntl.LOCK_NB
try:
    fcntl.flock(int(fd), flags)
except BlockingIOError:
    sys.exit(1)
''')
        self.fake("sleep", r'''
if [ "$1" = 5 ]; then
    echo BACKOFF
    read -r resume
    touch "$FIXTURE/backoff"
fi
''')
        command = ["/bin/sh", "-c", self.rendered_script()]
        with subprocess.Popen(command, env=self.env, text=True, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as owner:
            try:
                ready, _, _ = select.select([owner.stdout], [], [], 12)
                self.assertTrue(ready, "existing owner did not enter restore backoff")
                self.assertEqual(owner.stdout.readline().strip(), "BACKOFF")
                self.assertTrue((self.root / "watchdog.restore").exists())
                self.assertFalse((self.root / "watchdog").exists())
                pulse = subprocess.run(command, env=self.env, capture_output=True,
                                       text=True, timeout=12)
                self.assertEqual(pulse.returncode, 0, pulse.stderr)
                self.assertEqual((self.root / "reloads").read_text().count("activate"), 1)
                owner.stdin.write("resume\n")
                owner.stdin.flush()
                _, stderr = owner.communicate(timeout=12)
                self.assertEqual(owner.returncode, 0, stderr)
            finally:
                if owner.poll() is None:
                    owner.kill()
                    owner.communicate()
        self.assertFalse((self.root / "watchdog.restore").exists())
        self.assertTrue((self.pid / "cmdline").read_bytes().endswith(b"45s\0"))

    def test_confirmed_manual_stop_retires_interrupted_restore(self):
        (self.root / "watchdog.restore").touch()
        (self.root / "stopped").touch()
        log = self.run_script()
        self.assertIn("phase=restore result=resume", log)
        self.assertIn("phase=restore result=skipped reason=stopped", log)
        self.assertFalse((self.root / "reloads").exists())
        self.assertFalse((self.root / "watchdog.restore").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
