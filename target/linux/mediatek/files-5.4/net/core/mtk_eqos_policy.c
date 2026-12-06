// SPDX-License-Identifier: GPL-2.0
#include <linux/atomic.h>
#include <linux/cache.h>
#include <linux/cpumask.h>
#include <linux/etherdevice.h>
#include <linux/export.h>
#include <linux/if_ether.h>
#include <linux/inet.h>
#include <linux/kernel.h>
#include <linux/mm.h>
#include <linux/moduleparam.h>
#include <linux/percpu.h>
#include <linux/rcupdate.h>
#include <linux/slab.h>
#include <linux/sort.h>
#include <linux/string.h>
#include <net/mtk_eqos.h>

#define EQOS_MAX_DEVICES	256
#define EQOS_MAX_VIP_MACS	128

struct eqos_device {
	u32 addr;
	enum mtk_eqos_traffic traffic;
};

struct mtk_eqos_policy {
	struct rcu_head rcu;
	unsigned int count;
	struct eqos_device devices[EQOS_MAX_DEVICES];
};

struct mtk_eqos_vip_macs {
	struct rcu_head rcu;
	unsigned int count;
	u8 macs[EQOS_MAX_VIP_MACS][ETH_ALEN];
};

struct mtk_eqos_cpu_stats {
	atomic64_t cnt[MTK_EQOS_STAT_MAX];
} ____cacheline_aligned_in_smp;

static struct mtk_eqos_policy __rcu *eqos_policy;
static struct mtk_eqos_vip_macs __rcu *eqos_vip_macs;
static DEFINE_PER_CPU(struct mtk_eqos_cpu_stats, eqos_cpu_stats);

static bool proxy_vip_en = true;
module_param(proxy_vip_en, bool, 0644);

static bool trace_en;
module_param(trace_en, bool, 0644);

static const char * const eqos_stat_names[MTK_EQOS_STAT_MAX] = {
	[MTK_EQOS_STAT_CAKE_VIP_V4]		= "cake_vip_v4",
	[MTK_EQOS_STAT_CAKE_VIP_V6_MAC]		= "cake_vip_v6_mac",
	[MTK_EQOS_STAT_CAKE_VIP_PROXY]		= "cake_vip_proxy",
	[MTK_EQOS_STAT_CAKE_GAME_109]		= "cake_game_109",
	[MTK_EQOS_STAT_CAKE_NORMAL]		= "cake_normal",
	[MTK_EQOS_STAT_CAKE_BESTEFFORT_SKIP]	= "cake_besteffort_skip",
	[MTK_EQOS_STAT_CAKE_PPPOE_UNWRAP]	= "cake_pppoe_unwrap",
	[MTK_EQOS_STAT_CAKE_NON_IP]		= "cake_non_ip",
	[MTK_EQOS_STAT_CAKE_CT_HIT]		= "cake_ct_hit",
	[MTK_EQOS_STAT_CAKE_CT_MISS]		= "cake_ct_miss",
};

const struct mtk_eqos_policy *mtk_eqos_ipv4_policy(void)
{
	return rcu_dereference(eqos_policy);
}
EXPORT_SYMBOL_GPL(mtk_eqos_ipv4_policy);

enum mtk_eqos_traffic
mtk_eqos_ipv4_classify(const struct mtk_eqos_policy *policy, __be32 addr)
{
	u32 ip = ntohl(addr);
	unsigned int lo = 0, hi;
	unsigned int subnet = (ip >> 8) & 0xff;
	unsigned int host = ip & 0xff;

	hi = policy ? policy->count : 0;
	while (lo < hi) {
		unsigned int mid = lo + (hi - lo) / 2;
		const struct eqos_device *dev = &policy->devices[mid];

		if (ip == dev->addr)
			return dev->traffic;
		if (ip < dev->addr)
			hi = mid;
		else
			lo = mid + 1;
	}

	if ((ip >> 16) != 0xc0a8)
		return MTK_EQOS_NORMAL;
	if (subnet >= 110 && subnet <= 119 && host >= 10 && host <= 39)
		return MTK_EQOS_VIP;
	if (subnet == 109)
		return MTK_EQOS_GAME;
	return MTK_EQOS_NORMAL;
}
EXPORT_SYMBOL_GPL(mtk_eqos_ipv4_classify);

