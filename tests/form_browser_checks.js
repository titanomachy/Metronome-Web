document.addEventListener('DOMContentLoaded', async () => {
  const result = document.createElement('pre');
  result.id = 'browser-test-result';
  document.body.append(result);
  const check = (condition, message) => {
    if (!condition) throw new Error(message);
  };
  try {
    if (location.pathname === '/playground') {
      const form = document.querySelector('#playground-form');
      const deploy = document.querySelector('.deploy-all');
      check(deploy.form === form, 'Deploy button is not attached to its form');
      let request;
      form.addEventListener('htmx:configRequest', (event) => {
        request = event.detail;
        event.preventDefault();
      }, { once: true });
      form.elements.code.value += '\n# edited sample';
      deploy.click();
      check(request?.verb === 'post' && request.path === '/playground/deploy',
        'Deploy did not submit through HTMX');
      check(request.parameters.csrf_token === 'browser-test-token', 'Deploy omitted CSRF token');
      check(request.parameters.code.endsWith('# edited sample'), 'Deploy omitted editor text');
      const swapped = new Promise((resolve) => {
        document.addEventListener('htmx:afterSwap', resolve, { once: true });
      });
      deploy.click();
      await swapped;
      check(document.getElementById('playground-result').textContent.includes('invalid declaration'),
        'Playground validation response was not displayed');
      check(form.elements.code.value.endsWith('# edited sample'), 'Validation discarded the edited code');
      result.textContent = 'PASS';
      return;
    }
    const form = document.querySelector('#job-form');
    const field = (name) => form.elements[name];
    const controls = 'input, select, textarea, button';
    const checkPanels = (selected) => {
      form.querySelectorAll('[data-type-panel]').forEach((panel) => {
        const active = panel.getAttribute('data-type-panel') === selected;
        panel.querySelectorAll(controls).forEach((control) => {
          check(control.disabled !== active, `Incorrect disabled state: ${control.name}`);
        });
      });
    };

    if (location.search === '?no-app') {
      checkPanels('cron');
      field('name').value = 'native-submit';
      field('execution_command').value = 'printf test';
      check(form.checkValidity(), 'Inactive required controls block native submission');
      check(!new FormData(form).has('run_at'), 'Inactive run_at is submitted');
    } else if (location.pathname === '/error') {
      checkPanels('one-shot');
      check(field('run_date').value === '2030-07-14', 'Error date was discarded');
      check(field('run_time').value === '11:15 PM', 'Error time was discarded');
      check(field('time_notation').value === '12', 'Error notation was discarded');
      check(field('run_at_timezone').value === 'Unknown/Zone', 'Error timezone was discarded');
      check(field('run_at').value === '2030-07-14T23:15', 'Error clock was not synchronized');
    } else {
      field('environment').value = 'PRIVATE_SETTING=child-only';
      field('secret_refs').value = 'TOKEN=private-name';
      let parameters;
      // Capture the values HTMX has actually serialized, then cancel transport.
      form.addEventListener('htmx:configRequest', (event) => {
        parameters = { ...event.detail.parameters };
        event.preventDefault();
      });
      const change = (element, value) => {
        parameters = undefined;
        if (value !== undefined) element.value = value;
        element.dispatchEvent(new Event('change', { bubbles: true }));
        check(parameters, `HTMX did not serialize ${element.name}`);
        return parameters;
      };
      const select = (kind) => {
        const radio = form.querySelector(`input[name="scheduler_type"][value="${kind}"]`);
        radio.checked = true;
        const values = change(radio);
        checkPanels(kind);
        check(values.scheduler_type === kind, 'HTMX serialized the old scheduler type');
        check(!('csrf_token' in values), 'Preview leaked the CSRF field');
        check(!('environment' in values) && !('secret_refs' in values), 'Preview serialized private job environment');
        return values;
      };
      checkPanels('cron');
      field('csrf_token')?.setAttribute('value', 'secret');
      field('interval_value').value = '7';
      let values = select('interval');
      check(values.interval_value === '7', 'First interval change serialized disabled controls');
      check(!('minute' in values) && !('run_at' in values), 'Inactive fields leaked');
      values = select('timer');
      check('oncalendar' in values && !('interval_value' in values), 'Timer panel was stale');
      const preset = form.querySelector('[data-timer-value="daily Europe/Amsterdam"]');
      check(preset && preset.dataset.timerValue === 'daily Europe/Amsterdam', 'Preset data attribute missing');
      preset.click();
      check(field('oncalendar').value === 'daily Europe/Amsterdam', 'Timer preset did not update its input');
      select('one-shot');
      field('run_date').value = '2030-07-14';
      field('run_time').value = '23:15';
      field('time_notation').value = '24';
      values = change(field('run_at_timezone'), 'UTC');
      check(values.run_at === '2030-07-14T23:15', 'One-shot change serialized stale run_at');
      values = change(field('time_notation'), '12');
      check(field('run_time').value === '11:15 PM', '12-hour conversion failed');
      check(values.run_at === '2030-07-14T23:15', '12-hour change serialized stale run_at');
      values = change(field('run_time'), '12:05 AM');
      check(values.run_at === '2030-07-14T00:05', '12-hour midnight serialized incorrectly');
      values = change(field('run_time'), 'invalid');
      check(values.run_at === '', 'Invalid time reused a previous valid run_at');
      // Submit synchronization also covers callers that set values without events.
      field('run_time').value = '01:30 PM';
      form.addEventListener('submit', (event) => event.preventDefault(), { once: true });
      form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
      check(new FormData(form).get('run_at') === '2030-07-14T13:30', 'Submit used stale run_at');
      values = select('cron');
      check('minute' in values && !('run_at' in values), 'Switch back to cron leaked one-shot');

      const copy = document.querySelector('[data-copy-target]');
      const label = copy.querySelector('[data-copy-label]');
      const status = copy.nextElementSibling;
      const icon = copy.querySelector('.material-symbols-outlined');
      const originalLabel = label.textContent;
      check(status && status.hasAttribute('data-copy-status') &&
        status.getAttribute('role') === 'status' && status.textContent === '',
        'External live status region missing or non-empty at rest');
      check(!label.hasAttribute('role') && !label.hasAttribute('aria-live'),
        'Live region attributes must not be nested inside the copy button');
      const pending = [];
      const unhandled = [];
      window.addEventListener('unhandledrejection', (event) => unhandled.push(event.reason));
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: {
        writeText: (text) => new Promise((resolve, reject) => pending.push({ text, resolve, reject })),
      } });
      // Reinitialization after HTMX swaps must not register extra handlers.
      document.dispatchEvent(new Event('htmx:afterSwap'));
      copy.click();
      document.querySelector('#dsl-preview').textContent = 'updated preview';
      copy.click();
      check(pending.length === 2, 'Copy handler registered more than once');
      check(pending[1].text === 'updated preview', 'Copy used an old preview');
      pending[1].resolve();
      await Promise.resolve();
      check(label.textContent === 'Copied to clipboard', 'Copy success feedback missing');
      check(status.textContent.trim() === 'Copied to clipboard', 'Live status announcement missing');
      pending[0].reject(new Error('older click denied'));
      await Promise.resolve();
      check(label.textContent === 'Copied to clipboard', 'Older promise overwrote latest feedback');
      await new Promise((resolve) => setTimeout(resolve, 1500));
      check(label.textContent === originalLabel, 'Repeated clicks corrupted the original label');
      check(status.textContent === '', 'Live status region did not clear after timeout');
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: undefined });
      copy.click();
      check(label.textContent === 'Copy failed; try again', 'Unavailable clipboard was not handled');
      check(status.textContent.trim() === 'Copy failed; try again', 'Failure live status missing');
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: {
        writeText: () => { throw new Error('clipboard denied'); },
      } });
      copy.click();
      check(label.textContent === 'Copy failed; try again', 'Synchronous clipboard error escaped');
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: {
        writeText: () => Promise.reject(new Error('clipboard rejected')),
      } });
      copy.click();
      await Promise.resolve();
      check(label.textContent === 'Copy failed; try again', 'Clipboard rejection was not handled');
      await new Promise((resolve) => setTimeout(resolve, 1500));
      check(label.textContent === originalLabel, 'Failure feedback did not reset');
      check(status.textContent === '', 'Failure live status did not clear after timeout');
      check(copy.querySelector('.material-symbols-outlined') === icon &&
        icon.textContent === 'content_copy', 'Copy destroyed the icon');
      check(copy.querySelector('[data-copy-label]') === label, 'Copy replaced the label node');
      check(unhandled.length === 0, 'Clipboard error became an unhandled rejection');
    }
    result.textContent = 'PASS';
  } catch (error) {
    result.textContent = error.stack;
  }
});
