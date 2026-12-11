#!/usr/bin/env python3
"""Exercise released script functions with isolated files and command doubles."""
from pathlib import Path
import hashlib
import re
import shutil
import select
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
BOOT = (ROOT/'files/usr/bin/boot-net-diag.sh').read_text()
DNS = (ROOT/'package/network/services/dnsmasq/files/dnsmasq.init').read_text()


class Recovery(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)

    def shell(self, code):
        code = code.replace('/var/lock', '.').replace('/var/etc/', './')
        code = code.replace('/tmp/resolv.conf','./resolv.conf').replace('/var/run/mosdns.resolv','./mosdns.resolv')
        res = subprocess.run(['bash', '-c', 'set -e\nlogger(){ echo "$*" >>debug; }\n'+code],
                             cwd=self.base, capture_output=True, text=True, timeout=8)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)

    def test_persist_bound(self):
        self.shell(BOOT[BOOT.index('persist_tail()'):BOOT.index('check_and_self_heal()')]+r'''
for n in 12 49151 49152 60001; do
    printf "%0*d" "$n" 1 > src
    persist_tail src dst
    [ "$(wc -c <dst)" -le 49152 ] && [ -s dst ] || exit 1
    if [ "$n" -le 49152 ]; then cmp src dst; fi
done
printf '\nlast\n' >>src
persist_tail src dst
[ "$(cat dst)" = last ]
cp dst old
if persist_tail missing dst; then exit 2; fi
cmp old dst
mv(){ [ "$2" != "dst.tmp.$$.lines" ] || return 74; command mv "$@"; }
if persist_tail src dst; then exit 3; fi
cmp old dst
[ ! -e "dst.tmp.$$" ] && [ ! -e "dst.tmp.$$.lines" ] || exit 4
grep -q 'phase=trim' debug
unset -f mv
persist_tail src dst
cmp old dst
''')

    def test_deadlines(self):
        self.shell(BOOT[BOOT.index('boot_watch()'):BOOT.index('dump_report()')]+r'''
uptime_str(){ echo "$fake_clock.15"; }
flock(){ :; }
sleep(){ [ "$1" -ge 0 ] || exit 3; fake_clock=$((fake_clock+$1)); }
log_to(){ :; }
collect_snapshot(){ echo "$fake_clock" >> times; fake_clock=$((fake_clock+8)); }
check_and_self_heal(){ fake_clock=$((fake_clock+heal)); }
persist_tail(){ :; }
fake_clock=22 heal=10
boot_watch
[ "$(cat times)" = "$(printf '37\n67\n112')" ]
: >times
fake_clock=22 heal=60
boot_watch
[ "$(cat times)" = "$(printf '37\n67\n135')" ]
''')

    def test_install(self):
        src = (ROOT/'install_all_files').read_text().replace('/etc/pre_install','./fixtures')
        self.shell(r'''
opkg(){ echo install >>calls; return "$op"; }
rm(){ echo cleanup >>calls; return "$remove"; }
flock(){ :; }
run_install() (
''' + src + r'''
)
op=0 remove=0
run_install
mkdir fixtures
touch fixtures/metadata
run_install
[ ! -e calls ]
touch fixtures/a.ipk
op=5
if run_install; then exit 1; fi
[ "$(cat calls)" = install ]
op=0 remove=4
if run_install; then exit 2; fi
if grep -q 'directory cleaned' debug; then exit 3; fi
remove=0
run_install
grep -q 'directory cleaned' debug
''')

    def test_watchdog(self):
        src = (ROOT/'files/root/ssr_watchdog.sh').read_text()
        for old,new in [('/usr/bin/ssr-check','probe'),('/usr/bin/boot-net-diag.sh','./absent'),
                        ('/var/log/ssr_watchdog.log','./watch.log'),
                        ('. /lib/functions/mosdns-health.sh',':'),('/etc/init.d/shadowsocksr','recover')]:
            src=src.replace(old,new)
        self.shell(r'''
ping(){ :; }
uci(){ echo server; }
iptables(){
    case "$*" in
        *PREROUTING*) echo "$pre"; return "$pre_rc";;
        *OUTPUT*) echo _SS_SPEC_RULE_; return "$out_rc";;
    esac
}
probe(){ echo probe >> calls; return "$probe_rc"; }
mosdns_recover(){ return "$mock_dns_rc"; }
mosdns_dns_ready(){ :; }
recover(){ echo recover >> calls; return "$mock_ssr_rc"; }
sleep(){ :; }
watch() (
''' + src + r'''
)
pre_rc=4 out_rc=0 probe_rc=1 mock_dns_rc=0 mock_ssr_rc=7 pre=''
if watch; then exit 1; fi
[ ! -e calls ]
pre_rc=0
if watch; then exit 2; fi
[ "$(cat calls)" = recover ]
grep -q 'reason=missing_chain' watch.log
pre=SS_SPEC_WAN_AC out_rc=4
if watch; then exit 3; fi
[ "$(cat calls)" = recover ]
out_rc=0 mock_ssr_rc=0
watch
[ "$(grep -c probe calls)" = 5 ]
[ "$(grep -c recover calls)" = 2 ]
probe_rc=0
watch
[ "$(grep -c recover calls)" = 2 ]
mock_dns_rc=5 pre=''
if watch; then exit 4; fi
''')

    def test_stamp(self):
        self.shell(DNS[DNS.index('dhcp_check()'):DNS.index('log_once()')]+DNS[DNS.index('dnsmasq_stop()'):DNS.index('\n}',DNS.index('dnsmasq_stop()'))+2]+r'''
BASEDHCPSTAMPFILE=$PWD/stamp
REDIRECT_DIR=$PWD/desired
config_get_bool(){ printf -v "$1" %s 0; }
config_get(){ :; }
BASEDHCPSTAMPFILE_CFG=$PWD/stamp.a
devstatus(){ echo up; }
jsonfilter(){ cat; }
udhcpc(){ echo "$*" >>probes; return "$result"; }
echo 1 >stamp.a.eth0.dhcp
echo 0 >stamp.a.br-lan.dhcp
echo 1 >stamp.b.eth0.dhcp
dnsmasq_stop a
[ ! -f stamp.a.eth0.dhcp ]
[ ! -f stamp.a.br-lan.dhcp ]
[ "$(cat stamp.b.eth0.dhcp)" = 1 ]
result=1
dhcp_check eth0
result=0
if dhcp_check br-lan; then exit 12; fi
[ "$(wc -l <probes)" -eq 2 ]
[ "$(cat stamp.a.eth0.dhcp)" = 0 ]
[ "$(cat stamp.a.br-lan.dhcp)" = 1 ]
''')

    def test_two_instances_and_replay(self):
        src=(ROOT/'package/network/services/dnsmasq/files/dns-redirect.sh').read_text()
        src=src.replace('. /lib/functions.sh',':').replace('/var/run/dnsmasq-redirect','./desired')
        lib=(ROOT/'package/base-files/files/lib/functions.sh').read_text()
        self.shell(lib[lib.index('append() {'):lib.index('list_contains()')]+
                   DNS[DNS.index('dnsmasq_stop()'):DNS.index('add_interface_trigger()')]+
                   DNS[DNS.index('stop_service() {'):]+r"""
REDIRECT_DIR=./desired
REDIRECT_SCRIPT=replay
N='
'
flock(){ :; }
config_load(){ config_cb dnsmasq a; config_cb dnsmasq b; }
config_get(){ :; }
config_get_bool(){ printf -v "$1" %s 1; }
config_foreach(){ local fn="$1"; shift 2; [ -e removed ] || "$fn" a "$@"; "$fn" b "$@"; }
dnsmasq_start(){ append DNS_REDIRECT_PLAN "$1 $newport" "$N"; }
mosdns_release_resolver(){ :; }
uci(){ echo br-lan; }
ubus(){ [ ! -e timeout ] || return 7; echo '{}'; }
jsonfilter(){ :; }
json_load(){ :; }
json_select(){ [ ! -f absent ]; }
json_get_keys(){ names='a b'; }
json_get_var(){ running=1; }
command(){ [ "$2" != ip6tables ]; }
iptables-save(){ [ ! -f fail_read ] && cat active; }
iptables-restore(){
    [ "$*" = '--wait=5 --noflush' ] || exit 20
    cat >batch
    [ ! -f fail_apply ] || exit 21
    if grep -q -- '^-D .*OTHER' batch; then exit 22; fi
    # Require the complete previous owned set to be accounted for.
    grep 'DNSMASQ:' active | sed 's/^-A /-D /' >old
    grep '^-D ' batch >deleted || :
    cmp old deleted || exit 23
    grep '^-A ' batch >active || :
    echo '-A PREROUTING -m comment --comment OTHER -j REDIRECT --to-ports 53' >> active
}
replay() (
""" +src+r"""
)
: >active
BASEDHCPSTAMPFILE=$PWD/stamp
ln -s ./mosdns.resolv resolv.conf
touch mosdns.resolv stamp.b.eth0.dhcp
for order in 'a b' 'b a'; do
    PROCD_LAST_UBUS_RC=0
    for cfg in $order; do
        if [ "$cfg" = a ]; then newport=53; else newport=5353; fi
        plan_redirects start "$cfg"
        service_started
    done
    [ "$(grep -c 'DNSMASQ:a ' active)" = 2 ]
    [ "$(grep -c 'DNSMASQ:b ' active)" = 2 ]
    head -1 active | grep -q 'DNSMASQ:b '
    cp active old_rules
    replay
    cmp active old_rules
done
# A rejected add cannot publish its port, even on a later fw3 replay.
newport=5354
plan_redirects start b
PROCD_LAST_UBUS_RC=7
if service_started; then exit 31; fi
replay
cmp active old_rules
stop_service b
if service_stopped; then exit 32; fi
cmp active old_rules
[ -e stamp.b.eth0.dhcp ]
[ "$(readlink resolv.conf)" = ./mosdns.resolv ]
# Failed revocation must not let rc.common kill the listener.
for mode in fail_read fail_apply; do
    touch "$mode"
    if (stop_service b); then exit 40; fi
    cmp active old_rules
    mv "$mode" "done-$mode"
    replay
    cmp active old_rules
done
touch removed timeout
stop_service b
if service_stopped; then exit 41; fi
[ "$(grep -c 'DNSMASQ:b ' active)" = 0 ]
[ "$(grep -c 'DNSMASQ:a ' active)" = 2 ]
[ -e stamp.b.eth0.dhcp ]
mv timeout absent
stop_service b
service_stopped
PROCD_LAST_UBUS_RC=0
[ ! -e stamp.b.eth0.dhcp ]
[ "$(readlink resolv.conf)" = ./mosdns.resolv ]
replay
[ "$(grep -c 'DNSMASQ:a ' active)" = 2 ]
[ "$(grep -c 'DNSMASQ:b ' active)" = 0 ]
stop_service
service_stopped
replay
[ ! -e desired/ports ]
[ "$(wc -l <active)" -eq 1 ]
grep -q OTHER active
""")

    def test_fw3_replay_waits_for_complete_manifest(self):
        src=(ROOT/'package/network/services/dnsmasq/files/dns-redirect.sh').read_text()
        src=src.replace('/var/run/dnsmasq-redirect','./desired').replace('/var/lock/','./')
        (self.base/'desired').mkdir()
        (self.base/'desired/ports').write_text('a 53\n')
        prefix=r"""
role=$1
if [ "$role" = publisher ]; then
    DNS_REDIRECT_UPDATE=1
    DNS_REDIRECT_PORTS='a 53
b 5353'
fi
flock(){
    python3 - "$2" "$role" <<'PYLOCK'
import fcntl, sys
fd=int(sys.argv[1])
try:
    fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
except BlockingIOError:
    print("waiting",flush=True)
    fcntl.flock(fd,fcntl.LOCK_EX)
else:
    if sys.argv[2]=="reader":
        raise SystemExit(21)
PYLOCK
}
logger(){ :; }
ubus(){ :; }
jsonfilter(){ :; }
uci(){ echo br-lan; }
command(){ [ "$2" != ip6tables ]; }
iptables-save(){
    if [ "$role" = publisher ]; then
        echo locked >&3
        read -r resume
    fi
    cat active
}
iptables-restore(){
    cat >"$role.batch"
    grep '^-A ' "$role.batch" >active
}
exec 3>&1
"""
        (self.base/'active').touch()
        def spawn(role):
            return subprocess.Popen(['bash','-c',prefix+src,'test',role],cwd=self.base,
                                    stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        def event(child, expected):
            self.assertTrue(select.select([child.stdout],[],[],5)[0],expected)
            self.assertEqual(child.stdout.readline().strip(),expected)
        children=[]
        try:
            publisher=spawn('publisher')
            children.append(publisher)
            event(publisher,'locked')
            reader=spawn('reader')
            children.append(reader)
            event(reader,'waiting')
            self.assertFalse((self.base/'reader.batch').exists())
            for child in children:
                _,err=child.communicate('resume\n' if child is publisher else None,timeout=5)
                self.assertEqual(child.returncode,0,err)
            batch=(self.base/'reader.batch').read_text()
            self.assertEqual(batch.count('-D PREROUTING'),4)
            self.assertEqual(batch.count('-A PREROUTING'),4)
            self.assertEqual(batch.count('DNSMASQ:b '),4)
        finally:
            for child in children:
                if child.poll() is None:
                    child.kill()
                    child.communicate()

    def test_geodata(self):
        recipe=(ROOT/'package/v2ray-geodata/Makefile').read_text()
        self.assertNotIn('latest/download', recipe)
        self.assertNotIn('curl ',recipe)
        self.assertEqual(recipe.count('$(call Download,'),2)
        self.assertIn('$(DL_DIR)',recipe)
        self.assertIn('sha256sum -c -',recipe)

        prepare=recipe[recipe.index('GEOIP_FILE:='):recipe.index('define Build/Compile')]
        (self.base/'cache').mkdir()
        (self.base/'out').mkdir()
        for name, file in [('GEOIP','geoip-only-cn-private-x.dat'),('GEOSITE','geosite-y.dat')]:
            raw=name.encode()
            (self.base/'cache'/file).write_bytes(raw)
            prepare=re.sub(name + '_HASH:=[0-9a-f]{64}',name + '_HASH:='+hashlib.sha256(raw).hexdigest(),prepare)
        rules = 'GEOIP_VERSION:=x\nGEOSITE_VERSION:=y\nCP:=cp\nDL_DIR:=cache\nPKG_BUILD_DIR:=out\n'
        rules += 'STAMP_PREPARED:=verify\nlocked=false\ninclude ' + str(ROOT/'include/download.mk') + '\n'
        rules += prepare + '\nverify:\n\t$(Build/Prepare)\n'
        def verify():
            return subprocess.run([shutil.which('gmake') or 'make','-f','-','verify'],cwd=self.base,
                                  input=rules,text=True,capture_output=True,timeout=5)
        result=verify()
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual((self.base/'out/geoip.dat').read_bytes(),b'GEOIP')
        self.assertEqual((self.base/'out/geosite.dat').read_bytes(),b'GEOSITE')
        (self.base/'cache/geosite-y.dat').write_bytes(b'broken')
        self.assertNotEqual(verify().returncode,0)
        (self.base/'cache/geosite-y.dat').rename(self.base/'bad-data')
        self.assertIn('cache/geosite-y.dat',verify().stderr)

if __name__ == '__main__':
    unittest.main(verbosity=2)
