// Assertions execute inside Chromium against the real DOM and SVG renderer.
(async () => {
  const result = document.createElement('pre');
  result.id = 'browser-test-result';
  document.body.append(result);
  const check = (condition, message) => { if (!condition) throw new Error(message); };
  const near = (a, b, message) => check(Math.abs(a - b) < 0.1, `${message}: ${a} != ${b}`);
  const equal = (a, b, message) => check(JSON.stringify(a) === JSON.stringify(b), message);
  const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
  try {
    const root = document.querySelector('#workflow-editor');
    const canvas = root?.workflowCanvas;
    check(canvas, 'Canvas controller missing');
    const stage = canvas.stage;
    const card = id => [...stage.querySelectorAll('[data-node-id]')].find(card => card.dataset.nodeId === id);
    const center = el => {
      const rect = el.getBoundingClientRect();
      return { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 };
    };
    const pointer = (target, type, point, id = 1) => target.dispatchEvent(new PointerEvent(type,
      { bubbles: true, cancelable: true, pointerId: id, button: 0, clientX: point.x, clientY: point.y }));
    const setCamera = zoom => { canvas.camera = { x: 30, y: 40, zoom }; canvas.applyCamera(); };
    const node = id => canvas.getDocument().nodes.find(node => node.id === id);
    const before = canvas.getDocument();

    if (canvas.run) {
      check(!canvas.editable, 'Run viewer must be read-only');
      check(!root.querySelector('[data-canvas-action="save"]'), 'Viewer has no save action');
      canvas.select('node', 'build');
      setCamera(0.7);
      canvas.camera.x = -150;
      canvas.applyCamera();
      const camera = { ...canvas.camera };
      const stdout = canvas.inspector.querySelector('[data-run-stream="stdout"]');
      equal(stdout.textContent, '\n<built>\n\nready\n', 'Run stream whitespace/HTML must survive');
      check(!stdout.querySelector('built'), 'Captured output must be plain text');
      const replay = canvas.inspector.querySelector('[data-replay-node]');
      check(replay.disabled, 'Active runs cannot replay');
      for (let count = 0; count < 70 && !canvas.run.completedAt; count++) await pause(100);
      check(canvas.run.completedAt, 'Live polling did not recover and settle');
      equal(canvas.camera, camera, 'Polling moved the camera');
      check(canvas.selection.id === 'build', 'Polling lost selected node');
      check(canvas.inspector.querySelector('[data-run-stream="stdout"]') === stdout, 'Polling remounted output inspector');
      check(card('test').dataset.status === 'success', 'Live node color status did not update');
      check(!replay.disabled, 'Replay should enable on settlement');
      equal(canvas.getDocument(), before, 'Status overlays changed persisted graph');
      replay.click();
      for (let count = 0; count < 30 && location.hash !== '#replayed'; count++) await pause(50);
      check(location.hash === '#replayed', 'Replay action did not navigate to the returned run');
      canvas.destroy();
      check(canvas.destroyed && canvas.requests.signal.aborted, 'Viewer cleanup must stop polling/requests');
    } else if (location.search.includes('reload=1')) {
      equal(node('build').x, 160, 'Reload must preserve moved x');
      equal(node('build').y, 160, 'Reload must preserve moved y');
      check(canvas.document.edges.some(edge => edge.condition === 'on_failure'), 'Reload lost edge condition');
      check(canvas.undoStack.length === 0, 'Initial load must not enter history');
      check(!('camera' in canvas.getDocument()), 'Camera must stay out of JSON');
    } else {
      check(canvas.undoStack.length === 0, 'Initial load must not enter history');
      for (const zoom of [0.25, 0.5, 1.5, 2]) {
        setCamera(zoom);
        canvas.camera.x = -90; canvas.camera.y = 70; canvas.applyCamera();
        root.style.transformOrigin = '0 0'; root.style.transform = 'scale(.9)';
        window.scrollTo(0, 40);
        stage.style.height = '510px';
        for (const point of [{ x: -123, y: 47 }, { x: 500, y: -250 }]) {
          const roundTrip = canvas.clientToWorld(canvas.worldToClient(point));
          near(roundTrip.x, point.x, 'Client/world x round trip');
          near(roundTrip.y, point.y, 'Client/world y round trip');
        }
      }
      root.style.transform = ''; stage.style.height = ''; window.scrollTo(0, 0);
      setCamera(0.8);
      const point = center(stage);
      const wheel = new WheelEvent('wheel', { bubbles: true, cancelable: true,
        clientX: point.x, clientY: point.y, deltaY: -120, deltaMode: 0 });
      // Mouse/WheelEvent client coordinates may be quantized by the browser.
      const anchorClient = { x: wheel.clientX, y: wheel.clientY };
      const anchorWorld = canvas.clientToWorld(anchorClient);
      stage.dispatchEvent(wheel);
      near(canvas.clientToWorld(anchorClient).x, anchorWorld.x, 'Wheel zoom x anchor');
      near(canvas.clientToWorld(anchorClient).y, anchorWorld.y, 'Wheel zoom y anchor');
      canvas.zoomAt({ x: 150, y: 120 }, 20); equal(canvas.camera.zoom, 2, 'Zoom upper clamp');
      canvas.zoomAt({ x: 150, y: 120 }, 0.01); equal(canvas.camera.zoom, 0.25, 'Zoom lower clamp');
      equal(canvas.getDocument(), before, 'Zoom must not mutate graph');

      // Baseline-relative drag is independent of intermediate rounded candidates.
      for (const zoom of [0.5, 1.5]) {
        setCamera(zoom);
        const start = center(card('build'));
        const oldPath = stage.querySelector('[data-edge-id="build-test"]').getAttribute('d');
        const history = canvas.undoStack.length;
        pointer(card('build'), 'pointerdown', start);
        for (const amount of [5, 11, 37, 96]) {
          pointer(stage, 'pointermove', { x: start.x + amount * zoom, y: start.y + amount / 3 * zoom });
        }
        pointer(stage, 'pointerup', { x: start.x + 96 * zoom, y: start.y + 32 * zoom });
        equal(node('build').x, 160, 'Drag x displacement at non-unit zoom');
        equal(node('build').y, 160, 'Drag y displacement at non-unit zoom');
        equal(canvas.undoStack.length, history + 1, 'Drag creates exactly one history entry');
        check(stage.querySelector('[data-edge-id="build-test"]').getAttribute('d') !== oldPath, 'Edge must re-route on movement');
        const outputPort = center(card('build').querySelector('[data-port="output"]'));
        const boundPoint = canvas.worldToClient({ x: node('build').x + 224, y: node('build').y + 50 });
        near(outputPort.x, boundPoint.x, 'Edge x remains bound to actual output port');
        near(outputPort.y, boundPoint.y, 'Edge y remains bound to actual output port');
        canvas.undo(); equal(canvas.getDocument(), before, 'Undo must restore full graph');
        canvas.redo(); equal(node('build').x, 160, 'Redo must restore drag');
        canvas.undo();
      }

      for (const cancel of ['pointercancel', 'lostpointercapture']) {
        setCamera(0.8);
        const history = canvas.undoStack.length;
        const start = center(card('build'));
        pointer(card('build'), 'pointerdown', start);
        pointer(stage, 'pointermove', { x: start.x + 64, y: start.y + 32 });
        pointer(stage, cancel, start);
        check(!canvas.gesture, `${cancel} left active gesture`);
        equal(canvas.getDocument(), before, `${cancel} must restore document`);
        equal(canvas.undoStack.length, history, `${cancel} must not enter history`);
        const output = card('build').querySelector('[data-port="output"]');
        pointer(output, 'pointerdown', center(output));
        pointer(stage, 'pointermove', { x: 600, y: 200 });
        check(stage.querySelector('.draft'), 'Edge draft is visible');
        pointer(stage, cancel, center(output));
        check(!stage.querySelector('.draft'), `${cancel} left edge draft`);
      }

      setCamera(0.7);
      const panBefore = canvas.getDocument();
      const viewport = center(stage);
      const cameraBefore = { ...canvas.camera };
      pointer(stage, 'pointerdown', viewport);
      pointer(stage, 'pointermove', { x: viewport.x + 72, y: viewport.y - 36 });
      pointer(stage, 'pointerup', { x: viewport.x + 72, y: viewport.y - 36 });
      near(canvas.camera.x, cameraBefore.x + 72, 'Pan x');
      near(canvas.camera.y, cameraBefore.y - 36, 'Pan y');
      equal(canvas.getDocument(), panBefore, 'Pan must not change document');

      // Complete a real port-to-port hit test through the SVG/HTML layers.
      canvas.fitToView();
      const output = card('build').querySelector('[data-port="output"]');
      const input = card('deploy').querySelector('[data-port="input"]');
      const count = canvas.document.edges.length;
      const history = canvas.undoStack.length;
      pointer(output, 'pointerdown', center(output));
      pointer(stage, 'pointermove', center(input));
      pointer(stage, 'pointerup', center(input));
      equal(canvas.document.edges.length, count + 1, 'Port connection must commit an edge');
      equal(canvas.undoStack.length, history + 1, 'Connect must create one history entry');
      canvas.undo(); equal(canvas.document.edges.length, count, 'Undo connection');
      canvas.redo(); equal(canvas.document.edges.length, count + 1, 'Redo connection');
      const edgeId = canvas.document.edges.at(-1).id;
      canvas.select('edge', edgeId);
      const form = canvas.inspector.querySelector('form');
      form.elements.condition.value = 'on_failure';
      form.requestSubmit();
      equal(canvas.document.edges.at(-1).condition, 'on_failure', 'Inspector edits edge condition');
      canvas.undo(); equal(canvas.document.edges.at(-1).condition, 'on_success', 'Undo condition edit');
      canvas.redo();
      const safe = canvas.getDocument();
      canvas.connect('deploy', 'build');
      equal(canvas.getDocument(), safe, 'Cycle must not change document/history');

      canvas.select('node', 'test');
      const historyBeforeDelete = canvas.undoStack.length;
      canvas.deleteSelection();
      check(!node('test'), 'Delete removes selected node');
      check(!canvas.document.edges.some(edge => edge.sourceNodeId === 'test' || edge.targetNodeId === 'test'), 'Delete must remove bound edges atomically');
      equal(canvas.undoStack.length, historyBeforeDelete + 1, 'Delete has one history entry');
      canvas.undo(); equal(canvas.getDocument(), safe, 'Undo restores node and all connectors');

      canvas.select('node', 'build');
      let config = canvas.inspector.querySelector('form');
      config.elements.label.value = 'Edited label';
      config.elements.command.value = "printf '<safe>\\n'";
      config.requestSubmit();
      equal(node('build').label, 'Edited label', 'Apply node inspector');
      canvas.undo(); equal(node('build').label, 'Build artifacts', 'Undo inspector');
      canvas.select('node', 'build');
      config = canvas.inspector.querySelector('form');
      config.elements.label.focus();
      config.elements.label.dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, ctrlKey: true, key: 'z' }));
      equal(canvas.getDocument(), safe, 'Text editing shortcuts must not alter canvas history');
      config.elements.label.blur();
      canvas.select('', '');
      const settings = canvas.inspector.querySelector('form');
      settings.elements.scheduleKind.value = 'interval';
      settings.elements.scheduleKind.dispatchEvent(new Event('change'));
      settings.elements.intervalSeconds.value = '120';
      settings.requestSubmit();
      equal(canvas.document.intervalSeconds, 120, 'Workflow schedule inspector');
      equal(canvas.document.expression, '', 'Inactive expression must be cleared');
      canvas.undo(); equal(canvas.document.scheduleKind, 'manual', 'Undo schedule edit');

      const beforeAdd = canvas.getDocument();
      for (const kind of ['command', 'job', 'delay']) {
        canvas.addNode(kind);
        equal(canvas.document.nodes.at(-1).kind, kind, `Add ${kind}`);
        check(canvas.document.nodes.at(-1).x % 16 === 0, 'New nodes snap to grid');
        if (kind === 'job') {
          const form = canvas.inspector.querySelector('form');
          const job = form.elements.jobId;
          check([...job.options].some(option => option.value === 'tick' && option.textContent === 'heartbeat'),
            'Job picker must pair the display name with the stable ID');
          job.value = 'tick';
          form.requestSubmit();
          const saved = canvas.document.nodes.at(-1);
          equal(saved.jobId, 'tick', 'Job reference stores the ID');
          check(card(saved.id).textContent.includes('heartbeat'), 'Job node shows the display name');
          canvas.undo();
        }
        canvas.undo(); equal(canvas.getDocument(), beforeAdd, `Undo add ${kind}`);
      }
      // Leave a moved node + failure connector in the saved document.
      setCamera(0.5);
      const start = center(card('build'));
      pointer(card('build'), 'pointerdown', start);
      pointer(stage, 'pointerup', { x: start.x + 48, y: start.y + 16 });
      canvas.edit(doc => { doc.name = 'Rejected example'; });
      const rejected = canvas.getDocument();
      await canvas.save('validate');
      check(root.querySelector('#workflow-feedback').textContent === 'Rejected example', 'Validation failure must be visible');
      equal(canvas.getDocument(), rejected, 'Validation failure must preserve edits');
      canvas.undo();
      await canvas.save('validate');
      check(root.querySelector('#workflow-feedback').textContent === 'Workflow is valid.', 'Validate request/result');
      await canvas.save('save');
      check(root.querySelector('#workflow-feedback').textContent === 'Saved.', 'Save request/result');
      check(!('camera' in canvas.getDocument()) && !('selection' in canvas.getDocument()), 'Saved JSON excludes ephemeral state');
      equal(node('build').x, 160, 'Saved node x');
      equal(node('build').y, 160, 'Saved node y');
      const saved = canvas.getDocument();
      const camera = { ...canvas.camera };
      const savedHistory = canvas.undoStack.length;
      canvas.destroy();
      window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true }));
      const restored = root.workflowCanvas;
      check(restored !== canvas && !restored.destroyed, 'Back/forward restore must rebind the canvas');
      equal(restored.getDocument(), saved, 'Back/forward restore must keep saved graph edits');
      equal(restored.camera, camera, 'Back/forward restore must keep the camera');
      equal(restored.undoStack.length, savedHistory, 'Back/forward restore must keep history');
      restored.destroy();
    }
    result.textContent = 'PASS';
  } catch (error) { result.textContent = error.stack; }
})();
