// SPDX-License-Identifier: GPL-2.0
#include <linux/atomic.h>
#include <linux/bitmap.h>
#include <linux/cache.h>
#include <linux/cpumask.h>
#include <linux/etherdevice.h>
#include <linux/export.h>
#include <linux/if_ether.h>
#include <linux/if_pppox.h>
#include <linux/if_vlan.h>
#include <linux/inet.h>
#include <linux/ip.h>
#include <linux/ipv6.h>
#include <linux/kernel.h>
#include <linux/mm.h>
#include <linux/moduleparam.h>
#include <linux/percpu.h>
#include <linux/ppp_defs.h>
#include <linux/rcupdate.h>
#include <linux/skbuff.h>
#include <linux/slab.h>
#include <linux/sort.h>
#include <linux/string.h>
#include <linux/udp.h>
#include <net/ip.h>
#if IS_ENABLED(CONFIG_NF_CONNTRACK)
#include <net/netfilter/nf_conntrack.h>
#endif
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

static bool qos_active;
module_param(qos_active, bool, 0644);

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
	return READ_ONCE(proxy_vip_en) && READ_ONCE(qos_active);
}
EXPORT_SYMBOL_GPL(mtk_eqos_proxy_vip_enabled);

bool mtk_eqos_trace_enabled(void)
{
	return READ_ONCE(trace_en);
}
EXPORT_SYMBOL_GPL(mtk_eqos_trace_enabled);

bool mtk_eqos_qos_is_active(void)
{
	return READ_ONCE(qos_active);
}
EXPORT_SYMBOL_GPL(mtk_eqos_qos_is_active);

void mtk_eqos_set_qos_active(bool active)
{
	WRITE_ONCE(qos_active, active);
}
EXPORT_SYMBOL_GPL(mtk_eqos_set_qos_active);

static bool mtk_eqos_ipv4_is_lan(__be32 addr)
{
	u32 ip = ntohl(addr);

	if ((ip & 0xffff0000U) == 0xc0a80000U) /* 192.168.0.0/16 */
		return true;
	if ((ip & 0xff000000U) == 0x0a000000U) /* 10.0.0.0/8 */
		return true;
	if ((ip & 0xfff00000U) == 0xac100000U) /* 172.16.0.0/12 */
		return true;
	if ((ip & 0xffff0000U) == 0xa9fe0000U) /* 169.254.0.0/16 */
		return true;
	if ((ip & 0xf0000000U) == 0xe0000000U || ip == 0xffffffffU)
		return true;
	return false;
}

static bool mtk_eqos_ipv6_is_local(const struct in6_addr *addr)
{
	/* Link-local fe80::/10, ULA fc00::/7, or multicast ff00::/8 */
	if (addr->s6_addr[0] == 0xfe && (addr->s6_addr[1] & 0xc0) == 0x80)
		return true;
	if ((addr->s6_addr[0] & 0xfe) == 0xfc)
		return true;
	if (addr->s6_addr[0] == 0xff)
		return true;
	return false;
}

struct eqos_udp_ports {
	struct rcu_head rcu;
	DECLARE_BITMAP(excluded, 65536);
};

static struct eqos_udp_ports __rcu *eqos_game_udp_ports;

static int eqos_set_game_udp_ports(const char *value, const struct kernel_param *kp)
{
	struct eqos_udp_ports *ports, *old;
	char *copy, *cursor, *token;
	int ret = 0;

	copy = kstrdup(value, GFP_KERNEL);
	if (!copy)
		return -ENOMEM;
	ports = kzalloc(sizeof(*ports), GFP_KERNEL);
	if (!ports) {
		kfree(copy);
		return -ENOMEM;
	}

	cursor = copy;
	while ((token = strsep(&cursor, " \t\r\n")) != NULL) {
		u16 port;

		if (!*token)
			continue;
		if (kstrtou16(token, 10, &port) || !port) {
			ret = -EINVAL;
			break;
		}
		__set_bit(port, ports->excluded);
	}
	kfree(copy);
	if (ret) {
		kfree(ports);
		return ret;
	}

	/* The kernel parameter lock serializes writers. */
	old = rcu_dereference_protected(eqos_game_udp_ports, 1);
	rcu_assign_pointer(eqos_game_udp_ports, ports);
	if (old)
		kfree_rcu(old, rcu);
	return 0;
}

