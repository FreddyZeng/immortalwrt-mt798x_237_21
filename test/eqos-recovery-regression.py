#!/usr/bin/env python3
"""Exercise EQoS service recovery and qdisc ownership without changing host networking."""

from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(os.environ.get("EQOS_REPO", Path(__file__).resolve().parents[1]))
EQOS = ROOT / "package/mtk/applications/luci-app-eqos-mtk/root"
INIT = (EQOS / "etc/init.d/eqos").read_text()
TC = EQOS / "lib/functions/eqos-tc.sh"
POLICY = EQOS / "lib/functions/eqos-policy.sh"
MWAN = ROOT / "package/mtk/applications/luci-app-mwan3helper-chinaroute/root/etc/init.d/mwan3helper"
RC_COMMON = (ROOT / "package/base-files/files/etc/rc.common").read_text()
PROCD_START = RC_COMMON[RC_COMMON.index("\trc_procd()"):RC_COMMON.index("\n\ttrace()")]
INIT_BODY = re.sub(r"^\. /lib/functions/eqos-.*\n", "", INIT, flags=re.MULTILINE)


def run_shell(script, state, *args):
    run = subprocess.run(
        ["/bin/sh", "-s", "--", *args],
        input=script,
        env={"PATH": "/usr/bin:/bin", "EQOS_STATE": str(state)},
        text=True,
        capture_output=True,
    )
    if run.returncode:
        raise AssertionError(f"shell exited {run.returncode}\n{run.stdout}{run.stderr}")
    return run.stdout


