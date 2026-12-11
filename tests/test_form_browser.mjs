// Run with `nimble testBrowser`. Uses Chromium and Node's standard library.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';

const execute = promisify(execFile);
const fixture = './build/tests/editor_fixture';
const normal = (await execute(fixture)).stdout;
const error = (await execute(fixture, ['--error'])).stdout;
const playground = (await execute(fixture, ['--playground'])).stdout;
const cluster = (await execute(fixture, ['--cluster'])).stdout;
const scripts = {
  '/app.js': await readFile('public/app.js'),
  '/htmx.min.js': await readFile('node_modules/htmx.org/dist/htmx.min.js'),
  '/browser-checks.js': await readFile('tests/form_browser_checks.js'),
};
const server = createServer((request, response) => {
  if (scripts[new URL(request.url, 'http://localhost').pathname]) {
    response.setHeader('Content-Type', 'text/javascript');
    response.end(scripts[new URL(request.url, 'http://localhost').pathname]);
  } else if (request.method === 'POST' && request.url === '/playground/deploy') {
    response.writeHead(400, { 'Content-Type': 'text/html' });
    response.end('<div id="playground-result">Line 2: invalid declaration</div>');
  } else {
    // Keep the editor checks independent of styling.
    let html = (request.url === '/playground' ? playground
      : request.url === '/error' ? error
      : request.url === '/cluster' ? cluster
      : normal)
      .replace(/<link\b[^>]*>/g, '')
      .replace('</head>', '<script defer src="/browser-checks.js"></script></head>');
    if (request.url === '/?no-app') html = html.replace(/<script\b[^>]*src="\/app.js(?:\?[^"]*)?"[^>]*><\/script>/, '');
    response.setHeader('Content-Type', 'text/html');
    response.end(html);
  }
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const profile = await mkdtemp(join(tmpdir(), 'metronome-form-browser-'));
try {
  for (const path of ['/', '/error', '/?no-app', '/playground', '/cluster']) {
    const { stdout } = await execute(process.env.CHROMIUM || 'chromium', [
      '--headless', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage',
      '--no-first-run', '--no-default-browser-check',
      `--user-data-dir=${profile}`, '--dump-dom', '--virtual-time-budget=6000',
      `http://127.0.0.1:${server.address().port}${path}`,
    ], { timeout: 20000, maxBuffer: 2 * 1024 * 1024 });
    const result = stdout.match(/<pre id="browser-test-result">([\s\S]*?)<\/pre>/)?.[1];
    assert.equal(result, 'PASS', `Browser scenario ${path}: ${result || 'no result'}`);
    console.log(`PASS browser editor ${path}`);
  }
} finally {
  await new Promise((resolve) => server.close(resolve));
  await rm(profile, { recursive: true, force: true });
}