static const struct kernel_param_ops eqos_game_udp_ports_ops = {
	.set = eqos_set_game_udp_ports,
};
late_param_cb(game_udp_exclude_ports, &eqos_game_udp_ports_ops, NULL, 0200);

bool mtk_eqos_ipv4_game_udp(const struct sk_buff *skb,
			  const struct iphdr *iph, int nhoff)
{
	const struct eqos_udp_ports *ports;
	const struct udphdr *uh;
	struct udphdr header;
	u16 sport, dport;
	bool eligible;

	if (iph->protocol != IPPROTO_UDP || ip_is_fragment(iph) ||
	    ntohs(iph->tot_len) < iph->ihl * 4 + sizeof(header))
		return false;
	uh = skb_header_pointer(skb, nhoff + iph->ihl * 4, sizeof(header), &header);
	if (!uh || ntohs(uh->len) < sizeof(header))
		return false;
	sport = ntohs(uh->source);
	dport = ntohs(uh->dest);

	rcu_read_lock();
	ports = rcu_dereference(eqos_game_udp_ports);
	if (ports)
		eligible = !test_bit(sport, ports->excluded) &&
			   !test_bit(dport, ports->excluded);
	else
		eligible = sport != 443 && dport != 443 && sport != 80 && dport != 80;
	rcu_read_unlock();
	return eligible;
}
EXPORT_SYMBOL_GPL(mtk_eqos_ipv4_game_udp);

/* Select QDMA TX queue for unmarked CPU-TX packets (skb->mark & 0x3f == 0)
 * when EQoS 4-scheduler layout is active on MT7986 (NETSYS_V2):
 *   mac_id == 1 (GMAC2 / WAN upload):
 *     Q0  = VIP / proxy VIP / IPv6 VIP (SP 80%)
 *     Q1  = 109.x Game UDP (SP 10%)
 *     Q2  = Normal WRR upload (NEVER Q32!)
 *     Q31 = Rate-limited upload
 *   mac_id == 0 (GMAC1 / LAN download):
 *     Q62 = Pure local router<->LAN / non-IP (SP uncapped 10G)
 *     Q32 = VIP / proxy VIP / IPv6 VIP (SP 80%)
 *     Q33 = 109.x Game UDP (SP 10%)
 *     Q34 = Normal WRR download (NEVER Q0!)
 *     Q63 = Rate-limited download
 */