class EqosRecoveryTests(unittest.TestCase):
    def service(self, entry, queue_failure, rollback_failures=0):
        # Keep the real install-state transition and use a double for QDMA.
        # The full entry function and shared recovery run from the init script.
        apply = re.search(
            r'^\t: > "\$EQOS_STATE/installing".*?^\teqos start .*?\n',
            INIT,
            flags=re.MULTILINE | re.DOTALL,
        ).group()
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            (state / "active").write_text("1 1\n")
            (state / "clients").write_text("192.0.2.10 100 100 limited - -\n")
            script = "extra_command() { :; }\n" + INIT_BODY + r"""
eqos_lock() { echo lock; }
eqos_unlock() { echo unlock; }
log_debug() { printf 'debug %s\n' "$*"; }
log_boot_diag() { :; }
eqos_enrich_client_macs() {
    printf '%s\n' '192.0.2.10 100 100 limited 02:00:00:00:00:01 -' > "$1"
}
eqos() { printf '%s\n' 'queues written'; return "$queue_rc"; }
stop_locked() {
    echo rollback
    rm -f "$EQOS_STATE/active"
    if [ "$rollback_failures" -gt 0 ]; then
        rollback_failures=$((rollback_failures - 1))
        return 12
    fi
    rm -f "$EQOS_STATE/installing"
}
queue_rc="$2"
rollback_failures="$3"
""" + "\napply_locked() {\n" + apply + r"""
    printf '1 1\n' > "$EQOS_STATE/active"
    rm -f "$EQOS_STATE/installing"
}
show_state() {
printf 'rc=%s active=%s installing=%s\n' "$1" \
    "$(test -f "$EQOS_STATE/active" && echo yes || echo no)" \
    "$(test -f "$EQOS_STATE/installing" && echo yes || echo no)"
}
"$1"
show_state "$?"
if [ "$3" -gt 0 ]; then
    queue_rc=0
    dhcp_reconcile
    show_state "$?"
    dhcp_reconcile
    show_state "$?"
fi
"""
            return run_shell(script, state, entry, str(queue_failure), str(rollback_failures))

    def test_dhcp_failure_rolls_back_before_unlock(self):
        trace = self.service("dhcp_reconcile", 1)
        self.assertIn("rc=1 active=no installing=no", trace)
        self.assertLess(trace.splitlines().index("rollback"), trace.splitlines().index("unlock"))
        self.assertIn("origin=dhcp", trace)
        self.assertIn("rollback=ok", trace)

    def test_start_failure_rolls_back(self):
        trace = self.service("start_service", 1)
        self.assertIn("rc=1 active=no installing=no", trace)
        self.assertLess(trace.splitlines().index("rollback"), trace.splitlines().index("unlock"))

    def test_success_keeps_policy_active(self):
        trace = self.service("dhcp_reconcile", 0)
        self.assertIn("rc=0 active=yes installing=no", trace)
        self.assertNotIn("rollback\n", trace)

    def test_dhcp_retries_failed_rollback_before_reapplying(self):
        trace = self.service("dhcp_reconcile", 1, rollback_failures=2)
        self.assertIn("rc=1 active=no installing=yes", trace)
        self.assertIn("rc=12 active=no installing=yes", trace)
        self.assertIn("rc=0 active=yes installing=no", trace)
        self.assertEqual(trace.count("queues written"), 2)
        self.assertIn("origin=dhcp_retry phase=pending_rollback result=ok", trace)
        self.assertRegex(trace, r"queues written\nrollback\n.*phase=reapply result=pending rc=1\n.*result=failed rc=1 rollback=failed")

    def test_dhcp_retries_preparation_after_rollback_until_active_or_stopped(self):
        for terminal in ("recover", "stop", "disable", "stop_failure", "restart",
                         "stop_interrupted", "stop_unlink_error", "disabled_reload", "stop_read_error", "dhcp_read_error"):
            with self.subTest(terminal=terminal), tempfile.TemporaryDirectory() as tmp:
                state = Path(tmp)
                (state / "installing").touch()
                (state / "clients").touch()
                script = "extra_command() { :; }\n" + INIT_BODY + r"""
eqos_lock() { :; }
eqos_unlock() { :; }
log_debug() { echo "$*"; }
log_boot_diag() { :; }
eqos_tc_stop() { [ "$detach" != fail ]; }
ip() { return 1; }
eqos_tc_has_orphan_qdisc() { return 1; }
eqos_publish_game_udp_ports() { :; }
eqos_clear_vip_macs() { :; }
eqos_ipv4_rules() { :; }
eqos_prepare_ipv4_policy() { :; }
eqos_publish_ipv4_policy() { :; }
eqos_changed_addrs() { :; }
eqos_changed_macs() { :; }
eqos_rebind_ipv4() { :; }
eqos_lan_prefixes() { :; }
eqos() { echo "queue=$1"; }
config_load() { :; }
config_get_bool() { case "$1" in enabled) enabled=$configured;; *) eval "$1=0";; esac; }
config_get() { case "$1" in interfaces) interfaces=wan;; *) eval "$1=0";; esac; }
eqos_normalize_game_udp_ports() { cat; }
config_foreach() { :; }
eqos_enrich_client_macs() { :; }
loadbalance() { [ -z "$1" ] || [ "$wan" = healthy ]; }
eqos_sync_vip_macs() { :; }
eqos_tc_apply() { :; }
eqos_wan_devs() { :; }
eqos_rebind_macs() { :; }
EQOS_HNAT_DEBUGFS=$EQOS_STATE
configured=1
wan=fault
dhcp_reconcile
echo "fault=$?"
test ! -f "$EQOS_STATE/active" || exit 3
case "$1" in
    stop) stop_service || exit 4 ;;
    stop_interrupted)
        # Crash boundary between publishing stop and unlinking the old request.
        echo stop > "$EQOS_STATE/installing"
        test -e "$EQOS_STATE/reapply" || exit 11
        ;;
    stop_read_error|dhcp_read_error)
        cat() {
            if [ "$1" = "$EQOS_STATE/installing" ]; then printf st; return 1; fi
            command cat "$@"
        }
        if [ "$1" = stop_read_error ]; then
            if stop_service; then exit 21; fi
        else
            echo stop > "$EQOS_STATE/installing"
            if dhcp_reconcile; then exit 22; fi
        fi
        unset -f cat
        grep -qx stop "$EQOS_STATE/installing" || exit 23
        test -f "$EQOS_STATE/reapply" || exit 24
        ;;
    stop_unlink_error)
        rm() {
            [ "$2" != "$EQOS_STATE/reapply" ] || return 9
            command rm "$@"
        }
        if stop_service; then exit 12; fi
        unset -f rm
        ;;
    disabled_reload)
        command rm -f "$EQOS_STATE/reapply"
        echo '0 0' > "$EQOS_STATE/active"
        echo old > "$EQOS_STATE/clients"
        detach=fail
        configured=0
        if reload_service; then exit 13; fi
        detach=ok
        ;;
    stop_failure|restart)
        detach=fail
        if stop_service; then exit 8; fi
        grep -qx stop "$EQOS_STATE/installing" || exit 9
        if [ "$1" = restart ]; then
            if reload_service; then exit 10; fi
        fi
        detach=ok
        ;;
    disable) configured=0; dhcp_reconcile || exit 5; configured=1 ;;
esac
wan=healthy
dhcp_reconcile || exit 6
dhcp_reconcile || exit 7
echo "active=$(test -e "$EQOS_STATE/active" && echo yes || echo no)"
"""
                trace = run_shell(script, state, terminal)
                self.assertIn("fault=1", trace)
                self.assertIn("active=yes" if terminal in ("recover", "restart") else "active=no", trace)
                self.assertEqual(trace.count("queue=start"), int(terminal in ("recover", "restart")))
                self.assertFalse((state / "reapply").exists())
                self.assertFalse((state / "installing").exists())
                if terminal in ("stop_read_error", "dhcp_read_error"):
                    self.assertIn("phase=read_intent result=failed", trace)
                if terminal in ("stop_failure", "stop_interrupted", "stop_unlink_error", "disabled_reload", "stop_read_error", "dhcp_read_error"):
                    self.assertFalse((state / "clients").exists())
                    self.assertRegex(trace, "policy_stop .*origin=dhcp_retry rc=0")

    def stopping(self, root="absent", ingress="absent", ifb="absent"):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            (state / "tc-active").write_text("lan_dev=br-test\nhas_dl=1\nhas_ul=1\n")
            (state / "net/br-test").mkdir(parents=True)
            if ifb != "absent":
                link = state / "net/ifb4eqos"
                link.mkdir()
                marker = "" if ifb == "foreign" else "eqos:upload\n"
                (link / "ifalias").write_text(marker)
            script = TC.read_text() + r"""
EQOS_NET_SYSFS="$EQOS_STATE/net"
log_debug() { printf '%s\n' "$*"; }
eqos_tc_lan_dev() { echo br-test; }
ip() {
    case "$*" in
        'link del dev ifb4eqos alias eqos:upload')
            echo 'guarded IFB deletion'
            if [ "$ifb" = replaced ]; then
                printf 'other-owner\n' > "$EQOS_NET_SYSFS/ifb4eqos/ifalias"
                return 1
            fi
            [ "$ifb" != busy ]
            ;;
        *) echo "unexpected ip: $*"; return 1 ;;
    esac
}
tc() {
    case "$*" in
        'qdisc show dev br-test')
            [ "$root" != unreadable ] || return 2
            case "$root" in
                foreign) echo 'qdisc htb 1: root refcnt 2 r2q 100 default 0x1' ;;
                owned|busy|replaced) echo 'qdisc htb e051: root refcnt 2 r2q 100 default 0x1' ;;
            esac
            case "$ingress" in
                foreign) echo 'qdisc ingress ffff: parent ffff:fff1 ingress_block 75' ;;
                clsact) echo 'qdisc clsact ffff: parent ffff:fff1 ingress_block 578370' ;;
                owned|busy|replaced) echo 'qdisc ingress ffff: parent ffff:fff1 ingress_block 578370' ;;
            esac
            ;;
        'qdisc del dev br-test root handle e051: htb')
            echo 'guarded root deletion'
            if [ "$root" = replaced ]; then root=foreign; return 1; fi
            [ "$root" != busy ]
            ;;
        'qdisc del dev br-test ingress_block 578370 ingress')
            echo 'guarded ingress deletion'
            if [ "$ingress" = replaced ]; then ingress=foreign; return 1; fi
            [ "$ingress" != busy ]
            ;;
        *) echo "unexpected tc: $*"; return 1 ;;
    esac
}
root="$1" ingress="$2" ifb="$3"
eqos_tc_stop
rc=$?
printf 'rc=%s state=%s\n' "$rc" "$(test -f "$EQOS_TC_STATE" && echo yes || echo no)"
"""
            return run_shell(script, state, root, ingress, ifb)

    def tc_apply(self, download, upload, mac):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            (state / "clients").write_text(f"192.0.2.10 {download} {upload} limited {mac} -\n")
            script = TC.read_text() + r"""
EQOS_NET_SYSFS="$EQOS_STATE/net"
EQOS_ARP_FILE=/dev/null
eqos_tc_lan_dev() { echo br-test; }
eqos_tc_lan_subnets() { echo 192.0.2.0/24; }
eqos_tc_lan_subnets6() { :; }
eqos_tc_dev_mtu() { echo 1500; }
log_debug() { printf '%s\n' "$*"; }
uci() { echo /dev/null; }
ip() {
    case "$*" in
        'neigh show') : ;;
        'link add name ifb4eqos alias eqos:upload type ifb')
            [ -f "$EQOS_TC_STATE" ] || return 3
            echo "$*" ;;
        'link set dev ifb4eqos up'|'link set dev ifb4eqos mtu 1500') echo "$*" ;;
        *) return 4 ;;
    esac
}
tc() {
    case "$*" in
        '-batch -') cat ;;
        'qdisc add dev br-test root handle e051: htb default 1 r2q 100'|\
        'qdisc add dev br-test ingress_block 578370 ingress')
            [ -f "$EQOS_TC_STATE" ] || return 5
            echo "$*" ;;
        *) return 6 ;;
    esac
}
eqos_tc_apply "$EQOS_STATE/clients" 1 || exit "$?"
cat "$EQOS_TC_STATE"
"""
            return run_shell(script, state)

    def test_tc_apply_builds_owned_upload_and_download_rules(self):
        trace = self.tc_apply(100, 200, "-")
        self.assertIn("dl_count=1\nul_count=1", trace)
        self.assertIn("classid e051:10 htb rate 100kbit", trace)
        self.assertIn("classid e051:10 htb rate 200kbit", trace)
        self.assertIn("filter add block 578370 protocol ip prio 3", trace)
        self.assertLess(trace.index("ifb4eqos up"), trace.index("ingress_block 578370 ingress"))

    def test_tc_priority_has_one_protocol_per_chain_and_bypasses_first(self):
        for dl, up in ((100, 200), (100, 0), (0, 200)):
            for mac in ("-", "02:00:00:00:00:01"):
                with self.subTest(dl=dl, up=up, mac=mac):
                    trace = self.tc_apply(dl, up, mac)
                    protocols = {}
                    for line in trace.splitlines():
                        if not line.startswith("filter add "):
                            continue
                        chain, args = line.split(" protocol ")
                        proto, _, priority, *_ = args.split()
                        key = (chain, int(priority))
                        self.assertEqual(protocols.setdefault(key, proto), proto, line)
                        bypass = line.endswith(("action ok", "flowid e051:1"))
                        self.assertEqual(int(priority), (1 if bypass else 3) + (proto == "ipv6"))
                    self.assertEqual(len({key[0] for key in protocols}), bool(dl) + 2 * bool(up))
                    if mac != "-":
                        self.assertIn("match ether", trace)

    def test_foreign_htb_ingress_and_ifb_are_preserved(self):
        for ingress in ("foreign", "clsact"):
            with self.subTest(ingress=ingress):
                trace = self.stopping("foreign", ingress, "foreign")
                self.assertNotIn("deletion", trace)
                self.assertIn("rc=0 state=no", trace)

    def test_owned_objects_are_removed_and_ingress_precedes_ifb(self):
        trace = self.stopping("owned", "owned", "owned")
        self.assertIn("guarded root deletion", trace)
        self.assertLess(trace.index("guarded ingress deletion"), trace.index("guarded IFB deletion"))
        self.assertIn("rc=0 state=no", trace)

    def test_replacements_between_query_and_delete_are_preserved(self):
        trace = self.stopping("replaced", "replaced", "replaced")
        self.assertEqual(trace.count("result=ownership_changed"), 3)
        self.assertIn("rc=0 state=no", trace)

    def test_failed_queries_and_deletion_keep_retry_state(self):
        for root, ingress, ifb in (("busy", "owned", "owned"),
                                  ("unreadable", "owned", "owned"),
                                  ("owned", "busy", "owned"),
                                  ("owned", "owned", "busy")):
            with self.subTest(root=root, ingress=ingress, ifb=ifb):
                trace = self.stopping(root, ingress, ifb)
                self.assertIn("rc=1 state=yes", trace)
                if ifb != "busy":
                    self.assertNotIn("IFB deletion", trace)

    def test_game_udp_ports_match_published_policy_and_firewall(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            (state / "kernel-param").touch()
            restore = state / "iptables-restore"
            restore.write_text("#!/bin/sh\ncat\n")
            restore.chmod(0o700)
            script = POLICY.read_text() + r"""
EQOS_GAME_UDP_PARAM="$EQOS_STATE/kernel-param"
log_debug() { printf '%s\n' "$*"; }
iptables() { return 1; }
PATH="$EQOS_STATE:$PATH"
eqos_wan_devs() { :; }
ports="$(printf '%s\n' "$1" | eqos_normalize_game_udp_ports)" || exit 15
eqos_publish_game_udp_ports "$ports" || exit 16
printf 'kernel=[%s]\n' "$(cat "$EQOS_GAME_UDP_PARAM")"
eqos_ipv4_rules /dev/null 0 1 "$ports"
"""
            for raw, expected in (("00443, 65535 443 0 65536 xx", "443 65535"),
                                  ("none", ""), ("443 80", "443 80")):
                with self.subTest(raw=raw):
                    trace = run_shell(script, state, raw)
                    self.assertIn(f"kernel=[{expected}]", trace)
                    self.assertIn('4&0x3fff=0" -j DSCP --set-dscp 1\n', trace)
                    self.assertIn('4&0x3fff=0" -j DSCP --set-dscp 33\n', trace)
                    for port in expected.split():
                        self.assertEqual(trace.count(f"--sport {port} "), 2)
                        self.assertEqual(trace.count(f"--dport {port} "), 2)
                    if not expected:
                        self.assertNotRegex(trace, r"-[sd]port ")

    def test_cpu_and_cake_udp_classifier(self):
        # Compile only the production classification function against synthetic skb headers.
        cc = shutil.which("cc")
        if not cc:
            self.fail("a host C compiler is required for the targeted UDP test")
        source = (ROOT / "target/linux/mediatek/files-5.4/net/core/mtk_eqos_policy.c").read_text()
        body = re.search(r"^bool mtk_eqos_ipv4_game_udp\(.*?^}", source, re.M | re.S).group()
        cake = (ROOT / "target/linux/mediatek/patches-5.4/9999998-eqos-cake-priority-policy.patch").read_text()
        self.assertIn("mtk_eqos_ipv4_game_udp(skb, iph, nhoff)", cake)
        self.assertEqual(source.count("mtk_eqos_ipv4_game_udp(skb, iph, nhoff)"), 2)
        fixture = r"""
#include <arpa/inet.h>
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#define rcu_read_lock() (void)0
#define rcu_read_unlock() (void)0
#define rcu_dereference(p) (p)
typedef uint16_t u16;
struct iphdr { u16 frag_off, tot_len; unsigned int ihl; int protocol; };
struct udphdr { u16 source, dest, len, check; };
struct sk_buff { struct udphdr udp; bool has_udp_header; };
struct eqos_udp_ports { bool excluded[65536]; };
static struct eqos_udp_ports *eqos_game_udp_ports;
static bool ip_is_fragment(const struct iphdr *iph) { return ntohs(iph->frag_off) & 0x3fff; }
static bool test_bit(u16 port, const bool *ports) { return ports[port]; }
static const struct udphdr *skb_header_pointer(
        const struct sk_buff *skb, int offset, size_t len, struct udphdr *tmp)
{
    assert(offset == 24 && len == sizeof(*tmp));
    return skb->has_udp_header ? &skb->udp : NULL;
}
""" + body + r"""
int main(void)
{
    static struct eqos_udp_ports configured;
    struct iphdr ip = { 0, htons(28), 5, IPPROTO_UDP };
    struct sk_buff skb = { { htons(5000), htons(5001), htons(8), 0 }, true };
    assert(mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    ip.frag_off = htons(0x4000);
    assert(mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    ip.frag_off = htons(0x2000);
    assert(!mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    ip.frag_off = htons(1);
    assert(!mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    ip.frag_off = 0;
    ip.tot_len = htons(27);
    assert(!mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    ip.tot_len = htons(28);
    skb.has_udp_header = false;
    assert(!mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    skb.has_udp_header = true;
    skb.udp.len = htons(7);
    assert(!mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    skb.udp.len = htons(8);
    skb.udp.source = htons(443);
    assert(!mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    skb.udp.source = htons(80);
    assert(!mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    eqos_game_udp_ports = &configured;
    assert(mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    configured.excluded[65535] = true;
    skb.udp.dest = htons(65535);
    assert(!mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    skb.udp.dest = htons(5001);
    skb.udp.source = htons(65535);
    assert(!mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    skb.udp.source = htons(5000);
    ip.protocol = IPPROTO_TCP;
    assert(!mtk_eqos_ipv4_game_udp(&skb, &ip, 4));
    return 0;
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            probe = Path(tmp) / "game-udp"
            subprocess.run(
                [cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-x", "c", "-", "-o", str(probe)],
                input=fixture,
                text=True,
                check=True,
            )
            subprocess.run([str(probe)], check=True)

    def test_helper_table_is_disjoint_from_all_eqos_wan_slots(self):
        with tempfile.TemporaryDirectory() as tmp:
            script = (EQOS / "lib/functions/eqos-wan.sh").read_text() + r"""
eqos_wan_device() { echo "$1"; }
ip() {
    case "$*" in
        '-4 route show default dev '*) echo "default dev $6" ;;
        '-4 rule add '*|'-4 route replace '*) : ;;
        '-4 rule show '*) echo 'lookup main suppress_prefixlength 0' ;;
        *) return 1 ;;
    esac
}
log_debug() { :; }
eqos_wan_rules() { :; }
loadbalance "$1" /dev/null || exit 1
awk '{print $3}' "$EQOS_STATE/wan-routes"
"""
            tables = run_shell(script, Path(tmp), " ".join(f"wan{i}" for i in range(15))).split()
            self.assertEqual(len(set(tables)), 15)
            self.assertIn("290", tables)
            helper = re.search(r'MWAN3HELPER_TABLE="(\d+)"', MWAN.read_text()).group(1)
            self.assertNotIn(helper, tables)

    def mwan(self, operation, scenario):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            (state / "route").write_text("old\n")
            (state / "marks").write_text("old\n")
            (state / "all_cn.txt").write_text("192.0.2.0/24\n")
            if scenario not in ("first", "cn_failure", "cn_read_failure", "cn_mark_failure"):
                (state / "cn").write_text("existing\n")
            legacy = (MWAN.parents[1] / 'mwan3helper/genipset.sh').read_text()
            legacy = legacy.replace('/tmp/mwan3.ipset', '"$EQOS_STATE/batch-cn"')
            (state / "genipset.sh").write_text('''#!/bin/sh
if [ "$1" != cn ]; then echo ipset-feed; exit 0; fi
ipset() {
    case "$*" in
        '-! flush cn') echo empty > "$EQOS_STATE/cn" ;;
        '-! restore') cat >/dev/null; return 26 ;;
        *) return 1 ;;
    esac
}
''' + legacy)
            (state / "genipset.sh").chmod(0o700)
            wan = (EQOS / "lib/functions/eqos-wan.sh").read_text()
            wrappers = RC_COMMON[RC_COMMON.index("\nrestart()"):RC_COMMON.index("\nboot()")]
            wrappers += RC_COMMON[RC_COMMON.index("\tstop()"):RC_COMMON.index("\n\treload()")]
            script = wrappers + wan + MWAN.read_text().replace("iptables-restore ", "restore_batch ") + PROCD_START + r"""
