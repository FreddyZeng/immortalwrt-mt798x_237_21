'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const source = fs.readFileSync(process.env.TURBOACC_SOURCE || path.join(
	__dirname, '../package/mtk/applications/luci-app-turboacc-mtk/htdocs/luci-static/resources/view/turboacc.js'), 'utf8');
const features = { hasMEDIATEKHNAT: true, hasTCPCCA: 'reno cubic' };

class Element {
	constructor(tag, attrs, children) {
		this.tag = tag;
		this.attrs = attrs;
		this.children = [];
		this.html = '';
		[].concat(children || []).forEach(child => this.appendChild(child));
	}

	appendChild(child) {
		if (child instanceof Element)
			child.parentNode = this;
		this.children.push(child);
		this.notifyMutation([], [child]);
		return child;
	}

	removeChild(child) {
		assert.equal(child.parentNode, this);
		this.children.splice(this.children.indexOf(child), 1);
		child.parentNode = null;
		this.notifyMutation([child], []);
	}

	notifyMutation(removedNodes, addedNodes) {
		for (let node = this; node; node = node.parentNode) {
			for (const observer of node.observers || [])
				observer.notify({ removedNodes, addedNodes });
		}
	}

	contains(child) {
		return this === child || this.children.some(node => node instanceof Element && node.contains(child));
	}

	querySelector(query) {
		const id = query.slice(1);
		if (this.attrs.id === id)
			return this;
		for (const child of this.children) {
			const result = child instanceof Element && child.querySelector(query);
			if (result)
				return result;
		}
		return null;
	}

	set innerHTML(value) {
		this.html = value;
		for (const child of this.children.slice())
			if (child instanceof Element)
				this.removeChild(child);
			else
				this.children.splice(this.children.indexOf(child), 1);
	}

	get innerHTML() {
		return this.html || this.children.map(child => child instanceof Element ? child.innerHTML : child).join('');
	}
}

class MockMutationObserver {
	constructor(callback) {
		this.callback = callback;
		this.records = [];
	}

	observe(target, options) {
		assert.deepEqual({ ...options }, { childList: true, subtree: true });
		this.target = target;
		target.observers ||= new Set();
		target.observers.add(this);
	}

	notify(record) {
		if (!this.records.length)
			queueMicrotask(() => {
				const records = this.records.splice(0);
				if (records.length)
					this.callback(records);
			});
		this.records.push(record);
	}

	disconnect() {
		this.target.observers.delete(this);
		this.records = [];
	}
}

function ppe(count, bound = 10) {
	const stats = { PPE_NUM: String(count) };
	for (let i = 0; i < count; i++) {
		stats['BIND_PPE' + i] = String(bound + i);
		stats['ALL_PPE' + i] = '100';
	}
	return stats;
}

function deferred() {
	let resolve;
	const promise = new Promise(done => { resolve = done; });
	return { promise, resolve };
}

function fixture() {
	const body = new Element('body', {});
	const callbacks = new Map();
	const polls = {
		get size() { return callbacks.size; },
		get(interval) { return Array.from(callbacks).reverse().find(entry => entry[1] === interval)?.[0]; }
	};
	const maps = [];
	const logs = [];
	const handlers = {
		getSystemFeatures: () => features,
		getMTKPPEStat: () => ppe(1),
		getFastPathStat: () => ({ type: 'MediaTek HNAT' }),
		getFullConeStat: () => ({}),
		getTCPCCAStat: () => ({ type: 'CUBIC' })
	};
	class FormMap {
		constructor() {
			this.sections = [];
			this.options = {};
			maps.push(this);
		}
		section() {
			const section = { option: (_, name) => this.options[name] = {
				values: [], value(key) { this.values.push(key); }, depends() {}
			} };
			this.sections.push(section);
			return section;
		}
		render() {
			return this.sections[0].render();
		}
		save() {
			this.saved = true;
		}
	}
	const ctx = vm.createContext({
		E: (tag, attrs, children) => new Element(tag, attrs, children),
		MutationObserver: MockMutationObserver,
		document: { body, getElementById: id => body.querySelector('#' + id) },
		form: { Map: FormMap },
		fs: {},
		poll: {
			add(fn, interval) { callbacks.set(fn, interval || 'service'); },
			remove(fn) { callbacks.delete(fn); }
		},
		rpc: { declare: ({ method }) => () => Promise.resolve().then(handlers[method]) },
		uci: {
			load: () => Promise.resolve(),
			get: (_, __, option) => ({ tcpcca: 'bbr', fastpath: 'mediatek_hnat' })[option]
		},
		L: { resolveDefault: (promise, fallback) => Promise.resolve(promise).catch(() => fallback) },
		view: { extend: value => value },
		_: value => value,
		console: { debug: (...args) => logs.push(args.join(' ')) }
	});
	vm.runInContext("String.prototype.format = function(...values) { return this.replace(/%[.0-9]*[sdf%]/g, key => key === '%%' ? '%' : values.shift()); };", ctx);
	const view = vm.runInContext('(function() {\n' + source + '\n})()', ctx);
	return {
		view, handlers, polls, maps, logs, body,
		mount(node) { body.appendChild(node); return node; },
		find(id) { return body.querySelector('#' + id); },
		async open() { return this.mount(await view.render(await view.load())); }
	};
}

