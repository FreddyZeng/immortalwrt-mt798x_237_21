/* SPDX-License-Identifier: GPL-2.0 */
#ifndef _NET_MTK_EQOS_H
#define _NET_MTK_EQOS_H

#include <linux/types.h>
#include <linux/rcupdate.h>

enum mtk_eqos_traffic {
	MTK_EQOS_NORMAL = 0,
	MTK_EQOS_LIMITED,
	MTK_EQOS_GAME,
	MTK_EQOS_VIP,
};

struct mtk_eqos_policy;

/* Keep the same RCU read-side section across a packet's endpoint lookups. */
const struct mtk_eqos_policy *mtk_eqos_ipv4_policy(void);
enum mtk_eqos_traffic
mtk_eqos_ipv4_classify(const struct mtk_eqos_policy *policy, __be32 addr);

static inline enum mtk_eqos_traffic mtk_eqos_ipv4_class(__be32 addr)
{
	enum mtk_eqos_traffic traffic;

	rcu_read_lock();
	traffic = mtk_eqos_ipv4_classify(mtk_eqos_ipv4_policy(), addr);
	rcu_read_unlock();
	return traffic;
}

#endif