MWAN3HELPER_DIR="$EQOS_STATE"
MWAN3HELPER_PENDING="$EQOS_STATE/pending"
MWAN3HELPER_DNSMASQ_CONF="$EQOS_STATE/dnsmasq"
MWAN3HELPER_DNSMASQ_DIR="$EQOS_STATE/dnsmasq.d"
MWAN3HELPER_FIREWALL_USER="$EQOS_STATE/firewall.user"
MWAN3HELPER_DNSMASQ_INIT=/usr/bin/false
initscript=mwan3helper
new_commit_id() {
    echo tick >> "$EQOS_STATE/id"
    printf 'm3h-%032d\n' "$(wc -l < "$EQOS_STATE/id" | tr -d ' ')"
}
procd_lock() { :; }
procd_kill() { :; }
config_load() {
    echo read-config
    [ "$scenario" != uci_error ] || return 7
}
config_get() {
    local v
    v=$(uci -q get "$2.$3") || v="$4"
    eval "$1=\$v"
}
procd_open_service() { :; }
procd_close_service() { echo procd-close; }
logger() { printf 'debug %s\n' "$*"; }
uci() {
    case "$*" in
        *config.enabled)
            echo read-enabled >> "$EQOS_STATE/reads"
            case "$scenario" in
                uci_error) return 7 ;;
                disabled_failure|disabled) echo 0 ;;
                *) echo 1 ;;
            esac ;;
        *config.dns) [ "$scenario" != unconfigured ] && echo 192.0.2.1 ;;
        *config.dev) echo eth0 ;;
        *config.mode) [ "$scenario" = default_mode ] || echo 0 ;;
    esac
}
iptables() {
    case " $* " in
        *' -S '*)
            if [ "$*" = "-t mangle -S" ]; then
                [ "$scenario" != read_commit_error ] || return 16
                if [ -e "$EQOS_STATE/live-batch" ]; then cat "$EQOS_STATE/live-batch"; fi
                return 0
            fi
            case "$scenario" in
                mark_read_failure) return 6 ;;
                existing_rule) echo '-A PREROUTING -j mwan3helper' ;;
                duplicate) printf '%s\n' '-A PREROUTING -j mwan3helper' '-A PREROUTING -j mwan3helper' ;;
            esac
            return 0 ;;
        *' -A '*) echo mark; case "$scenario" in mark_failure*) return 5 ;; esac ;;
        *) return 1 ;;
    esac
}
restore_batch() {
    [ "$*" = "--wait=10 --noflush" ] || return 8
    cat > "$EQOS_STATE/batch"
    n=$(grep -c -- '-j MARK ' "$EQOS_STATE/batch")
    echo "batch=$n"
    if grep -q -- '--match-set cn' "$EQOS_STATE/batch"; then
        echo "publish-cn=$(cat "$EQOS_STATE/cn")"
    fi
    case "$scenario" in
        mark_failure*)
            i=0
            while read -r line; do
                case "$line" in
                    *' -j MARK '*) i=$((i + 1)) ;;
                    *) continue ;;
                esac
                if [ "$i" -eq "${scenario#mark_failure}" ]; then echo "reject=$i"; return 5; fi
            done < "$EQOS_STATE/batch"
            ;;
        stop_failure|disabled_failure) return 5 ;;
        undo_busy|rollback_busy|rollback_persistent|cn_mark_failure|mark_old|mark_empty) return 5 ;;
        external_change) touch "$EQOS_STATE/other"; echo external > "$EQOS_STATE/route"; return 5 ;;
    esac
    [ "$(tail -1 "$EQOS_STATE/batch")" = COMMIT ] || return 9
    cp "$EQOS_STATE/batch" "$EQOS_STATE/live-batch"
    echo updated > "$EQOS_STATE/marks"
    cat "$EQOS_STATE/batch"
    echo mark
}
sed() {
    if [ "$scenario" = cn_read_failure ]; then return 27; fi
    command sed "$@"
}
ipset() {
    case "$*" in
        'create m3h_cn_'*' hash:net')
            [ ! -e "$EQOS_STATE/$2" ] || return 1
            echo empty > "$EQOS_STATE/$2" ;;
        'rename m3h_cn_'*' cn')
            [ ! -e "$EQOS_STATE/cn" ] || return 1
            mv "$EQOS_STATE/$2" "$EQOS_STATE/cn" ;;
        'swap m3h_cn_'*' cn')
            [ -f "$EQOS_STATE/cn" ] && [ -f "$EQOS_STATE/$2" ] || return 1
            [ "$scenario" != swap_error ] || [ "$(cat "$EQOS_STATE/$2")" != ready ] || return 29
            if [ "$scenario" = undo_busy ] && [ "$(cat "$EQOS_STATE/cn")" = ready ]; then return 28; fi
            mv "$EQOS_STATE/cn" "$EQOS_STATE/old-cn" &&
            mv "$EQOS_STATE/$2" "$EQOS_STATE/cn" &&
            mv "$EQOS_STATE/old-cn" "$EQOS_STATE/$2" ;;
        'save cn')
            [ -f "$EQOS_STATE/cn" ] || return 27
            [ "$scenario" != save_error ] || return 32
            echo "create cn hash:net family inet"
            case "$(cat "$EQOS_STATE/cn")" in
                existing) echo "add cn 198.51.100.0/24" ;;
                ready) echo "add cn 192.0.2.0/24" ;;
            esac ;;
        'restore')
            read -r op name kind family inet || return 40
            [ "$op $kind" = "create hash:net" ] || return 41
            [ ! -f "$EQOS_STATE/$name" ] || return 42
            printf '%s\n' empty > "$EQOS_STATE/$name"
            if read -r op setname prefix; then
                [ "$op $setname" = "add $name" ] || return 43
                case "$prefix" in
                    198.51.100.0/24) echo existing > "$EQOS_STATE/$name" ;;
                    192.0.2.0/24) echo ready > "$EQOS_STATE/$name" ;;
                    *) return 44 ;;
                esac
            fi ;;
        'list -n')
            if [ -f "$EQOS_STATE/cn" ]; then echo cn; fi
            for name in "$EQOS_STATE"/m3h_cn_*; do
                if [ -f "$name" ]; then basename "$name"; fi
            done
            return 0 ;;
        'destroy m3h_cn_'*) command rm -f "$EQOS_STATE/$2" ;;
        'create cn hash:net')
            [ ! -e "$EQOS_STATE/cn" ] || return 1
            echo empty > "$EQOS_STATE/cn" ;;
        'list cn') [ -e "$EQOS_STATE/cn" ] ;;
        '-exist restore')
            entries="$(cat)"
            [ -n "$entries" ] || return 0
            set -- $entries
            [ "$1 $3" = "add 192.0.2.0/24" ] || return 9
            [ "$scenario" != existing_bad_feed ] || return 26
            [ "$scenario" != cn_failure ] || return 26
            echo ready > "$EQOS_STATE/$2" ;;
        'destroy cn') command rm -f "$EQOS_STATE/cn" ;;
        *) : ;;
    esac
}
ip() {
    case "$*" in
        '-4 route show default dev '*) echo "default dev $6" ;;
        '-4 rule show pref 23999'|'-4 rule show pref 23999 table main')
            if [ -e "$EQOS_STATE/main-suppress" ]; then
                echo '23999: from all lookup main suppress_prefixlength 0'
            fi ;;
        '-4 rule add pref 23999 lookup main suppress_prefixlength 0')
            touch "$EQOS_STATE/main-suppress" ;;
        '-4 rule del pref 23999 table main suppress_prefixlength 0')
            [ -e "$EQOS_STATE/main-suppress" ] || return 1
            command rm "$EQOS_STATE/main-suppress" ;;
        '-4 rule show pref 240'*) return 0 ;;
        '-4 rule add pref 32765 fwmark 0x20000000/0x20000000 table 12900')
            echo add-rule
            [ "$scenario" != rule_failure ] || return 24
            touch "$EQOS_STATE/rule" ;;
        '-4 rule add pref 2'*) return 0 ;;
        '-4 rule del pref 23999 '*|'-4 rule del pref 240'*) return 1 ;;
        '-4 route replace default dev wan'*)
            printf '%s\n' "$6" > "$EQOS_STATE/table.${10}" ;;
        '-4 -N route show table all exact default proto static')
            for state_file in "$EQOS_STATE"/table.2*; do
                [ -f "$state_file" ] || continue
                read -r dev < "$state_file" || continue
                [ "$dev" != gone ] || continue
                printf 'default dev %s table %s proto static\n' "$dev" "${state_file##*.}"
            done ;;
        '-4 route del default proto static table 2'*|'-4 route del default dev '*)
            for table_arg do :; done
            printf 'gone\n' > "$EQOS_STATE/table.$table_arg" ;;
        '-4 route show table all exact default')
            case "$(cat "$EQOS_STATE/route")" in
                old) echo "default via 192.0.2.254 dev eth1 table 12900 proto static" ;;
                new) echo "default via 192.0.2.1 dev eth0 table 12900 proto static" ;;
                external) echo "default via 192.0.2.30 dev eth2 table 12900 proto static" ;;
            esac
            return 0 ;;
        '-4 route replace default via 192.0.2.254 dev eth1 proto static table 12900')
            [ "$scenario" != rollback_persistent ] || { touch "$EQOS_STATE/denied"; return 25; }
            if [ "$scenario" = rollback_busy ] && [ ! -e "$EQOS_STATE/busy" ]; then
                touch "$EQOS_STATE/busy"; return 25
            fi
            echo old > "$EQOS_STATE/route"; return 0 ;;
        '-4 rule show') printf '0: from all lookup local\n32766: from all lookup main\n' ;;
        '-4 rule show fwmark 0x20000000/0x20000000 table '"$MWAN3HELPER_TABLE")
            [ "$scenario" != query_failure ] || return 4
            if [ -f "$EQOS_STATE/rule" ] && [ "$scenario" = postquery ]; then return 4; fi
            if [ "$scenario" = persistent_query ] && [ -f "$EQOS_STATE/replace-count" ]; then
                touch "$EQOS_STATE/other"
                return 4
            fi
            if [ -f "$EQOS_STATE/other" ]; then
                echo "30000: from all fwmark 0x20000000/0x20000000 lookup 12900"
            fi
            [ ! -f "$EQOS_STATE/rule" ] ||
                printf '32765:\tfrom all fwmark 0x20000000/0x20000000 lookup %s \n' "$MWAN3HELPER_TABLE"
            ;;
        '-4 route replace default via 192.0.2.1 dev eth0 proto static table '"$MWAN3HELPER_TABLE")
            echo replace
            echo replace >> "$EQOS_STATE/replace-count"
            [ "$scenario" != route_failure ] || return 23
            printf 'new\n' > "$EQOS_STATE/route"
            ;;
        'rule del fwmark 200 table 200') : ;;
        '-4 route del default proto static table 12900'|'-4 route del default via 192.0.2.'*' proto static table 12900')
            echo deleted
            [ "$scenario" != delete_route_error ] || return 23
            echo gone > "$EQOS_STATE/route"; return 0 ;;
        '-4 rule del pref 30000 '*) echo removed-other; command rm -f "$EQOS_STATE/other" ;;
        '-4 rule del pref 32765 fwmark 0x20000000/0x20000000 table 12900')
            echo detach-rule
            [ "$scenario" != delete_rule_error ] || return 24
            [ -f "$EQOS_STATE/rule" ] || return 1
            rm -f "$EQOS_STATE/rule" ;;
        *) echo "unexpected ip: $*"; return 99 ;;
    esac
}
eqos_wan_device() { echo "$1"; }
eqos_wan_rules() { :; }
log_debug() { :; }
wan_start() { loadbalance "wan0 wan1 wan2 wan3 wan4 wan5 wan6 wan7 wan8 wan9" /dev/null; }
both_services() {
    if [ "$scenario" = eqos_first ]; then
        wan_start && start || return 1
    else
        start && wan_start || return 2
    fi
    [ "$(cat "$EQOS_STATE/table.290")" = wan9 ] && [ "$(cat "$EQOS_STATE/route")" = new ] || return 3
    [ -e "$EQOS_STATE/main-suppress" ] || return 9
    if [ "$scenario" = eqos_first ]; then
        stop_service || return 4
        [ ! -s "$MWAN3HELPER_FIREWALL_USER" ] || return 8
        [ "$(cat "$EQOS_STATE/table.290")" = wan9 ] && [ "$(cat "$EQOS_STATE/route")" = gone ] || return 5
    else
        loadbalance "" /dev/null || return 6
        [ ! -e "$EQOS_STATE/main-suppress" ] || return 10
        [ "$(cat "$EQOS_STATE/table.290")" = gone ] && [ "$(cat "$EQOS_STATE/route")" = new ] || return 7
    fi
}
journal_fault() {
    if [ "$scenario" = undo_busy ]; then (start); fi
    (
        scenario=mark_old
        mv() {
            case "$*" in *"$MWAN3HELPER_PENDING"*) return 13 ;; esac
            command mv "$@"
        }
        rm() {
            case "$*" in *"$MWAN3HELPER_PENDING"*) return 13 ;; esac
            command rm "$@"
        }
        reload_service
    )
    echo "blocked=$? cn=$(cat "$EQOS_STATE/cn")"
    if [ "$scenario" = undo_busy ]; then
        scenario=mark_old
        (reload_service)
    fi
}
recovery_conflict() {
    scenario=rollback_persistent
    (start)
    echo external > "$EQOS_STATE/route"
    scenario=success
    (reload_service)
}
baseline_fault() {
    (
        mv() {
            [ "$3" != "$MWAN3HELPER_PENDING" ] || return 13
            command mv "$@"
        }
        start
    )
}
commit_double_fault() {
    (
        mv() {
            if [ "$3" = "$MWAN3HELPER_PENDING" ] && [ -e "$EQOS_STATE/live-batch" ]; then return 13; fi
            command mv "$@"
        }
        rm() {
            [ "$2" != "$MWAN3HELPER_PENDING" ] || return 12
            command rm "$@"
        }
        start
    )
    echo "published=$? route=$(cat "$EQOS_STATE/route")"
    scenario=read_commit_error
    (reload_service)
    echo "unreadable=$? route=$(cat "$EQOS_STATE/route")"
    scenario=mark_old
    (reload_service)
}
commit_unlink_fault() {
    (
        rm() {
            [ "$2" != "$MWAN3HELPER_PENDING" ] || return 12
            command rm "$@"
        }
        start
    )
    echo "published=$? route=$(cat "$EQOS_STATE/route")"
    scenario=mark_old
    (reload_service)
}
late_route_fault() {
    (
        mv() {
            if [ "$3" = "$MWAN3HELPER_PENDING" ] && [ -e "$EQOS_STATE/denied" ]; then return 13; fi
            command mv "$@"
        }
        start
    )
    echo "first=$? route=$(cat "$EQOS_STATE/route")"
    scenario=mark_old
    (reload_service)
}
late_checkpoint_fault() {
    (start)
    scenario=save_error
    (reload_service)
    echo "snapshot=$? cn=$(cat "$EQOS_STATE/cn")"
    scenario=undo_busy
    (start)
    scenario=mark_old
    (
        rm() {
            [ "$2" != "$MWAN3HELPER_PENDING" ] || return 12
            command rm "$@"
        }
        mv() {
            [ "$3" != "$MWAN3HELPER_PENDING" ] || return 13
            command mv "$@"
        }
        reload_service
    )
    echo "late=$? cn=$(cat "$EQOS_STATE/cn")"
    (reload_service)
}

