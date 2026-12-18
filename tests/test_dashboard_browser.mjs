// Real HTMX polling and ECharts in Chromium; only Node standard-library imports.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';

const execute = promisify(execFile);
const telemetryPaths = ['/partials/server-status', '/partials/scheduler-runtime'];
const failedPolls = new Set();
let metricsUnavailable = false;
let tagRequests = 0;
let runHistoryUpdated = false;
let fixtureTimezone = '';
let reportResult;
const pathKey = (path) => {
  const url = new URL(path, 'http://localhost');
  const query = url.searchParams.toString();
  return url.pathname + (query ? `?${query}` : '');
};
const amsterdamPath = '/jobs/tick?timezone=amsterdam';
const paths = ['/secrets', '/jobs', '/jobs?tag=ops', '/notifications', '/notifications/channels', '/maintenance', '/jobs/tick/edit', '/', '/logs', '/jobs/tick', amsterdamPath, '/partials/logs?scope=dashboard', '/partials/logs?limit=100', '/partials/logs?job=tick',
  '/jobs/tick?page=2', '/partials/runs/33', '/partials/runs/8', '/api/jobs/tick/run-trends',
  '/logs?job=tick&level=error&q=100%25_%20%2B&limit=50',
  '/partials/logs?job=tick&level=error&q=100%25_%20%2B&limit=50&scope=global',
  '/logs/export?job=tick&level=error&q=100%25_%20%2B&limit=50&format=jsonl',
  ...telemetryPaths];
