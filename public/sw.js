// The document supplies the same build version to script URLs and registration.
// Authenticated HTML, API responses, mutations and arbitrary URLs stay on network.
const version = new URL(self.location).searchParams.get('v');
const cachePrefix = 'metronome-static-';
const cacheName = cachePrefix + version;
const assets = new Map([
  ['/app.css', 'text/css'], ['/app.js', 'javascript'],
  ['/workflow_canvas.js', 'javascript'], ['/htmx.min.js', 'javascript'],
  ['/echarts.min.js', 'javascript'],
  ['/icons/icon-192.png', 'image/png'], ['/icons/icon-512.png', 'image/png'],
]);
const assetRequest = (url) => new Request(url, { credentials: 'omit', redirect: 'error', cache: 'no-cache' });
const cacheable = (url, response) => response.ok && !response.redirected &&
  (response.headers.get('Content-Type') || '').includes(assets.get(url.pathname));

self.addEventListener('install', (event) => {
  event.waitUntil((async () => {
    if (!version) throw new Error('Missing static asset version');
    const cache = await caches.open(cacheName);
    for (const path of assets.keys()) {
      const url = new URL(path, self.location);
      url.searchParams.set('v', version);
      const request = assetRequest(url);
      const response = await fetch(request);
      if (!cacheable(url, response)) throw new Error('Static asset unavailable');
      await cache.put(request, response);
    }
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', (event) => {
  event.waitUntil((async () => {
    for (const key of await caches.keys()) {
      if (key.startsWith(cachePrefix) && key !== cacheName) await caches.delete(key);
    }
    await self.clients.claim();
  })());
});

self.addEventListener('fetch', (event) => {
  const request = event.request;
  const url = new URL(request.url);
  if (request.method !== 'GET' || request.mode === 'navigate' ||
      request.headers.has('Authorization') || url.origin !== self.location.origin ||
      !assets.has(url.pathname) || url.searchParams.size !== 1 ||
      url.searchParams.get('v') !== version) return;
  event.respondWith((async () => {
    const cache = await caches.open(cacheName);
    const cached = await cache.match(request);
    if (cached) return cached;
    const response = await fetch(assetRequest(url));
    if (cacheable(url, response)) await cache.put(request, response.clone());
    return response;
  })());
});
