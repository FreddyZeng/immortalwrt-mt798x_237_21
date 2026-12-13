#!/usr/bin/env python3
"""Run the vendor ACK profile reader and setters against a recording chip stub."""
import re
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATCH = ROOT / 'package/mtk/drivers/mt_wifi/patches/023-fix-ack-timeout-defaults.patch'
COMMON = Path('mt_wifi/embedded/common')

STUB = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define TRUE 1
#define FALSE 0
#define IN
#define DBDC_BAND_NUM 2
#define rstrtok strtok
#define os_str_tol strtol
#define MTWF_DBG(...) (++errors)
typedef unsigned int UINT32;
typedef unsigned short UINT16;
typedef unsigned char UCHAR;
typedef int INT, INT32;
typedef char RTMP_STRING;
typedef enum { CCK_TIME_OUT, OFDM_TIME_OUT, OFDMA_TIME_OUT, ACK_ALL_TIME_OUT } ACK_TIMEOUT_MODE_T;
typedef struct {
    void *hdev_ctrl;
    struct {
        UINT32 cck_timeout[2], ofdm_timeout[2], ofdma_timeout[2], distance[2], ack_cts_enable[2];
    } CommonCfg;
} RTMP_ADAPTER;
typedef struct {
    INT (*set_ack_timeout_mode_byband)(RTMP_ADAPTER *, UINT32, UINT32, ACK_TIMEOUT_MODE_T);
} RTMP_CHIP_OP;
static int errors, fail;
static int record(RTMP_ADAPTER *ad, UINT32 value, UINT32 band, ACK_TIMEOUT_MODE_T mode) {
    printf("%u/%u/%u ", band, mode, value);
    return mode != fail;
}
static RTMP_CHIP_OP chip = {record};
#define hc_get_chip_ops(ctrl) (&chip)
static int RTMPGetKeyParameter(char *key, char *buf, int size, char *profile, int trim) {
    const char *v = getenv(key);
    if (!v) return FALSE;
    snprintf(buf, size, "%s", v);
    return TRUE;
}
'''
MAIN = r'''
int main(int argc, char **argv) {
    RTMP_ADAPTER ad = {0};
    char buf[256];
    fail = atoi(argv[1]);
    rtmp_read_ackcts_timeout_parms_from_file(&ad, buf, NULL);
    int result = set_datcfg_ack_cts_timeout(&ad);
    printf("result=%d errors=%d\n", result, errors);
}
'''


def function(source, signature):
    start = source.index(signature)
    return source[start:source.index('\n}', start) + 2] + '\n'


class AckTimeout(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        base = Path(tmp.name)
        (base / COMMON).mkdir(parents=True)
        with tarfile.open(ROOT / 'dl/mt798x-7.6.6.1-src.tar.xz') as archive:
            for name in ['cmm_profile.c', 'cmm_cfg.c']:
                path = COMMON / name
                (base / path).write_bytes(archive.extractfile(str(path)).read())
            for name in ['mt_wifi/hw_ctrl/cmm_asic.c', 'mt_wifi/embedded/include/rtmp.h']:
                (base / name).parent.mkdir(parents=True, exist_ok=True)
                (base / name).write_bytes(archive.extractfile(name).read())
            headers = '\n'.join(archive.extractfile(path).read().decode('latin1') for path in [
                'mt_wifi/include/mac/mac_mt/dmac/wf_tmac.h', 'mt_wifi/embedded/include/rtmp.h'])
        if PATCH.exists():
            subprocess.run(['patch', '-F0', '-p1', '-i', str(PATCH)], cwd=base, check=True)
        defines = re.findall(r'^#define\s+(?:DEFALT_TMAC_\w+DTR_VALUE|LIGHT_SPEED|INVALID_DISTANCE|MAX_ACK_TIMEOUT)\s+.*$', headers, re.M)
        profile = (base / COMMON / 'cmm_profile.c').read_text(encoding='latin1')
        cfg = (base / COMMON / 'cmm_cfg.c').read_text(encoding='latin1')
        code = STUB + '\n'.join(defines) + '\n'
        code += function(profile, 'void rtmp_read_ackcts_timeout_parms_from_file(')
        code += function(cfg, 'INT set_ack_timeout_mode_byband(')
        code += function(cfg, 'INT32 set_datcfg_ack_cts_timeout (')
        cls.exe = base / 'ack'
        subprocess.run(['cc', '-std=c99', '-x', 'c', '-', '-o', str(cls.exe)],
                       input=code + MAIN, text=True, check=True)

        # Exercise the actual MT7986 callback and command submission as a second layer.
        asic = (base / 'mt_wifi/hw_ctrl/cmm_asic.c').read_text(encoding='latin1')
        bridge = r'''
