/* SPDX-License-Identifier: GPL-2.0 */
#ifndef _NET_MTK_EQOS_H
#define _NET_MTK_EQOS_H

#include <linux/types.h>
#include <linux/rcupdate.h>

/* 0x4000 alone identifies the proxy, never the originating client's tier. */
#define MTK_EQOS_PROXY_MARK	0x4000U
#define MTK_EQOS_PROXY_VIP_MARK	0x20004000U
#define MTK_EQOS_IPV6_VIP_MARK	0x10000000U

struct iphdr;
struct sk_buff;

enum mtk_eqos_traffic {
	MTK_EQOS_NORMAL = 0,
	MTK_EQOS_LIMITED,
	MTK_EQOS_GAME,
	MTK_EQOS_VIP,
};

enum mtk_eqos_stat_id {
	MTK_EQOS_STAT_CAKE_VIP_V4 = 0,
	MTK_EQOS_STAT_CAKE_VIP_V6_MAC,
	MTK_EQOS_STAT_CAKE_VIP_PROXY,
	MTK_EQOS_STAT_CAKE_GAME_109,
	MTK_EQOS_STAT_CAKE_NORMAL,
	MTK_EQOS_STAT_CAKE_BESTEFFORT_SKIP,
	MTK_EQOS_STAT_CAKE_PPPOE_UNWRAP,
	MTK_EQOS_STAT_CAKE_NON_IP,
	MTK_EQOS_STAT_CAKE_CT_HIT,
	MTK_EQOS_STAT_CAKE_CT_MISS,
	MTK_EQOS_STAT_MAX,
};

struct mtk_eqos_policy;

/* Keep the same RCU read-side section across a packet's endpoint lookups. */
const struct mtk_eqos_policy *mtk_eqos_ipv4_policy(void);
enum mtk_eqos_traffic
mtk_eqos_ipv4_classify(const struct mtk_eqos_policy *policy, __be32 addr);

bool mtk_eqos_ipv4_game_udp(const struct sk_buff *skb,
			  const struct iphdr *iph, int nhoff);
bool mtk_eqos_mac_is_vip(const u8 *mac);
bool mtk_eqos_proxy_vip_enabled(void);
/* Do not assemble a VIP identity from two unrelated partial marks. */
static inline bool mtk_eqos_proxy_mark(u32 packet, u32 connection)
{
	u32 mark = (packet & MTK_EQOS_PROXY_MARK) ? packet : connection;

	return (mark & MTK_EQOS_PROXY_VIP_MARK) == MTK_EQOS_PROXY_VIP_MARK &&
	       mtk_eqos_proxy_vip_enabled();
}
bool mtk_eqos_trace_enabled(void);
bool mtk_eqos_qos_is_active(void);
void mtk_eqos_set_qos_active(bool active);
u32 mtk_eqos_select_cpu_tx_qid(const struct sk_buff *skb, u32 mac_id);
void mtk_eqos_stat_inc(enum mtk_eqos_stat_id id);

static inline enum mtk_eqos_traffic mtk_eqos_ipv4_class(__be32 addr)
{
	enum mtk_eqos_traffic traffic;

	rcu_read_lock();
	traffic = mtk_eqos_ipv4_classify(mtk_eqos_ipv4_policy(), addr);
	rcu_read_unlock();
	return traffic;
}

#endif
