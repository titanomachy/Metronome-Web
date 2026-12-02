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
    const panel = document.querySelector('.terminal-panel');
    const viewport = panel.querySelector('.terminal-content');
    const input = panel.querySelector('input');
    const originalEntries = viewport.firstElementChild;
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
    await until(() => swaps >= 2);
    check(document.getElementById(panel.id) === panel, 'Panel replaced during polling');
    check(panel.querySelector('.terminal-content') === viewport, 'Scroll viewport replaced');
    check(viewport.firstElementChild !== originalEntries, 'Entries did not refresh');
    check(viewport.scrollTop === scrollTop, 'Scroll position changed');
    if (input) {
      check(panel.querySelector('input') === input, 'Command input replaced');
      check(document.activeElement === input, 'Command focus lost');
      check(input.value === 'keep this command', 'Typed command lost');
      check(input.selectionStart === 5 && input.selectionEnd === 9, 'Selection lost');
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
    result.textContent = 'PASS';
  } catch (error) {
    result.textContent = error.stack || error.message;
  }
});