const pages = Object.fromEntries(await Promise.all(paths.map(async (path) => {
  const args = path === '/notifications' ? [path, 'deliveries'] :
    ['/partials/logs?limit=100', '/partials/logs?job=tick'].includes(path) ? [path, 'logs-updated'] : [path];
  const { stdout } = await execute('./build/tests/dashboard_fixture', args, {
    env: { ...process.env, METRONOME_TIMEZONE: path === amsterdamPath ? 'Europe/Amsterdam' : '' },
  });
  return [pathKey(path), stdout];
})));
const jobRuntimeUpdates = Object.fromEntries(await Promise.all(['/jobs', '/jobs?tag=ops'].map(async (path) => {
  const poll = pages[path].match(/hx-get="(\/partials\/jobs\/runtime\?[^"]+)"/)[1];
  return [pathKey(poll), (await execute('./build/tests/dashboard_fixture', [poll, 'jobs-updated'])).stdout];
})));
const scripts = Object.fromEntries(await Promise.all(Object.entries({
  '/app.js': 'public/app.js',
  '/htmx.min.js': 'node_modules/htmx.org/dist/htmx.min.js',
  '/echarts.min.js': 'node_modules/echarts/dist/echarts.min.js',
  '/browser-checks.js': 'tests/dashboard_browser_checks.js',
}).map(async ([url, file]) => [url, await readFile(file)])));
const server = createServer(async (request, response) => {
  const route = pathKey(request.url);
  if (scripts[new URL(request.url, 'http://localhost').pathname]) {
    response.setHeader('Content-Type', 'text/javascript');
    response.end(scripts[new URL(request.url, 'http://localhost').pathname]);
  } else if (request.method === 'POST' && request.url === '/terminal') {
    response.writeHead(404, { 'Content-Type': 'text/html' });
    response.end('<pre id="terminal-result">Unknown job: missing</pre>');
  } else if (request.method === 'POST' && route === '/fixture/browser-result') {
    let result = '';
    request.setEncoding('utf8');
    request.on('data', (chunk) => { result += chunk; });
    request.on('end', () => {
      response.writeHead(204).end();
      reportResult(result);
    });
  } else if (route.startsWith('/fixture/metrics-')) {
    metricsUnavailable = route.endsWith('unavailable');
    response.end('ok');
  } else if (route === '/fixture/complete-run') {
    runHistoryUpdated = true;
    response.writeHead(204).end();
  } else if (route.startsWith('/partials/jobs/tick/run-history?')) {
    const args = runHistoryUpdated ? [route, 'run-history-updated'] : [route];
    const { stdout } = await execute('./build/tests/dashboard_fixture', args, {
      env: { ...process.env, METRONOME_TIMEZONE: fixtureTimezone },
    });
    response.writeHead(stdout ? 200 : 204, { 'Content-Type': 'text/html' }).end(stdout);
  } else if (route === '/api/job-tags') {
    const tags = ['ops', 'prod', 'project'];
    if (++tagRequests > 1) tags.push('staging');
    response.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(tags));
  } else if (route.startsWith('/api/system-load')) {
    if (metricsUnavailable) { response.writeHead(503).end(); return; }
    response.setHeader('Content-Type', 'application/json');
    const hours = { '6h': 6, '24h': 24, '7d': 168 }[new URL(request.url, 'http://localhost').searchParams.get('window')];
    const sample = { time: new Date().toISOString(), oneMinute: 0.1, fiveMinutes: 0.2,
      fifteenMinutes: 0.3, memUsedPct: 60, diskUsedPct: 40, rootDiskUsedPct: hours === 168 ? null : 20 };
    response.end(JSON.stringify({ windowHours: hours, cpuCount: 4,
      aggregation: hours === 6 ? 'minute' : 'hourly', samples: [sample], latest: sample }));
  } else if (telemetryPaths.includes(request.url) && !failedPolls.has(request.url)) {
    failedPolls.add(request.url);
    response.writeHead(503).end();
  } else if (jobRuntimeUpdates[route]) {
    response.setHeader('Content-Type', 'text/html');
    response.end(jobRuntimeUpdates[route]);
  } else if (request.url.startsWith('/api/jobs/') || request.url.startsWith('/logs/export')) {
    response.setHeader('Content-Type', 'application/json');
    response.end(pages[route]);
  } else if (request.url.startsWith('/partials/')) {
    response.setHeader('Content-Type', 'text/html');
    response.end(pages[route]);
  } else if (pages[route]) {
    // Keep tests offline, with enough log height for a meaningful scroll check.
    response.setHeader('Content-Type', 'text/html');
    response.end(pages[route].replace(/<link\b[^>]*>/g, '').replace('</head>',
      '<style>.log-line{height:30px;margin:0}#system-load-chart{width:500px;height:200px}' +
      '#host-capacity-chart{width:500px;height:180px}#run-trends-chart{width:800px;height:420px}</style>' +
      '<script defer src="/browser-checks.js"></script></head>'));
  } else {
    response.writeHead(404).end();
  }
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const profile = await mkdtemp(join(tmpdir(), 'metronome-dashboard-browser-'));
try {
  for (const path of ['/secrets', '/jobs', '/jobs?tag=ops', '/notifications', '/notifications/channels', '/maintenance', '/jobs/tick/edit', '/', '/logs', '/jobs/tick', amsterdamPath, '/jobs/tick?page=2',
    '/logs?job=tick&level=error&q=100%25_%20%2B&limit=50']) {
    failedPolls.clear();
    metricsUnavailable = false;
    runHistoryUpdated = false;
    fixtureTimezone = path === amsterdamPath ? 'Europe/Amsterdam' : '';
    // Let polling, requests and native dialog events finish on the browser's real clock.
    const result = new Promise((resolve) => { reportResult = resolve; });
    const timeout = 45000;
    const browser = execute(process.env.CHROMIUM || 'chromium', [
      '--headless', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage',
      '--no-first-run', '--no-default-browser-check', `--user-data-dir=${profile}`,
      `http://127.0.0.1:${server.address().port}${path}`,
    ], { env: { ...process.env, TZ: 'Pacific/Honolulu' }, timeout, killSignal: 'SIGKILL' });
    try {
      const outcome = await Promise.race([result, browser.then(
        () => { throw new Error(`Chromium exited before reporting a result for ${path}`); },
        (error) => {
          const reason = error.killed && error.signal === 'SIGKILL'
            ? `timed out after ${timeout / 1000}s` : 'failed';
          throw new Error(`Chromium ${reason} before reporting a result for ${path}`, { cause: error });
        },
      )]);
      assert.equal(outcome, 'PASS', `Browser scenario ${path}: ${outcome}`);
    } finally {
      browser.child.kill('SIGTERM');
      await browser.catch(() => {});
    }
    console.log(`PASS browser dashboard ${path} (polling recovery, non-UTC timezone)`);
  }
} finally {
  await new Promise((resolve) => server.close(resolve));
  await rm(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
}
