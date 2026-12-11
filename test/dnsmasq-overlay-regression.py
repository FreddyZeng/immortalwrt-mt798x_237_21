#!/usr/bin/env python3
"""Exercise the firmware's dnsmasq generation helpers without touching host DNS."""
from pathlib import Path
import subprocess
import tempfile
import unittest

root = Path(__file__).resolve().parents[1]
init = (root/'package/network/services/dnsmasq/files/dnsmasq.init').read_text()
lib = (root/'package/base-files/files/lib/functions.sh').read_text()


class Overlay(unittest.TestCase):
    def test_resolver_and_servers(self):
        with tempfile.TemporaryDirectory() as tmp:
            code = lib[lib.index('config_get()'):lib.index('config_foreach()')]
            code += init[init.index('append_server()'):init.index('append_rev_server()')]
            code = code.replace('/tmp/resolv.conf', tmp+'/resolv.conf').replace('/var/run/mosdns.', tmp+'/mosdns.')
            code += r'''
logger() { :; }
xappend() { echo "$*" >> output; }
MOSDNS_INSTANCE=first
touch mosdns.redirect.pending
echo 5335 > mosdns.redirect
ln -s original resolv.conf
echo 'nameserver 192.0.2.1' > original
cfg=second
mosdns_overlay "$cfg"
[ -z "$mosdns_port" ]
cfg=first
mosdns_overlay "$cfg"
[ "$mosdns_port" = 5335 ]
[ "$CONFIG_first_noresolv:$CONFIG_first_localuse:$CONFIG_first_cachelocal:$CONFIG_first_cachesize" = 1:1:1:0 ]
append_server '/test.ts.net/100.100.100.100'
append_server '/corp/10.0.0.1'
append_server '9.9.9.9'
append_server '/#/8.8.8.8'
append_server '//10.0.0.2'
[ "$(wc -l < output | tr -d ' ')" = 4 ]
grep -Fx -- '--server=127.0.0.1#5335' output
grep -Fx -- '--server=/test.ts.net/100.100.100.100' output
grep -Fx -- '--server=/corp/10.0.0.1' output
grep -Fx -- '--server=//10.0.0.2' output
echo 'nameserver 127.0.0.1' | mosdns_resolver
grep -Fx 'nameserver 127.0.0.1' resolv.conf
config_set first dnssec 1
config_set first cachesize 500
echo 5353 > mosdns.redirect
mosdns_overlay first
[ "$mosdns_port" = 5353 ]
[ "$CONFIG_first_cachesize" = 500 ]
echo 'nameserver 127.0.0.1' | mosdns_resolver
mv mosdns.redirect off
mosdns_overlay first
[ -z "$mosdns_port" ]
[ "$(readlink resolv.conf)" = original ]
grep -Fx 'nameserver 192.0.2.1' resolv.conf
MOSDNS_RELEASED=0
mosdns_overlay first
[ "$MOSDNS_RELEASED" = 1 ]
[ "$(readlink resolv.conf)" = original ]
append_server '9.9.9.9'
grep -Fx -- '--server=9.9.9.9' output
echo 5335 > mosdns.redirect
mosdns_overlay first
echo 'nameserver 127.0.0.1' | mosdns_resolver
echo 'nameserver 192.0.2.99' > edited
mv -f edited resolv.conf
echo invalid > mosdns.redirect
mosdns_overlay first
[ -z "$mosdns_port" ]
[ "$MOSDNS_RELEASED" = 1 ]
grep -Fx 'nameserver 192.0.2.99' resolv.conf
'''
            subprocess.run(['bash', '-ec', code], cwd=tmp, check=True, timeout=10)


    def test_pid_ack(self):
        with tempfile.TemporaryDirectory() as tmp:
            code = init[init.index('mosdns_wait_instance()'):init.index('reload_service()')]
            code = code.replace('/proc/$pid/cmdline', 'cmdline.$pid')
            code += r'''
logger() { :; }
sleep() { :; }
kill() { [ "$2" = 567 ]; }
MOSDNS_PIDFILE="$PWD/dnsmasq.first.pid"
echo 567 > "$MOSDNS_PIDFILE"
printf 'dnsmasq\0-x\0%s\0' "$PWD/dnsmasq.first.mosdns.5335.pid" > cmdline.567
if mosdns_wait_instance; then exit 41; fi
printf 'dnsmasq\0-x\0%s\0' "$MOSDNS_PIDFILE" > cmdline.567
mosdns_wait_instance
echo 998 > "$MOSDNS_PIDFILE"
if mosdns_wait_instance; then exit 42; fi
'''
            subprocess.run(['bash', '-ec', code], cwd=tmp, check=True, timeout=10)

    def test_real_ubus_result(self):
        procd = (root/'package/system/procd/files/procd.sh').read_text()
        code = procd[procd.index('_procd_ubus_call()'):procd.index('_procd_open_service()')]
        code += init[init.index('service_started()'):init.index('rollback_redirects()')]
        code += init[init.index('reload_service()'):init.index('stop_service()')]
        code += r"""
json_dump() { echo '{}'; }
json_cleanup() { :; }
logger() { :; }
ubus() { if [ "$3" = set ]; then return "$SET"; else return "$SIGNAL"; fi; }
rc_procd() { MOSDNS_APPLIED=$GENERATED; _procd_ubus_call set; :; }
procd_send_signal() { _procd_ubus_call signal; :; }
mosdns_wait_instance() { [ "$READY" = 1 ]; }
sync_redirects() { publish=$((publish+1)); }
publish=0
MOSDNS_SYNC=0
GENERATED=1 SET=7 SIGNAL=0
if reload_service; then exit 10; fi
[ "$publish" = 0 ] || exit 15
SET=0
reload_service
[ "$publish" = 1 ] || exit 16
MOSDNS_SYNC=1
READY=1
GENERATED=1
for pair in "16 0" "0 16" "16 16"; do
    set -- $pair
    SET=$1 SIGNAL=$2
    if reload_service; then exit 11; fi
done
SET=0 SIGNAL=0
GENERATED=0
if reload_service; then exit 12; fi
GENERATED=1
READY=0
if reload_service; then exit 13; fi
READY=1
reload_service
"""
        subprocess.run(['bash', '-ec', code], check=True, timeout=10)


if __name__ == '__main__':
    unittest.main()
