/* Copyright (C) 2022 ImmortalWrt.org */

'use strict';
'require form';
'require poll';
'require rpc';
'require uci';
'require view';

var getSystemFeatures = rpc.declare({
	object: 'luci.turboacc',
	method: 'getSystemFeatures',
	reject: true,
	expect: { '': {} }
});

var getFastPathStat = rpc.declare({
	object: 'luci.turboacc',
	method: 'getFastPathStat',
	reject: true,
	expect: { '': {} }
});

var getFullConeStat = rpc.declare({
	object: 'luci.turboacc',
	method: 'getFullConeStat',
	reject: true,
	expect: { '': {} }
});

var getTCPCCAStat = rpc.declare({
	object: 'luci.turboacc',
	method: 'getTCPCCAStat',
	reject: true,
	expect: { '': {} }
});

var getMTKPPEStat = rpc.declare({
	object: 'luci.turboacc',
	method: 'getMTKPPEStat',
	reject: true,
	expect: { '': {} }
});

function getServiceStatus() {
	return Promise.all([
		L.resolveDefault(getFastPathStat(), null),
		L.resolveDefault(getFullConeStat(), null),
		L.resolveDefault(getTCPCCAStat(), null)
	]);
}

function debugStatus(event, details) {
	if (typeof console !== 'undefined' && typeof console.debug === 'function')
		console.debug('turboacc ' + event, details || '');
}

function readSystemFeatures(attempt) {
	var started = Date.now();

	return Promise.resolve().then(getSystemFeatures).catch(function () {
		return null;
	}).then(function (features) {
		if (features && typeof features.hasTCPCCA === 'string' && features.hasTCPCCA.trim()) {
			if (attempt > 1)
				debugStatus('capabilities recovered', { attempt: attempt, elapsedMs: Date.now() - started });
			return features;
		}

		debugStatus('capabilities unavailable', { attempt: attempt, elapsedMs: Date.now() - started });
		return attempt < 2 ? readSystemFeatures(attempt + 1) : null;
	});
}

function readPPEStats() {
	return Promise.resolve().then(getMTKPPEStat).catch(function () {
		return null;
	});
}

// The N60 driver exports a maximum of two PPEs. Apply a snapshot only
// after all of its rows have been validated.
function ppeCount(stats) {
	if (!stats || !/^[0-2]$/.test(stats.PPE_NUM))
		return null;

	var count = Number(stats.PPE_NUM);
	for (var i = 0; i < count; i++) {
		var bound = stats['BIND_PPE' + i];
		var total = stats['ALL_PPE' + i];
		if (!/^\d+$/.test(bound) || !/^\d+$/.test(total) || Number(bound) > Number(total))
			return null;
	}
	return count;
}

function progressbar(value, max, byte) {
	var vn = parseInt(value) || 0,
		mn = parseInt(max) || 100,
		fv = byte ? String.format('%1024.2mB', value) : value,
		fm = byte ? String.format('%1024.2mB', max) : max,
		pc = Math.floor((100 / mn) * vn);

	return E('div', {
		'class': 'cbi-progressbar',
		'title': '%s / %s (%d%%)'.format(fv, fm, pc)
	}, E('div', { 'style': 'width:%.2f%%'.format(pc) }));
}

function renderStatus(stats) {
	var spanTemp = '<em><span style="color:%s"><strong>%s</strong></span></em>';
	var renderHTML = [];
	for (var stat of stats)
		if (stat == null) {
			renderHTML.push(null);
		} else if (stat.type) {
			if (stat.type.includes(' / ')) {
				var types = stat.type.split(' / ');
				var inner = spanTemp.format('green', types[0]);
				for (var i of types.slice(1))
					inner += spanTemp.format('none', ' / ') + spanTemp.format('red', i);
				renderHTML.push(inner);
			} else
				renderHTML.push(spanTemp.format('green', stat.type));
		} else
			renderHTML.push(spanTemp.format('red', _('Disabled')));
	return renderHTML;
}

