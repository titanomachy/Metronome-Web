(() => {
  const systemLoadCharts = new WeakMap();
  const loadColors = ['#00f5ff', '#00ff9d', '#ffcc00'];
  const timeFormatter = new Intl.DateTimeFormat('en-GB', {
    timeZone: 'UTC',
    hour12: false,
    hour: '2-digit',
    minute: '2-digit',
  });
  const twelveHourTimezone = /^(?:US\/.+$|Pacific\/Honolulu$|America\/(?:New_York|Detroit|Indiana\/[^/]+|Kentucky\/[^/]+|Chicago|Menominee|North_Dakota\/[^/]+|Denver|Boise|Phoenix|Los_Angeles|Anchorage|Juneau|Sitka|Metlakatla|Yakutat|Nome|Adak)$)/;

  const automaticTimeMode = (timezone) => twelveHourTimezone.test(timezone) ? '12' : '24';

  const parseClock = (value, mode) => {
    const normalized = String(value || '').trim().toUpperCase();
    if (mode === '12') {
      const match = normalized.match(/^(0?[1-9]|1[0-2]):([0-5][0-9])\s*(AM|PM)$/);
      if (!match) return null;
      let hour = Number(match[1]) % 12;
      if (match[3] === 'PM') hour += 12;
      return hour * 60 + Number(match[2]);
    }
    const match = normalized.match(/^([01]?[0-9]|2[0-3]):([0-5][0-9])$/);
    return match ? Number(match[1]) * 60 + Number(match[2]) : null;
  };

  const formatClock = (minutes, mode) => {
    const hour = Math.floor(minutes / 60);
    const minute = String(minutes % 60).padStart(2, '0');
    if (mode === '12') {
      const period = hour >= 12 ? 'PM' : 'AM';
      return `${String(hour % 12 || 12).padStart(2, '0')}:${minute} ${period}`;
    }
    return `${String(hour).padStart(2, '0')}:${minute}`;
  };

  const synchronizeOneShotFields = (form) => {
    const date = form.elements.run_date;
    const time = form.elements.run_time;
    const timezone = form.elements.run_at_timezone;
    const notation = form.elements.time_notation;
    const canonical = form.elements.run_at;
    if (!date || !time || !timezone || !notation || !canonical) return;

    const desiredMode = notation.value === 'auto'
      ? automaticTimeMode(timezone.value)
      : notation.value;
    const previousMode = form.dataset.oneShotTimeMode || '24';
    let minutes = parseClock(time.value, previousMode);
    if (minutes === null && desiredMode !== previousMode) {
      minutes = parseClock(time.value, desiredMode);
    }
    if (minutes !== null && desiredMode !== previousMode) {
      time.value = formatClock(minutes, desiredMode);
    }

    form.dataset.oneShotTimeMode = desiredMode;
    time.placeholder = desiredMode === '12' ? '11:15 PM' : '23:15';
    time.pattern = desiredMode === '12'
      ? '(0?[1-9]|1[0-2]):[0-5][0-9] ?[AaPp][Mm]'
      : '([01][0-9]|2[0-3]):[0-5][0-9]';
    time.title = desiredMode === '12'
      ? 'Enter a time such as 11:15 PM'
      : 'Enter a 24-hour time such as 23:15';

    canonical.value = date.value && minutes !== null
      ? `${date.value}T${formatClock(minutes, '24')}`
      : '';
    const hint = document.querySelector('#one-shot-time-mode-hint');
    if (hint) {
      const source = notation.value === 'auto' ? 'Auto' : 'Manual';
      hint.textContent = `${source} · ${desiredMode === '12' ? '12-hour' : '24-hour'} notation`;
    }
  };

  const systemLoadSeries = (name, field, color, samples, withArea = false) => ({
    name,
    type: 'line',
    data: samples.map((sample) => [new Date(sample.time).getTime(), sample[field]]),
    smooth: 0.25,
    showSymbol: samples.length < 2,
    symbol: 'circle',
    symbolSize: samples.length < 2 ? 9 : 6,
    lineStyle: { color, width: withArea ? 2.5 : 1.5, opacity: withArea ? 1 : 0.78 },
    itemStyle: { color },
    emphasis: { focus: 'series' },
    areaStyle: withArea ? {
      color: new window.echarts.graphic.LinearGradient(0, 0, 0, 1, [
        { offset: 0, color: 'rgba(0, 245, 255, 0.28)' },
        { offset: 1, color: 'rgba(0, 245, 255, 0.01)' },
      ]),
    } : undefined,
  });

  const systemLoadOptions = (payload) => {
    const samples = payload.samples || [];
    const now = Date.now();
    const windowStart = now - (payload.windowHours || 6) * 60 * 60 * 1000;

    return {
      useUTC: true,
      animationDuration: 350,
      backgroundColor: 'transparent',
      color: loadColors,
      aria: {
        enabled: true,
        description: 'Host load averages over the last six hours.',
      },
      grid: { left: 7, right: 8, top: 32, bottom: 25, containLabel: true },
      legend: {
        top: 2,
        left: 0,
        itemWidth: 12,
        itemHeight: 3,
        itemGap: 12,
        textStyle: { color: '#8b9eb0', fontFamily: 'JetBrains Mono', fontSize: 9 },
      },
      tooltip: {
        trigger: 'axis',
        backgroundColor: '#192121',
        borderColor: '#2e3637',
        textStyle: { color: '#dce4e4', fontFamily: 'JetBrains Mono', fontSize: 11 },
        axisPointer: { lineStyle: { color: 'rgba(0, 245, 255, 0.4)' } },
        valueFormatter: (value) => Number(value).toFixed(2),
      },
      xAxis: {
        type: 'time',
        min: windowStart,
        max: now,
        boundaryGap: false,
        splitNumber: 3,
        axisPointer: {
          label: {
            formatter: ({ value }) => `${new Date(value).toISOString().slice(0, 19).replace('T', ' ')} UTC`,
          },
        },
        axisLine: { lineStyle: { color: '#2e3637' } },
        axisTick: { show: false },
        axisLabel: {
          color: '#8b9eb0',
          fontFamily: 'JetBrains Mono',
          fontSize: 9,
          hideOverlap: true,
          formatter: (value) => `${timeFormatter.format(value)} UTC`,
        },
        splitLine: { show: false },
      },
      yAxis: {
        type: 'value',
        min: 0,
        splitNumber: 3,
        axisLine: { show: false },
        axisTick: { show: false },
        axisLabel: {
          color: '#8b9eb0',
          fontFamily: 'JetBrains Mono',
          fontSize: 9,
          formatter: (value) => Number(value).toFixed(value < 10 ? 1 : 0),
        },
        splitLine: { lineStyle: { color: 'rgba(139, 158, 176, 0.12)' } },
      },
      series: [
        systemLoadSeries('1 min', 'oneMinute', loadColors[0], samples, true),
        systemLoadSeries('5 min', 'fiveMinutes', loadColors[1], samples),
        systemLoadSeries('15 min', 'fifteenMinutes', loadColors[2], samples),
      ],
      graphic: samples.length === 0 ? [{
        type: 'text',
        left: 'center',
        top: 'middle',
        style: {
          text: 'WAITING FOR LOAD SAMPLES',
          fill: '#8b9eb0',
          font: '10px JetBrains Mono',
        },
      }] : [],
    };
  };

  const refreshSystemLoadChart = async (element, chart) => {
    if (element.dataset.loadPending) return;
    element.dataset.loadPending = 'true';
    const current = document.querySelector('#system-load-current');
    const metadata = document.querySelector('#system-load-meta');

    try {
      const response = await fetch('/api/system-load', {
        headers: { Accept: 'application/json' },
        cache: 'no-store',
      });
      if (!response.ok) throw new Error(`Metrics request failed (${response.status})`);
      const payload = await response.json();
      const samples = payload.samples || [];
      const latest = samples[samples.length - 1];

      chart.setOption(systemLoadOptions(payload), true);
      if (current) current.textContent = latest ? Number(latest.oneMinute).toFixed(2) : '--';
      if (metadata) {
        const sampleLabel = samples.length === 1 ? 'sample' : 'samples';
        metadata.textContent = samples.length === 1
          ? `${payload.cpuCount || '--'} CPU cores · next point in under a minute`
          : `${payload.cpuCount || '--'} CPU cores · ${samples.length} ${sampleLabel}`;
      }
    } catch (error) {
      if (metadata) metadata.textContent = 'Metrics temporarily unavailable';
      console.error(error);
    } finally {
      delete element.dataset.loadPending;
    }
  };

  const initializeSystemLoadChart = () => {
    const element = document.querySelector('#system-load-chart');
    if (!element || element.dataset.chartReady) return;
    if (!window.echarts) {
      const metadata = document.querySelector('#system-load-meta');
      if (metadata) metadata.textContent = 'Chart library unavailable';
      return;
    }

    element.dataset.chartReady = 'true';
    const chart = window.echarts.init(element, null, { renderer: 'canvas' });
    systemLoadCharts.set(element, chart);
    refreshSystemLoadChart(element, chart);

    if ('ResizeObserver' in window) {
      const observer = new ResizeObserver(() => chart.resize());
      observer.observe(element);
    } else {
      window.addEventListener('resize', () => chart.resize());
    }
  };

  const runTrendsOptions = (payload) => {
    const rollups = payload.rollups || [];
    const points = (field) => rollups.map((row) => [Date.parse(row.time), row[field]]);
    const outcomes = [
      ['Succeeded', 'succeeded', '#00ff9d'], ['Failed', 'failed', '#ff657a'],
      ['Timed out', 'timedOut', '#ffcc00'], ['Cancelled', 'cancelled', '#8b9eb0'],
    ].map(([name, field, color]) => ({
      name, type: 'bar', stack: 'outcomes', data: points(field),
      itemStyle: { color }, xAxisIndex: 1, yAxisIndex: 1,
    }));
    return {
      useUTC: true,
      backgroundColor: 'transparent',
      textStyle: { color: '#8b9eb0' },
      legend: { textStyle: { color: '#dce4e4' } },
      tooltip: {
        trigger: 'axis',
        axisPointer: { type: 'line' },
        valueFormatter: (value) => Number(value).toLocaleString('en-GB', { maximumFractionDigits: 1 }),
      },
      grid: [
        { left: 70, right: 25, top: 65, height: '32%' },
        { left: 70, right: 25, top: '62%', height: '25%' },
      ],
      xAxis: [0, 1].map((gridIndex) => ({
        type: 'time', gridIndex,
        axisLabel: { formatter: (value) => `${new Date(value).toISOString().slice(5, 16).replace('T', ' ')} UTC` },
        axisPointer: { label: {
          formatter: ({ value }) => `${new Date(value).toISOString().slice(0, 19).replace('T', ' ')} UTC`,
        } },
      })),
      yAxis: [
        { type: 'value', name: 'Duration (ms)', min: 0 },
        { type: 'value', name: 'Attempts / hour', minInterval: 1, gridIndex: 1, min: 0 },
      ],
      series: [
        { name: 'Hourly average', type: 'line', showSymbol: true, itemStyle: { color: '#00dce5' },
          data: rollups.map((row) => [Date.parse(row.time), row.total ? row.durationMsSum / row.total : 0]) },
        { name: 'Hourly max', type: 'line', itemStyle: { color: '#ffcc00' }, data: points('durationMsMax') },
        { name: 'Recent attempts', type: 'scatter', itemStyle: { color: '#dce4e4' }, symbolSize: 5,
          data: (payload.recentRuns || []).map((run) => [Date.parse(run.time), run.durationMs]) },
        ...outcomes,
      ],
    };
  };

  const initializeRunTrendsChart = async () => {
    const element = document.getElementById('run-trends-chart');
    if (!element || element.dataset.chartReady) return;
    const status = document.getElementById('run-trends-status');
    if (!window.echarts) {
      status.textContent = 'Chart library unavailable';
      return;
    }
    element.dataset.chartReady = 'true';
    const chart = window.echarts.init(element, null, { renderer: 'canvas' });
    const observer = new ResizeObserver(() => chart.resize());
    observer.observe(element);
    try {
      const response = await fetch(element.dataset.trendsUrl, {
        headers: { Accept: 'application/json' }, cache: 'no-store',
      });
      if (!response.ok) throw new Error(`Execution trends request failed (${response.status})`);
      const payload = await response.json();
      chart.setOption(runTrendsOptions(payload), true);
      status.textContent = payload.rollups.length
        ? 'Hourly completion counts and durations · latest 100 retained attempts'
        : 'No executions in the last 90 days';
    } catch (error) {
      status.textContent = 'Execution trends temporarily unavailable';
      console.error(error);
    }
  };

  const refreshFormUi = () => {
    const form = document.querySelector('#job-form');
    if (form) {
      const selected = form.querySelector('input[name="scheduler_type"]:checked')?.value || 'cron';
      form.querySelectorAll('[data-type-panel]').forEach((panel) => {
        const type = panel.getAttribute('data-type-panel');
        const isActive = type === selected;
        panel.classList.toggle('schedule-panel-active', isActive);
        panel.querySelectorAll('input, select, textarea, button').forEach((control) => {
          control.disabled = !isActive;
        });
      });
      const fields = ['minute', 'hour', 'dom', 'month', 'dow'].map((name) => form.elements[name]?.value || '*');
      const expression = form.querySelector('.expression-preview code');
      if (expression) expression.textContent = fields.join(' ');
      const intervalValue = form.elements.interval_value?.value || '1';
      const intervalUnit = form.elements.interval_unit?.value || 'seconds';
      const intervalPreview = document.querySelector('#interval-expression-preview');
      if (intervalPreview) {
        const unit = Number(intervalValue) === 1 ? intervalUnit.replace(/s$/, '') : intervalUnit;
        intervalPreview.textContent = `Every ${intervalValue} ${unit}`;
      }
      const timerExpression = form.elements.oncalendar?.value || '';
      const timerPreview = document.querySelector('#timer-expression-preview');
      if (timerPreview) timerPreview.textContent = timerExpression;
      synchronizeOneShotFields(form);
      const oneShotValue = form.elements.run_at?.value || '';
      const oneShotTimezone = form.elements.run_at_timezone?.value || '';
      const oneShotPreview = document.querySelector('#one-shot-expression-preview');
      if (oneShotPreview) {
        const enteredValue = oneShotValue || [
          form.elements.run_date?.value,
          form.elements.run_time?.value,
        ].filter(Boolean).join(' ');
        oneShotPreview.textContent = `${enteredValue} ${oneShotTimezone}`.trim();
      }
      const throttle = form.elements.throttle_ms;
      const output = document.querySelector('#throttle-output');
      if (throttle && output) output.textContent = `${throttle.value}ms`;

      form.querySelectorAll('[data-timer-value]').forEach((button) => {
        if (button.dataset.timerPresetReady) return;
        button.dataset.timerPresetReady = 'true';
        button.addEventListener('click', () => {
          const input = form.elements.oncalendar;
          if (!input) return;
          input.value = button.getAttribute('data-timer-value');
          input.dispatchEvent(new Event('input', { bubbles: true }));
        });
      });
    }

    document.querySelectorAll('[data-copy-target]').forEach((button) => {
      if (button.dataset.copyReady) return;
      const label = button.querySelector('[data-copy-label]');
      if (!label) return;
      button.dataset.copyReady = 'true';
      const originalLabel = label.textContent;
      let resetTimer;
      let latestRequest = 0;
      button.addEventListener('click', async () => {
        const target = document.getElementById(button.dataset.copyTarget);
        if (!target) return;
        const request = ++latestRequest;
        window.clearTimeout(resetTimer);
        try {
          if (!navigator.clipboard?.writeText) throw new Error('Clipboard unavailable');
          await navigator.clipboard.writeText(target.textContent || '');
          if (request !== latestRequest) return;
          label.textContent = 'Copied to clipboard';
        } catch {
          if (request !== latestRequest) return;
          label.textContent = 'Copy failed; try again';
        }
        // Only the latest click may update or restore feedback. Keep the
        // original label and icon nodes intact across overlapping promises.
        resetTimer = window.setTimeout(() => {
          if (request === latestRequest) label.textContent = originalLabel;
        }, 1400);
      });
    });

    document.querySelectorAll('[data-auto-submit]').forEach((control) => {
      if (control.dataset.autoSubmitReady) return;
      control.dataset.autoSubmitReady = 'true';
      control.addEventListener('change', () => control.form?.requestSubmit());
    });

    document.querySelectorAll('[data-password-toggle]').forEach((button) => {
      if (button.dataset.passwordToggleReady) return;
      const input = document.getElementById(button.dataset.passwordToggle);
      if (!input) return;
      button.dataset.passwordToggleReady = 'true';
      button.addEventListener('click', () => {
        const revealed = input.type === 'text';
        input.type = revealed ? 'password' : 'text';
        button.setAttribute('aria-pressed', revealed ? 'false' : 'true');
        button.setAttribute('aria-label', revealed ? 'Show password' : 'Hide password');
        const iconEl = button.querySelector('.material-symbols-outlined');
        if (iconEl) iconEl.textContent = revealed ? 'visibility' : 'visibility_off';
      });
    });

    initializeSystemLoadChart();
    initializeRunTrendsChart();
  };

  window.setInterval(() => {
    const element = document.querySelector('#system-load-chart');
    const chart = element ? systemLoadCharts.get(element) : null;
    if (element && chart) refreshSystemLoadChart(element, chart);
  }, 60_000);

  // Capture before the event reaches HTMX's form listeners: HTMX serializes
  // immediately on change, including which controls are enabled and run_at.
  document.addEventListener('input', refreshFormUi, true);
  document.addEventListener('change', refreshFormUi, true);
  document.addEventListener('submit', refreshFormUi, true);
  document.addEventListener('htmx:afterSwap', refreshFormUi);
  document.addEventListener('htmx:beforeSwap', ({ detail }) => {
    const { target, xhr } = detail;
    const expectedErrors = target?.id === 'playground-result' ? [400, 409] :
      target?.id === 'terminal-result' ? [400, 403, 404, 409] : [];
    if (!expectedErrors.includes(xhr.status)) return;
    const fragment = new DOMParser().parseFromString(xhr.responseText, 'text/html');
    if (fragment.body.firstElementChild?.id === target.id) {
      detail.shouldSwap = true;
      detail.isError = false;
    }
  });
  document.addEventListener('htmx:afterRequest', ({ target, detail }) => {
    if (!(target instanceof Element) || !target.hasAttribute('data-telemetry-poll') ||
        detail?.xhr?.status === 200) return;
    const error = target.querySelector('[data-telemetry-error]');
    if (error) error.hidden = false;
    target.querySelectorAll('[data-telemetry-value]').forEach((value) => { value.hidden = true; });
  });
  document.addEventListener('DOMContentLoaded', refreshFormUi);
})();
