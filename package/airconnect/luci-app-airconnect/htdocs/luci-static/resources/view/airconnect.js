'use strict';
'require form';
'require poll';
'require rpc';
'require uci';
'require view';
'require tools.widgets as widgets';

var callServiceList = rpc.declare({
	object: 'service',
	method: 'list',
	params: ['name'],
	reject: true
});

var retireStatusPoll;

function getServiceStatus() {
	return callServiceList('airconnect').then(function (res) {
		if (!res || typeof res !== 'object' || Array.isArray(res))
			throw new Error('Unexpected service status reply');
		var instances = (res.airconnect && res.airconnect.instances) || {};
		return Boolean(
			(instances.airupnp && instances.airupnp.running) ||
			(instances.aircast && instances.aircast.running)
		);
	});
}

function renderStatus(isRunning) {
	var spanTemp = '<em><span style="color:%s"><strong>%s %s</strong></span></em>';
	var renderHTML;
	if (isRunning == null) {
		renderHTML = spanTemp.format('inherit', 'AirConnect', _('Status unavailable'));
	} else if (isRunning) {
		renderHTML = spanTemp.format('green', 'AirConnect', _('RUNNING'));
	} else {
		renderHTML = spanTemp.format('red', 'AirConnect', _('NOT RUNNING'));
	}

	return renderHTML;
}

return view.extend({
	render: function() {
		var m, s, o;

		m = new form.Map('airconnect', _('AirConnect'),
			_('Send audio to UPnP/Sonos/Chromecast players using AirPlay.'));

		s = m.section(form.TypedSection);
		s.anonymous = true;
		s.render = function () {
			if (retireStatusPoll)
				retireStatusPoll();

			var status = E('p', { 'id': 'service_status' }, _('Collecting data...'));
			var retired = false;
			var reading = false;
			var unavailable = false;

			function isCurrent() {
				return !retired && document.body.contains(status);
			}

			function refresh() {
				if (!isCurrent() || reading)
					return;
				reading = true;
				var started = Date.now();
				return getServiceStatus().then(function (running) {
					if (!isCurrent())
						return;
					if (unavailable)
						console.debug('airconnect status recovered', { elapsedMs: Date.now() - started });
					unavailable = false;
					status.innerHTML = renderStatus(running);
				}, function () {
					if (!isCurrent())
						return;
					if (!unavailable)
						console.debug('airconnect status unavailable', { elapsedMs: Date.now() - started });
					unavailable = true;
					status.innerHTML = renderStatus(null);
				}).finally(function () {
					reading = false;
				});
			}

			function retire() {
				retired = true;
				lifecycle.disconnect();
				poll.remove(refresh);
				if (retireStatusPoll === retire)
					retireStatusPoll = null;
			}

			var lifecycle = new MutationObserver(function (records) {
				if (isCurrent())
					return;
				for (var record of records) {
					for (var node of record.removedNodes) {
						if (node.contains(status)) {
							retire();
							return;
						}
					}
				}
			});
			lifecycle.observe(document.body, { childList: true, subtree: true });
			retireStatusPoll = retire;
			poll.add(refresh);

			return E('div', { class: 'cbi-section', id: 'status_bar' }, [ status ]);
		}

		s = m.section(form.NamedSection, 'config', 'airconnect');

		o = s.option(form.Flag, 'enabled', _('Enabled'));
		o.default = o.disabled;
		o.rmempty = false;

		o = s.option(widgets.DeviceSelect, 'interface',
			_('Bind interface'));
		o.filter = function(section_id, value) {
			var dev = this.devices.filter(function(dev) { return dev.getName() == value })[0];
			var excludeDevice = ['docker', 'dummy', 'radio', 'sit', 'teql', 'veth', 'ztly'];
			return (dev && dev.getName() != null && !excludeDevice.some(prefix => dev.getName().startsWith(prefix)));
		}
		o.rmempty = false;

		o = s.option(form.Flag, 'airupnp', _('UPnP/Sonos'), _('Enable UPnP/Sonos Device Support'));
		o.default = o.disabled;
		o.rmempty = false;

		o = s.option(form.Flag, 'aircast', _('Chromecast'), _('Enable Chromecast Device Support'));
		o.default = o.disabled;
		o.rmempty = false;

		return m.render();
	}
});
