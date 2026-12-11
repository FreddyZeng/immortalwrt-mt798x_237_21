#!/usr/bin/env python3
import os
from pathlib import Path
import selectors
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1] / "package/mtk/applications"
EQOS = ROOT / "luci-app-eqos-mtk/root/usr/sbin/eqos"
TURBO = ROOT / "luci-app-turboacc-mtk/root/etc/init.d/turboacc"


class BindRateTests(unittest.TestCase):
    def check_order(self, first, eqos_rate):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            (directory / "uci-rate").write_text("30" if eqos_rate == 5 else "5")
            (directory / "lock").mkdir()
            (directory / "config").mkdir()
            (directory / "config" / "turboacc").touch()
            (directory / "gate").mkdir()
            (directory / "hnat_setting").write_text("initial")
            for event in ("ready", "release", "second-waiting"):
                os.mkfifo(directory / "gate" / event)

            locks = directory / "flock"
            locks.write_text(f"#!{os.sys.executable}\n" + '''import fcntl, os, sys
fd = int(sys.argv[2])
if os.environ["ROLE"] == "second":
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.stdout.flush()
        with open("gate/second-waiting", "w") as stream:
            stream.write("blocked")
        fcntl.flock(fd, fcntl.LOCK_EX)
    else:
        with open("gate/second-waiting", "w") as stream:
            stream.write("unexpectedly unlocked")
else:
    fcntl.flock(fd, fcntl.LOCK_EX)
''')
            locks.chmod(0o755)
            prefix = r'''
logger() { printf '%s\n' "$*" >> logs; }
uci() {
	case "$2" in
		get)
			if [ "$3" = ./config/turboacc.config ]; then
				[ -f uci-rate ]
				return $?
			fi
			local value
			value="$(cat uci-rate)" || return 1
			if [ "$ROLE" = first ] && [ ! -f gate/released ]; then
				printf '%s' ready > gate/ready
				read -r _ < gate/release
				: > gate/released
			fi
			printf '%s\n' "$value"
			;;
		set) printf '%s\n' "${3#*=}" > uci-rate ;;
		changes) : ;;
	esac
}
HNAT_DEBUGFS=.
'''
            eqos = EQOS.read_text().split("eqos_bind_rate() (", 1)[1].split("\n)\n", 1)[0]
            turbo = TURBO.read_text().split("turboacc_bind_rate() (", 1)[1].split("\n)\n", 1)[0]
            script = (
                prefix + "eqos_bind_rate() (" + eqos + "\n)\n"
                + "turboacc_bind_rate() (" + turbo + "\n)\n"
                + 'if [ "$1" = eqos ]; then eqos_bind_rate "$2"; else turboacc_bind_rate .; fi\n'
            ).replace("/var/lock", "./lock").replace("/etc/config/turboacc", "./config/turboacc")
            waiting = []

            def expect_event(name, expected):
                fd = os.open(directory / "gate" / name, os.O_RDWR | os.O_NONBLOCK)
                try:
                    with selectors.DefaultSelector() as sel:
                        sel.register(fd, selectors.EVENT_READ)
                        self.assertTrue(sel.select(5), f"timeout waiting for {name}")
                    self.assertEqual(os.read(fd, 80), expected)
                finally:
                    os.close(fd)

            def start(who, role):
                proc = subprocess.Popen(
                    ["/bin/bash", "-c", script, "test", who, str(eqos_rate)],
                    cwd=tmp, env=dict(os.environ, ROLE=role, PATH=tmp + ":" + os.environ["PATH"]),
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                )
                waiting.append(proc)
                return proc

            release = os.open(directory / "gate" / "release", os.O_RDWR)
            try:
                start(first, "first")
                expect_event("ready", b"ready")
                start("turbo" if first == "eqos" else "eqos", "second")
                expect_event("second-waiting", b"blocked")
                self.assertEqual((directory / "hnat_setting").read_text(), "initial")
                os.write(release, b"go\n")
                os.close(release)
                release = None
                for proc in waiting:
                    output, _ = proc.communicate(timeout=5)
                    self.assertEqual(proc.returncode, 0, output)
                self.assertEqual((directory / "uci-rate").read_text().strip(), str(eqos_rate))
                self.assertEqual((directory / "hnat_setting").read_text().strip(), f"11 {eqos_rate}")
                self.assertEqual((directory / "logs").read_text().count("result=applied"), 2)
            finally:
                if release is not None:
                    os.close(release)
                for proc in waiting:
                    if proc.poll() is None:
                        proc.kill()
                    proc.communicate()

    def test_turboacc_snapshot_precedes_eqos_start(self):
        self.check_order("turbo", 5)

    def test_eqos_stop_precedes_turboacc_snapshot(self):
        self.check_order("eqos", 30)


