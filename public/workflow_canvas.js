/* Dependency-free HTML/SVG workflow editor. World geometry is the JSON v1
 * document; camera, selection and pointer previews belong only to this view. */
(() => {
  'use strict';
  const GRID = 16;
  const NODE_WIDTH = 224;
  const NODE_HEIGHT = 100;
  const COORDINATE_LIMIT = 1000000;
  const SVG_NS = 'http://www.w3.org/2000/svg';
  const clone = value => JSON.parse(JSON.stringify(value));
  const clamp = (value, min, max) => Math.max(min, Math.min(max, value));
  const snap = value => clamp(Math.round(value / GRID) * GRID, -COORDINATE_LIMIT, COORDINATE_LIMIT);
  const element = (tag, text, className) => {
    const node = document.createElement(tag);
    if (text !== undefined) node.textContent = text;
    if (className) node.className = className;
    return node;
  };
  const svgElement = (tag, attributes) => {
    const node = document.createElementNS(SVG_NS, tag);
    for (const [name, value] of Object.entries(attributes)) node.setAttribute(name, value);
    return node;
  };
  const bezier = (source, target) => {
    const bend = Math.max(64, Math.abs(target.x - source.x) / 2);
    return `M ${source.x} ${source.y} C ${source.x + bend} ${source.y}, ${target.x - bend} ${target.y}, ${target.x} ${target.y}`;
  };

  class WorkflowCanvas {
    constructor(root) {
      const previous = root.workflowCanvas;
      this.root = root;
      this.stage = root.querySelector('#workflow-stage');
      this.world = root.querySelector('#workflow-world');
      this.inspector = root.querySelector('#workflow-inspector');
      this.document = previous ? previous.getDocument() : JSON.parse(root.dataset.document);
      this.jobs = JSON.parse(root.dataset.jobs);
      this.run = previous?.run || (root.dataset.run ? JSON.parse(root.dataset.run) : undefined);
      this.editable = root.dataset.editable === 'true';
      this.camera = previous ? { ...previous.camera } : { x: 0, y: 0, zoom: 1 };
      this.selection = previous?.selection;
      this.gesture = undefined;
      this.undoStack = previous?.undoStack || [];
      this.redoStack = previous?.redoStack || [];
      this.savedDocument = previous?.savedDocument || JSON.stringify(this.document);
      this.events = new AbortController();
      this.requests = new AbortController();
      this.destroyed = false;
      this.world.style.setProperty('--wf-node-width', `${NODE_WIDTH}px`);
      this.world.style.setProperty('--wf-node-height', `${NODE_HEIGHT}px`);
      this.bindEvents();
      this.render();
      if (previous) this.applyCamera(); else this.fitToView();
      this.resize = new ResizeObserver(() => this.applyCamera());
      this.resize.observe(this.stage);
      if (this.run) {
        this.updateRun(this.run);
        this.pollTimer = setTimeout(() => this.pollRun(), 1500);
      }
    }

    listen(target, event, callback, options = {}) {
      target.addEventListener(event, callback, { ...options, signal: this.events.signal });
    }

    bindEvents() {
      this.listen(this.stage, 'pointerdown', event => this.pointerDown(event));
      this.listen(this.stage, 'pointermove', event => this.pointerMove(event));
      this.listen(this.stage, 'pointerup', event => this.finishGesture(event));
      for (const event of ['pointercancel', 'lostpointercapture']) {
        this.listen(this.stage, event, pointer => {
          if (pointer.pointerId === this.gesture?.pointerId) this.cancelGesture();
        });
      }
      this.listen(this.stage, 'wheel', event => {
        event.preventDefault();
        if (this.gesture) return;
        const unit = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? this.stage.clientHeight : 1;
        this.zoomAt(this.clientToViewport({ x: event.clientX, y: event.clientY }),
          this.camera.zoom * Math.exp(-event.deltaY * unit * 0.0015));
      }, { passive: false });
      this.listen(this.root, 'click', event => {
        const action = event.target.closest('[data-canvas-action]');
        if (action) this.action(action.dataset.canvasAction);
        const card = event.target.closest('[data-node-id]');
        if (card && !this.gesture) this.select('node', card.dataset.nodeId);
      });
      this.listen(this.root, 'keydown', event => this.keyDown(event));
      this.listen(window, 'blur', () => this.cancelGesture());
      this.listen(window, 'beforeunload', event => {
        if (this.editable && this.savedDocument !== JSON.stringify(this.document)) {
          event.preventDefault();
          event.returnValue = '';
        }
      });
      this.listen(document, 'htmx:beforeCleanupElement', event => {
        if (event.detail.elt.contains(this.root)) this.destroy();
      });
    }

    // Pointer coordinates stay in CSS pixels. Rect ratios also handle positive
    // axis-aligned CSS scale; DPR affects neither world geometry nor dragging.
    clientToViewport(point) {
      const rect = this.stage.getBoundingClientRect();
      return { x: (point.x - rect.left) * this.stage.clientWidth / rect.width,
        y: (point.y - rect.top) * this.stage.clientHeight / rect.height };
    }

    viewportToWorld(point) {
      return { x: (point.x - this.camera.x) / this.camera.zoom,
        y: (point.y - this.camera.y) / this.camera.zoom };
    }

    clientToWorld(point) { return this.viewportToWorld(this.clientToViewport(point)); }

    worldToClient(point) {
      const rect = this.stage.getBoundingClientRect();
      return { x: rect.left + (point.x * this.camera.zoom + this.camera.x) * rect.width / this.stage.clientWidth,
        y: rect.top + (point.y * this.camera.zoom + this.camera.y) * rect.height / this.stage.clientHeight };
    }

    zoomAt(viewport, zoom) {
      const anchor = this.viewportToWorld(viewport);
      this.camera.zoom = clamp(zoom, 0.25, 2);
      this.camera.x = viewport.x - anchor.x * this.camera.zoom;
      this.camera.y = viewport.y - anchor.y * this.camera.zoom;
      this.applyCamera();
    }

    applyCamera() {
      const { x, y, zoom } = this.camera;
      this.world.style.transform = `translate(${x}px, ${y}px) scale(${zoom})`;
      this.stage.style.backgroundSize = `${GRID * zoom}px ${GRID * zoom}px`;
      this.stage.style.backgroundPosition = `${x}px ${y}px`;
      this.root.querySelector('#workflow-zoom').textContent = `${Math.round(zoom * 100)}%`;
    }

    displayNodes() {
      const nodes = [...this.document.nodes];
      // Histories keep IDs/streams, not definitions. Keep removed historical
      // nodes inspectable without adding synthetic geometry to the document.
      for (const snapshot of this.run?.nodes || []) {
        if (!nodes.some(node => node.id === snapshot.nodeId)) {
          nodes.push({ id: snapshot.nodeId, label: `Historical: ${snapshot.nodeId}`, kind: 'delay',
            x: 64 + (nodes.length % 3) * 320, y: Math.max(0, ...nodes.map(node => node.y)) + 160 });
        }
      }
      return nodes;
    }

    fitToView() {
      const nodes = this.displayNodes();
      if (!nodes.length) return;
      const left = Math.min(...nodes.map(node => node.x));
      const top = Math.min(...nodes.map(node => node.y));
      const width = Math.max(...nodes.map(node => node.x + NODE_WIDTH)) - left;
      const height = Math.max(...nodes.map(node => node.y + NODE_HEIGHT)) - top;
      const zoom = clamp(Math.min((this.stage.clientWidth - 80) / width,
        (this.stage.clientHeight - 80) / height, 1), 0.25, 2);
      this.camera = { zoom, x: (this.stage.clientWidth - width * zoom) / 2 - left * zoom,
        y: (this.stage.clientHeight - height * zoom) / 2 - top * zoom };
      this.applyCamera();
    }

    getDocument() { return clone(this.document); }

    commit(before, next) {
      if (!this.editable || this.busy) return;
      if (JSON.stringify(before) === JSON.stringify(next)) return;
      this.undoStack.push(clone(before));
      if (this.undoStack.length > 100) this.undoStack.shift();
      this.redoStack = [];
      this.document = clone(next);
      this.render();
      this.feedback('Unsaved changes');
    }

    edit(change) {
      if (!this.editable || this.busy) return;
      this.cancelGesture();
      const next = this.getDocument();
      change(next);
      this.commit(this.document, next);
    }

    undo() {
      if (!this.editable || this.busy) return;
      this.cancelGesture();
      if (!this.undoStack.length) return;
      this.redoStack.push(this.getDocument());
      this.document = this.undoStack.pop();
      this.render();
      this.feedback('Undone; save to keep these changes.');
    }

    redo() {
      if (!this.editable || this.busy) return;
      this.cancelGesture();
      if (!this.redoStack.length) return;
      this.undoStack.push(this.getDocument());
      this.document = this.redoStack.pop();
      this.render();
      this.feedback('Redone; save to keep these changes.');
    }

    render() {
      this.world.replaceChildren();
      this.edges = svgElement('svg', { class: 'workflow-edges', 'aria-label': 'Conditional edges' });
      this.world.append(this.edges);
      for (const node of this.displayNodes()) this.world.append(this.nodeCard(node));
      this.renderEdges();
      this.renderInspector();
      this.updateHistoryButtons();
    }

    nodeSummary(node) {
      const job = node.jobId && this.jobs.find(job => job.id === node.jobId);
      return job?.name || node.jobId || node.command || `${node.delayMs || 0} ms`;
    }

    nodeCard(node) {
      const card = element('div', undefined, 'workflow-node');
      card.dataset.nodeId = node.id;
      card.tabIndex = 0;
      card.setAttribute('role', 'button');
      card.setAttribute('aria-label', node.label);
      card.style.left = `${node.x}px`;
      card.style.top = `${node.y}px`;
      card.classList.toggle('selected', this.selection?.kind === 'node' && this.selection.id === node.id);
      card.dataset.status = this.run ? this.run.nodes.find(run => run.nodeId === node.id)?.status || 'not_in_run' : '';
      card.append(element('strong', node.label), element('small', node.kind));
      card.append(element('span', this.run ? card.dataset.status : this.nodeSummary(node)));
      if (this.editable) {
        for (const direction of ['input', 'output']) {
          const port = element('button', '', `workflow-port ${direction}`);
          port.type = 'button';
          port.dataset.port = direction;
          port.setAttribute('aria-label', `${node.label} ${direction} port`);
          card.append(port);
        }
      }
      return card;
    }

    endpoint(id, port) {
      const node = this.displayNodes().find(node => node.id === id);
      return { x: node.x + (port === 'output' ? NODE_WIDTH : 0), y: node.y + NODE_HEIGHT / 2 };
    }

    renderEdges() {
      this.edges.replaceChildren();
      for (const edge of this.document.edges) {
        const source = this.endpoint(edge.sourceNodeId, 'output');
        const target = this.endpoint(edge.targetNodeId, 'input');
        const path = svgElement('path', { d: bezier(source, target), 'data-edge-id': edge.id,
          class: `workflow-edge ${edge.condition}${this.selection?.id === edge.id && this.selection.kind === 'edge' ? ' selected' : ''}` });
        const label = svgElement('text', { x: (source.x + target.x) / 2, y: (source.y + target.y) / 2 - 10,
          'data-edge-id': edge.id, class: 'workflow-edge-label', 'text-anchor': 'middle' });
        label.textContent = edge.condition;
        this.edges.append(path, label);
      }
      if (this.gesture?.kind === 'edge') {
        this.edges.append(svgElement('path', { d: bezier(this.endpoint(this.gesture.nodeId, 'output'), this.gesture.end),
          class: 'workflow-edge draft' }));
      }
    }

    select(kind, id) {
      this.selection = id ? { kind, id } : undefined;
      for (const card of this.world.querySelectorAll('[data-node-id]')) {
        card.classList.toggle('selected', kind === 'node' && card.dataset.nodeId === id);
      }
      this.renderEdges();
      this.renderInspector();
    }

    pointerDown(event) {
      if (this.busy || ![0, 1].includes(event.button)) return;
      if (this.gesture) { this.cancelGesture(); return; }
      const card = event.target.closest('[data-node-id]');
      const edge = event.target.closest('[data-edge-id]');
      if (edge && event.button === 0) { this.select('edge', edge.dataset.edgeId); return; }
      const point = { x: event.clientX, y: event.clientY };
      const base = { pointerId: event.pointerId, before: this.getDocument() };
      if (card && event.button === 0) {
        const nodeId = card.dataset.nodeId;
        this.select('node', nodeId);
        if (!this.editable) return;
        if (event.target.dataset.port === 'output') {
          this.gesture = { ...base, kind: 'edge', nodeId, end: this.clientToWorld(point) };
        } else if (event.target.dataset.port === 'input') return;
        else {
          const node = this.document.nodes.find(node => node.id === nodeId);
          this.gesture = { ...base, kind: 'node', nodeId, start: this.clientToWorld(point), x: node.x, y: node.y };
        }
      } else {
        this.select('', '');
        this.gesture = { ...base, kind: 'pan', start: this.clientToViewport(point), camera: { ...this.camera } };
      }
      event.preventDefault();
      this.stage.focus({ preventScroll: true });
      if (event.isTrusted) this.stage.setPointerCapture(event.pointerId);
    }

    pointerMove(event) {
      const gesture = this.gesture;
      if (!gesture || event.pointerId !== gesture.pointerId) return;
      const point = { x: event.clientX, y: event.clientY };
      if (gesture.kind === 'pan') {
        const viewport = this.clientToViewport(point);
        this.camera.x = gesture.camera.x + viewport.x - gesture.start.x;
        this.camera.y = gesture.camera.y + viewport.y - gesture.start.y;
        this.applyCamera();
      } else if (gesture.kind === 'node') {
        const world = this.clientToWorld(point);
        const node = this.document.nodes.find(node => node.id === gesture.nodeId);
        node.x = snap(gesture.x + world.x - gesture.start.x);
        node.y = snap(gesture.y + world.y - gesture.start.y);
        const card = [...this.world.querySelectorAll('[data-node-id]')].find(card => card.dataset.nodeId === node.id);
        card.style.left = `${node.x}px`;
        card.style.top = `${node.y}px`;
        this.renderEdges();
      } else {
        gesture.end = this.clientToWorld(point);
        this.renderEdges();
      }
    }

    releaseGesture() {
      const gesture = this.gesture;
      this.gesture = undefined;
      if (gesture && this.stage.hasPointerCapture(gesture.pointerId)) this.stage.releasePointerCapture(gesture.pointerId);
      return gesture;
    }

    cancelGesture() {
      const gesture = this.releaseGesture();
      if (!gesture) return;
      if (gesture.kind === 'node') { this.document = gesture.before; this.render(); }
      if (gesture.kind === 'pan') { this.camera = gesture.camera; this.applyCamera(); }
      this.renderEdges();
    }

    finishGesture(event) {
      if (!this.gesture || this.gesture.pointerId !== event.pointerId) return;
      this.pointerMove(event);
      const gesture = this.releaseGesture();
      if (gesture.kind === 'node') this.commit(gesture.before, this.document);
      if (gesture.kind === 'edge') {
        const port = document.elementFromPoint(event.clientX, event.clientY)?.closest('[data-port="input"]');
        if (port && this.stage.contains(port)) this.connect(gesture.nodeId, port.closest('[data-node-id]').dataset.nodeId);
      }
      this.renderEdges();
    }

    connect(sourceNodeId, targetNodeId) {
      const reachable = new Set([targetNodeId]);
      for (let changed = true; changed;) {
        changed = false;
        for (const edge of this.document.edges) {
          if (reachable.has(edge.sourceNodeId) && !reachable.has(edge.targetNodeId)) {
            reachable.add(edge.targetNodeId); changed = true;
          }
        }
      }
      if (reachable.has(sourceNodeId)) { this.feedback('This connection would create a cycle.'); return; }
      this.edit(doc => doc.edges.push({ id: this.freshId('edge'), sourceNodeId, targetNodeId, condition: 'on_success' }));
    }

    freshId(prefix) {
      const ids = new Set([...this.document.nodes, ...this.document.edges].map(item => item.id));
      let index = 1;
      while (ids.has(`${prefix}-${index}`)) index++;
      return `${prefix}-${index}`;
    }

    addNode(kind) {
      const position = this.viewportToWorld({ x: this.stage.clientWidth / 2, y: this.stage.clientHeight / 2 });
      const node = { id: this.freshId(kind), label: `New ${kind}`, kind, jobId: '', command: '',
        workingDirectory: '', timeoutMs: 60000, delayMs: 0, x: snap(position.x), y: snap(position.y) };
      if (kind === 'command') node.command = "printf 'hello\\n'";
      if (kind === 'delay') node.delayMs = 1000;
      if (kind === 'job') {
        if (!this.jobs.length) { this.feedback('Create a job before adding a linked job node.'); return; }
        node.jobId = this.jobs[0].id;
      }
      this.selection = { kind: 'node', id: node.id };
      this.edit(doc => doc.nodes.push(node));
    }

    deleteSelection() {
      const selected = this.selection;
      if (!selected) return;
      this.edit(doc => {
        if (selected.kind === 'node') {
          doc.nodes = doc.nodes.filter(node => node.id !== selected.id);
          doc.edges = doc.edges.filter(edge => edge.sourceNodeId !== selected.id && edge.targetNodeId !== selected.id);
        } else doc.edges = doc.edges.filter(edge => edge.id !== selected.id);
      });
      this.selection = undefined;
      this.renderInspector();
    }

    field(form, name, caption, value, options = {}) {
      const label = element('label', undefined, 'field-label');
      label.append(element('span', caption));
      let input;
      if (options.choices) {
        input = element('select');
        for (const choice of options.choices) {
          const value = typeof choice === 'string' ? choice : choice.id;
          const option = element('option', choice.name || value);
          option.value = value;
          input.append(option);
        }
      } else input = element(options.multiline ? 'textarea' : 'input');
      input.name = name;
      input.value = value;
      for (const [key, setting] of Object.entries(options)) {
        if (!['choices', 'multiline'].includes(key)) input[key] = setting;
      }
      label.append(input);
      form.append(label);
      return input;
    }

    editorForm(title, apply) {
      this.inspector.append(element('h3', title));
      const form = element('form');
      form.addEventListener('submit', event => {
        event.preventDefault();
        if (form.reportValidity() && !this.busy) apply(new FormData(form));
      });
      this.inspector.append(form);
      return form;
    }

    submitButton(form, text = 'Apply changes') {
      const button = element('button', text, 'ghost-button');
      button.type = 'submit';
      form.append(button);
    }

    renderInspector() {
      this.inspector.replaceChildren();
      const selected = this.selection;
      if (!selected) {
        if (this.editable) this.workflowSettings();
        else this.inspector.append(element('p', 'Select a node or edge to inspect it.'));
        return;
      }
      if (selected.kind === 'edge') {
        const edge = this.document.edges.find(edge => edge.id === selected.id);
        if (!edge) return;
        this.inspector.append(element('h3', 'Connection'));
        this.inspector.append(element('p', `${edge.sourceNodeId} → ${edge.targetNodeId}`));
        if (this.editable) {
          const form = this.editorForm('Condition', data => this.edit(doc => {
            doc.edges.find(item => item.id === edge.id).condition = data.get('condition');
          }));
          this.field(form, 'condition', 'Run target when', edge.condition, { choices: ['on_success', 'on_failure', 'always'] });
          this.submitButton(form);
          this.deleteButton();
        } else this.inspector.append(element('p', edge.condition));
        return;
      }
      const node = this.displayNodes().find(node => node.id === selected.id);
      if (!node) return;
      if (this.editable) this.nodeSettings(node);
      else {
        this.inspector.append(element('h3', node.label));
        this.inspector.append(element('p', this.nodeSummary(node)));
        if (this.run) this.runInspector(node.id);
      }
    }

    workflowSettings() {
      const workflow = this.document;
      const form = this.editorForm('Workflow settings', data => this.edit(doc => {
        for (const key of ['id', 'name', 'description', 'scheduleKind', 'state']) doc[key] = data.get(key);
        doc.expression = ['cron', 'timer', 'one-shot'].includes(doc.scheduleKind) ? data.get('expression') : '';
        doc.intervalSeconds = doc.scheduleKind === 'interval' ? Number(data.get('intervalSeconds')) : 0;
      }));
      this.field(form, 'id', 'ID', workflow.id, { required: true, pattern: '[A-Za-z0-9_-]{1,64}', readOnly: this.root.dataset.saveUrl !== '/workflows' });
      this.field(form, 'name', 'Name', workflow.name, { required: true, maxLength: 256 });
      this.field(form, 'description', 'Description', workflow.description, { multiline: true, maxLength: 4096 });
      this.field(form, 'state', 'Schedule state', workflow.state, { choices: ['running', 'paused', 'stopped'] });
      const schedule = this.field(form, 'scheduleKind', 'Schedule', workflow.scheduleKind,
        { choices: ['manual', 'interval', 'cron', 'timer', 'one-shot'] });
      const interval = this.field(form, 'intervalSeconds', 'Interval (seconds)', workflow.intervalSeconds || 60,
        { type: 'number', min: 1, max: 31536000, required: true });
      const expression = this.field(form, 'expression', 'Schedule expression', workflow.expression,
        { required: true, maxLength: 1024 });
      const toggle = () => {
        interval.disabled = schedule.value !== 'interval';
        interval.parentElement.hidden = interval.disabled;
        expression.disabled = !['cron', 'timer', 'one-shot'].includes(schedule.value);
        expression.parentElement.hidden = expression.disabled;
      };
      schedule.addEventListener('change', toggle);
      toggle();
      form.append(element('p', 'Cron: five fields. Timer: Metronome OnCalendar. One-shot: YYYY-MM-DDTHH:mm Europe/Amsterdam.', 'form-help'));
      this.submitButton(form);
    }

    nodeSettings(node) {
      const form = this.editorForm('Node inspector', data => {
        const kind = data.get('kind');
        this.edit(doc => {
          const current = doc.nodes.find(item => item.id === node.id);
          Object.assign(current, { label: data.get('label'), kind,
            jobId: kind === 'job' ? data.get('jobId') : '', command: kind === 'command' ? data.get('command') : '',
            workingDirectory: kind === 'command' ? data.get('workingDirectory') : '',
            timeoutMs: kind === 'command' ? Number(data.get('timeoutMs')) : 60000,
            delayMs: kind === 'delay' ? Number(data.get('delayMs')) : 0 });
        });
      });
      this.field(form, 'id', 'Node ID', node.id, { readOnly: true });
      this.field(form, 'label', 'Label', node.label, { required: true, maxLength: 256 });
      const kind = this.field(form, 'kind', 'Kind', node.kind, { choices: ['job', 'command', 'delay'] });
      const job = this.field(form, 'jobId', 'Existing job', node.jobId, { choices: this.jobs, required: true });
      const command = this.field(form, 'command', 'Shell command', node.command, { multiline: true, required: true, maxLength: 4096 });
      const directory = this.field(form, 'workingDirectory', 'Working directory', node.workingDirectory, { maxLength: 1024 });
      const timeout = this.field(form, 'timeoutMs', 'Timeout (ms)', node.timeoutMs, { type: 'number', min: 1, max: 86400000, required: true });
      const delay = this.field(form, 'delayMs', 'Delay (ms)', node.delayMs, { type: 'number', min: 0, max: 86400000, required: true });
      const toggle = () => {
        for (const [input, activeKind] of [[job, 'job'], [command, 'command'], [directory, 'command'], [timeout, 'command'], [delay, 'delay']]) {
          input.disabled = kind.value !== activeKind;
          input.parentElement.hidden = input.disabled;
        }
      };
      kind.addEventListener('change', toggle);
      toggle();
      this.submitButton(form);
      this.deleteButton();
    }

    deleteButton() {
      const button = element('button', 'Delete selection', 'ghost-button');
      button.type = 'button';
      button.addEventListener('click', () => this.deleteSelection());
      this.inspector.append(button);
    }

    runInspector(nodeId) {
      const snapshot = this.run.nodes.find(node => node.nodeId === nodeId);
      if (!snapshot) { this.inspector.append(element('p', 'This node was not part of this run.')); return; }
      const metrics = element('p');
      metrics.dataset.runMetrics = '';
      this.inspector.append(metrics);
      for (const stream of ['stdout', 'stderr']) {
        this.inspector.append(element('h4', stream));
        const output = element('pre', snapshot[stream]);
        output.dataset.runStream = stream;
        this.inspector.append(output);
      }
      if (this.root.dataset.operator === 'true') {
        const replay = element('button', 'Replay from node', 'ghost-button');
        replay.dataset.replayNode = nodeId;
        replay.addEventListener('click', () => this.replay(nodeId));
        this.inspector.append(replay);
      }
      this.updateRunInspector();
    }

    updateRunInspector() {
      const snapshot = this.run.nodes.find(node => node.nodeId === this.selection?.id);
      if (!snapshot) return;
      const metrics = this.inspector.querySelector('[data-run-metrics]');
      if (metrics) metrics.textContent = `${snapshot.status} · ${snapshot.durationMs} ms · exit ${snapshot.exitCode ?? '—'}`;
      for (const output of this.inspector.querySelectorAll('[data-run-stream]')) {
        const text = snapshot[output.dataset.runStream];
        if (output.textContent !== text) output.textContent = text;
      }
      const replay = this.inspector.querySelector('[data-replay-node]');
      if (replay) replay.disabled = !this.run.completedAt || this.busy;
    }

    updateHistoryButtons() {
      for (const [action, stack] of [['undo', this.undoStack], ['redo', this.redoStack]]) {
        const button = this.root.querySelector(`[data-canvas-action="${action}"]`);
        if (button) button.disabled = !stack.length || this.busy;
      }
    }

    action(action) {
      this.cancelGesture();
      const center = { x: this.stage.clientWidth / 2, y: this.stage.clientHeight / 2 };
      if (action === 'fit') this.fitToView();
      else if (action === 'zoom-in') this.zoomAt(center, this.camera.zoom * 1.2);
      else if (action === 'zoom-out') this.zoomAt(center, this.camera.zoom / 1.2);
      else if (action === 'settings') this.select('', '');
      else if (!this.editable || this.busy) return;
      else if (action.startsWith('add-')) this.addNode(action.slice(4));
      else if (action === 'undo') this.undo();
      else if (action === 'redo') this.redo();
      else if (action === 'save' || action === 'validate') this.save(action);
    }

    keyDown(event) {
      if (event.isComposing || event.target.closest('input, textarea, select, [contenteditable]')) return;
      if (event.key === 'Escape') { this.cancelGesture(); return; }
      if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === 'z') {
        event.preventDefault();
        if (event.shiftKey) this.redo(); else this.undo();
      } else if (event.key === 'Delete' || event.key === 'Backspace') {
        if (this.editable) { event.preventDefault(); this.deleteSelection(); }
      } else if (event.key === 'Enter' && event.target.dataset.nodeId) this.select('node', event.target.dataset.nodeId);
    }

    feedback(message) { this.root.querySelector('#workflow-feedback').textContent = message; }

    async request(url, options = {}) {
      const response = await fetch(url, { credentials: 'same-origin', cache: 'no-store',
        ...options, signal: this.requests.signal,
        headers: { Accept: 'application/json', 'X-CSRF-Token': this.root.dataset.csrf, ...options.headers } });
      const data = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(data.error || `Request failed (${response.status}). Reload if your session expired.`);
      return data;
    }

    async save(action) {
      if (!this.editable || this.busy || this.destroyed) return;
      this.cancelGesture();
      this.busy = true;
      this.root.setAttribute('aria-busy', 'true');
      this.updateHistoryButtons();
      try {
        const data = await this.request(action === 'validate' ? '/workflows/validate' : this.root.dataset.saveUrl,
          { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(this.document) });
        if (action === 'save') {
          this.document = data.workflow;
          this.savedDocument = JSON.stringify(this.document);
          this.root.dataset.saveUrl = data.href;
          history.replaceState(null, '', data.href);
          this.render();
          this.root.dispatchEvent(new CustomEvent('canvas:saved', { detail: this.getDocument() }));
        }
        this.feedback(action === 'save' ? 'Saved.' : 'Workflow is valid.');
      } catch (error) {
        if (error.name !== 'AbortError') this.feedback(error.message);
      } finally {
        this.busy = false;
        this.root.removeAttribute('aria-busy');
        this.updateHistoryButtons();
      }
    }

    updateRun(data) {
      this.run = data;
      const status = document.querySelector('#workflow-run-status');
      if (status) status.textContent = `${data.status} · Started ${data.startedAt} (UTC)`;
      for (const card of this.world.querySelectorAll('[data-node-id]')) {
        card.dataset.status = data.nodes.find(node => node.nodeId === card.dataset.nodeId)?.status || 'not_in_run';
        card.querySelector('span').textContent = card.dataset.status;
      }
      this.updateRunInspector();
    }

    async pollRun() {
      if (this.destroyed || this.run.completedAt) return;
      try {
        this.updateRun(await this.request(this.root.dataset.statusUrl));
        this.feedback('');
      } catch (error) {
        if (error.name !== 'AbortError') this.feedback('Live update failed; retrying…');
      } finally {
        if (!this.destroyed && !this.run.completedAt) this.pollTimer = setTimeout(() => this.pollRun(), 1500);
      }
    }

    async replay(nodeId) {
      if (this.busy || !this.run.completedAt) return;
      this.busy = true;
      this.updateRunInspector();
      try {
        const data = await this.request(this.root.dataset.statusUrl.replace(/\/status$/, '/replay'),
          { method: 'POST', body: new URLSearchParams({ nodeId }) });
        location.assign(data.href);
      } catch (error) {
        if (error.name !== 'AbortError') this.feedback(error.message);
      } finally { this.busy = false; this.updateRunInspector(); }
    }

    destroy() {
      this.cancelGesture();
      this.destroyed = true;
      this.events.abort();
      this.requests.abort();
      clearTimeout(this.pollTimer);
      this.resize.disconnect();
    }
  }

  const initialize = () => {
    const root = document.querySelector('#workflow-editor');
    if (root && (!root.workflowCanvas || root.workflowCanvas.destroyed)) root.workflowCanvas = new WorkflowCanvas(root);
  };
  initialize();
  window.addEventListener('pagehide', () => document.querySelector('#workflow-editor')?.workflowCanvas?.destroy());
  window.addEventListener('pageshow', initialize);
})();
