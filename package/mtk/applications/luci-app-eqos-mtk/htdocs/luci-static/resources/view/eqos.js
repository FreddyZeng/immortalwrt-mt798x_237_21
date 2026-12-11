'use strict';
'require form';
'require network';
'require uci';
'require view';

return view.extend({
	load: function() {
		return Promise.all([
			uci.load('eqos'),
			network.getHostHints()
		]);
	},

	render: function(data) {
		var m, s, o;

		m = new form.Map('eqos', _('EQoS'),
			_('Hardware-accelerated QoS service (Compatible with MediaTek HNAT + CAKE 4-level priority: VIP SP > 109 Game UDP SP > WRR Fair Queue > Rate-Limited CS1).'));

		s = m.section(form.NamedSection, 'config', 'eqos');

		o = s.option(form.Flag, 'enabled', _('Enable'));
		o.default = o.disabled;
		o.rmempty = false;

		o = s.option(form.Value, 'interface', _('Multi-WAN load balance (IPv4)'),
			_('Comma-separated WAN interface names (up to 15, indexed 0-14; e.g. pppoe-wan,eth1). Set distinct gateway metrics first. Leave blank to disable and follow system routing / mwan3.'));
		o.placeholder = 'pppoe-wan,eth1';
		o.rmempty = true;

		o = s.option(form.Flag, 'ipv6enabled', _('IPv6 hardware QoS'),
			_('Apply MAC-based IPv6 HNAT QoS (VIP MAC / WRR / rate-limit). Multi-WAN load balance above applies to IPv4 only.'));
		o.default = o.disabled;
		o.rmempty = false;

		o = s.option(form.Flag, 'smarthqos', _('Smart hardware fair queue (WRR)'),
			_('Automatically hash DHCP hosts into 28 hardware WRR slots (Q2-Q29 / Q34-Q61) for per-device fairness. Fully compatible with VIP, 109 Game UDP, and fixed rate limits.'));
		o.default = o.disabled;
		o.rmempty = false;

		o = s.option(form.Flag, 'lan_tc_enabled', _('Proxy / soft-path rate limit (br-lan TC)'),
			_('Enable independent TC soft rate limiting on br-lan for rate-limited devices, covering SSR+ proxy and non-HNAT software paths (Mode A: direct traffic stays on hardware Q31/Q63 while proxy traffic is shaped independently on br-lan; skipped when no devices are rate-limited, and automatically bypasses LAN-to-LAN and VIP/regular devices).'));
		o.default = o.enabled;
		o.rmempty = false;

		o = s.option(form.Value, 'download', _('Download speed (Mbit/s)'),
			_('Total download bandwidth cap (100% for WRR sch3 regular/rate-limited queues; VIP SP Q32 capped at 80%, 109 Game UDP SP Q33 capped at 10% with a 5 Mbit/s floor to prevent starving normal devices; CAKE Tin 7 elastic priority threshold 80%).'));
		o.datatype = 'and(uinteger,min(1))';
		o.rmempty = false;

		o = s.option(form.Value, 'upload', _('Upload speed (Mbit/s)'),
			_('Total upload bandwidth cap (100% for WRR sch2 regular/rate-limited queues; VIP SP Q0 capped at 80%, 109 Game UDP SP Q1 capped at 10% with a 5 Mbit/s floor to prevent starving normal devices; CAKE Tin 7 elastic priority threshold 80%).'));
		o.datatype = 'and(uinteger,min(1))';
		o.rmempty = false;

		o = s.option(form.Value, 'game_udp_exclude_ports', _('109 Game UDP excluded ports'),
			_('UDP ports excluded from 192.168.109.0/24 Game SP queue (Q1/Q33) and demoted to WRR (e.g. QUIC/HTTP3). Space- or comma-separated; leave blank to exclude none.'));
		o.placeholder = '443 80';
		o.rmempty = true;
		o.cfgvalue = function(section_id) {
			var val = uci.get('eqos', section_id, 'game_udp_exclude_ports');
			if (val == null)
				return '443 80';
			return (String(val).trim().toLowerCase() === 'none') ? '' : val;
		};
		o.validate = function(section_id, value) {
			var v = (value || '').trim();
			if (!v)
				return true;
			var parts = v.split(/[\s,]+/);
			for (var i = 0; i < parts.length; i++) {
				if (!/^\d+$/.test(parts[i]))
					return _('Expecting space- or comma-separated port numbers (1-65535)');
				var port = parseInt(parts[i], 10);
				if (port < 1 || port > 65535)
					return _('Expecting space- or comma-separated port numbers (1-65535)');
			}
			return true;
		};
		o.write = function(section_id, formvalue) {
			var v = (formvalue || '').trim();
			uci.set('eqos', section_id, 'game_udp_exclude_ports', v || 'none');
		};
		o.remove = function(section_id) {
			uci.set('eqos', section_id, 'game_udp_exclude_ports', 'none');
		};

		s = m.section(form.TableSection, 'device',
			_('Per-device VIP, rate limit and WAN binding (HNAT QoS)'),
			_('Priority order: (1) Explicit VIP (comment = vip or 64, case-insensitive) -> SP Q0/Q32 (80% cap) & CAKE Tin 7 (80% elastic threshold); (2) Explicit rate limit (rate > 0, overrides static VIP & 109) -> shared hardware Q31/Q63 for direct traffic (max rate per direction) plus independent per-IP br-lan TC shaping for proxy/soft-path traffic when enabled (0 = unlimited on that direction); (3) Built-in static VIP 192.168.110-119.10-39 -> SP Q0/Q32; (4) Built-in 192.168.109.0/24 Game UDP -> SP Q1/Q33 (10% cap, min 5 Mbit/s). Unit for per-device limits is kbit/s (0 = unlimited).'));
		s.addremove = true;
		s.anonymous = true;
		s.sortable = true;

		o = s.option(form.Flag, 'enabled', _('Enable'));
		o.default = o.enabled;

		var hosts = data[1]?.hosts || {};
		o = s.option(form.Value, 'ip', _('IPv4 address'));
		o.datatype = 'ip4addr';
		for (var i of Object.entries(hosts))
			for (var v in (i[1]?.ipaddrs || {}))
				if (i[1].ipaddrs[v]) {
					var ip_addr = i[1].ipaddrs[v], ip_host = i[1].name;
					o.value(ip_addr, ip_host ? String.format('%s (%s)', ip_host, ip_addr) : ip_addr);
				}
		o.rmempty = true;

		o = s.option(form.Value, 'mac', _('MAC address (IPv6 / VIP MAC)'));
		o.datatype = 'macaddr';
		Object.keys(hosts).forEach(function(mac) {
			var hint = hosts[mac].name || L.toArray(hosts[mac].ipaddrs || hosts[mac].ipv4)[0];
			o.value(mac, hint ? '%s (%s)'.format(mac, hint) : mac);
		});
		o.rmempty = true;

		o = s.option(form.Value, 'download', _('Download speed (kbit/s)'));
		o.datatype = 'and(uinteger,min(0))';
		o.default = '0';
		o.placeholder = '0';
		o.rmempty = true;

		o = s.option(form.Value, 'upload', _('Upload speed (kbit/s)'));
		o.datatype = 'and(uinteger,min(0))';
		o.default = '0';
		o.placeholder = '0';
		o.rmempty = true;

		o = s.option(form.Value, 'comment', _('Comment / VIP (vip or 64)'));
		o.placeholder = 'vip / 64 / ...';
		o.rmempty = true;

		o = s.option(form.Value, 'interfacename', _('WAN index (0-14, optional)'));
		o.datatype = 'and(uinteger,range(0,14))';
		o.placeholder = '0-14';
		o.rmempty = true;

		return m.render();
	}
});
