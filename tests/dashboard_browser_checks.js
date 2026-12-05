document.addEventListener('DOMContentLoaded', async () => {
  const result = document.createElement('pre');
  result.id = 'browser-test-result';
  document.body.append(result);
  const check = (condition, message) => { if (!condition) throw new Error(message); };
  const until = async (condition) => {
    for (let attempt = 0; attempt < 110; attempt++) {
      if (condition()) return;
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    throw new Error('Timed out waiting for polling/chart initialization');
  };
  try {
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
      result.textContent = 'PASS';
      return;
    }
    const panel = document.querySelector('.terminal-panel');
    const viewport = panel.querySelector('.terminal-content');
    const input = panel.querySelector('#terminal-command-input');
    const originalEntries = viewport.firstElementChild;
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
    const trends = document.getElementById('run-trends-chart');
    if (trends) {
      const chart = window.echarts.getInstanceByDom(trends);
      await until(() => chart.getOption().series?.length === 7);
      const options = chart.getOption();
      check(options.useUTC === true, 'Run trends must use UTC');
      check(options.xAxis[0].axisLabel.formatter(Date.UTC(2030, 0, 2, 3, 4)) ===
        '01-02 03:04 UTC', 'Run axis uses browser timezone');
      check(options.series.find((series) => series.name === 'Failed').data[0][1] === 26,
        'Rollup outcome count missing');
      check(options.series.find((series) => series.name === 'Recent attempts').data.length === 27,
        'Recent duration samples missing');
      const button = document.querySelector('button[hx-get^="/partials/runs/"]');
      button.click();
      await until(() => document.querySelector('[data-run-stdout]'));
      check(document.querySelector('[data-run-stdout]').textContent === '\n<output>\n\nlast\n',
        'Expanded stdout lost whitespace or escaped content');
      check(document.querySelector('[data-run-stderr]').textContent === '\nproblem\n', 'Expanded stderr missing');
      const pageTwo = new URLSearchParams(location.search).get('page') === '2';
      check(document.querySelectorAll('button[hx-get^="/partials/runs/"]').length === (pageTwo ? 2 : 25),
        'History pagination did not bound rows');
    }
    result.textContent = 'PASS';
  } catch (error) {
    result.textContent = error.stack || error.message;
  }
});
