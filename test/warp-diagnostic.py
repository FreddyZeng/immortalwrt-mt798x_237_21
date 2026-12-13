"""Exercise the patched WARP selector without loading a kernel module."""
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATCHES = ROOT / 'package/mtk/drivers/warp/patches'


class WarpDiagnostic(unittest.TestCase):
    # Technical driver diagnostics only. No product journey or page transition.
    # flow-id:
    # bdd-id:
    # jump-id:
    def test_probe_reports_unavailable_slots_and_keeps_first_match(self):
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            with tarfile.open(ROOT / 'dl/warp_20221209-3e6ae1-src.tar.xz') as archive:
                for name in ('warp_main.c', 'warp_ser.c'):
                    (work / name).write_bytes(archive.extractfile('warp/' + name).read())
            for patch in sorted(PATCHES.glob('*.patch')):
                subprocess.run(['patch', '-p1', '-F0', '-i', str(patch)], cwd=work,
                               check=True, timeout=10)
            source = (work / 'warp_main.c').read_text()
            self.assertNotIn('probe fail since warp is full', source)
            probe = source.split('warp = warp_entry_get_by_pdev(pdev);', 1)[1].split('memset(', 1)[0]
            self.assertRegex(probe, r'if \(warp == NULL\)\s*\{?\s*return -1;')
            start = source.index('static struct warp_entry *\nwarp_entry_get_by_pdev(')
            selector = source[start:source.index('\n}', start) + 2]
            self.assertNotIn('%p', selector)
            dma = source[source.index('warp = warp_entry_get_by_pdev(pdev);'):
                         source.index('/*build sw base cr mirror mapping */')]
            release = source[source.index('#define  warp_entry_release_pdev'):].split('\n\n', 1)[0]
            fixture = r'''
#include <stdio.h>
#include <assert.h>
typedef unsigned char u8;
#include <string.h>
struct platform_device { int dev; };
struct wifi_hw { int non_coherent_dma_addr_size, coherent_dma_addr_size; };
struct wifi_entry { struct wifi_hw hw; };
struct warp_entry {
    void *pdev;
    struct { void *probe; } pdriver;
    struct { int res_ctrl; } wdma;
    struct wifi_entry wifi;
    u8 idx;
};
struct warp_ctrl { u8 warp_num; struct warp_entry entry[2]; };
static struct warp_ctrl ctrl;
static struct warp_ctrl *warp_ctrl_get(void) { return &ctrl; }
#define WARP_DBG_ERR 1
#define WARP_DBG_OFF 0
#define warp_dbg(level, ...) do { if (level) printf(__VA_ARGS__); } while (0)
''' + selector + r'''
''' + release + r'''
static int fail_stream, fail_coherent, queues;
#define dev_info(...) ((void)0)
#define dev_err(...) ((void)0)
#define DMA_BIT_MASK(bits) (bits)
#define dma_set_mask(dev, bits) (fail_stream)
#define dma_set_coherent_mask(dev, bits) (fail_coherent)
#define warp_msg_init(idx) queues++
static int probe_dma(struct platform_device *pdev) {
    struct warp_entry *warp;
    struct wifi_entry *wifi;
    struct wifi_hw *hw;
''' + dma + r'''
    return 0;
}
static void test_dma_recovery(void) {
    struct platform_device dev;
    struct warp_entry *entry = &ctrl.entry[0];
    ctrl.warp_num = 1;
    entry->pdriver.probe = &dev;
    for (int bits = 32; bits <= 36; bits += 4) {
        entry->wifi.hw.non_coherent_dma_addr_size = bits;
        entry->wifi.hw.coherent_dma_addr_size = bits;
        for (int i = 0; i < 2; i++) {
            fail_stream = !i;
            fail_coherent = i;
            assert(probe_dma(&dev) == -1);
            assert(!entry->pdev && !queues);
        }
    }
    fail_stream = fail_coherent = 0;
    assert(probe_dma(&dev) == 0);
    assert(entry->pdev == &dev && queues == 1);
    warp_entry_release_pdev(entry);
    memset(&ctrl, 0, sizeof(ctrl));
}
int main(void) {
    int device, other;
    test_dma_recovery();
    assert(!warp_entry_get_by_pdev(&device));
    ctrl.warp_num = 2;
    ctrl.entry[0].pdev = &other;
    assert(!warp_entry_get_by_pdev(&device));
    ctrl.entry[1].pdriver.probe = &other;
    assert(warp_entry_get_by_pdev(&device) == &ctrl.entry[1]);
    assert(ctrl.entry[1].pdev == &device && ctrl.entry[0].pdev == &other);
    assert(!warp_entry_get_by_pdev(&device));
    ctrl.entry[0].pdev = ctrl.entry[1].pdev = NULL;
    ctrl.entry[0].pdriver.probe = &other;
    assert(warp_entry_get_by_pdev(&device) == &ctrl.entry[0]);
    assert(!ctrl.entry[1].pdev);
    return 0;
}
'''
            subprocess.run(['cc', '-Werror', '-Wall', '-x', 'c', '-', '-o', 'selector'],
                           input=fixture, cwd=work, text=True, check=True, timeout=15)
            logs = subprocess.check_output([str(work / 'selector')], text=True, timeout=5)
            self.assertEqual(len(logs.splitlines()), 3)
            for line, counts in zip(logs.splitlines(), ('slots=0 bound=0 missing_probe=0',
                                                        'slots=2 bound=1 missing_probe=1',
                                                        'slots=2 bound=2 missing_probe=0')):
                self.assertIn('result=no_eligible_entry ' + counts, line)


if __name__ == '__main__':
    unittest.main(verbosity=2)