u32 mtk_eqos_select_cpu_tx_qid(const struct sk_buff *skb, u32 mac_id)
{
	const struct mtk_eqos_policy *policy;
	__be16 proto = skb->protocol;
	int nhoff = skb_network_offset(skb);
	unsigned int depth = VLAN_MAX_DEPTH;
	u32 ct_mark = 0;
	bool proxy_vip, v6_vip_mark;
#if IS_ENABLED(CONFIG_NF_CONNTRACK)
	enum ip_conntrack_info ctinfo;
	const struct nf_conn *ct = nf_ct_get(skb, &ctinfo);
#endif

#if IS_ENABLED(CONFIG_NF_CONNTRACK) && defined(CONFIG_NF_CONNTRACK_MARK)
	if (ct)
		ct_mark = ct->mark;
#endif
	proxy_vip = mtk_eqos_proxy_mark(skb->mark, ct_mark);
	/* Never classify the upstream server or WAN address as the client. */
	if ((skb->mark | ct_mark) & MTK_EQOS_PROXY_MARK)
		return mac_id ? (proxy_vip ? 0 : 2) : (proxy_vip ? 32 : 34);
	v6_vip_mark = (((skb->mark | ct_mark) & MTK_EQOS_IPV6_VIP_MARK) != 0);

	if (eth_type_vlan(proto)) {
		if (skb_mac_header_was_set(skb))
			nhoff = skb_mac_offset(skb) + ETH_HLEN;
		if (nhoff < 0)
			return mac_id ? (v6_vip_mark ? 0 : 2) : 62;
		while (eth_type_vlan(proto)) {
			struct vlan_hdr vhdr, *vh;

			vh = skb_header_pointer(skb, nhoff, sizeof(vhdr), &vhdr);
			if (!vh || !--depth)
				return mac_id ? (v6_vip_mark ? 0 : 2) : 62;
			proto = vh->h_vlan_encapsulated_proto;
			nhoff += sizeof(vhdr);
		}
	}

	if (proto == htons(ETH_P_PPP_SES) && nhoff >= 0) {
		struct {
			struct pppoe_hdr hdr;
			__be16 proto;
		} __packed pppoe, *ph;

		if (skb_mac_header_was_set(skb) && nhoff <= skb_mac_offset(skb))
			nhoff = skb_mac_offset(skb) + ETH_HLEN;
		ph = skb_header_pointer(skb, nhoff, sizeof(pppoe), &pppoe);
		if (ph && ph->hdr.ver == 1 && ph->hdr.type == 1 &&
		    ph->hdr.code == 0) {
			if (ph->proto == htons(PPP_IP)) {
				proto = htons(ETH_P_IP);
				nhoff += sizeof(pppoe);
			} else if (ph->proto == htons(PPP_IPV6)) {
				proto = htons(ETH_P_IPV6);
				nhoff += sizeof(pppoe);
			}
		}
	}

	/* WAN upload (GMAC2, mac_id != 0) */
	if (mac_id) {
		if (v6_vip_mark)
			return 0;

		if (proto == htons(ETH_P_IP) && nhoff >= 0) {
			struct iphdr _iph;
			const struct iphdr *iph;
			enum mtk_eqos_traffic traffic;

			iph = skb_header_pointer(skb, nhoff, sizeof(_iph), &_iph);
			if (iph && iph->version == 4 && iph->ihl >= 5) {
				rcu_read_lock();
				policy = mtk_eqos_ipv4_policy();
				traffic = mtk_eqos_ipv4_classify(policy, iph->saddr);
#if IS_ENABLED(CONFIG_NF_CONNTRACK)
				if (ct && nf_ct_l3num(ct) == NFPROTO_IPV4) {
					const struct nf_conntrack_tuple *orig =
						nf_ct_tuple(ct, IP_CT_DIR_ORIGINAL);
					const struct nf_conntrack_tuple *reply =
						nf_ct_tuple(ct, IP_CT_DIR_REPLY);

					traffic = max(traffic,
						      mtk_eqos_ipv4_classify(policy,
									     orig->src.u3.ip));
					traffic = max(traffic,
						      mtk_eqos_ipv4_classify(policy,
									     reply->src.u3.ip));
				}
#endif
				rcu_read_unlock();

				if (traffic == MTK_EQOS_VIP)
					return 0;
				if (traffic == MTK_EQOS_GAME &&
				    mtk_eqos_ipv4_game_udp(skb, iph, nhoff))
					return 1;
				if (traffic == MTK_EQOS_LIMITED)
					return 31;
			}
		}
		return 2;
	}

	/* Wired LAN egress (GMAC1, mac_id == 0) */
	if (proto != htons(ETH_P_IP) && proto != htons(ETH_P_IPV6))
		return 62;

	if (nhoff < 0)
		return 62;

	if (proto == htons(ETH_P_IP)) {
		struct iphdr _iph;
		const struct iphdr *iph;
		enum mtk_eqos_traffic traffic;
		bool is_local;

		iph = skb_header_pointer(skb, nhoff, sizeof(_iph), &_iph);
		if (!iph || iph->version != 4 || iph->ihl < 5)
			return 62;

		is_local = !v6_vip_mark &&
			   mtk_eqos_ipv4_is_lan(iph->saddr) &&
			   mtk_eqos_ipv4_is_lan(iph->daddr);
#if IS_ENABLED(CONFIG_NF_CONNTRACK)
		if (is_local && ct && nf_ct_l3num(ct) == NFPROTO_IPV4) {
			const struct nf_conntrack_tuple *orig =
				nf_ct_tuple(ct, IP_CT_DIR_ORIGINAL);
			const struct nf_conntrack_tuple *reply =
				nf_ct_tuple(ct, IP_CT_DIR_REPLY);

			if (!mtk_eqos_ipv4_is_lan(orig->src.u3.ip) ||
			    !mtk_eqos_ipv4_is_lan(orig->dst.u3.ip) ||
			    !mtk_eqos_ipv4_is_lan(reply->src.u3.ip) ||
			    !mtk_eqos_ipv4_is_lan(reply->dst.u3.ip))
				is_local = false;
		}
#endif
		if (is_local)
			return 62;

		rcu_read_lock();
		policy = mtk_eqos_ipv4_policy();
		traffic = mtk_eqos_ipv4_classify(policy, iph->daddr);
		rcu_read_unlock();

		if (traffic == MTK_EQOS_LIMITED)
			return 63;
		if (traffic == MTK_EQOS_VIP || v6_vip_mark)
			return 32;
		if (traffic == MTK_EQOS_GAME &&
		    mtk_eqos_ipv4_game_udp(skb, iph, nhoff))
			return 33;
		return 34;
	}

	/* IPv6 wired LAN egress */
	{
		struct ipv6hdr _ip6h;
		const struct ipv6hdr *ip6h;
		u8 _dmac[ETH_ALEN];
		const u8 *dmac;
		bool is_local;

		ip6h = skb_header_pointer(skb, nhoff, sizeof(_ip6h), &_ip6h);
		if (!ip6h)
			return 62;

		is_local = !v6_vip_mark &&
			   mtk_eqos_ipv6_is_local(&ip6h->saddr) &&
			   mtk_eqos_ipv6_is_local(&ip6h->daddr);
#if IS_ENABLED(CONFIG_NF_CONNTRACK)
		if (is_local && ct && nf_ct_l3num(ct) == NFPROTO_IPV6) {
			const struct nf_conntrack_tuple *orig =
				nf_ct_tuple(ct, IP_CT_DIR_ORIGINAL);
			const struct nf_conntrack_tuple *reply =
				nf_ct_tuple(ct, IP_CT_DIR_REPLY);

			if (!mtk_eqos_ipv6_is_local(&orig->src.u3.in6) ||
			    !mtk_eqos_ipv6_is_local(&orig->dst.u3.in6) ||
			    !mtk_eqos_ipv6_is_local(&reply->src.u3.in6) ||
			    !mtk_eqos_ipv6_is_local(&reply->dst.u3.in6))
				is_local = false;
		}
#endif
		if (is_local)
			return 62;

		/* At mtk_tx_map(), skb->data[0..5] is always DMAC even after
		 * MediaTek DSA mtk_tag_xmit() pushes the 4-byte special tag.
		 */
		dmac = skb_header_pointer(skb, 0, ETH_ALEN, _dmac);
		if (v6_vip_mark || (dmac && mtk_eqos_mac_is_vip(dmac)))
			return 32;
		return 34;
	}
}
EXPORT_SYMBOL_GPL(mtk_eqos_select_cpu_tx_qid);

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
			if (len > PAGE_SIZE - 2 ||
			    (len == PAGE_SIZE - 2 && i + 1 < policy->count)) {
				rcu_read_unlock();
				return -EOVERFLOW;
			}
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

/* The proxy reads one committed list per new stream. While disabled, keep
 * existing streams intact and let the datapath suppress their priority. */
static int eqos_get_proxy_devices(char *buf, const struct kernel_param *kp)
{
	if (!mtk_eqos_proxy_vip_enabled())
		return 0; /* EOF, never wait for a sysfs notification */
	return eqos_get_policy(buf, kp);
}

static const struct kernel_param_ops eqos_proxy_ops = {
	.get = eqos_get_proxy_devices,
};
late_param_cb(proxy_devices, &eqos_proxy_ops, NULL, 0400);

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
