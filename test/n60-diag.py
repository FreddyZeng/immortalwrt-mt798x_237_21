#!/usr/bin/env python3
"""Technical telemetry only, no user journey or page navigation.
flow-id:
bdd-id:
jump-id:
"""
import subprocess, tempfile, unittest, tarfile
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]

class Diagnostics(unittest.TestCase):
    def test_report(self):
        script=(ROOT/'files/usr/bin/n60-diag').read_text()
        with tempfile.TemporaryDirectory() as d:
            p=Path(d)
            node=p/'sys/bus/platform/devices/15010000.wed/of_node'
            node.mkdir(parents=True)
            (node/'compatible').write_bytes(b'mediatek,wed2\0')
            (node.parent/'driver').symlink_to('/sys/bus/platform/drivers/warp')
            (p/'proc/net').mkdir(parents=True)
            (p/'proc/sys/net/netfilter').mkdir(parents=True)
            (p/'proc/net/dev').write_text('  ra0: 128 1 3 4 0 0 0 0 256 2 0 0 0 0 0 0\n')
            (p/'proc/stat').write_text('cpu  1 2 3 4 5 6 7 8\n')
            (p/'proc/uptime').write_text('72.40 2.33\n')
            (p/'proc/meminfo').write_text('MemAvailable: 8344 kB\n')
            (p/'proc/sys/net/netfilter/nf_conntrack_count').write_text('123\n')
            (p/'proc/sys/net/netfilter/nf_conntrack_max').write_text('2048\n')
            (p/'proc/net/softnet_stat').write_text('00000010 00000001 00000002\n')
            mocked="""dmesg(){ echo private; echo 'n60-rx source=warp bss=0 errors=12'; }
logread(){ echo 'secret'; echo 'n60-proxy: window_s=60 vip4=3 ordinary4=4 ipv6_no_identity=2 unknown=0'; }
tc(){ echo 'qdisc cake 8001: dev wan root'; echo '  av_delay  1ms  2ms'; }
sleep(){ :; }
"""
            script=script.replace('/sys/bus/',str(p)+'/sys/bus/').replace('/proc/',str(p)+'/proc/').replace('/tmp/n60-diag',str(p)+'/diag')
            def run(mode):
                return subprocess.check_output(['sh','-c',mocked+script,'test',mode],text=True,timeout=5)
            run('sample')
            result=run('report')
            for expected in ['wed2','driver=warp','ra0','rx_err=3','mem_kb=8344','ct=123/2048','ipv6_no_identity=2','source=warp','av_delay']:
                self.assertIn(expected,result)
            self.assertNotIn('private',result)
            self.assertNotIn('secret',result)
            def active():
                return subprocess.check_output(['sh','-c',mocked+"""
sleep(){
 echo '75.40 1' > """+str(p)+"""/proc/uptime
 echo 'cpu  31 2 3 74 5 6 7 8' > """+str(p)+"""/proc/stat
 echo 'ra0: 3000128 1 7 4 0 0 0 0 256 2 0 0 0 0 0 0' > """+str(p)+"""/proc/net/dev
}
"""+script,'test','report'],text=True,timeout=5)
            measured=active()
            self.assertIn('cpu_busy_pct=30.0',measured)
            self.assertIn('rx_Mbps=8.000 tx_Mbps=0.000 rx_err_delta=4',measured)
            (node.parent/'driver').unlink()
            self.assertIn('driver=unbound',run('report'))
            (p/'proc/net/dev').write_text('')
            self.assertIn('mem_kb=8344',run('report'))

    def test_watch_bounds(self):
        with tempfile.TemporaryDirectory() as d:
            s=(ROOT/'files/usr/bin/n60-diag').read_text().replace('/tmp/n60-diag',d+'/diag')
            s=s[:s.index('snapshot() {')]+"""snapshot(){ echo "$round"; }
flock(){ return "$lock"; }
sleep(){ round=$((round+1)); [ "$round" -le 12 ]; }
round=0
"""+s[s.index('save_sample() {'):]
            s=s.replace('$(cat /tmp/sysinfo/board_name 2>/dev/null)','$board')
            def watch(board,lock):
                subprocess.run(['sh','-c', 'board='+board+';lock='+lock+'\n'+s,'n60','watch'],check=True,timeout=5)
            watch('other','0')
            watch('netcore,n60-pro','1')
            self.assertFalse(list(Path(d,'diag').glob('boot*')))
            watch('netcore,n60-pro','0')
            self.assertEqual(len(list(Path(d,'diag').glob('boot*'))),4)
            self.assertEqual(len(list(Path(d,'diag').glob('recent*'))),6)
            self.assertEqual(Path(d,'diag','recent0').read_text().strip(),'10')

    def test_rx_limiter(self):
        patch=next((ROOT/'package/mtk/drivers/mt_wifi/patches').glob('026*')).read_text()
        snippet='\n'.join(x[1:] for x in patch.split('@@ -6882')[0].splitlines() if x.startswith('+\t'))
        code=r'''
#include <stdio.h>
#define READ_ONCE(x) (x)
#define cmpxchg __sync_val_compare_and_swap
#define time_after_eq(a,b) ((long)((a)-(b))>=0)
#define HZ 100
#define pr_info printf
struct stats {unsigned bss_idx,RxErrorCount,CipherErr;};
static void report(unsigned long jiffies, struct stats *pRxBlk) {
 struct stats *pMbss=pRxBlk,*pRxInfo=pRxBlk;
''' + snippet + '''
}
int main(void){
 struct stats s={0,1,1};
 report(1,&s);report(2,&s);
 s.bss_idx=1;report(3,&s);
 s.bss_idx=0;report(6001,&s);
 s.bss_idx=100;report(6002,&s);
}
'''
        with tempfile.TemporaryDirectory() as d:
            exe=Path(d,'rx')
            subprocess.run(['cc','-Wall','-Werror','-x','c','-','-o',exe],text=True,input=code,check=True)
            lines=subprocess.check_output([exe],text=True).splitlines()
            self.assertEqual([x.split()[2] for x in lines],['bss=0','bss=1','bss=0','bss=100'])

    def test_driver_logs(self):
        with tempfile.TemporaryDirectory() as d:
            for name,archive,files in [
              ('mt_wifi','mt798x-7.6.6.1-src.tar.xz',['embedded/common/cmm_data.c','embedded/plug_in/warp_proxy/warp_proxy.c']),
              ('warp','warp_20221209-3e6ae1-src.tar.xz',['warp_main.c','warp_ser.c'])]:
                with tarfile.open(ROOT/'dl'/archive) as t:
                    for f in files:
                        out=Path(d,'mt_wifi' if name=='mt_wifi' else '',f)
                        out.parent.mkdir(exist_ok=True,parents=True)
                        out.write_bytes(t.extractfile(name+'/'+f).read())
                patches=ROOT/'package/mtk/drivers'/name/'patches'
                for patch in sorted(patches.glob('026*' if name=='mt_wifi' else '*.patch')):
                    subprocess.run(['patch','-F0','-p1','-i',patch],cwd=d,check=True)
            src='\n'.join(x.read_text(encoding='latin1') for x in Path(d).rglob('*.c'))
            for label in ['cipher','8023','80211','warp']:
                self.assertIn('n60-rx source='+label+' ',src)
            self.assertEqual(src.count('cmpxchg(&n60_last[slot]'),4)
            self.assertIn('n60-warp phase=begin',src)
            self.assertIn('n60-warp phase=end',src)
if __name__=='__main__':unittest.main(verbosity=2)
