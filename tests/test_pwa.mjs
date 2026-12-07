// Exercise the actual worker with a small deterministic Service Worker boundary.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import vm from 'node:vm';

const manifest = JSON.parse(await readFile('public/manifest.json', 'utf8'));
assert.equal(manifest.display, 'standalone');
assert.equal(manifest.start_url, '/');
assert.equal(manifest.background_color, '#0d1515');
assert.equal(manifest.theme_color, '#00dce5');
for (const size of [192, 512]) {
  const icon = manifest.icons.find(icon => icon.sizes === `${size}x${size}`);
  const png = await readFile(`public${icon.src}`);
  assert.equal(png.readUInt32BE(16), size);
  assert.equal(png.readUInt32BE(20), size);
}
const events = {};
const values = new Map();
const deleted = [];
let networkCalls = 0;
let failNetwork = false;
let contentType = 'text/javascript';
let httpStatus = 200;
const origin = 'https://metronome.example';
const version = (await readFile('public/asset-version.txt', 'utf8')).trim();
const cache = {
  async put(request, response) { values.set(String(request.url || request), response); },
  async match(request) { return values.get(String(request.url || request)); },
};
const context = {
  URL, Request, Response,
  self: {
    location: new URL(`${origin}/sw.js?v=${version}`),
    addEventListener(name, callback) { events[name] = callback; },
    async skipWaiting() {}, clients: { async claim() {} },
  },
  caches: {
    async open() { return cache; },
    async keys() { return ['metronome-static-old', 'another-app']; },
    async delete(name) { deleted.push(name); },
  },
  async fetch(request) {
    networkCalls++;
    if (failNetwork) throw new Error('offline');
    assert.equal(request.credentials, 'omit');
    const path = new URL(request.url).pathname;
    const mime = path.endsWith('.css') ? 'text/css' : path.endsWith('.png') ? 'image/png' :
      path.endsWith('.woff2') ? 'font/woff2' : contentType;
    return new Response('asset', { status: httpStatus, headers: { 'Content-Type': mime } });
  },
};
vm.runInNewContext(await readFile('public/sw.js', 'utf8'), context);
const lifecycle = async name => {
  let work;
  events[name]({ waitUntil(promise) { work = promise; } });
  await work;
};
await lifecycle('install');
assert.ok(values.size >= 5);
assert.ok([...values.keys()].every(url => new URL(url).searchParams.get('v') === version));
await lifecycle('activate');
assert.deepEqual(deleted, ['metronome-static-old']);
const dispatch = async (path, options) => {
  let response;
  const work = [];
  events.fetch({ request: new Request(new URL(path, origin), options),
    respondWith(promise) { response = promise; }, waitUntil(promise) { work.push(promise); } });
  const result = await response;
  await Promise.all(work);
  return result;
};
const before = networkCalls;
for (const path of ['/', '/login', '/jobs/tick', '/api/system-load', '/api/v1/jobs', '/metrics',
  '/app.js', `/app.js?v=wrong`, `/app.js?v=${version}&extra=1`, `https://other.example/app.js?v=${version}`]) {
  assert.equal(await dispatch(path), undefined, `Intercepted private/unversioned request ${path}`);
}
assert.equal(await dispatch(`/app.js?v=${version}`, { method: 'POST', body: 'private' }), undefined);
assert.equal(await dispatch(`/app.js?v=${version}`, { headers: { Authorization: 'Bearer private' } }), undefined);
assert.equal(networkCalls, before);
failNetwork = true;
assert.equal(await (await dispatch(`/app.js?v=${version}`)).text(), 'asset');
// Never save a login redirect, HTML response, or failed HTTP result as a script.
values.clear(); failNetwork = false; contentType = 'text/html';
await dispatch(`/app.js?v=${version}`);
assert.equal(values.size, 0);
contentType = 'text/javascript'; httpStatus = 503;
await dispatch(`/app.js?v=${version}`);
assert.equal(values.size, 0);
httpStatus = 302;
await dispatch(`/app.js?v=${version}`);
assert.equal(values.size, 0);
console.log('PASS PWA manifest/icons, static-only versioned cache, offline assets, private requests, cache upgrade');
