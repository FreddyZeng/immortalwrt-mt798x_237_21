// SPDX-License-Identifier: GPL-2.0
#include <linux/export.h>
#include <linux/inet.h>
#include <linux/mm.h>
#include <linux/moduleparam.h>
#include <linux/rcupdate.h>
#include <linux/slab.h>
#include <linux/sort.h>
#include <net/mtk_eqos.h>

#define EQOS_MAX_DEVICES 256

struct eqos_device {
	u32 addr;
	enum mtk_eqos_traffic traffic;
};

struct mtk_eqos_policy {
	struct rcu_head rcu;
	unsigned int count;
	struct eqos_device devices[EQOS_MAX_DEVICES];
};

static struct mtk_eqos_policy __rcu *eqos_policy;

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

static int eqos_cmp_device(const void *lhs, const void *rhs)
{
	u32 a = ((const struct eqos_device *)lhs)->addr;
	u32 b = ((const struct eqos_device *)rhs)->addr;

	return (a > b) - (a < b);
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

static const struct kernel_param_ops eqos_policy_ops = {
	.set = eqos_set_policy,
};
late_param_cb(ipv4_devices, &eqos_policy_ops, NULL, 0200);