bool mtk_eqos_mac_is_vip(const u8 *mac)
{
	const struct mtk_eqos_vip_macs *table;
	unsigned int lo = 0, hi;
	bool found = false;

	if (!mac)
		return false;

	rcu_read_lock();
	table = rcu_dereference(eqos_vip_macs);
	hi = table ? table->count : 0;
	while (lo < hi) {
		unsigned int mid = lo + (hi - lo) / 2;
		int cmp = memcmp(mac, table->macs[mid], ETH_ALEN);

		if (cmp == 0) {
			found = true;
			break;
		}
		if (cmp < 0)
			hi = mid;
		else
			lo = mid + 1;
	}
	rcu_read_unlock();

	return found;
}
EXPORT_SYMBOL_GPL(mtk_eqos_mac_is_vip);

bool mtk_eqos_proxy_vip_enabled(void)
{
	return READ_ONCE(proxy_vip_en);
}
EXPORT_SYMBOL_GPL(mtk_eqos_proxy_vip_enabled);

bool mtk_eqos_trace_enabled(void)
{
	return READ_ONCE(trace_en);
}
EXPORT_SYMBOL_GPL(mtk_eqos_trace_enabled);

void mtk_eqos_stat_inc(enum mtk_eqos_stat_id id)
{
	struct mtk_eqos_cpu_stats *stats;

	if (unlikely((unsigned int)id >= MTK_EQOS_STAT_MAX))
		return;

	stats = get_cpu_ptr(&eqos_cpu_stats);
	atomic64_inc(&stats->cnt[id]);
	put_cpu_ptr(&eqos_cpu_stats);
}
EXPORT_SYMBOL_GPL(mtk_eqos_stat_inc);

static int eqos_cmp_device(const void *lhs, const void *rhs)
{
	u32 a = ((const struct eqos_device *)lhs)->addr;
	u32 b = ((const struct eqos_device *)rhs)->addr;

	return (a > b) - (a < b);
}

static int eqos_cmp_mac(const void *lhs, const void *rhs)
{
	return memcmp(lhs, rhs, ETH_ALEN);
}

/* The parameter lock serializes writers. Publish only a completely parsed
 * replacement; TC and HNAT can keep using the previous one on failure.
 */
static int eqos_set_policy(const char *value, const struct kernel_param *kp)
{
	struct mtk_eqos_policy *policy, *old;
	char *copy, *cursor, *token;
	int ret = -EINVAL;
	unsigned int i;

	policy = kzalloc(sizeof(*policy), GFP_KERNEL);
	if (!policy)
		return -ENOMEM;
	copy = kstrdup(value, GFP_KERNEL);
	if (!copy) {
		kfree(policy);
		return -ENOMEM;
	}

	cursor = copy;
	while ((token = strsep(&cursor, " \n\t")) != NULL) {
		struct eqos_device *dev;
		const char *end;
		__be32 addr;

		if (!*token)
			continue;
		if ((token[0] != 'v' && token[0] != 'l') || token[1] != ':')
			goto free;
		if (policy->count == EQOS_MAX_DEVICES) {
			ret = -E2BIG;
			goto free;
		}
		if (!in4_pton(token + 2, -1, (u8 *)&addr, '\0', &end) || *end)
			goto free;
		dev = &policy->devices[policy->count++];
		dev->addr = ntohl(addr);
		dev->traffic = token[0] == 'v' ? MTK_EQOS_VIP : MTK_EQOS_LIMITED;
	}
	sort(policy->devices, policy->count, sizeof(policy->devices[0]),
	     eqos_cmp_device, NULL);
	for (i = 1; i < policy->count; i++)
		if (policy->devices[i - 1].addr == policy->devices[i].addr)
			goto free;

	old = rcu_dereference_protected(eqos_policy, 1);
	rcu_assign_pointer(eqos_policy, policy);
	if (old)
		kfree_rcu(old, rcu);
	pr_debug("mtk_eqos: committed IPv4 priority policy (%u devices)\n",
		 policy->count);
	kfree(copy);
	return 0;
free:
	kfree(copy);
	kfree(policy);
	return ret;
}

static int eqos_get_policy(char *buf, const struct kernel_param *kp)
{
	const struct mtk_eqos_policy *policy;
	unsigned int i;
	int len = 0;

	rcu_read_lock();
	policy = rcu_dereference(eqos_policy);
	if (policy) {
		for (i = 0; i < policy->count; i++) {
			const struct eqos_device *dev = &policy->devices[i];
			__be32 addr = htonl(dev->addr);

			len += scnprintf(buf + len, PAGE_SIZE - len,
					 "%s%c:%pI4",
					 i ? " " : "",
					 dev->traffic == MTK_EQOS_VIP ? 'v' : 'l',
					 &addr);
			if (len >= PAGE_SIZE - 2)
				break;
		}
	}
	rcu_read_unlock();

	len += scnprintf(buf + len, PAGE_SIZE - len, "\n");
	return len;
}

