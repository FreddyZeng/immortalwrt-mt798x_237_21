import subprocess
import select
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def function_block(path, start, end):
    src = (ROOT / path).read_text()
    return src[src.index(start):src.index(end)]


def shell(script, *args):
    return subprocess.run(['bash', '-c', script, 'fixture', *args], check=True,
                          capture_output=True, text=True, timeout=8).stdout


class Board(unittest.TestCase):
    def test_n60_pro_rejects_invalid_factory_addresses(self):
        src = function_block('target/linux/mediatek/mt7986/base-files/etc/board.d/02_network',
                             'mediatek_setup_interfaces()', '\nboard_config_update')
        mac_add = function_block('package/base-files/files/lib/functions/system.sh',
                                 'macaddr_add() {', '\nmacaddr_generate_from_mmc_cid')
        code = mac_add + src + r'''
factory="$1"
mtd_get_mac_binary() { printf %s "$factory"; }
ucidef_set_interface_macaddr() { echo "$1 $2"; }
logger() { :; }
mediatek_setup_macs netcore,n60-pro
'''
        for invalid in ('', '00:00:00:00:00:00', 'ff:ff:ff:ff:ff:ff', '01:01:02:03:04:05',
                        '00:00:00:00:00:01', '00:00:00:00:00:02', 'wrong'):
            with self.subTest(invalid=invalid):
                self.assertEqual(shell(code, invalid), '')
        self.assertEqual(shell(code, '00:ab:cd:12:34:02'),
                         'lan 00:ab:cd:12:34:01\nwan 00:ab:cd:12:34:00\n')

    def test_n60_pro_maps_wan_to_second_physical_mac(self):
        src = function_block('package/mtk/applications/mtk-smp/files/smp.sh',
                             'get_eth_if_name()', '# Try to get Wi-Fi')
        code = src + r'''
fixture_board="$1"
board_name() { echo "$fixture_board"; }
logger() { :; }
dbg2() { :; }
get_eth_if_name
echo "$ethif1 $ethif2"
'''
        self.assertEqual(shell(code, 'netcore,n60-pro'), 'eth0 wan\n')
        self.assertEqual(shell(code, 'netcore,n60'), 'eth0 eth1\n')

