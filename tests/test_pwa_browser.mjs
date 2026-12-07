import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const version = (await readFile('public/asset-version.txt', 'utf8')).trim();
const paths = {
  '/app.js': ['public/app.js', 'text/javascript'],
  '/app.css': ['public/app.css', 'text/css'],
  '/workflow_canvas.js': ['public/workflow_canvas.js', 'text/javascript'],
  '/htmx.min.js': ['node_modules/htmx.org/dist/htmx.min.js', 'text/javascript'],
  '/echarts.min.js': ['node_modules/echarts/dist/echarts.min.js', 'text/javascript'],
  '/icons/icon-192.png': ['public/icons/icon-192.png', 'image/png'],
  '/icons/icon-512.png': ['public/icons/icon-512.png', 'image/png'],
  '/sw.js': ['public/sw.js', 'text/javascript'],
  '/manifest.json': ['public/manifest.json', 'application/manifest+json'],
};
const assets = Object.fromEntries(await Promise.all(Object.entries(paths).map(async ([path, [file, type]]) =>
  [path, { bytes: await readFile(file), type }])));
let unavailable = false;
let privateReads = 0;
const server = createServer((request, response) => {
  const path = new URL(request.url, 'http://localhost').pathname;
  response.setHeader('Cache-Control', 'no-store');
  if (path === '/unavailable') {
    unavailable = true;
    response.end('ok');
  } else if (assets[path]) {
    if (unavailable && !['/sw.js', '/manifest.json'].includes(path)) response.writeHead(503).end();
    else response.writeHead(200, { 'Content-Type': assets[path].type }).end(assets[path].bytes);
  } else if (path === '/private' || path === '/api/system-load') {
    privateReads++;
    response.writeHead(unavailable ? 503 : 200).end('private');
  } else {
    response.setHeader('Content-Type', 'text/html');
    response.end(`<!doctype html><html><head><link rel="manifest" href="/manifest.json">
      <script defer src="/app.js?v=${version}"></script></head><body><pre id="result">WAIT</pre>
      <script>
      window.addEventListener('load', async () => {
        const check = (condition, message) => { if (!condition) throw new Error(message); };
        try {
          const registration = await navigator.serviceWorker.ready;
          if (!navigator.serviceWorker.controller) await new Promise(resolve =>
            navigator.serviceWorker.addEventListener('controllerchange', resolve, { once: true }));
          check(registration.scope === location.origin + '/', 'Incorrect worker scope');
          const manifest = await (await fetch('/manifest.json')).json();
          check(manifest.display === 'standalone', 'Manifest unavailable in browser');
          await fetch('/private'); await fetch('/api/system-load');
          const keys = await caches.keys();
          check(keys.length === 1, 'Expected one static cache');
          const cached = await (await caches.open(keys[0])).keys();
          check(cached.length >= 5 && cached.every(request => new URL(request.url).searchParams.get('v') === '${version}'),
            'Private/unversioned URL in cache');
          await fetch('/unavailable');
          check((await fetch('/app.css?v=${version}', { cache: 'no-store' })).ok, 'Cached asset unavailable');
          check((await fetch('/app.css', { cache: 'no-store' })).status === 503, 'Unversioned asset intercepted');
          check((await fetch('/private')).status === 503, 'Private HTML cached');
          check((await fetch('/api/system-load')).status === 503, 'API cached');
          document.getElementById('result').textContent = 'PASS';
        } catch (error) { document.getElementById('result').textContent = error.stack; }
      });
      </script></body></html>`);
  }
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const profile = await mkdtemp(join(tmpdir(), 'metronome-pwa-browser-'));
const browser = spawn(process.env.CHROMIUM || 'chromium', [
  '--headless', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage',
  '--no-first-run', '--no-default-browser-check', `--user-data-dir=${profile}`,
  '--remote-debugging-port=0', 'about:blank',
], { stdio: ['ignore', 'ignore', 'pipe'] });
let socket;
let nextId = 0;
const pending = new Map();
const deadline = setTimeout(() => browser.kill('SIGKILL'), 20000);
try {
  const endpoint = await new Promise((resolve, reject) => {
    let output = '';
    browser.stderr.on('data', chunk => {
      output += chunk;
      const match = output.match(/DevTools listening on (ws:\/\/[^\s]+)/);
      if (match) resolve(match[1]);
    });
    browser.on('error', reject);
    browser.on('exit', code => reject(new Error(`Chromium exited (${code})`)));
  });
  socket = new WebSocket(endpoint);
  await new Promise((resolve, reject) => {
    socket.addEventListener('open', resolve, { once: true });
    socket.addEventListener('error', reject, { once: true });
  });
  socket.addEventListener('message', event => {
    const message = JSON.parse(event.data);
    const waiting = pending.get(message.id);
    if (!waiting) return;
    pending.delete(message.id);
    if (message.error) waiting.reject(new Error(JSON.stringify(message.error)));
    else waiting.resolve(message.result);
  });
  socket.addEventListener('close', () => {
    for (const waiting of pending.values()) waiting.reject(new Error('CDP disconnected'));
    pending.clear();
  });
  const call = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
    const id = ++nextId;
    pending.set(id, { resolve, reject });
    socket.send(JSON.stringify({ id, method, params, sessionId }));
  });
  const { targetId } = await call('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await call('Target.attachToTarget', { targetId, flatten: true });
  await call('Page.navigate', { url: `http://127.0.0.1:${server.address().port}/` }, sessionId);
  let result;
  for (let attempt = 0; attempt < 150; attempt++) {
    const reply = await call('Runtime.evaluate', {
      expression: 'document.querySelector("#result")?.textContent', returnByValue: true,
    }, sessionId);
    result = reply.result.value;
    if (result && result !== 'WAIT') break;
    await new Promise(resolve => setTimeout(resolve, 50));
  }
  assert.equal(result, 'PASS');
  const manifest = await call('Page.getAppManifest', {}, sessionId);
  assert.equal(manifest.errors.length, 0, 'Chromium rejected the manifest');
  assert.equal(JSON.parse(manifest.data).display, 'standalone');
  unavailable = false;
  const installability = await call('Page.getInstallabilityErrors', {}, sessionId);
  assert.deepEqual(installability.installabilityErrors, [], 'Chromium reports installability errors');
  assert.equal(privateReads, 4, 'Private HTML/API reads must always reach network');
  console.log('PASS Chromium PWA registration, manifest, cached assets and network-only private routes');
} finally {
  clearTimeout(deadline);
  if (browser.exitCode === null) {
    const exited = new Promise(resolve => browser.once('exit', resolve));
    browser.kill('SIGTERM');
    await exited;
  }
  socket?.close();
  await new Promise(resolve => server.close(resolve));
  await rm(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
}
