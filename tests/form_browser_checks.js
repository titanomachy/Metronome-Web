document.addEventListener('DOMContentLoaded', () => {
  const result = document.createElement('pre');
  result.id = 'browser-test-result';
  document.body.append(result);
  const check = (condition, message) => {
    if (!condition) throw new Error(message);
  };
  try {
    const form = document.querySelector('#job-form');
    const field = (name) => form.elements[name];
    const controls = 'input, select, textarea, button';
    const checkPanels = (selected) => {
      form.querySelectorAll('[data_type_panel]').forEach((panel) => {
        const active = panel.getAttribute('data_type_panel') === selected;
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
    }
    result.textContent = 'PASS';
  } catch (error) {
    result.textContent = error.stack;
  }
});