recovery_unlink() {
    scenario=undo_busy
    (start)
    scenario=mark_old
    (rm() {
        if [ "$2" = "$MWAN3HELPER_PENDING" ]; then return 12; fi
        command rm "$@"
    }
    reload_service)
    echo "unlink=$? cn=$(cat "$EQOS_STATE/cn")"
    (reload_service)
}
retry_chain() {
    local final=mark_old
    if [ "$scenario" = retry_success ]; then scenario=rollback_persistent; final=success; fi
    (start)
    echo "first=$? route=$(cat "$EQOS_STATE/route") rule=$(test -e "$EQOS_STATE/rule" && echo yes || echo no)"
    if [ "$scenario" = rollback_persistent ]; then
        (reload_service)
        echo "still-busy=$? replaces=$(wc -l < "$EQOS_STATE/replace-count" | tr -d ' ')"
    fi
    scenario="$final"
    (reload_service)
}
interrupted_cn() {
    (
        # Simulate process loss after rules and cn are live, before MARK.
        publish_marks() { exit 143; }
        start
    )
    echo "interrupted=$? route=$(cat "$EQOS_STATE/route")"
    recover_pending || return $?
    recover_pending
}
interrupted_commit() {
    (
        # mangle COMMIT has succeeded, but the old set and journal exist.
        retire_cn() { exit 143; }
        start
    )
    echo "interrupted=$? route=$(cat "$EQOS_STATE/route")"
    if [ "$scenario" = flushed ]; then command rm "$EQOS_STATE/live-batch"; fi
    recover_pending || return $?
    recover_pending
}
interrupted_snapshot() {
    (
        # Stop after recording the planned set, before the first set mutation.
        snapshot_cn() { exit 143; }
        start
    )
    echo "interrupted=$? route=$(cat "$EQOS_STATE/route")"
    recover_pending || return $?
    recover_pending
}
recovery_rule_retired() {
    scenario=rollback_persistent
    (start)
    # Simulate an independent writer reusing the same preference after
    # our rule was removed but while route rollback was still pending.
    test ! -e "$EQOS_STATE/rule" || return 47
    touch "$EQOS_STATE/rule"
    scenario=success
    recover_pending
}
scenario="$2"
case "$scenario" in
    existing_rule|mark_old|delete_*|duplicate|disabled*|uci_error) touch "$EQOS_STATE/rule" ;;
    mark_empty) echo gone > "$EQOS_STATE/route" ;;
