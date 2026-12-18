document.addEventListener('DOMContentLoaded', async () => {
  let result = 'PASS';
  const check = (condition, message) => { if (!condition) throw new Error(message); };
  const until = async (condition, description = 'polling or chart initialization') => {
    const deadline = performance.now() + 20000;
    while (performance.now() < deadline) {
      if (condition()) return;
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    throw new Error(`Timed out waiting for ${description}`);
  };
  try {
    if (location.pathname === '/secrets') {
      check(!document.documentElement.outerHTML.includes('browser-private-value'), 'Plaintext secret reached the browser');
      const form = document.querySelector('form[action="/secrets"]');
      check(form.elements.value.type === 'password' && form.elements.value.value === '', 'Secret input must start empty');
      form.elements.name.value = 'new-token';
      form.elements.value.value = 'typed-once';
      check(form.checkValidity(), 'Secret form native validation failed');
      check(new FormData(form).get('value') === 'typed-once', 'New secret value not submitted');
      for (const mutation of document.querySelectorAll('form[method="post"]')) {
        check(new FormData(mutation).get('csrf_token'), 'Secret form lost CSRF token');
      }
      return;
    }
    if (location.pathname === '/jobs') {
      const batchForm = document.getElementById('jobs-batch-delete-form');
      check(batchForm && new FormData(batchForm).get('csrf_token'), 'Batch delete form missing CSRF token');
      check(new FormData(batchForm).get('confirm') === 'batch-delete', 'Batch delete confirm token missing');
      const tickRow = document.getElementById('inventory-status-tick').closest('.inventory-row');
      check(document.getElementById('jobs-runtime-poll').getAttribute('hx-trigger') === 'every 10s',
        'Inventory polling interval changed');
      check(tickRow.querySelector('.inventory-result').textContent.includes('Failed'), 'Initial run status missing');
      check(tickRow.querySelector('.inventory-next-run').textContent.trim() === 'Pending', 'Initial fire time missing');
      const checkLiveUpdate = async () => {
        await until(() => tickRow.querySelector('.inventory-result').textContent.includes('Success') &&
          tickRow.querySelector('.inventory-next-run').textContent.trim().startsWith('in '),
          'HTMX to refresh the job status and next fire time');
        check(tickRow.isConnected, 'Polling replaced the inventory row');
        check(tickRow.classList.contains('inventory-row-running') &&
          tickRow.querySelector('.inventory-state-running'), 'Polling left the failure styling behind');
        const clock = document.getElementById('inventory-next-tick');
        const countdown = clock.textContent;
        await until(() => clock.textContent !== countdown, 'the next fire time countdown to tick');
        check(clock.isConnected, 'Countdown waited for another poll');
      };
      if (location.search.includes('tag=ops')) {
        check(document.querySelector('input[name="tag"]').value === 'ops', 'Exact tag filter lost');
        const rows = [...document.querySelectorAll('.inventory-row')];
        check(rows.length === 1 && rows[0].textContent.includes('tick'), 'Tag filter selected wrong jobs');
        check(document.querySelectorAll('.bulk-actions form').length === 3, 'Bulk actions missing');
        for (const form of document.querySelectorAll('.bulk-actions form, .inventory-action-form, #jobs-batch-delete-form')) {
          check(new URL(form.action).searchParams.get('tag') === 'ops', 'Action lost tag filter');
          check(new FormData(form).get('csrf_token'), 'Bulk action lost CSRF token');
        }
        await checkLiveUpdate();
        check(document.querySelectorAll('.inventory-row').length === 1, 'Polling lost the tag filter');
        return;
      }
      const boxes = [...document.querySelectorAll('[data-batch-job-checkbox]')];
      check(boxes.length >= 2, 'Expected multiple jobs on /jobs for batch delete test');
      const selectAll = document.getElementById('jobs-select-all');
      const countEl = document.querySelector('[data-batch-count]');
      const trigger = document.getElementById('jobs-batch-delete-trigger');
      const clearBtn = document.querySelector('[data-batch-clear]');
      const dialog = document.getElementById('batch-delete-dialog');
      check(countEl.textContent === '0 jobs selected', 'Initial batch count wrong');
      check(trigger.getAttribute('aria-disabled') === 'true', 'Trigger must start aria-disabled');
      check(clearBtn.hidden === true, 'Clear button should start hidden');
      trigger.click();
      check(!dialog.open, 'Dialog opened with zero jobs selected');

      boxes[0].click();
      const groupForm = document.getElementById('jobs-group-form');
      const choice = groupForm.elements.group_choice;
      choice.value = 'Production monitoring';
      choice.dispatchEvent(new Event('change'));
      const groupData = new FormData(groupForm);
      check(groupData.get('job_ids') === boxes[0].value && groupData.get('group_color') === 'blue' &&
        groupForm.checkValidity(), 'Group assignment lost selection or existing color');
      check(tickRow.querySelector('.job-group').textContent === choice.value, 'Group badge missing after poll');
      check(countEl.textContent === '1 job selected', 'Single selection count wrong');
      check(selectAll.indeterminate === true && selectAll.checked === false, 'Select-all indeterminate state wrong');
      check(boxes[0].closest('.inventory-row').classList.contains('inventory-row-selected'), 'Selected row highlight missing');
      check(trigger.getAttribute('aria-disabled') === 'false', 'Trigger stayed disabled after selecting job');
      check(clearBtn.hidden === false, 'Clear button stayed hidden after selecting job');

      selectAll.click();
      check(boxes.every((cb) => cb.checked), 'Select-all did not check every row');
      check(selectAll.indeterminate === false && selectAll.checked === true, 'Select-all checked state wrong');

      trigger.click();
      check(dialog.open === true && dialog.matches(':modal'), 'Native modal dialog did not open');
      const previewItems = [...document.querySelectorAll('#batch-delete-dialog-list li')];
      check(previewItems.length === boxes.length, 'Dialog preview list count mismatch');
      const focused = document.activeElement;
      await checkLiveUpdate();
      check(dialog.open && document.activeElement === focused, 'Polling dismissed the dialog or changed focus');
      check(boxes.every((cb) => cb.isConnected && cb.checked), 'Polling cleared selected rows');
      dialog.querySelector('button[value="cancel"]').click();
      check(dialog.open === false && dialog.returnValue === 'cancel', 'Cancel did not close dialog');

      clearBtn.click();
      check(boxes.every((cb) => !cb.checked), 'Clear button did not uncheck rows');
      check(countEl.textContent === '0 jobs selected', 'Count did not reset after Clear');

      boxes[0].click();
      boxes[1].click();
      let submitted = false;
      batchForm.submit = () => { submitted = true; };
      trigger.click();
      check(dialog.open === true, 'Dialog did not reopen for two selected jobs');
      check(document.getElementById('batch-delete-dialog-title').textContent === 'Delete 2 jobs?', 'Dialog title count wrong');
      document.getElementById('batch-delete-dialog-confirm').click();
      await until(() => submitted === true, 'the batch delete dialog to submit the form');
      check(dialog.open === false && dialog.returnValue === '', 'Confirm did not close and reset dialog');
      const submittedIds = new FormData(batchForm).getAll('job_ids');
      check(submittedIds.length === 2 && submittedIds.includes(boxes[0].value) && submittedIds.includes(boxes[1].value),
        'Batch delete FormData did not include all selected job IDs');
      return;
    }
    if (['/notifications', '/notifications/channels', '/maintenance', '/jobs/tick/edit'].includes(location.pathname)) {
      check(document.querySelector('a[aria-label="Notifications"]').getAttribute('href') === '/notifications',
        'Bell does not link to notification history');
      if (location.pathname === '/notifications') {
        check(document.querySelector('a[href="/notifications/channels"]'), 'Missing channel management link');
        check(document.getElementById('notification-deliveries'), 'Delivery history missing');
        check(document.querySelectorAll('#notification-deliveries tbody tr').length === 6, 'Missing delivery rows');
        check([...document.querySelectorAll('.delivery-summary dd')].map(el => el.textContent).join() === '3,1,1,1',
          'Delivery counts disagree with history');
        const target = document.querySelector('.delivery-target');
        check(target.firstElementChild.textContent === 'nightly-backup' &&
          target.lastElementChild.textContent.startsWith('job:'), 'Expected job name above the target ID');
        const filters = document.querySelector('.delivery-filters');
        check(filters.elements.sort.value === '-time', 'Expected newest deliveries first');
        check(filters.elements.status.querySelector('option[value="timeout"]'), 'Missing timeout filter');
        const time = document.querySelector('#notification-deliveries th[aria-sort="descending"] a');
        check(new URL(time.href).searchParams.get('sort') === 'time', 'Time heading should reverse sort');
        check(!document.querySelector('[data-channel-kind]'), 'Channel forms on overview');
        return;
      }
      const forms = [...document.querySelectorAll('form[method="post"]')];
      check(forms.length > 0, 'No management forms');
      for (const form of forms) {
        check(new FormData(form).get('csrf_token'), 'Management form lost CSRF token');
      }
      if (location.pathname === '/notifications/channels') {
        const form = forms.find((item) => item.querySelector('input[name="id"][type="text"]'));
        const create = form.closest('details');
        const edit = document.querySelector('form[action="/notifications/browser-alerts/test"]').closest('details');
        check(!create.open && !edit.open, 'Channel editors should start collapsed');
        edit.querySelector('summary').click();
        check(edit.open, 'Saved channel did not open');
        create.querySelector('summary').click();
        check(create.open && !edit.open, 'Opening a new channel should collapse the previous editor');
        form.elements.id.value = 'browser-created';
        form.elements.name.value = 'Browser channel';
        const webhook = form.querySelector('[data-channel-fields="webhook"]');
        const email = form.querySelector('[data-channel-fields="email"]');
        const command = form.querySelector('[data-channel-fields="command"]');
        webhook.querySelector('[name="target"]').value = 'https://example.com/hook';
        form.elements.enabled.checked = false;
        check(form.checkValidity(), 'Valid channel form fails native validation');
        const data = new FormData(form);
        check(data.get('id') === 'browser-created' && !data.has('enabled'), 'Channel serialization changed');
        check(email.hidden && email.disabled && !data.has('smtp_host'), 'SMTP fields are active for webhooks');
        form.elements.kind.value = 'email';
        form.elements.kind.dispatchEvent(new Event('change', { bubbles: true }));
        check(!email.hidden && !email.disabled && webhook.hidden && command.hidden, 'Email form did not open');
        email.querySelector('[name="target"]').value = 'ops@example.test, alerts@example.test';
        form.elements.smtp_host.value = 'mail.example.test';
        check(form.checkValidity(), 'Multiple email recipients fail native validation');
        const emailData = new FormData(form);
        check(emailData.getAll('target').length === 1 && emailData.get('target').includes('alerts@example.test'),
          'Email form submitted another channel type target');
        check(emailData.get('smtp_host') === 'mail.example.test', 'Email form did not submit the relay');
        form.elements.kind.value = 'command';
        form.elements.kind.dispatchEvent(new Event('change', { bubbles: true }));
        command.querySelector('[name="target"]').value = 'true';
        const commandData = new FormData(form);
        check(form.checkValidity() && email.hidden && commandData.get('target') === 'true' &&
          !commandData.has('smtp_host'), 'Switching to command retained active email fields');
        check(forms.some((item) => item.action.endsWith('/notifications/browser-alerts/test')), 'Missing Test Channel form');
        check(!document.getElementById('notification-deliveries'), 'Delivery history on channel page');
      } else if (location.pathname === '/maintenance') {
        const form = forms.find((item) => item.querySelector('input[name="id"][type="text"]'));
        form.elements.id.value = 'browser-window';
        form.elements.name.value = 'Deployment';
        form.elements.starts_at.value = '2030-01-01T10:00:00';
        form.elements.ends_at.value = '2030-01-01T11:00:00';
        form.elements.suppress_hooks.checked = false;
        const data = new FormData(form);
        check(form.checkValidity() && data.get('suppress_runs') === 'true' && !data.has('suppress_hooks'),
          'Maintenance suppression controls are coupled');
      } else {
        const form = forms.find((item) => item.elements.hooks_present);
        const data = new FormData(form);
        const tags = form.querySelector('#job-tags');
        const typeTag = value => {
          tags.value = value;
          tags.dispatchEvent(new Event('input', { bubbles: true }));
        };
        const key = key => tags.dispatchEvent(new KeyboardEvent('keydown', { key, cancelable: true }));
        check(data.get('tags') === 'ops', 'Existing tag missing');
        tags.focus();
        typeTag('pr');
        await until(() => document.querySelectorAll('#tag-options [role=option]').length === 2, 'tag suggestions');
        typeTag('sta');
        await until(() => document.querySelector('#tag-options')?.textContent === 'staging', 'tag refresh');
        check(tags.value === 'sta', 'Tag polling overwrote draft');
        typeTag('pr');
        key('ArrowDown');
        check(!key('Tab'), 'Tab failed to accept a suggestion');
        typeTag('pro');
        key('Enter');
        typeTag('nightly');
        key(' ');
        check(new FormData(form).get('tags') === 'ops, project, prod, nightly', 'Tag completion failed');
        form.querySelector('[aria-label="Remove prod"]').click();
        typeTag('pr');
        document.querySelector('#tag-options [role=option]').click();
        check(new FormData(form).get('tags') === 'ops, project, nightly, prod', 'Tag removal and selection failed');
        check(key('Tab'), 'Empty tag field trapped Tab');
        check(data.get('organization_present') === 'true', 'Organization marker missing');
        check(data.get('environment') === 'REGION=eu=west', 'Environment value changed');
        check(data.get('secret_refs') === 'TOKEN=browser-token', 'Secret reference lost');
        check(!document.documentElement.outerHTML.includes('browser-private-value'), 'Editor exposed secret');
        check(data.get('hooks_present') === 'true' && data.get('hook_browser-alerts_enabled') === 'true',
          'Attached channel not serialized');
        check(data.get('hook_browser-alerts_threshold') === '3', 'Attachment threshold lost');
        check(!data.has('hook_browser-alerts_skip'), 'Unchecked event was submitted');
      }
      return;
    }
    const filtered = location.pathname === '/logs' && location.search;
    if (filtered) {
      const entries = document.getElementById('runtime-log-entries');
      const query = document.querySelector('#log-filter-form input[name=q]');
      check(query.value === '100%_ +', 'Log filter text was not preserved');
      check(entries.textContent.includes('Literal 100%_ + failure'), 'Filtered log missing');
      check(!entries.textContent.includes('Not selected'), 'Other job leaked into filtered logs');
      await until(() => document.getElementById('runtime-log-entries') !== entries);
      const refreshed = document.getElementById('runtime-log-entries');
      check(refreshed.textContent.includes('Literal 100%_ + failure'), 'Filter lost on polling');
      check(!refreshed.textContent.includes('Not selected'), 'Polling lost job filter');
      const link = [...document.querySelectorAll('a')].find((item) => item.textContent === 'JSONL');
      const response = await fetch(link.href);
      const rows = (await response.text()).trim().split('\n').map((line) => JSON.parse(line));
      check(rows.length === 1 && rows[0].jobId === 'tick' && rows[0].level === 'error', 'Wrong exported logs');
      check(rows[0].message === 'Literal 100%_ + failure', 'Literal export filter lost');
      return;
    }
    const panel = document.querySelector('.terminal-panel');
    const viewport = panel.querySelector('.terminal-content');
    const input = panel.querySelector('#terminal-command-input');
    const originalEntries = viewport.firstElementChild;
    const jobLogs = panel.id === 'job-terminal';
    const history = document.getElementById('run-history');
    const [newest, oldest] = panel.querySelectorAll('.log-order button');
    const sortable = jobLogs || location.pathname === '/logs';
    const selected = (button) => button.getAttribute('aria-pressed') === 'true';
    const logLines = () => [...viewport.querySelectorAll('.log-line')];
    if (sortable) {
      check(selected(newest) && !selected(oldest), 'Logs must start newest first');
      const latest = jobLogs ? 'Literal 100%_ + failure' : 'Not selected';
      newest.click();
      check(logLines()[0].textContent.endsWith(latest), 'Newest log must start at the top');
      check(originalEntries.firstElementChild.matches('.listening'), 'Listening status must start at the top');
      oldest.click();
      check(selected(oldest) && !selected(newest), 'Oldest first was not selected');
      check(logLines().at(-1).textContent.endsWith(latest), 'Oldest first did not reverse the logs');
      check(originalEntries.lastElementChild.matches('.listening'), 'Oldest first must move the listening status to the bottom');
    }
    const footer = document.getElementById('server-status');
    const identity = document.getElementById('server-identity');
    const runtime = document.getElementById('scheduler-runtime');
    // Fixed geometry makes scroll preservation independent of page layout.
    viewport.style.cssText = 'height:100px;max-height:100px;overflow:auto';
    if (input) {
      input.value = 'keep this command';
      input.focus();
      input.setSelectionRange(5, 9);
    }
    viewport.scrollTop = 40;
    const scrollTop = viewport.scrollTop;
    check(scrollTop > 0, 'Fixture must have scrollable log entries');
    let swaps = 0;
    document.addEventListener('htmx:afterSwap', (event) => {
      if (event.detail.target.classList.contains('log-entries')) swaps++;
    });
    const unavailable = (panel) => !panel.querySelector('[data-telemetry-error]').hidden;
    await until(() => unavailable(footer) && (!runtime || unavailable(runtime)));
    for (const panel of [footer, runtime].filter(Boolean)) {
      check([...panel.querySelectorAll('[data-telemetry-value]')].every((value) => value.hidden),
        'Stale telemetry values are still shown');
    }
    await until(() => swaps >= 2 && document.getElementById('server-status') !== footer &&
      (!runtime || document.getElementById('scheduler-runtime') !== runtime));
    check(document.getElementById('server-status').textContent.includes('SQLITE AVAILABLE'),
      'SQLite status did not refresh');
    check(!unavailable(document.getElementById('server-status')), 'Footer did not recover');
    if (runtime) check(!unavailable(document.getElementById('scheduler-runtime')), 'Runtime did not recover');
    check(document.getElementById('server-identity').textContent !== identity.textContent,
      'Header did not receive the serving process identity');
    check(document.getElementById(panel.id) === panel, 'Panel replaced during polling');
    check(panel.querySelector('.terminal-content') === viewport, 'Scroll viewport replaced');
    check(viewport.firstElementChild !== originalEntries, 'Entries did not refresh');
    check(viewport.scrollTop === scrollTop, 'Scroll position changed');
    if (sortable) {
      const refreshedEntries = viewport.firstElementChild;
      check(selected(oldest) && !selected(newest), 'Polling reset the log order');
      check(logLines().at(-1).textContent.endsWith('Refreshed polling entry'), 'New log did not go to the bottom');
      check(refreshedEntries.lastElementChild.matches('.listening'), 'Polling moved the listening status away from the bottom');
      newest.click();
      check(selected(newest) && !selected(oldest), 'Newest first was not selected');
      check(logLines()[0].textContent.endsWith('Refreshed polling entry'), 'Newest first did not put the new log on top');
      check(refreshedEntries.firstElementChild.matches('.listening'), 'Newest first must move the listening status back to the top');
    }
    if (input) {
      check(panel.querySelector('#terminal-command-input') === input, 'Command input replaced');
      check(document.activeElement === input, 'Command focus lost');
      check(input.value === 'keep this command', 'Typed command lost');
      check(input.selectionStart === 5 && input.selectionEnd === 9, 'Selection lost');
      input.value = 'status missing';
      input.form.requestSubmit();
      await until(() => document.getElementById('terminal-result').textContent.includes('Unknown job'));
      check(panel.querySelector('#terminal-command-input') === input, 'Terminal request replaced the input');
    }
    const chartElement = document.querySelector('#system-load-chart');
    if (chartElement) {
      const chart = window.echarts.getInstanceByDom(chartElement);
      await until(() => chart.getOption().series?.length === 3);
      const options = chart.getOption();
      const instant = Date.UTC(2030, 0, 2, 3, 4, 5);
      check(options.useUTC === true, 'ECharts default timezone is not UTC');
      check(options.xAxis[0].axisLabel.formatter(instant) === '03:04 UTC', 'Axis uses local timezone');
      check(options.xAxis[0].axisPointer.label.formatter({ value: instant }) ===
        '2030-01-02 03:04:05 UTC', 'Tooltip uses local timezone');
    }
    if (chartElement) {
      const selector = document.querySelector('#host-metric-window');
      const loadChart = window.echarts.getInstanceByDom(chartElement);
      const capacity = window.echarts.getInstanceByDom(document.querySelector('#host-capacity-chart'));
      await until(() => capacity.getOption().series?.length === 3);
      check(capacity.getOption().yAxis[0].max === 100, 'Capacity is not a percentage axis');
      check(document.querySelector('#host-memory-current').textContent === '60.0%', 'Memory reading missing');
      for (const [window, hours] of [['24h', 24], ['7d', 168], ['6h', 6]]) {
        selector.value = window;
        selector.dispatchEvent(new Event('change', { bubbles: true }));
        await until(() => document.querySelector('#system-load-meta').textContent.includes(hours === 6 ? 'minute' : 'hourly') &&
          Math.abs(loadChart.getOption().xAxis[0].max - loadChart.getOption().xAxis[0].min - hours * 3600000) < 1000);
        check(loadChart.getOption().series.length === 3, 'Window switch lost legacy load series');
        check(capacity.getOption().useUTC === true, 'Capacity chart uses browser timezone');
        if (hours === 168) {
          check(capacity.getOption().series[2].data[0][1] === null, 'Unavailable disk rendered as zero');
          check(document.querySelector('#host-root-disk-current').textContent === '--', 'Unavailable disk current is stale');
          check(loadChart.getOption().xAxis[0].axisLabel.formatter(Date.UTC(2030, 0, 2, 3, 4)) ===
            '01-02 03:04 UTC', 'Long window labels lost UTC date');
        }
      }
    }
    if (chartElement) {
      const selector = document.querySelector('#host-metric-window');
      await fetch('/fixture/metrics-unavailable');
      selector.value = '24h'; selector.dispatchEvent(new Event('change', { bubbles: true }));
      await until(() => document.querySelector('#system-load-meta').textContent === 'Metrics temporarily unavailable');
      check(document.querySelector('#system-load-current').textContent === '--', 'Failed load request left stale reading');
      check(document.querySelector('#host-memory-current').textContent === '--', 'Failed capacity request left stale reading');
      await fetch('/fixture/metrics-available');
      // A quick change while a request is pending must settle on the last choice.
      for (const window of ['24h', '7d', '6h']) {
        selector.value = window; selector.dispatchEvent(new Event('change', { bubbles: true }));
      }
      await until(() => document.querySelector('#system-load-meta').textContent.includes('minute'));
      check(document.querySelector('#host-memory-current').textContent === '60.0%', 'Capacity did not recover');
    }
    const trends = document.getElementById('run-trends-chart');
    if (trends) {
      const chart = window.echarts.getInstanceByDom(trends);
      await until(() => chart.getOption().series?.length === 7);
      const options = chart.getOption();
      check(options.useUTC === true, 'Run trends must use UTC');
      check(options.yAxis[0].splitLine.lineStyle.type === 'dashed', 'Run trends split lines must be subtle dashed');
      const amsterdam = new URLSearchParams(location.search).get('timezone') === 'amsterdam';
      check(options.xAxis[0].axisLabel.formatter(Date.UTC(2030, 0, 2, 3, 4)) ===
        (amsterdam ? '01-02 04:04 Europe/Amsterdam' : '01-02 03:04 UTC'),
        'Run axis ignored the configured timezone');
      if (amsterdam) {
        check(options.xAxis[0].axisPointer.label.formatter({ value: Date.UTC(2030, 6, 14, 22, 4, 5) }) ===
          '2030-07-15 00:04:05 Europe/Amsterdam', 'Run tooltip ignored daylight saving or the local date');
      }
      check(options.series.find((series) => series.name === 'Failed').data[0][1] === 26,
        'Rollup outcome count missing');
      check(options.series.find((series) => series.name === 'Recent attempts').data.length === 27,
        'Recent duration samples missing');
      check(history.isConnected, 'Polling replaced an unchanged history');
      const buttons = 'button[hx-get^="/partials/runs/"]';
      const button = history.querySelector(buttons);
      button.click();
      await until(() => history.querySelector('[data-run-stdout]'));
      const output = history.querySelector('[data-run-stdout]');
      check(output.textContent === '\n<output>\n\nlast\n',
        'Expanded stdout lost whitespace or escaped content');
      check(history.querySelector('[data-run-stderr]').textContent === '\nproblem\n', 'Expanded stderr missing');
      const pageTwo = new URLSearchParams(location.search).get('page') === '2';
      check(history.querySelectorAll(buttons).length === (pageTwo ? 2 : 25),
        'History pagination did not bound rows');
      await fetch('/fixture/complete-run');
      const currentHistory = () => document.getElementById('run-history');
      await until(() => currentHistory().textContent.includes('28 retained attempts'), 'the run history to refresh');
      const refreshed = currentHistory();
      check(refreshed.textContent.includes(pageTwo ? 'Page 2 of 2' : 'Page 1 of 2'), 'Polling changed history page');
      check(refreshed.querySelectorAll(buttons).length === (pageTwo ? 3 : 25), 'Live history broke pagination');
      if (!pageTwo) {
        const latest = refreshed.querySelector('tbody tr');
        check(latest.querySelector('.status-pill').textContent === 'success' && latest.textContent.includes('73ms'),
          'The new run did not appear at the top');
        check(latest.querySelector('td').textContent.endsWith(amsterdam ? 'Europe/Amsterdam' : 'UTC'),
          'The live history ignored the configured timezone');
      }
      check(output.isConnected && button.isConnected, 'Polling closed the inspected run output');
    }
  } catch (error) {
    result = error.stack || error.message;
  } finally {
    await fetch('/fixture/browser-result', { method: 'POST', body: result });
  }
});