class SharedLock(unittest.TestCase):
    def fixture(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        path = Path(tmp.name)
        lock = path / 'flock.py'
        lock.write_text("""import fcntl, sys
fd = int(sys.argv[-1])
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    print('wait', flush=True)
    fcntl.flock(fd, fcntl.LOCK_EX)
""")
        helpers = f"""
flock() {{ "{sys.executable}" "{lock}" "$@"; }}
logger() {{ printf '%s\\n' "$*" >&2; }}
"""
        return path, helpers

    def runner(self, source):
        p = subprocess.Popen(['bash', '-c', source], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True)
        self.addCleanup(self.reap, p)
        return p

    @staticmethod
    def reap(p):
        if p.poll() is None:
            p.kill()
        p.communicate(timeout=5)

    def line(self, p, expected):
        self.assertTrue(select.select([p.stdout], [], [], 5)[0], expected)
        self.assertEqual(p.stdout.readline().strip(), expected)

    def finish(self, p):
        out, err = p.communicate(timeout=5)
        self.assertEqual(p.returncode, 0, err)
        return out, err

    def test_wapp_serializes_hotplug_and_config_and_does_not_leak_lock(self):
        tmp, helpers = self.fixture()
        source = (ROOT / 'package/mtk/applications/mtwifi-cfg/files/wapp/startwapp.sh').read_text()
        source = source.replace('/var/lock', str(tmp)).replace('/sys/class/net/br-lan/address', str(tmp / 'mac'))
        wrappers = f"""
uci() {{
    if [ "$3" = wireless.MT7986_1_1.bandsteering ]; then
        if [ ! -f "{tmp}/$role.entered" ]; then
            : > "{tmp}/$role.entered"
            printf 'read %s\\n' "$role" >&3
            test "$role" != first || read -r release
        fi
        echo 1
    fi
}}
sleep() {{ command sleep 0.03; }}
pidof() {{ [ -e "{tmp}/$1" ]; }}
killall() {{ rm -f "{tmp}/$1"; }}
wappctrl() {{ :; }}
iwpriv() {{ :; }}
start_daemon() {{
    if {{ : >&9; }} 2>/dev/null; then
        printf 'inherited %s\\n' "$1" >&3
    fi
    : > "{tmp}/$1"
    printf 'started %s %s\\n' "$role" "$1" >&3
}}
wapp() {{ start_daemon wapp; }}
bs20() {{ start_daemon bs20; }}
exec 3>&1
"""
        first = self.runner(helpers + '\nrole=first\n' + wrappers + source)
        self.line(first, 'read first')
        second = self.runner(helpers + '\nrole=second\n' + wrappers + source)
        self.line(second, 'wait')
        self.assertFalse((tmp / 'second.entered').exists())
        first.stdin.write('go\n')
        first.stdin.flush()
        self.assertEqual(self.finish(first)[0], 'started first wapp\nstarted first bs20\n')
        self.assertEqual(self.finish(second)[0], 'read second\nstarted second wapp\nstarted second bs20\n')


    def test_failed_bs20_start_clears_wapp_process_and_next_event_can_retry(self):
        tmp, helpers = self.fixture()
        path = ROOT / 'package/mtk/applications/mtwifi-cfg/files/wapp/startwapp.sh'
        source = path.read_text().replace('/var/lock', str(tmp))
        source = source.replace('/sys/class/net/br-lan/address', str(tmp / 'mac'))
        wrappers = f"""
uci() {{ [ "$3" != wireless.MT7986_1_1.bandsteering ] || echo 1; }}
sleep() {{ command sleep 0.03; }}
pidof() {{ [ -e "{tmp}/$1" ]; }}
killall() {{ rm -f "{tmp}/$1"; }}
wappctrl() {{ :; }}
iwpriv() {{ :; }}
wapp() {{ : > "{tmp}/wapp"; }}
bs20() {{ [ ! -e "{tmp}/allow-bs20" ] || : > "{tmp}/bs20"; }}
"""
        first = self.runner(helpers + wrappers + source)
        _, err = first.communicate(timeout=5)
        self.assertEqual(first.returncode, 1)
        self.assertIn('phase=start result=failed daemon=bs20', err)
        self.assertIn('phase=process_cleanup result=ok daemon=bs20', err)
        self.assertFalse((tmp / 'wapp').exists())
        (tmp / 'allow-bs20').touch()
        self.finish(self.runner(helpers + wrappers + source))
        self.assertTrue((tmp / 'wapp').exists())
        self.assertTrue((tmp / 'bs20').exists())

    def test_wapp_logs_process_observation_and_separate_active_control_results(self):
        tmp, helpers = self.fixture()
        path = ROOT / 'package/mtk/applications/mtwifi-cfg/files/wapp/startwapp.sh'
        source = path.read_text().replace('/var/lock', str(tmp))
        source = source.replace('/sys/class/net/br-lan/address', str(tmp / 'mac'))
        wrappers = f"""
uci() {{ [ "$3" != wireless.MT7986_1_1.bandsteering ] || echo 1; }}
sleep() {{ command sleep 0.03; }}
pidof() {{ [ -e "{tmp}/$1" ]; }}
killall() {{ rm -f "{tmp}/$1"; }}
wappctrl() {{ if [ "$1" = ra0 ]; then return 7; fi; }}
iwpriv() {{ :; }}
wapp() {{ : > "{tmp}/wapp"; }}
bs20() {{ : > "{tmp}/bs20"; }}
"""
        _, err = self.finish(self.runner(helpers + wrappers + source))
        self.assertIn('phase=start result=observed daemon=wapp', err)
        self.assertIn('phase=start result=observed daemon=bs20', err)
        self.assertIn('phase=mbo_reset result=failed iface=ra0 rc=7', err)
        self.assertIn('phase=mbo_reset result=ok iface=rax0', err)
        self.assertNotIn('phase=apply result=ok', err)

    # Technical procfs regression only. No product journey or page transition.
    # flow-id:
    # bdd-id:
    # jump-id:
    def test_hqos_reads_complete_socket_limits(self):
        tmp, helpers = self.fixture()
        hqos = function_block('package/mtk/applications/mtkhqos_util/files/mtkhqos',
                              '# Coordinate with the boot', '\nif [ ! -d $hqos_path ]')
        hqos = hqos.replace('/var/lock', str(tmp)).replace('/proc/sys/net/core/', str(tmp) + '/')
        rx, tx = tmp / 'rmem_max', tmp / 'wmem_max'
        rx.write_text('262144')
        tx.write_text('8388608')
        _, err = self.finish(self.runner(helpers + hqos))
        self.assertIn('key=rmem_max result=raised', err)
        self.assertNotIn('read_failed', err)
        self.assertEqual(rx.read_text(), '1035876\n')
        self.assertEqual(tx.read_text(), '8388608')
        rx.unlink()
        for invalid in ('', '-1\n', '1\n8388608\n', '1x\n', '99999999999\n'):
            with self.subTest(invalid=invalid):
                tx.write_text(invalid)
                _, err = self.finish(self.runner(helpers + hqos))
                self.assertIn('key=rmem_max result=read_failed', err)
                self.assertIn('key=wmem_max result=invalid_limit', err)
                self.assertFalse(rx.exists())
                self.assertEqual(tx.read_text(), invalid)

        # A failed bulk read can still emit a partial value. Never use it.
        rx.write_text('8388608\n')
        tx.write_text('262144\n')
        for _ in range(2):
            _, err = self.finish(self.runner(helpers + 'cat() { printf 1; return 1; }\n' + hqos))
            self.assertEqual(err.count('result=read_failed'), 2)
            self.assertEqual(rx.read_text(), '8388608\n')
            self.assertEqual(tx.read_text(), '262144\n')
        _, err = self.finish(self.runner(helpers + hqos))
        self.assertNotIn('read_failed', err)
        self.assertIn('key=wmem_max result=raised', err)
        self.assertEqual(rx.read_text(), '8388608\n')
        self.assertEqual(tx.read_text(), '1035876\n')

    def test_hqos_never_shrinks_buffers_during_sysctl_reload(self):
        tmp, helpers = self.fixture()
        sysctl = (ROOT / 'package/base-files/files/etc/init.d/sysctl').read_text()
        sysctl = sysctl.replace('/var/lock', str(tmp)).replace('/sbin/mtkhqos', '/bin/sh')
        sysctl = sysctl.replace('/etc/sysctl.d/*.conf /etc/sysctl.conf', str(tmp / 'sysctl.conf'))
        (tmp / 'sysctl.conf').touch()
        hqos = function_block('package/mtk/applications/mtkhqos_util/files/mtkhqos',
                              '# Coordinate with the boot', '\nif [ ! -d $hqos_path ]')
        hqos = hqos.replace('/var/lock', str(tmp)).replace('/proc/sys/net/core/', str(tmp) + '/')
        for key in ('rmem_max', 'wmem_max'):
            (tmp / key).write_text('262144\n')
        sysctl_helpers = f"""
apply_defaults() {{ :; }}
sysctl() {{
    echo loaded >&3
    read -r release
    printf '8388608\\n' > "{tmp}/rmem_max"
    printf '8388608\\n' > "{tmp}/wmem_max"
}}
exec 3>&1
start
"""
        first = self.runner(helpers + sysctl + sysctl_helpers)
        self.line(first, 'loaded')
        second = self.runner(helpers + hqos)
        self.line(second, 'wait')
        self.assertEqual((tmp / 'rmem_max').read_text(), '262144\n')
        first.stdin.write('go\n')
        first.stdin.flush()
        self.finish(first)
        self.finish(second)
        for key in ('rmem_max', 'wmem_max'):
            self.assertEqual((tmp / key).read_text(), '8388608\n')


if __name__ == '__main__':
    unittest.main(verbosity=2)