test('a deferred status reply cannot write into a replacement page', async () => {
	const f = fixture();
	const oldPage = await f.open();
	const previous = deferred();
	f.handlers.getFastPathStat = () => previous.promise;
	const oldPoll = f.polls.get('service');
	const pending = oldPoll();
	await Promise.resolve();
	f.body.removeChild(oldPage);
	f.handlers.getFastPathStat = () => ({ type: 'Current engine' });
	await f.open();
	await f.polls.get('service')();
	previous.resolve({ type: 'Old engine' });
	await pending;
	assert.match(f.find('fastpath_state').innerHTML, /Current engine/);
	assert.doesNotMatch(oldPage.querySelector('#fastpath_state').innerHTML, /Old engine/);
	assert.equal(f.polls.size, 2);
});

test('a deferred reply on navigation away retires both polls', async () => {
	const f = fixture();
	const page = await f.open();
	const previous = deferred();
	f.handlers.getFastPathStat = () => previous.promise;
	const pending = f.polls.get('service')();
	await Promise.resolve();
	f.body.removeChild(page);
	previous.resolve({ type: 'Old engine' });
	await pending;
	assert.equal(f.polls.size, 0);
	assert.equal(f.logs.filter(line => line.includes('retired')).length, 1);
});

test('the immediate poll before mounting is ignored, then reset retires its old callbacks', async () => {
	const f = fixture();
	const first = await f.view.render(await f.view.load());
	let calls = 0;
	f.handlers.getFastPathStat = () => {
		calls++;
		return { type: 'Current engine' };
	};
	await f.polls.get('service')();
	assert.equal(calls, 0);
	assert.equal(f.polls.size, 2);
	f.mount(first);
	const later = deferred();
	f.handlers.getFastPathStat = () => later.promise;
	const previousPoll = f.polls.get('service');
	const pending = previousPoll();
	await Promise.resolve();

	const replacement = f.maps[0].sections[0].render();
	f.body.removeChild(first);
	f.mount(replacement);
	later.resolve({ type: 'Old engine' });
	await pending;
	assert.equal(f.polls.size, 2);
	assert.match(f.find('fastpath_state').innerHTML, /Collecting data/);
	assert.ok(f.logs.some(line => line.includes('rerender')));
});

test('mount and detach in one task retire polling before any tick sees the page', async () => {
	const f = fixture();
	const page = await f.view.render(await f.view.load());
	await f.polls.get('service')();
	assert.equal(f.polls.size, 2);
	f.mount(page);
	f.body.removeChild(page);
	await Promise.resolve();
	assert.equal(f.polls.size, 0);
	assert.equal(f.body.observers.size, 0);
	assert.equal(f.logs.filter(line => line.includes('retired')).length, 1);
});