return view.extend({
	load: function() {
		return Promise.all([
			uci.load('turboacc'),
			readSystemFeatures(1),
			readPPEStats()
		]);
	},

	render: function(data) {
		var m, s, o;
		var capabilitiesReady = data[1] != null;
		var features = data[1] || {};
		var retireStatusPoll = null;
		var ppe_stats = data[2];

		m = new form.Map('turboacc', _('TurboACC settings'),
			_('Open source flow offloading engine (fast path or hardware NAT).'));

		if (!capabilitiesReady) {
			m.readonly = true;
			m.save = function () {
				return Promise.reject(new Error(_('Unable to read acceleration capabilities. Reload the page to retry.')));
			};
		}

		s = m.section(form.TypedSection);
		s.anonymous = true;
		s.render = function () {
			if (retireStatusPoll)
				retireStatusPoll('rerender');

			var acc_status = E('table', { 'class': 'table', 'width': '100%', 'cellspacing': '10' }, [
				E('tr', {}, [
					E('td', { 'width': '33%' }, _('FastPath Engine')),
					E('td', { 'id': 'fastpath_state' }, E('em', {}, _('Collecting data...')))
				]),
				E('tr', {}, [
					E('td', { 'width': '33%' }, _('Full Cone NAT')),
					E('td', { 'id': 'fullcone_state' }, E('em', {}, _('Collecting data...')))
				]),
				E('tr', {}, [
					E('td', { 'width': '33%' }, _('TCP CCA')),
					E('td', { 'id': 'tcpcca_state' }, E('em', {}, _('Collecting data...')))
				])
			]);

			var missing = [];
			var mounted = false;
			var retired = false;
			var ppeRows = [];
			var ppeUnavailable = false;
			var tds = [ 'fastpath_state', 'fullcone_state', 'tcpcca_state' ].map(function (id) {
				return acc_status.querySelector('#' + id);
			});

			function retire(reason) {
				if (retired)
					return;
				retired = true;
				lifecycle.disconnect();
				poll.remove(refreshStatus);
				poll.remove(refreshPPE);
				debugStatus('poll retired', reason);
			}

			function isCurrent() {
				if (retired)
					return false;
				if (document.body.contains(acc_status)) {
					mounted = true;
					return true;
				}
				if (mounted)
					retire('detached');
				return false;
			}

			function refreshStatus() {
				if (!isCurrent())
					return;
				return getServiceStatus().then(function (response) {
					if (!isCurrent())
						return;
					var stats = renderStatus(response);
					tds.forEach(function (cell, i) {
						if (stats[i] == null) {
							if (!missing[i])
								debugStatus('status unavailable', { index: i });
							missing[i] = true;
							return;
						}
						if (missing[i])
							debugStatus('status recovered', { index: i });
						missing[i] = false;
						cell.innerHTML = stats[i];
					});
				});
			}

			function showPPE(stats, elapsedMs) {
				var count = ppeCount(stats);
				if (count == null) {
					if (!ppeUnavailable)
						debugStatus('ppe unavailable', { elapsedMs: elapsedMs });
					ppeUnavailable = true;
					return;
				}
				if (ppeUnavailable) {
					debugStatus('ppe recovered', { elapsedMs: elapsedMs });
					ppeUnavailable = false;
				}
				if (ppeRows.length !== count)
					debugStatus('ppe row count changed', { from: ppeRows.length, to: count });
				while (ppeRows.length > count)
					acc_status.removeChild(ppeRows.pop());
				for (var i = 0; i < count; i++) {
					var bar = progressbar(stats['BIND_PPE' + i], stats['ALL_PPE' + i]);
					if (i >= ppeRows.length) {
						var row = E('tr', {}, [
							E('td', { 'width': '33%' }, 'PPE' + i + ' ' + _('Bind Entrys')),
							E('td', { 'id': 'ppe' + i + '_entry' }, bar)
						]);
						ppeRows.push(acc_status.appendChild(row));
					} else {
						var cell = ppeRows[i].querySelector('#ppe' + i + '_entry');
						cell.innerHTML = '';
						cell.appendChild(bar);
					}
				}
			}

			function refreshPPE() {
				if (!isCurrent())
					return;
				var started = Date.now();
				return readPPEStats().then(function (stats) {
					if (isCurrent())
						showPPE(stats, Date.now() - started);
				});
			}

			// A view can mount and detach between ticks. The removal records
			// cover that interval without interpreting an initial detached
			// render as navigation away.
			var lifecycle = new MutationObserver(function (records) {
				if (isCurrent() || retired)
					return;

				for (var record of records) {
					for (var node of record.removedNodes) {
						if (node.contains(acc_status)) {
							retire('detached');
							return;
						}
					}
				}
			});
			lifecycle.observe(document.body, { childList: true, subtree: true });
			retireStatusPoll = retire;
			showPPE(ppe_stats, 0);
			poll.add(refreshStatus);
			poll.add(refreshPPE, 3);

			return E('fieldset', { 'class': 'cbi-section' }, [
				E('legend', {}, _('Acceleration Status')),
				acc_status
			]);
		}

		/* Mark user edited */
		s = m.section(form.NamedSection, 'global', 'turboacc');
		o = s.option(form.HiddenValue, 'set');
		o.load = (/* ... */) => { return 1 };
		o.readonly = true;
		o.rmempty = false;

		s = m.section(form.NamedSection, 'config', 'turboacc');

		o = s.option(form.ListValue, 'fastpath', _('Fastpath engine'),
			_('The offloading engine for routing/NAT.'));
		o.value('disabled', _('Disable'));
		if (features.hasFLOWOFFLOADING)
			o.value('flow_offloading', _('Flow offloading'));
		if (features.hasFASTCLASSIFIER)
			o.value('fast_classifier', _('Fast classifier'));
		if (features.hasSHORTCUTFECM)
			o.value('shortcut_fe_cm', _('SFE connection manager'));
		if (features.hasMEDIATEKHNAT)
			o.value('mediatek_hnat', _('MediaTek HNAT'));
		if (!capabilitiesReady) {
			var configuredFastPath = uci.get('turboacc', 'config', 'fastpath');
			if (configuredFastPath && configuredFastPath !== 'disabled')
				o.value(configuredFastPath);
		}
		o.default = 'disabled';
		o.rmempty = false;
		o.onchange = function(ev, section_id, value) {
			var desc = ev.target.nextElementSibling;
			if (value === 'flow_offloading')
				desc.innerHTML = _('Software based offloading for routing/NAT.');
			else if (value === 'fast_classifier')
				desc.innerHTML = _('Fast classifier connection manager for the shortcut forwarding engine.');
			else if (value === 'shortcut_fe_cm')
				desc.innerHTML = _('Simple connection manager for the shortcut forwarding engine.');
			else if (value === 'mediatek_hnat')
				desc.innerHTML = _('MediaTek\'s open source hardware offloading engine.');
			else
				desc.innerHTML = _('The offloading engine for routing/NAT.');
		}

		o = s.option(form.Flag, 'fastpath_fo_hw', _('Hardware flow offloading'),
			_('Requires hardware NAT support. Implemented at least for mt7621.'));
		o.default = o.disabled;
		o.rmempty = false;
		o.depends('fastpath', 'flow_offloading');

		o = s.option(form.Flag, 'fastpath_fc_br', _('Bridge Acceleration'),
			_('Enable bridge acceleration (may be functional conflict with bridge-mode VPN server).'));
		o.default = o.disabled;
		o.rmempty = false;
		o.depends('fastpath', 'fast_classifier');

		if (features.hasIPV6) {
			o = s.option(form.Flag, 'fastpath_fc_ipv6', _('IPv6 acceleration'),
				_('Enable IPv6 Acceleration.'));
			o.default = o.disabled;
			o.rmempty = false;
			o.depends('fastpath', 'fast_classifier');
		}

		o = s.option(form.Flag, 'fastpath_mh_eth_hnat', _('Enable ethernet HNAT'),
			_('Enable hardware offloading for wired connections.'));
		o.default = o.enabled;
		o.rmempty = false;
		o.depends('fastpath', 'mediatek_hnat');

		o = s.option(form.Flag, 'fastpath_mh_eth_hnat_v6', _('Enable ethernet IPv6 HNAT'),
			_('Enable hardware offloading for wired IPv6 connections.'));
		o.default = o.enabled;
		o.rmempty = false;
		o.depends('fastpath_mh_eth_hnat', '1');
		
		o = s.option(form.Flag, 'fastpath_mh_eth_hnat_macvlan', _('Enable ethernet HNAT for MACVLAN WAN device'),
			_('Enable hardware offloading for macvlan.'));
		o.default = o.disabled;
		o.rmempty = false;
		o.depends('fastpath_mh_eth_hnat', '1');
		
		o = s.option(form.Value, 'fastpath_mh_eth_hnat_bind_rate', _('HNAT bind rate threshold (pps)'),
			_('The smaller the threshold, the easier it is for the connection to be accelerated.'));
		o.optional = true;
		o.datatype = 'range(1,30)';
		o.placeholder = 30;
		o.depends('fastpath_mh_eth_hnat', '1');

		o = s.option(form.ListValue, 'fastpath_mh_eth_hnat_ppenum', _('Number of HNAT PPE'),
			_('Apply this setting after reboot.'));
		o.rmempty = false;
		o.value(1);
		o.value(2);
		o.default = 2;
		o.depends('fastpath_mh_eth_hnat', '1');

		o = s.option(form.ListValue, 'fullcone', _('Full cone NAT'),
			_('Full cone NAT (NAT1) can improve gaming performance effectively.'));
		o.value('0', _('Disable'))
		o.value('2', _('Boardcom_FULLCONE_NAT'));
		o.default = '0';
		o.rmempty = false;

		o = s.option(form.ListValue, 'tcpcca', _('TCP CCA'),
			_('TCP congestion control algorithm.'));
		var algorithms = capabilitiesReady ? features.hasTCPCCA.trim().split(/\s+/).sort() :
			[ uci.get('turboacc', 'config', 'tcpcca') || 'cubic' ];
		for (var i of algorithms)
			o.value(i);
		o.default = 'cubic';
		o.rmempty = false;

		return Promise.resolve().then(function () {
			return m.render();
		}).catch(function (error) {
			if (retireStatusPoll)
				retireStatusPoll('render failed');
			throw error;
		});
	}
});
