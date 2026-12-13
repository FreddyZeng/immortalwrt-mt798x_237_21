#!/usr/bin/env python3
"""Host-only checks of production helpers. No device writes or firmware build."""
import os, subprocess, tempfile, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MTK = ROOT / 'target/linux/mediatek'
L = Path(os.environ.get('LUCI_FEED', ROOT.parent/'luci')) / 'applications/luci-app-ssr-plus/root'
K = MTK / 'files-5.4/net/core/mtk_eqos_policy.c'
CAKE = MTK / 'patches-5.4/9999998-eqos-cake-priority-policy.patch'

class DevicePriority(unittest.TestCase):
    def test_mosdns_manual_stop(self):
        script = (ROOT/'files/lib/functions/mosdns-health.sh').read_text()
        with tempfile.TemporaryDirectory() as d:
            script = script.replace('/var/run/', './').replace('/var/lock','./locks').replace('/etc/init.d/mosdns ', 'action ')
            subprocess.run(['bash','-ec',script + """
flock(){ :; }
logger(){ :; }
uci(){ echo "$enabled"; }
mosdns_dns_ready(){ return 1; }
action(){ echo "$1" >> calls; }
touch mosdns.stopped
enabled=1
mosdns_recover
test ! -f calls
enabled=0
touch mosdns.redirect.pending
mosdns_recover
test "$(cat calls)" = stop
"""], cwd=d, check=True)

    def test_kernel_proxy_paths(self):
        src, cake = K.read_text(), CAKE.read_text()
        self.assertIn('mtk_eqos_proxy_mark(skb->mark, ct_mark)',src)
        self.assertNotIn('ct->mark & 0x4000',cake)
        self.assertEqual(cake.count('mtk_eqos_proxy_mark('),3)
        self.assertIn('mtk_eqos_qos_is_active()',cake)
        self.assertIn('late_param_cb(proxy_devices',src)
        self.assertIn('if (!mtk_eqos_proxy_vip_enabled())',src)

    def test_source_split(self):
        gen = L/'usr/share/shadowsocksr/gen_config.lua'
        lua = """
package.preload['luci.model.uci']=function() return {cursor=function() return {
 get_all=function() return {type='v2ray', v2ray_protocol='vmess',server='example.invalid',
 server_port='443',transport='tcp',mux='1'} end} end} end
package.preload['luci.jsonc']=function() return {stringify=function(x) cfg=x;return '' end} end
local file=arg[1]
local open=io.open
io.open=function(f,...) if f:match('/proxy_devices$') then return os.getenv('SSR_EQOS_POLICY') and {close=function() end} end return open(f,...) end
arg={'server','tcp','1234','1080'}
dofile(file)
assert(cfg.outbound.streamSettings.sockopt.mark==0x4000)
if os.getenv('SSR_EQOS_POLICY')==nil then assert(not cfg.routing);return end
local vip=assert(cfg.outboundDetour[1])
assert(vip.streamSettings.sockopt.mark==0x20004000)
assert(vip.tag~=cfg.outbound.tag and vip.mux~=cfg.outbound.mux)
assert(not cfg.routing and cfg.outbound.tag=='eqos-default' and vip.tag=='eqos-device-vip')
"""
        for policy in [None,'v:192.168.111.212 l:192.168.110.11']:
            env = dict(os.environ)
            if policy is not None: env['SSR_EQOS_POLICY']=policy
            subprocess.run(['lua','-',str(gen)],input=lua,text=True,check=True,env=env)


    def test_tcp_without_socks(self):
        # The actual init script passes a fourth argument even if SOCKS is off.
        gen = L/'usr/share/shadowsocksr/gen_config.lua'
        script = (L/'etc/init.d/shadowsocksr').read_text()
        gen_cmd = next(x.strip() for x in script.splitlines() if 'gen_config.lua "$1" "$mode"' in x)
        lua = """
package.preload['luci.model.uci']=function() return {cursor=function() return {
 get_all=function() return {type='v2ray',v2ray_protocol='vmess',server_port='443'} end} end} end
package.preload['luci.jsonc']=function() return {stringify=function(cfg)
 assert(cfg.inbound.port==1234)
 if os.getenv('EXPECT_SOCKS')=='1' then assert(cfg.inboundDetour[1].port==1080)
 else assert(not cfg.inboundDetour, 'unexpected SOCKS listener') end
 return ''
end} end
local file=table.remove(arg,1)
dofile(file)
"""
        for port in ['', '0','1080']:
            cmd = gen_cmd.replace('/usr/share/shadowsocksr/gen_config.lua','- "$GEN"')
            subprocess.run(['bash','-ec','mode=tcp; '+cmd, 'test','node','v2ray','1','1234',port],
                env=dict(os.environ, GEN=str(gen), EXPECT_SOCKS=str(int(port=='1080'))),
                input=lua, text=True, check=True)

    def test_mark_runtime(self):
        hdr = (MTK/'files-5.4/include/net/mtk_eqos.h').read_text()
        start = hdr.index('static inline bool mtk_eqos_proxy_mark')
        fn = hdr[start:hdr.index('\n}', start)+2]
        src = K.read_text()
        start = src.index('bool mtk_eqos_proxy_vip_enabled')
        ready = src[start:src.index('\n}',start)+2]
        code = """
#include <stdbool.h>
#include <assert.h>
typedef unsigned int u32;
#define READ_ONCE(x) (x)
static bool proxy_vip_en = true, qos_active = true;

""" + '\n'.join(x for x in hdr.splitlines() if x.startswith('#define MTK_EQOS_PROXY')) + '\n' + ready + '\n' + fn + """
int main(void) {
    assert(!mtk_eqos_proxy_mark(0x4000,0));
    assert(!mtk_eqos_proxy_mark(0,0x4000));
    assert(!mtk_eqos_proxy_mark(0x4000,0x20000000));
    assert(!mtk_eqos_proxy_mark(0x4000,0x20004000));
    assert(mtk_eqos_proxy_mark(0x20004000,0));
    assert(mtk_eqos_proxy_mark(0,0x20004000));
    proxy_vip_en=false;
    assert(!mtk_eqos_proxy_mark(0,0x20004000));
    proxy_vip_en=true;
    assert(mtk_eqos_proxy_mark(0,0x20004000));
    qos_active=false;
    assert(!mtk_eqos_proxy_mark(0x20004000,0));
    return 0;
}
"""
        with tempfile.TemporaryDirectory() as d:
            exe = Path(d)/'check'
            subprocess.run(['cc','-Wall','-Werror','-x','c','-','-o',exe],input=code,text=True,check=True)
            subprocess.run([exe],check=True)

    def test_snapshot_boundary(self):
        src = K.read_text()
        def fn(name):
            i = src.index('static int '+name+'(')
            return src[i:src.index('\n}', i)+2]
        code = """
#include <stdio.h>
#include <assert.h>
#include <stdbool.h>
#include <string.h>
#include <errno.h>
#define PAGE_SIZE 4096
#define MTK_EQOS_VIP 1
#define rcu_read_lock() (++depth)
#define rcu_read_unlock() (--depth)
#define rcu_dereference(x) (x)
#define htonl(x) (x)
typedef int __be32;
struct kernel_param { int unused; };
struct eqos_device { int traffic, addr; };
struct mtk_eqos_policy { unsigned count; struct eqos_device devices[256]; };
static struct mtk_eqos_policy policy, *eqos_policy=&policy;
static int depth, enabled;
static bool mtk_eqos_proxy_vip_enabled(void){ return enabled; }
static int scnprintf(char *dst, int size, const char *fmt, const char *sep, int kind, int *addr){
    (void)fmt;
    int n=snprintf(dst,size,"%s%c:%s",sep,kind,*addr?"192.168.110.100":"192.168.1.10");
    return n<size?n:size-1;
}
#define scnprintf(dst,size,fmt,...) snapshot_print(dst,size,fmt,##__VA_ARGS__,0,0,0)
#define snapshot_print(dst,size,fmt,sep,kind,addr,...) (strcmp(fmt,"\\n")==0 ? snprintf(dst,size,"\\n") : scnprintf(dst,size,fmt,(const char *)(sep),kind,addr))
""" + fn('eqos_get_policy') + '\n' + fn('eqos_get_proxy_devices') + """
int main(void){
    char buf[4096];
    assert(eqos_get_proxy_devices(buf,NULL)==0);
    enabled=1;
    assert(eqos_get_proxy_devices(buf,NULL)==1 && buf[0]=='\\n');
    policy.count=228;
    for(int i=0;i<225;i++) policy.devices[i].addr=1;
    assert(eqos_get_proxy_devices(buf,NULL)==4095 && buf[4094]=='\\n' && !depth);
    ++policy.count;
    assert(eqos_get_proxy_devices(buf,NULL)==-EOVERFLOW && !depth);
}
"""
        with tempfile.TemporaryDirectory() as d:
            exe=Path(d)/'snapshot'
            subprocess.run(['cc','-Wall','-Werror','-x','c','-','-o',exe],input=code,text=True,check=True)
            subprocess.run([exe],check=True)

    def test_refresh_guards(self):
        init = (L/'etc/init.d/shadowsocksr').read_text()
        eqos = (ROOT/'package/mtk/applications/luci-app-eqos-mtk/root/etc/init.d/eqos').read_text()
        self.assertNotIn('eqos_sync',init)
        self.assertNotRegex(eqos,r'\beqos_sync\b')
        self.assertIn('eqos_sync_vip_macs',eqos)
        self.assertNotIn('proxy_applied',init+eqos+K.read_text())
        self.assertNotIn('shadowsocksr',eqos.split('eqos_unlock() {')[1].split('}')[0])

if __name__ == '__main__':
    unittest.main()