@unittest.skipUnless(os.environ.get("ONLINER_TEST_UCI"),
                     "Set ONLINER_TEST_UCI to the project's host UCI executable")
class BindRatePersistenceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for subdir in ("config", "staging", "lock"):
            (self.root / subdir).mkdir()
        self.config = self.root / "config/turboacc"
        self.config.write_text("""config turboacc 'config'
	option fastpath_mh_eth_hnat_bind_rate '30'
	option third_party 'before'
""")
        self.env = dict(os.environ, TEST_ROOT=tmp.name)
        (self.root / "hnat_setting").write_text("11 30\n")
        prefix = r'''
logger() { printf '%s\n' "$*" >> logs; }
flock() { :; }
uci() {
	case "$2" in
		set)
			printf '%s\n' "$3" >> attempts
			case "$3" in
				/*) [ ! -f fail-publish ] || return 7 ;;
			esac
			;;
		commit) [ ! -f fail-publish ] || return 7 ;;
	esac
	"$ONLINER_TEST_UCI" -c "$TEST_ROOT/config" -t "$TEST_ROOT/staging" "$@"
}
HNAT_DEBUGFS=.
'''
        eqos = EQOS.read_text().split("eqos_bind_rate() (", 1)[1].split("\n)\n", 1)[0]
        self.script = (prefix + "eqos_bind_rate() (" + eqos + "\n)\neqos_bind_rate 5\n"
                       ).replace("/var/lock", "./lock").replace("/etc/config/turboacc", str(self.config))

    def cli(self, *args):
        return subprocess.check_output(
            [self.env["ONLINER_TEST_UCI"], "-c", str(self.config.parent), "-t",
             str(self.root / "staging"), *args], cwd=self.root, text=True,
        ).strip()

    def configure(self, expected):
        proc = subprocess.run(
            ["/bin/bash", "-c", self.script], cwd=self.root, env=self.env, timeout=10,
            text=True, capture_output=True,
        )
        self.assertEqual(proc.returncode, expected, proc.stdout + proc.stderr)

    def test_repeated_publish_failure_does_not_stage_or_acknowledge(self):
        fault = self.root / "fail-publish"
        fault.touch()
        key = "turboacc.config.fastpath_mh_eth_hnat_bind_rate"
        for _ in range(2):
            self.configure(1)
            self.assertEqual(self.cli("get", key), "30")
            self.assertEqual(self.cli("changes", "turboacc"), "")
            self.assertEqual((self.root / "hnat_setting").read_text().strip(), "11 30")
        fault.unlink()
        self.configure(0)
        self.assertEqual(self.cli("get", str(self.config) + ".config.fastpath_mh_eth_hnat_bind_rate"), "5")
        self.assertEqual(self.cli("changes", "turboacc"), "")
        self.assertEqual((self.root / "hnat_setting").read_text().strip(), "11 5")
        self.assertEqual(len((self.root / "attempts").read_text().splitlines()), 3)

    def test_foreign_stage_is_preserved_and_blocks_publish(self):
        self.cli("set", "turboacc.config.third_party=staged")
        delta = self.cli("changes", "turboacc")
        self.assertIn("staged", delta)
        self.configure(1)
        self.assertEqual(self.cli("changes", "turboacc"), delta)
        self.assertEqual(self.cli("get", str(self.config) + ".config.third_party"), "before")
        self.assertFalse((self.root / "attempts").exists())


if __name__ == "__main__":
    unittest.main()
