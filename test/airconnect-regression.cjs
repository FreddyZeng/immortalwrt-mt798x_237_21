'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const test = require('node:test');
const vm = require('node:vm');

const source = fs.readFileSync(process.env.AIRCONNECT_SOURCE || require('node:path').join(__dirname,
	'../package/airconnect/luci-app-airconnect/htdocs/luci-static/resources/view/airconnect.js'), 'utf8');

function fixture() {
	const callbacks = new Set();
	const requests = [];
	const statuses = [];
	const declarations = [];
	const body = { contains: node => node.mounted };
	const observers = new Set();
	const scope = {
		view: { extend: value => value },
		poll: { add: cb => callbacks.add(cb), remove: cb => callbacks.delete(cb) },
		rpc: { declare: opts => {
			declarations.push(opts);
			return () => new Promise((resolve, reject) => requests.push({
				resolve(payload) {
					const fallback = opts.expect && opts.expect[''];
					// LuCI rpc.js applies the fallback before resolving the call.
					if (fallback && Object.prototype.toString.call(payload) !== Object.prototype.toString.call(fallback))
						payload = fallback;
					resolve(payload);
				},
				reject
			}));
		} },
		form: { Map: class {
			constructor() { this.sections = []; }
			section() {
				const entry = { option: () => ({ value() {}, depends() {} }) };
				this.sections.push(entry);
				return entry;
			}
			render() { return this.sections[0].render(); }
		} },
		widgets: {},
		document: { body, getElementById: () => statuses.at(-1) },
		MutationObserver: class {
			constructor(cb) { this.cb = cb; }
			observe() { observers.add(this); }
			disconnect() { observers.delete(this); }
		},
		E: (tag, attrs, children) => {
			const el = { attrs, children, contains: node => [].concat(children).includes(node) };
			if (tag === 'p')
				statuses.push(el);
			return el;
		},
		L: { resolveDefault: (promise, fallback) => Promise.resolve(promise).catch(() => fallback) },
		_: text => text,
		console: { debug() {} }
	};
	vm.createContext(scope);
	vm.runInContext('String.prototype.format = function (...args) { return this.replace(/%s/g, () => args.shift()); };', scope);
	const view = vm.runInContext('(function () {' + source + '})()', scope);
	return {
		callbacks, requests, declarations, observers,
		render: () => {
			const tree = view.render();
			const status = statuses.at(-1);
			status.mounted = true;
			return { tree, status };
		},
		remove: (tree, status) => {
			status.mounted = false;
			for (const observer of observers)
				observer.cb([{ removedNodes: [tree] }]);
		}
	};
}

test('late reply from a rerendered view cannot overwrite the active status', async () => {
	const f = fixture();
	const first = f.render();
	const oldPoll = [...f.callbacks][0];
	const old = oldPoll();
	f.remove(first.tree, first.status);
	const second = f.render();
	const fresh = [...f.callbacks].at(-1)();
	f.requests[1].resolve({ airconnect: { instances: { aircast: { running: true } } } });
	await fresh;
	f.requests[0].resolve({});
	await old;
	assert.match(second.status.innerHTML, /AirConnect RUNNING/);
	assert.equal(f.callbacks.size, 1);
	assert.equal(f.observers.size, 1);
});

test('RPC failure shows unavailable then a successful empty reply shows stopped', async () => {
	const f = fixture();
	const { status } = f.render();
	const tick = [...f.callbacks][0];
	const failed = tick();
	f.requests[0].reject(new Error('rpc unavailable'));
	await failed;
	assert.equal(f.declarations[0].reject, true);
	assert.match(status.innerHTML, /Status unavailable/);
	const success = tick();
	f.requests[1].resolve({});
	await success;
	assert.match(status.innerHTML, /AirConnect NOT RUNNING/);
});

test('one request at a time and removal retires without waiting for RPC', async () => {
	const f = fixture();
	const { tree, status } = f.render();
	const tick = [...f.callbacks][0];
	const pending = tick();
	tick();
	assert.equal(f.requests.length, 1);
	f.remove(tree, status);
	assert.equal(f.callbacks.size, 0);
	assert.equal(f.observers.size, 0);
	f.requests[0].resolve({});
	await pending;
	assert.equal(status.innerHTML, undefined);
});

test('missing payload or an array is unavailable and does not look like an empty service list', async () => {
	const f = fixture();
	const { status } = f.render();
	const tick = [...f.callbacks][0];
	for (const [i, payload] of [undefined, [], null, {}].entries()) {
		const pending = tick();
		f.requests[i].resolve(payload);
		await pending;
		assert.match(status.innerHTML, i === 3 ? /NOT RUNNING/ : /Status unavailable/);
	}
});
