// Real mouse input exercises browser-owned pointer capture (Node's built-in CDP).
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';

export async function checkTrustedWorkflowDrag(url, profile) {
  const browser = spawn(process.env.CHROMIUM || 'chromium', [
    '--headless', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage',
    '--no-first-run', '--no-default-browser-check', '--window-size=1600,1100',
    '--remote-debugging-port=0', `--user-data-dir=${profile}`, 'about:blank',
  ], { stdio: ['ignore', 'ignore', 'pipe'] });
  let socket;
  const pending = new Map();
  let nextId = 0;
  const timeout = setTimeout(() => browser.kill('SIGKILL'), 20000);
  try {
    const endpoint = await new Promise((resolve, reject) => {
      let output = '';
      browser.stderr.on('data', chunk => {
        output += chunk;
        const match = output.match(/DevTools listening on (ws:\/\/[^\s]+)/);
        if (match) resolve(match[1]);
      });
      browser.on('error', reject);
      browser.on('exit', code => reject(new Error(`Chromium exited before CDP ready (${code})`)));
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
    const evaluate = async expression => {
      const result = await call('Runtime.evaluate', { expression, returnByValue: true }, sessionId);
      assert.ok(!result.exceptionDetails, JSON.stringify(result.exceptionDetails));
      return result.result.value;
    };
    await call('Target.activateTarget', { targetId });
    await call('Page.bringToFront', {}, sessionId);
    await call('Page.navigate', { url }, sessionId);
    for (let attempt = 0; attempt < 100; attempt++) {
      if (await evaluate("!!document.querySelector('#workflow-editor')?.workflowCanvas")) break;
      await new Promise(resolve => setTimeout(resolve, 50));
    }
    const start = await evaluate(`(() => {
      const canvas = document.querySelector('#workflow-editor').workflowCanvas;
      canvas.camera = { x: 30, y: 40, zoom: 0.5 }; canvas.applyCamera();
      window.pointerEvents = [];
      window.addEventListener('error', event => window.pointerEvents.push({ error: event.message }));
      for (const kind of ['pointerdown', 'pointermove', 'pointerup', 'pointercancel', 'lostpointercapture']) document.addEventListener(kind, event => window.pointerEvents.push({ kind, trusted: event.isTrusted, target: event.target.outerHTML.slice(0, 100), buttons: event.buttons, button: event.button }));
      const node = canvas.document.nodes.find(node => node.id === 'build');
      const card = document.querySelector('[data-node-id="build"]');
      const rect = card.getBoundingClientRect();
      return { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2,
        nodeX: node.x, nodeY: node.y, history: canvas.undoStack.length };
    })()`);
    const mouse = (type, x, y) => call('Input.dispatchMouseEvent', {
      type, x, y, button: 'left',
      buttons: type === 'mouseReleased' ? 0 : 1, clickCount: 1,
    }, sessionId);
    await mouse('mousePressed', start.x, start.y);
    await mouse('mouseMoved', start.x + 32, start.y + 16);
    const capture = await evaluate(`(() => {
      const canvas = document.querySelector('#workflow-editor').workflowCanvas;
      return { kind: canvas.gesture?.kind, captured: !!canvas.gesture && canvas.stage.hasPointerCapture(canvas.gesture.pointerId), events: window.pointerEvents, size: [innerWidth, innerHeight], focused: document.hasFocus() };
    })()`);
    assert.ok(capture.kind === 'node' && capture.captured, `Trusted mouse drag must own pointer capture: ${JSON.stringify(capture)}; start=${JSON.stringify(start)}`);
    await mouse('mouseReleased', start.x + 32, start.y + 16);
    const end = await evaluate(`(() => {
      const canvas = document.querySelector('#workflow-editor').workflowCanvas;
      const node = canvas.document.nodes.find(node => node.id === 'build');
      return { x: node.x, y: node.y, active: !!canvas.gesture, history: canvas.undoStack.length };
    })()`);
    assert.equal(end.x, start.nodeX + 64, 'Trusted drag x must divide CSS displacement by zoom');
    assert.equal(end.y, start.nodeY + 32, 'Trusted drag y must divide CSS displacement by zoom');
    assert.equal(end.active, false, 'Trusted pointerup must release gesture');
    assert.equal(end.history, start.history + 1, 'Trusted drag records one history entry');
    console.log('PASS workflow canvas trusted mouse drag and pointer capture');
  } finally {
    clearTimeout(timeout);
    if (browser.exitCode === null) {
      const exited = new Promise(resolve => browser.once('exit', resolve));
      if (socket?.readyState === WebSocket.OPEN) socket.send(JSON.stringify({ id: ++nextId, method: 'Browser.close' }));
      else browser.kill('SIGTERM');
      const forceClose = setTimeout(() => browser.kill('SIGKILL'), 3000);
      await exited;
      clearTimeout(forceClose);
    }
    socket?.close();
  }
}