static const struct kernel_param_ops eqos_policy_ops = {
	.set = eqos_set_policy,
	.get = eqos_get_policy,
};
late_param_cb(ipv4_devices, &eqos_policy_ops, NULL, 0600);

static int eqos_set_vip_macs(const char *value, const struct kernel_param *kp)
{
	struct mtk_eqos_vip_macs *table, *old;
	char *copy, *cursor, *token;
	int ret = -EINVAL;
	unsigned int i, out;

	table = kzalloc(sizeof(*table), GFP_KERNEL);
	if (!table)
		return -ENOMEM;
	copy = kstrdup(value, GFP_KERNEL);
	if (!copy) {
		kfree(table);
		return -ENOMEM;
	}

	cursor = copy;
	while ((token = strsep(&cursor, ", \n\t\r")) != NULL) {
		u8 mac[ETH_ALEN];

		if (!*token)
			continue;
		if (strlen(token) != 17 || !mac_pton(token, mac) ||
		    !is_valid_ether_addr(mac))
			goto free;
		if (table->count == EQOS_MAX_VIP_MACS) {
			ret = -E2BIG;
			goto free;
		}
		ether_addr_copy(table->macs[table->count++], mac);
	}

	if (table->count > 1) {
		sort(table->macs, table->count, ETH_ALEN, eqos_cmp_mac, NULL);
		out = 1;
		for (i = 1; i < table->count; i++) {
			if (memcmp(table->macs[out - 1], table->macs[i],
				   ETH_ALEN) != 0) {
				if (out != i)
					ether_addr_copy(table->macs[out],
							table->macs[i]);
				out++;
			}
		}
		table->count = out;
	}

	old = rcu_dereference_protected(eqos_vip_macs, 1);
	rcu_assign_pointer(eqos_vip_macs, table);
	if (old)
		kfree_rcu(old, rcu);
	pr_debug("mtk_eqos: committed VIP MAC table (%u entries)\n",
		 table->count);
	kfree(copy);
	return 0;
free:
	kfree(copy);
	kfree(table);
	return ret;
}

static int eqos_get_vip_macs(char *buf, const struct kernel_param *kp)
{
	const struct mtk_eqos_vip_macs *table;
	unsigned int i;
	int len = 0;

	rcu_read_lock();
	table = rcu_dereference(eqos_vip_macs);
	if (table) {
		for (i = 0; i < table->count; i++) {
			len += scnprintf(buf + len, PAGE_SIZE - len,
					 "%s%pM",
					 i ? "," : "",
					 table->macs[i]);
			if (len >= PAGE_SIZE - 2)
				break;
		}
	}
	rcu_read_unlock();

	len += scnprintf(buf + len, PAGE_SIZE - len, "\n");
	return len;
}

static const struct kernel_param_ops eqos_vip_macs_ops = {
	.set = eqos_set_vip_macs,
	.get = eqos_get_vip_macs,
};
late_param_cb(vip_macs, &eqos_vip_macs_ops, NULL, 0600);

static int eqos_set_stats(const char *value, const struct kernel_param *kp)
{
	int cpu;
	unsigned int i;

	if (!value || (!sysfs_streq(value, "0") && !sysfs_streq(value, "reset")))
		return -EINVAL;

	for_each_possible_cpu(cpu) {
		struct mtk_eqos_cpu_stats *stats =
			per_cpu_ptr(&eqos_cpu_stats, cpu);

		for (i = 0; i < MTK_EQOS_STAT_MAX; i++)
			atomic64_set(&stats->cnt[i], 0);
	}
	return 0;
}

static int eqos_get_stats(char *buf, const struct kernel_param *kp)
{
	unsigned int i;
	int len = 0;

	for (i = 0; i < MTK_EQOS_STAT_MAX; i++) {
		u64 sum = 0;
		int cpu;

		for_each_possible_cpu(cpu) {
			const struct mtk_eqos_cpu_stats *stats =
				per_cpu_ptr(&eqos_cpu_stats, cpu);

			sum += (u64)atomic64_read(&stats->cnt[i]);
		}

		len += scnprintf(buf + len, PAGE_SIZE - len, "%s=%llu\n",
				 eqos_stat_names[i], sum);
		if (len >= PAGE_SIZE - 1)
			break;
	}

	return len;
}

static const struct kernel_param_ops eqos_stats_ops = {
	.set = eqos_set_stats,
	.get = eqos_get_stats,
};
module_param_cb(stats, &eqos_stats_ops, NULL, 0644);