#include <stdio.h>
#include <stdlib.h>
#define TRUE 1
#define FALSE 0
#define CONFIG_AP_SUPPORT
#define OPMODE_AP 1
#define IS_MT7915(ad) 0
#define MTWF_DBG(...) ((void)0)
#define MTWF_PRINT(...) ((void)0)
#define MAC_IO_READ32(...) ((void)0)
#define MAC_IO_WRITE32(...) ((void)0)
#define HcGetBandByWdev(w) ((w)->band)
#define CFGINFO_ACK_CTS_FEATURE 1
#define NDIS_STATUS_SUCCESS 0
typedef unsigned int UINT32;
typedef int INT, INT32;
typedef unsigned char UCHAR, UINT8;
typedef struct { int ioctl_if, ioctl_if_type; } *POS_COOKIE;
struct wifi_dev { int band; };
typedef struct _RTMP_ADAPTER {
    void *hdev_ctrl;
    POS_COOKIE OS_Cookie;
    int OpMode;
    struct { int BssidNum; struct { struct wifi_dev wdev; } MBSSID[2]; } ApCfg;
} RTMP_ADAPTER;
typedef struct { UINT8 u1Type; UINT32 u4TimeoutValue; } EXT_CMD_CFG_SET_ACK_CTS_T;
enum { CCK_TIME_OUT, OFDM_TIME_OUT, OFDMA_TIME_OUT, ACK_ALL_TIME_OUT };
enum { WH_TX_ACK_CTS_TYPE_CCK_DCF_TIMEOUT, WH_TX_ACK_CTS_TYPE_OFDM_DCF_TIMEOUT,
       WH_TX_ACK_CTS_TYPE_OFDMA_MU_DCF_TIMEOUT, WH_TX_ACK_CTS_TYPE_MAX };
#define get_wdev_by_ioctl_idx_and_iftype(ad,i,t) (&(ad)->ApCfg.MBSSID[i].wdev)
static int fail;
static int CmdExtCmdCfgUpdate(RTMP_ADAPTER *ad, struct wifi_dev *wdev, int feature,
                              EXT_CMD_CFG_SET_ACK_CTS_T *cmd, int size) {
    printf("%d/%u/%u ", wdev->band, cmd->u1Type, cmd->u4TimeoutValue);
    return fail == cmd->u1Type ? -1 : NDIS_STATUS_SUCCESS;
}
'''
        bridge += '\n'.join(defines) + '\n'
        bridge += function(cfg, 'INT set_ack_timeout_cr(')
        bridge += function(asic, 'INT asic_set_ack_timeout_mode_byband_by_fw(')
        bridge += r'''
int main(int argc, char **argv) {
    RTMP_ADAPTER ad = {0};
    struct { int ioctl_if, ioctl_if_type; } cookie = {0};
    ad.hdev_ctrl = &ad;
    ad.OS_Cookie = (POS_COOKIE)&cookie;
    ad.OpMode = OPMODE_AP;
    ad.ApCfg.BssidNum = 2;
    ad.ApCfg.MBSSID[1].wdev.band = 1;
    fail = atoi(argv[1]);
    int result = asic_set_ack_timeout_mode_byband_by_fw(&ad, 77, atoi(argv[2]), atoi(argv[3]));
    printf("result=%d", result);
}
'''
        cls.fw = base / 'fw'
        subprocess.run(['cc', '-std=c99', '-x', 'c', '-', '-o', str(cls.fw)],
                       input=bridge, text=True, check=True)

    def test_mt7986_submission(self):
        for mode in range(3):
            for band in range(2):
                for failed in [False, True]:
                    with self.subTest(mode=mode, band=band, failed=failed):
                        out = subprocess.check_output([str(self.fw), str(mode if failed else -1),
                                                       str(band), str(mode)], text=True)
                        self.assertEqual(out, f'{band}/{mode}/77 result={int(not failed)}')
        for fail in [-1, 0, 1, 2]:
            with self.subTest(all_modes=True, fail=fail):
                out = subprocess.check_output([str(self.fw), str(fail), '1', '3'], text=True)
                self.assertEqual(out, f'1/0/77 1/1/77 1/2/77 result={int(fail < 0)}')

    def run_profile(self, fail=-1, **profile):
        return subprocess.check_output([str(self.exe), str(fail)], env=profile, text=True).strip()

    def test_default(self):
        self.assertEqual(self.run_profile(), 'result=1 errors=0')

    def test_one_override(self):
        self.assertEqual(self.run_profile(ACK_CTS_TOUT_EN='1;1', OFDM_ACK_TOUT='65535'),
                         '0/1/65535 result=1 errors=0')

    def test_distance_priority_and_other_band(self):
        self.assertEqual(self.run_profile(ACK_CTS_TOUT_EN='1;1', Distance='600;0',
                                         CCK_ACK_TOUT='2;3', OFDM_ACK_TOUT='0;4', OFDMA_ACK_TOUT='0;5'),
                         '0/3/4 1/0/3 1/1/4 1/2/5 result=1 errors=0')

    def test_each_failure_survives_later_success(self):
        for mode, key in enumerate(['CCK_ACK_TOUT', 'OFDM_ACK_TOUT', 'OFDMA_ACK_TOUT', 'Distance']):
            with self.subTest(key=key):
                config = dict(CCK_ACK_TOUT='0;0', OFDM_ACK_TOUT='0;0', OFDMA_ACK_TOUT='0;0')
                config[key] = '600;0'
                config['Distance'] = '600;0' if mode == 3 else '0;600'
                if mode == 3:
                    config['CCK_ACK_TOUT'] = '0;1'
                calls = '0/3/4 1/0/1' if mode == 3 else f'0/{mode}/600 1/3/4'
                self.assertEqual(self.run_profile(mode, ACK_CTS_TOUT_EN='1;1', **config),
                                 calls + ' result=0 errors=1')


if __name__ == '__main__':
    unittest.main()