test('a deferred PPE reply cannot affect the replacement page', async () => {
	const f = fixture();
	const oldPage = await f.open();
	const previous = deferred();
	f.handlers.getMTKPPEStat = () => previous.promise;
	const pending = f.polls.get(3)();
	await Promise.resolve();
	f.body.removeChild(oldPage);
	f.handlers.getMTKPPEStat = () => ppe(1, 41);
	await f.open();
	previous.resolve(ppe(2, 7));
	await pending;
	assert.match(f.find('ppe0_entry').children[0].attrs.title, /41 \/ 100/);
	assert.equal(f.find('ppe1_entry'), null);
	assert.equal(f.polls.size, 2);
});

test('PPE rows grow and shrink on valid snapshots', async () => {
	const f = fixture();
	await f.open();
	assert.ok(f.find('ppe0_entry'));
	assert.equal(f.find('ppe1_entry'), null);
	f.handlers.getMTKPPEStat = () => ppe(2, 31);
	await f.polls.get(3)();
	assert.match(f.find('ppe1_entry').children[0].attrs.title, /32 \/ 100/);
	f.handlers.getMTKPPEStat = () => ppe(0);
	await f.polls.get(3)();
	assert.equal(f.find('ppe0_entry'), null);
	assert.equal(f.find('ppe1_entry'), null);
	assert.ok(f.find('fastpath_state'));
});

test('PPE failures preserve the last snapshot and the next valid poll recovers', async () => {
	const f = fixture();
	f.handlers.getMTKPPEStat = () => Promise.reject(new Error('transport down'));
	await f.open();
	assert.equal(f.find('ppe0_entry'), null);
	f.handlers.getMTKPPEStat = () => ppe(2, 31);
	await f.polls.get(3)();
	const previous = f.find('ppe1_entry').children[0].attrs.title;
	f.handlers.getMTKPPEStat = () => ({ PPE_NUM: '2', BIND_PPE0: '2', ALL_PPE0: '100' });
	await f.polls.get(3)();
	await f.polls.get(3)();
	assert.match(f.find('ppe0_entry').children[0].attrs.title, /31 \/ 100/);
	assert.equal(f.find('ppe1_entry').children[0].attrs.title, previous);
	f.handlers.getMTKPPEStat = () => ppe(1, 7);
	await f.polls.get(3)();
	assert.match(f.find('ppe0_entry').children[0].attrs.title, /7 \/ 100/);
	assert.equal(f.find('ppe1_entry'), null);
	assert.equal(f.logs.filter(line => line.includes('ppe') && line.includes('unavailable')).length, 2);
	assert.equal(f.logs.filter(line => line.includes('ppe') && line.includes('recovered')).length, 2);
});

test('a failed capability request retries once before rendering supported CCA choices', async () => {
	const f = fixture();
	let attempts = 0;
	f.handlers.getSystemFeatures = () => {
		if (++attempts === 1)
			throw new Error('transient');
		return { ...features, hasTCPCCA: ' reno  cubic\t bbr ' };
	};
	await f.open();
	assert.equal(attempts, 2);
	assert.deepEqual(f.maps[0].options.tcpcca.values, ['bbr', 'cubic', 'reno']);
	assert.ok(f.logs.some(line => line.includes('capabilities') && line.includes('recovered')));
});

test('two failed capability reads keep the configured values and prevent a blind write', async () => {
	const f = fixture();
	f.handlers.getSystemFeatures = () => ({ hasTCPCCA: null });
	await f.open();
	const map = f.maps[0];
	assert.ok(f.find('fastpath_state'));
	assert.equal(map.readonly, true);
	assert.ok(map.options.fastpath.values.includes('mediatek_hnat'));
	assert.deepEqual(map.options.tcpcca.values, ['bbr']);
	await assert.rejects(Promise.resolve().then(() => map.save()), /Unable to read acceleration capabilities/);
	assert.equal(map.saved, undefined);
});

test('an RPC failure keeps the last reading until a real disabled result', async () => {
	const f = fixture();
	await f.open();
	const refresh = f.polls.get('service');
	await refresh();
	f.handlers.getFastPathStat = () => Promise.reject(new Error('unavailable'));
	for (let i = 0; i < 2; i++) {
		await refresh();
		assert.match(f.find('fastpath_state').innerHTML, /MediaTek HNAT/);
	}
	f.handlers.getFastPathStat = () => ({});
	await refresh();
	assert.match(f.find('fastpath_state').innerHTML, /Disabled/);
});