esac
"$1"
rc=$?
echo "rule=$(test -f "$EQOS_STATE/rule" && echo yes || echo no)"
echo "cn=$(cat "$EQOS_STATE/cn" 2>/dev/null || echo absent)"
echo "pending=$(test -e "$MWAN3HELPER_PENDING" && echo yes || echo no)"
echo "temps=$(find "$EQOS_STATE" -name 'm3h_cn_*' | wc -l | tr -d ' ')"
echo "other=$(test -e "$EQOS_STATE/other" && echo yes || echo no)"
echo "enabled_reads=$(grep -c read-enabled "$EQOS_STATE/reads" 2>/dev/null || :)"
echo "marks=$(cat "$EQOS_STATE/marks")"
printf 'rc=%s route=%s\n' "$rc" "$(cat "$EQOS_STATE/route")"
"""
            # BSD sed needs a separate empty backup suffix for the target's sed -i.
            if sys.platform == "darwin":
                script = script.replace("sed -i ", "sed -i '' ")
            return run_shell(script, state, operation, scenario)

    def test_mwan_failed_routes_propagate_through_start_and_reload(self):
        for operation in ("start", "reload_service"):
            for scenario, code in (("unconfigured", 1), ("query_failure", 4), ("route_failure", 23)):
                with self.subTest(operation=operation, scenario=scenario):
                    trace = self.mwan(operation, scenario)
                    self.assertIn(f"rc={code} route=old", trace)
                    self.assertNotRegex(trace, r"\b(deleted|mark|add-rule|ipset-feed)\n")
                    if operation == "start":
                        self.assertIn("procd-close", trace)

    def test_mwan_mark_batch_failure_reaches_caller(self):
        for operation in ("start", "reload_service"):
            for i in range(1, 5):
                with self.subTest(operation=operation, mark=i):
                    trace = self.mwan(operation, f"mark_failure{i}")
                    self.assertIn(f"reject={i}", trace)
                    self.assertIn("marks=old", trace)
                    self.assertIn("rc=5 route=old", trace)
                    self.assertIn("rule=no", trace)
                    self.assertNotIn("ipset-feed", trace)
                    self.assertIn("phase=mark_publish result=failed rc=5", trace)
                    self.assertNotIn("\nmark\n", trace)

    def test_mwan_rollback_preserves_before_image_and_concurrent_change(self):
        for scenario, route, rule in (("mark_old", "old", "yes"), ("mark_empty", "gone", "no"),
                                      ("rollback_busy", "old", "no"), ("external_change", "external", "no")):
            with self.subTest(scenario=scenario):
                trace = self.mwan("reload_service", scenario)
                self.assertIn(f"rc=5 route={route}", trace)
                self.assertIn(f"rule={rule}", trace)
                self.assertIn("marks=old", trace)
                self.assertIn("phase=rollback", trace)
                self.assertNotIn("unexpected ip", trace)
                if scenario == "external_change":
                    self.assertIn("other=yes", trace)
                    self.assertNotIn("removed-other", trace)
                    self.assertIn("reason=route_changed", trace)
                if scenario == "rollback_busy":
                    self.assertIn("phase=rollback result=ok attempt=2", trace)

    def test_mwan_initial_cn_population_precedes_mark_publication(self):
        self.assertIn("publish-cn=ready", self.mwan("start", "first"))
        trace = self.mwan("start", "cn_failure")
        self.assertIn("rc=26 route=old", trace)
        self.assertIn("rule=no", trace)
        self.assertIn("cn=absent", trace)
        self.assertNotIn("batch=", trace)
        trace = self.mwan("start", "cn_read_failure")
        self.assertIn("rc=27 route=old", trace)
        self.assertIn("cn=absent", trace)
        self.assertNotIn("batch=", trace)
        trace = self.mwan("start", "cn_mark_failure")
        self.assertIn("rc=5 route=old", trace)
        self.assertIn("cn=absent", trace)
        trace = self.mwan("start", "mark_old")
        self.assertIn("cn=existing", trace)
        self.assertNotIn("ipset-feed", trace)

    def test_mwan_existing_cn_is_replaced_only_as_a_complete_set(self):
        for scenario, code in (("existing_bad_feed", 26), ("swap_error", 29), ("mark_old", 5)):
            with self.subTest(scenario=scenario):
                trace = self.mwan("reload_service", scenario)
                self.assertIn(f"rc={code} route=old", trace)
                self.assertIn("cn=existing", trace)
                self.assertIn("temps=0", trace)
                self.assertIn("marks=old", trace)
                if code != 5:
                    self.assertNotIn("batch=", trace)
        trace = self.mwan("reload_service", "existing_rule")
        self.assertIn("publish-cn=ready", trace)
        self.assertIn("\ncn=ready", trace)
        self.assertIn("temps=0", trace)

    def test_mwan_interrupted_before_mark_recovers_without_republishing(self):
        for scenario, cn in (("start", "existing"), ("first", "absent")):
            with self.subTest(scenario=scenario):
                trace = self.mwan("interrupted_cn", scenario)
                self.assertIn("interrupted=143 route=new", trace)
                self.assertIn("rc=0 route=old", trace)
                self.assertIn("marks=old", trace)
                self.assertIn("\nrule=no", trace)
                self.assertIn(f"\ncn={cn}", trace)
                self.assertIn("\npending=no", trace)
                self.assertIn("\ntemps=0", trace)

    def test_mwan_interrupted_commit_retires_snapshot_without_undo(self):
        trace = self.mwan("interrupted_commit", "start")
        self.assertIn("interrupted=143 route=new", trace)
        self.assertIn("phase=recover result=committed", trace)
        self.assertIn("rc=0 route=new", trace)
        self.assertIn("marks=updated", trace)
        self.assertIn("\nrule=yes", trace)
        self.assertIn("\ncn=ready", trace)
        self.assertIn("\npending=no", trace)
        self.assertIn("\ntemps=0", trace)

    def test_mwan_interrupted_commit_survives_independent_firewall_flush(self):
        trace = self.mwan("interrupted_commit", "flushed")
        self.assertIn("interrupted=143 route=new", trace)
        self.assertIn("phase=recover result=committed", trace)
        self.assertIn("rc=0 route=new", trace)
        self.assertIn("\nrule=yes", trace)
        self.assertIn("\ncn=ready", trace)
        self.assertIn("\npending=no", trace)
        self.assertIn("\ntemps=0", trace)

    def test_mwan_interrupted_before_snapshot_keeps_the_original_set(self):
        trace = self.mwan("interrupted_snapshot", "start")
        self.assertIn("interrupted=143 route=new", trace)
        self.assertIn("rc=0 route=old", trace)
        self.assertIn("\nrule=no", trace)
        self.assertIn("\ncn=existing", trace)
        self.assertIn("\npending=no", trace)
        self.assertIn("\ntemps=0", trace)

    def test_mwan_reduced_journal_does_not_remove_a_reused_rule(self):
        trace = self.mwan("recovery_rule_retired", "start")
        self.assertEqual(trace.count("detach-rule"), 1)
        self.assertIn("rc=0 route=old", trace)
        self.assertIn("\nrule=yes", trace)
        self.assertIn("\npending=no", trace)
        self.assertIn("\ntemps=0", trace)

    def test_mwan_rule_verification_failure_never_reports_false_rollback(self):
        trace = self.mwan("start", "postquery")
        self.assertIn("phase=rule_verify result=failed", trace)
        self.assertIn("rule=no", trace)
        self.assertIn("pending=no", trace)
        trace = self.mwan("start", "persistent_query")
        self.assertIn("rule=no", trace)
        self.assertIn("other=yes", trace)
        self.assertNotIn("removed-other", trace)
        self.assertEqual(trace.count("detach-rule"), 1)
        self.assertNotIn("phase=rollback result=ok", trace)
        self.assertIn("pending=yes", trace)
        trace = self.mwan("retry_chain", "persistent_query")
        self.assertIn("other=yes", trace)
        self.assertIn("pending=no", trace)
        self.assertIn("rule=no", trace)
        self.assertIn("rc=5 route=old", trace)

    def test_mwan_next_invocation_recovers_original_gateway_before_retry(self):
        trace = self.mwan("retry_chain", "rollback_persistent")
        self.assertIn("first=5 route=new", trace)
        self.assertIn("still-busy=25 replaces=1", trace)
        self.assertIn("rc=5 route=old", trace)
        self.assertIn("marks=old", trace)
        self.assertIn("pending=no", trace)
        self.assertIn("phase=recover result=ok", trace)

    def test_mwan_journal_unavailable_before_replace_or_recovery(self):
        trace = self.mwan("journal_fault", "first_journal")
        self.assertNotIn("\nreplace\n", trace)
        self.assertIn("phase=journal result=failed", trace)
        trace = self.mwan("journal_fault", "undo_busy")
        self.assertIn("blocked=1 cn=ready", trace)
        self.assertIn("rc=5 route=old", trace)
        self.assertIn("cn=existing", trace)
        self.assertIn("pending=no", trace)
        self.assertIn("temps=0", trace)

    def test_mwan_recovery_conflict_does_not_overwrite_an_external_gateway(self):
        trace = self.mwan("recovery_conflict", "start")
        self.assertIn("reason=route_changed", trace)
        self.assertIn("rc=1 route=external", trace)
        self.assertEqual(trace.count("\nreplace\n"), 1)
        self.assertIn("marks=old", trace)

    def test_mwan_initial_checkpoint_failure_prevents_the_route_change(self):
        trace = self.mwan("baseline_fault", "rollback_persistent")
        self.assertNotIn("\nreplace\n", trace)
        self.assertIn("reason=baseline", trace)
        self.assertIn("rc=13 route=old", trace)
        self.assertIn("marks=old", trace)
        self.assertIn("rule=no", trace)

    def test_mwan_committed_batch_survives_both_journal_failures(self):
        trace = self.mwan("commit_double_fault", "first")
        self.assertIn("published=1 route=new", trace)
        self.assertIn("unreadable=16 route=new", trace)
        self.assertIn("phase=recover result=committed", trace)
        self.assertIn("rc=5 route=new", trace)
        self.assertIn("marks=updated", trace)
        self.assertIn("rule=yes", trace)
        self.assertIn("pending=no", trace)
        self.assertIn("cn=ready", trace)

    def test_mwan_committed_marks_are_not_undone_after_unlink_failure(self):
        trace = self.mwan("commit_unlink_fault", "first")
        self.assertIn("reason=commit_unlink", trace)
        self.assertIn("published=0 route=new", trace)
        self.assertIn("rc=5 route=new", trace)
        self.assertIn("marks=updated", trace)
        self.assertIn("rule=yes", trace)
        self.assertIn("pending=no", trace)

    def test_mwan_preserves_baseline_when_checkpoint_fails_after_route_error(self):
        trace = self.mwan("late_route_fault", "rollback_persistent")
        self.assertIn("first=5 route=new", trace)
        self.assertIn("rc=5 route=old", trace)
        self.assertIn("phase=recover result=ok", trace)
        self.assertIn("pending=no", trace)
        self.assertIn("marks=old", trace)

    def test_mwan_recovery_survives_late_checkpoint_and_unlink_failure(self):
        trace = self.mwan("late_checkpoint_fault", "undo_busy")
        self.assertIn("late=1 cn=existing", trace)
        self.assertIn("reason=unlink", trace)
        self.assertIn("rc=5 route=old", trace)
        self.assertIn("snapshot=32 cn=existing", trace)
        self.assertIn("cn=existing", trace)
        self.assertIn("pending=no", trace)
        self.assertIn("temps=0", trace)
        self.assertIn("marks=old", trace)

    def test_mwan_recovery_unlink_error_never_replays_a_completed_swap(self):
        trace = self.mwan("recovery_unlink", "start")
        self.assertIn("unlink=1 cn=existing", trace)
        self.assertIn("rc=5 route=old", trace)
        self.assertIn("cn=existing", trace)
        self.assertIn("temps=0", trace)
        self.assertIn("pending=no", trace)

    def test_mwan_failed_undo_preserves_backup_for_next_invocation(self):
        trace = self.mwan("retry_chain", "undo_busy")
        self.assertEqual(trace.count("phase=rollback_cn result=failed rc=28"), 2)
        self.assertIn("phase=recover result=ok", trace)
        self.assertIn("rc=5 route=old", trace)
        self.assertIn("cn=existing", trace)
        self.assertIn("pending=no", trace)
        self.assertIn("temps=0", trace)
        self.assertIn("marks=old", trace)

    def test_mwan_persistent_failure_then_success(self):
        trace = self.mwan("retry_chain", "retry_success")
        self.assertIn("still-busy=25 replaces=1", trace)
        self.assertIn("phase=recover result=ok", trace)
        self.assertIn("rc=0 route=new", trace)
        self.assertIn("marks=updated", trace)
        self.assertIn("cn=ready", trace)
        self.assertIn("pending=no", trace)
        self.assertIn("temps=0", trace)
        self.assertIn("\nrule=yes", trace)

    def test_mwan_rollback_exhaustion_keeps_original_error(self):
        trace = self.mwan("start", "rollback_persistent")
        self.assertIn("rc=5 route=new", trace)
        self.assertIn("marks=old", trace)
        self.assertEqual(trace.count("detach-rule"), 1)
        self.assertEqual(trace.count("phase=rollback result=failed"), 2)
        self.assertIn("attempt=2 rc=25", trace)
        self.assertNotIn("phase=rollback result=ok", trace)

    def test_mwan_stop_errors_survive_restart(self):
        for operation in ("stop", "restart"):
            for scenario, code in (("delete_rule_error", 24), ("delete_route_error", 23),
                                   ("disabled_failure", 5)):
                with self.subTest(operation=operation, scenario=scenario):
                    trace = self.mwan(operation, scenario)
                    self.assertIn(f"rc={code} ", trace)
                    self.assertNotIn("replace\n", trace)
                    if code != 5:
                        self.assertIn("phase=detach", trace)

    def test_mwan_config_failure_is_not_disable(self):
        for op in ("start", "reload_service", "restart"):
            trace = self.mwan(op, "uci_error")
            self.assertIn("rc=7 route=old", trace)
            self.assertIn("rule=yes", trace)
            self.assertIn("marks=old", trace)
            self.assertNotIn("batch=", trace)
        trace = self.mwan("reload_service", "first")
        self.assertIn("enabled_reads=1", trace)
        trace = self.mwan("restart", "first")
        self.assertIn("enabled_reads=1", trace)
        self.assertIn("rc=0 route=new", trace)
        trace = self.mwan("reload_service", "disabled")
        self.assertIn("rc=0 route=gone", trace)
        self.assertIn("rule=no", trace)

    def test_tenth_wan_survives_helper_and_vice_versa(self):
        for scenario in ("eqos_first", "helper_first"):
            with self.subTest(scenario=scenario):
                trace = self.mwan("both_services", scenario)
                self.assertIn("rc=0 route=", trace)
                self.assertNotIn("unexpected ip", trace)

    def test_mwan_default_mode_publishes_only_two_marks(self):
        trace = self.mwan("reload_service", "default_mode")
        self.assertIn("rc=0 route=new", trace)
        self.assertIn("batch=2", trace)
        self.assertNotIn("--match-set cn", trace)
        self.assertIn("--match-set gfwlist dst", trace)
        self.assertIn("-s 192.0.2.1 -j MARK --set-xmark 0/0x20000000", trace)

    def test_mwan_stop_and_repeated_reload_are_scoped(self):
        trace = self.mwan("reload_service", "duplicate")
        self.assertIn("rc=0", trace)
        self.assertEqual(trace.count("-D PREROUTING -j mwan3helper"), 1)
        self.assertNotIn("-A PREROUTING", trace)
        trace = self.mwan("stop_service", "duplicate")
        self.assertEqual(trace.count("-D PREROUTING -j mwan3helper"), 2)
        self.assertIn("-X mwan3helper\nCOMMIT", trace)
        self.assertNotIn("-F PREROUTING", trace)
        self.assertIn("deleted\ndetach-rule", trace)
        self.assertNotIn("unexpected ip", trace)
        self.assertIn("rc=0", trace)
        for fault, code in (("stop_failure", 5), ("mark_read_failure", 6)):
            trace = self.mwan("stop_service", fault)
            self.assertIn(f"rc={code}", trace)
            self.assertIn("marks=old", trace)
            self.assertNotIn("deleted", trace)

    def test_mwan_installs_policy_only_after_route_success(self):
        trace = self.mwan("start", "rule_failure")
        self.assertIn("rc=24 route=old", trace)
        self.assertNotIn("\nmark\n", trace)
        self.assertNotIn("ipset-feed", trace)
        for scenario in ("first", "existing_rule"):
            with self.subTest(scenario=scenario):
                trace = self.mwan("reload_service", scenario)
                self.assertIn("rc=0 route=new", trace)
                self.assertIn("batch=4", trace)
                self.assertEqual(trace.count("-A PREROUTING -j mwan3helper"), int(scenario == "first"))
                self.assertIn("-F mwan3helper", trace)
                self.assertNotIn("-F PREROUTING", trace)
                self.assertEqual(trace.count("COMMIT"), 1)
                self.assertLess(trace.index("replace\n"), trace.index("\nmark\n"))
                self.assertEqual("add-rule\n" in trace, scenario == "first")


if __name__ == "__main__":
    unittest.main(verbosity=2)
