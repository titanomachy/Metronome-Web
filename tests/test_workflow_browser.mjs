// Run via nimble testBrowser. Uses the real SSR page, CSS and canvas in Chromium.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { checkTrustedWorkflowDrag } from './workflow_pointer_browser.mjs';

const execute = promisify(execFile);
const fixture = './build/tests/workflow_fixture';
const paths = ['/workflows/browser-flow', '/workflows/browser-flow/runs/1'];
const pages = Object.fromEntries(await Promise.all(paths.map(async path =>
  [path, (await execute(fixture, [path])).stdout])));
const assets = Object.fromEntries(await Promise.all(Object.entries({
  '/app.css': 'public/app.css', '/app.js': 'public/app.js',
  '/workflow_canvas.js': 'public/workflow_canvas.js',
  '/htmx.min.js': 'node_modules/htmx.org/dist/htmx.min.js',
  '/browser-checks.js': 'tests/workflow_browser_checks.js',
}).map(async ([path, file]) => [path, await readFile(file)])));
let stored;
let pollCount = 0;
let saves = 0;
let replays = 0;
const server = createServer(async (request, response) => {
  const path = new URL(request.url, 'http://localhost').pathname;
  if (assets[path]) {
    response.setHeader('Content-Type', path.endsWith('.css') ? 'text/css' : 'text/javascript');
    response.end(assets[path]);
  } else if (request.method === 'POST') {
    let raw = '';
    for await (const chunk of request) raw += chunk;
    response.setHeader('Content-Type', 'application/json');
    if (!request.headers['x-csrf-token']) {
      response.writeHead(403).end(JSON.stringify({ error: 'CSRF token missing' }));
    } else if (path.endsWith('/validate')) {
      if (JSON.parse(raw).name === 'Rejected example') response.writeHead(400).end(JSON.stringify({ error: 'Rejected example' }));
      else response.end(JSON.stringify({ valid: true }));
    } else if (path.endsWith('/replay')) {
      const fields = new URLSearchParams(raw);
      assert.equal(fields.get('nodeId'), 'build');
      replays++;
      response.end(JSON.stringify({ href: '/workflows/browser-flow/runs/1#replayed', runId: 2 }));
    } else {
      stored = JSON.parse(raw);
      saves++;
      response.end(JSON.stringify({ workflow: stored, href: '/workflows/browser-flow' }));
    }
  } else if (path.endsWith('/status')) {
    response.setHeader('Content-Type', 'application/json');
    // First request fails; subsequent polling must recover without resetting view.
    if (++pollCount === 1) response.writeHead(503).end('{}');
    else response.end(JSON.stringify({ id: 1, workflowId: 'browser-flow', status: 'success',
      startedAt: '2026-01-01T10:00:00Z', completedAt: '2026-01-01T10:00:01Z', nodes: [
        { nodeId: 'build', status: 'success', stdout: '\n<built>\n\nready\n', stderr: '\nwarning\n', durationMs: 15, exitCode: 0 },
        { nodeId: 'test', status: 'success', stdout: 'tested\n', stderr: '', durationMs: 10, exitCode: 0 },
        { nodeId: 'deploy', status: 'success', stdout: '', stderr: '', durationMs: 100, exitCode: null },
      ] }));
  } else if (pages[path]) {
    const checks = request.url.includes('trusted=1') ? '' : '<script defer src="/browser-checks.js"></script>';
    let html = pages[path].replace(/<link\b[^>]*>/g, '')
      .replace('</head>', `<link rel="stylesheet" href="/app.css">${checks}</head>`);
    if (stored && request.url.includes('reload=1')) {
      html = html.replace(/data-document="[^"]*"/, `data-document="${JSON.stringify(stored).replaceAll('&', '&amp;').replaceAll('"', '&quot;').replaceAll('<', '&lt;')}"`);
    }
    response.setHeader('Content-Type', 'text/html');
    response.end(html);
  } else response.writeHead(404).end();
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const profile = await mkdtemp(join(tmpdir(), 'metronome-workflow-browser-'));
try {
  for (const path of [paths[0], paths[0] + '?reload=1', paths[1]]) {
    const { stdout } = await execute(process.env.CHROMIUM || 'chromium', [
      '--headless', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage',
      '--no-first-run', '--no-default-browser-check', `--user-data-dir=${profile}`,
      '--window-size=1600,1100', '--force-device-scale-factor=2',
      '--dump-dom', '--virtual-time-budget=12000',
      `http://127.0.0.1:${server.address().port}${path}`,
    ], { timeout: 25000, maxBuffer: 3 * 1024 * 1024 });
    const result = stdout.match(/<pre id="browser-test-result">([\s\S]*?)<\/pre>/)?.[1];
    assert.equal(result, 'PASS', `Workflow browser ${path}: ${result || 'no result'}`);
    console.log(`PASS workflow canvas ${path} (HTML/SVG, DPR 2)`);
  }
  await checkTrustedWorkflowDrag(`http://127.0.0.1:${server.address().port}/workflows/browser-flow?trusted=1`, profile);
  assert.ok(saves > 0, 'Canvas must send a save request');
  assert.ok(pollCount >= 2, 'Live viewer must recover from a failed poll');
  assert.equal(replays, 1, 'Viewer must submit the selected replay node');
} finally {
  await new Promise(resolve => server.close(resolve));
  await rm(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
}
