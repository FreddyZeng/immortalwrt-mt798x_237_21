#!/usr/bin/env python3
"""Host regression for MT798x AP statistics and neighbor request dispatch."""
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATCHES = ROOT / 'package/mtk/drivers/mt_wifi/patches'


def section(src, start, end):
    i = src.index(start)
    return src[i:src.index(end, i)]


class Driver(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.base = Path(tmp.name)
        with tarfile.open(ROOT / 'dl/mt798x-7.6.6.1-src.tar.xz') as tar:
            for file in ['hw_ctrl/cmm_asic.c', 'embedded/include/rtmp.h', 'embedded/include/rtmp_cmd.h', 'embedded/common/cmm_cfg.c',
                         'embedded/common/cmm_profile.c', 'embedded/common/cmm_info.c', 'embedded/ap/ap_cfg.c', 'embedded/common/rrm.c', 'os/linux/rt_main_dev.c']:
                path = cls.base / 'mt_wifi' / file
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(tar.extractfile('mt_wifi/' + file).read())
        for glob in ['023-*.patch', '024-*.patch', '025-*.patch']:
            for patch in sorted(PATCHES.glob(glob)):
                subprocess.run(['patch', '-F0', '-p1', '-i', str(patch)], cwd=cls.base, check=True)

    def src(self, name):
        return next(self.base.rglob(name)).read_text(encoding='latin1')

    def run_c(self, code, *args):
        exe = self.base / 'check'
        subprocess.run(['cc', '-std=c99', '-x', 'c', '-', '-o', str(exe)],
                       input=code, text=True, check=True)
        return subprocess.check_output([str(exe), *args], text=True)

    def test_ap_stats(self):
        stats = section(self.src('rtmp_cmd.h'), 'typedef struct __RT_CMD_STATS {', '} RT_CMD_STATS;')
        ap = section(self.src('cmm_cfg.c'), 'if (stat_db_source == 0) {', '} else if (stat_db_source == 1)')
        export = section(self.src('rt_main_dev.c'), 'pStats->rx_packets = pDrvStats->rx_packets;',
                         'pStats->tx_dropped = 0;')
        code = r'''
#include <stdio.h>
#define IN
#define OUT
#define VOID void
''' + stats + r'''
} RT_CMD_STATS;
struct adapter {
    struct {
        struct {
            unsigned long RxCount, TxCount, ReceivedByteCount, TransmittedByteCount,
                RxErrorCount, RxDropCount, TxErrorCount, mcPktsRx;
        } MBSSID[2];
    } ApCfg;
};
int main(void) {
    struct adapter ad = {0}, *pAd = &ad;
    RT_CMD_STATS drv = {0}, *pDrvStats = &drv;
    int index = 1, stat_db_source = 0;
    ad.ApCfg.MBSSID[1].RxCount = 32784;
    ad.ApCfg.MBSSID[1].RxErrorCount = 3923;
    ad.ApCfg.MBSSID[1].RxDropCount = 518;
    {
        RT_CMD_STATS *pStats = &drv;
''' + ap + r'''
        }
    }
    struct { unsigned long rx_packets, tx_packets, rx_bytes, tx_bytes,
        rx_errors, tx_errors, rx_dropped; } net = {0}, *pStats = &net;
''' + export + r'''
    printf("%lu %lu %lu", net.rx_packets, net.rx_errors, net.rx_dropped);
}
'''
        self.assertEqual(self.run_c(code), '32784 3923 518')

    def test_two_interfaces_retain_independent_results(self):
        stats = section(self.src('rtmp_cmd.h'), 'typedef struct __RT_CMD_STATS {', '} RT_CMD_STATS;')
        body = section(self.src('rt_main_dev.c'), 'struct net_device_stats *RT28xx_get_ether_stats(struct net_device *net_dev)\n{',
                       '\nBOOLEAN RtmpPhyNetDevExit')
        code = r'''
#include <stdio.h>
#include <string.h>
#define IN
#define OUT
#define VOID void
#define os_zero_mem(data,len) memset(data,0,len)
#define GET_PAD_FROM_NET_DEV(ad,dev) ((ad) = &shared)
''' + stats + r'''
} RT_CMD_STATS;
struct net_device_stats {
    unsigned long rx_packets, tx_packets, rx_bytes, tx_bytes, rx_errors, tx_errors,
        rx_dropped, tx_dropped, multicast, collisions, rx_length_errors, rx_over_errors,
        rx_crc_errors, rx_frame_errors, rx_fifo_errors, rx_missed_errors, tx_aborted_errors,
        tx_carrier_errors, tx_fifo_errors, tx_heartbeat_errors, tx_window_errors,
        rx_compressed, tx_compressed;
} shared;
struct net_device { struct net_device_stats stats; unsigned long errors, drops; };
static void RTMP_DRIVER_INF_STATS_GET(void *ad, RT_CMD_STATS *cmd) {
    struct net_device *dev = cmd->pNetDev;
    cmd->pStats = ad;
    cmd->rx_errors = dev->errors;
    cmd->rx_dropped = dev->drops;
}
''' + body + r'''
int main(void) {
    struct net_device ra = {{0}, 3925, 37}, rax = {{0}, 3923, 518};
    struct net_device_stats *a = RT28xx_get_ether_stats(&ra);
    struct net_device_stats *b = RT28xx_get_ether_stats(&rax);
    printf("%lu/%lu %lu/%lu", a->rx_errors, a->rx_dropped, b->rx_errors, b->rx_dropped);
}
'''
        self.assertEqual(self.run_c(code), '3925/37 3923/518')

    def test_source_breakdown(self):
        ap = self.src('ap_cfg.c')
        table = section(ap, 'RTMP_PRIVATE_SHOW_SUPPORT_PROC[] = {', '\n};')
        self.assertRegex(table, r'\{"rxstat",\s*show_ap_rx_stat\}')
        report = section(ap, 'static INT show_ap_rx_stat(RTMP_ADAPTER *pAd, RTMP_STRING *arg)\n{', '\n}\n') + '\n}\n'
        code = r'''
#include <stdio.h>
#define WMM_NUM_OF_AC 4
#define MTWF_PRINT printf
#define RTMP_OS_NETDEV_GET_DEVNAME(dev) (dev)
#define TRUE 1
typedef unsigned long ULONG;
typedef int INT;
typedef char RTMP_STRING;
typedef struct {
    struct { const char *if_dev; } wdev;
    ULONG RxCount, RxErrorCount, RxDropCount, RxErrorCountPerAC[4], RxDropCountPerAC[4];
} BSS_STRUCT;
typedef struct { struct { int BssidNum; BSS_STRUCT MBSSID[3]; } ApCfg; } RTMP_ADAPTER;
''' + report + r'''
int main(void) {
    RTMP_ADAPTER ad = {0};
    ad.ApCfg.BssidNum = 3;
    ad.ApCfg.MBSSID[0] = (BSS_STRUCT){{"ra0"}, 0, 3925, 37};
    ad.ApCfg.MBSSID[2] = (BSS_STRUCT){{"rax0"}, 32784, 3923, 518, {1,5,9,13}, {2,3,4,5}};
    return !show_ap_rx_stat(&ad, NULL);
}
'''
        first = 'if=ra0 bss=0 packets=0 errors=3925 drops=37'
        second = 'if=rax0 bss=2 packets=32784 errors=3923 drops=518'
        self.assertEqual(self.run_c('#define TR181_SUPPORT\n#define STAT_ENHANCE_SUPPORT\n' + code),
                         first + ' warp_errors=0 warp_drops=0\n' + second + ' warp_errors=28 warp_drops=14\n')
        self.assertEqual(self.run_c(code), first + ' warp=unavailable\n' + second + ' warp=unavailable\n')

    def test_neighbor_dispatch(self):
        action = section(self.src('rrm.c'), 'VOID RRM_PeerNeighborReqAction(', 'VOID RRM_BeaconReportHandler(')
        branch = section(action, 'if (RRM_PeerNeighborReqSanity(', '\n\t}\n\n\treturn;')
        code = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define MAX_LEN_OF_SSID 32
#define MTWF_DBG(ad,cat,sub,level,...) printf(__VA_ARGS__)
#define os_snprintf_error(n,r) ((r)<0 || (r)>=(n))
#define RRM_PeerNeighborReqSanity(...) 1
#define RRM_EnqueueNeighborRep(ad,entry,token,ssid,len) printf("queued=%u",len)
static void dispatch(unsigned char SsidLen) {
    unsigned char DialogToken = 2;
    char bytes[64], *pSsid = bytes;
    memset(bytes, 'Z', sizeof(bytes)-1);
    bytes[63] = 0;
''' + ('char ssidbuf[33]; int ret;\n' if 'ssidbuf[' in action else '') + branch + r'''
}
int main(int argc, char **argv) { dispatch(atoi(argv[1])); }
'''
        for n in (0, 1, 32, 33):
            with self.subTest(length=n):
                result = self.run_c(code, str(n))
                self.assertNotIn('ZZ', result)
                self.assertNotIn('snprintf error', result)
                if n <= 32:
                    self.assertIn(f'queued={n}', result)
                else:
                    self.assertNotIn('queued=', result)


if __name__ == '__main__':
    unittest.main()
