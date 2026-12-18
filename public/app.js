(() => {
  const staticVersion = new URL(document.currentScript.src).searchParams.get('v');
  if (staticVersion && 'serviceWorker' in navigator && window.isSecureContext) {
    navigator.serviceWorker.register(`/sw.js?v=${encodeURIComponent(staticVersion)}`, {
      scope: '/', updateViaCache: 'none',
    }).catch((error) => console.error('Static asset worker unavailable', error));
  }

  const systemLoadCharts = new WeakMap();
  const loadColors = ['#00f5ff', '#00ff9d', '#ffcc00'];
  const chartTimezone = document.documentElement.dataset.timezone || 'UTC';
  const createChartTimeFormatter = (timeZone) => new Intl.DateTimeFormat('en-GB', {
    timeZone, hourCycle: 'h23',
    year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', second: '2-digit',
  });
  let chartTimeFormatter;
  let chartTimezoneLabel = chartTimezone;
  try {
    chartTimeFormatter = createChartTimeFormatter(chartTimezone);
  } catch (error) {
    if (!(error instanceof RangeError)) throw error;
    chartTimezoneLabel = 'UTC';
    chartTimeFormatter = createChartTimeFormatter(chartTimezoneLabel);
  }
  const chartTimeParts = (value) => Object.fromEntries(
    chartTimeFormatter.formatToParts(value).map(({ type, value }) => [type, value]),
  );
  const chartClock = (value) => {
    const { hour, minute } = chartTimeParts(value);
    return `${hour}:${minute} ${chartTimezoneLabel}`;
  };
  const chartDateAndTime = (value) => {
    const { month, day, hour, minute } = chartTimeParts(value);
    return `${month}-${day} ${hour}:${minute} ${chartTimezoneLabel}`;
  };
  const chartTimestamp = ({ value }) => {
    const { year, month, day, hour, minute, second } = chartTimeParts(value);
    return `${year}-${month}-${day} ${hour}:${minute}:${second} ${chartTimezoneLabel}`;
  };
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

  const synchronizePlacementFields = (form) => {
    const panel = form.querySelector('[data-cluster-placement]');
    if (!panel) return;
    const modeRadio = form.querySelector('input[name="placement_mode"]:checked');
    const mode = modeRadio ? modeRadio.value : 'local';
    const quiet = form.querySelector('#quiet-hours');
    if (quiet) {
      quiet.hidden = mode !== 'local';
      quiet.querySelectorAll('input, select, button').forEach(control => {
        control.disabled = quiet.hidden;
      });
    }
    const isReadOnly = Boolean(modeRadio && modeRadio.disabled);
    const targetRow = panel.querySelector('[data-placement-target-row]');
    const targetSelect = form.elements.target_runner_id;
    const onlineCheckbox = form.elements.run_on_online;
    const onlineHint = document.querySelector('#placement-online-hint');

    const needsTarget = mode === 'named_runner';
    if (targetRow) targetRow.hidden = !needsTarget;
    if (targetSelect) {
      targetSelect.disabled = isReadOnly || !needsTarget;
      targetSelect.required = !isReadOnly && needsTarget;
      if (!needsTarget) {
        targetSelect.setCustomValidity('');
        targetSelect.setAttribute('aria-invalid', 'false');
      } else if (!targetSelect.hasAttribute('aria-invalid')) {
        targetSelect.setAttribute('aria-invalid', 'false');
      }
      if (!targetSelect.dataset.placementValidationReady) {
        targetSelect.dataset.placementValidationReady = 'true';
        const syncTargetAria = () => {
          const invalid = !targetSelect.disabled && (targetSelect.matches(':user-invalid') || !targetSelect.validity.valid);
          const errorId = targetSelect.dataset.error;
          const ids = (targetSelect.getAttribute('aria-describedby') || '').split(/\s+/).filter((id) => id && id !== errorId);
          if (invalid && targetSelect.matches(':user-invalid')) {
            targetSelect.setAttribute('aria-invalid', 'true');
            if (errorId) ids.push(errorId);
          } else {
            targetSelect.setAttribute('aria-invalid', 'false');
          }
          if (ids.length) targetSelect.setAttribute('aria-describedby', ids.join(' '));
        };
        targetSelect.addEventListener('blur', syncTargetAria);
        targetSelect.addEventListener('change', () => {
          targetSelect.setCustomValidity('');
          syncTargetAria();
        });
        targetSelect.addEventListener('invalid', () => {
          targetSelect.setAttribute('aria-invalid', 'true');
          const errorId = targetSelect.dataset.error;
          const ids = (targetSelect.getAttribute('aria-describedby') || '').split(/\s+/).filter((id) => id && id !== errorId);
          if (errorId) ids.push(errorId);
          if (ids.length) targetSelect.setAttribute('aria-describedby', ids.join(' '));
        });
      }
    }

    const onlineAllowed = mode === 'primary_only' || mode === 'named_runner';
    if (onlineCheckbox) {
      onlineCheckbox.disabled = isReadOnly || !onlineAllowed;
      if (!onlineAllowed) onlineCheckbox.checked = false;
    }
    if (onlineHint) {
      onlineHint.textContent = onlineAllowed
        ? 'Triggers one bounded occurrence when the pinned runner completes catalog sync and reports ready after startup or sustained disconnect.'
        : 'Run-on-online is only valid for primary_only or named_runner placements.';
    }
  };

  const hostSeries = (definition, samples) => ({
    name: definition.name,
    type: 'line',
    data: samples.map((sample) => [Date.parse(sample.time), sample[definition.field] ?? null]),
    smooth: 0.25,
    showSymbol: samples.length < 2,
    symbol: 'circle',
    symbolSize: 6,
    lineStyle: { color: definition.color, width: 2 },
    itemStyle: { color: definition.color },
    emphasis: { focus: 'series' },
  });

  const hostChartOptions = (payload) => ({
    useUTC: true,
    animationDuration: 350,
    backgroundColor: 'transparent',
    grid: { left: 7, right: 8, top: 32, bottom: 25, containLabel: true },
    legend: {
      top: 2, left: 0, itemWidth: 12, itemHeight: 3, itemGap: 12,
      textStyle: { color: '#8b9eb0', fontFamily: 'JetBrains Mono', fontSize: 9 },
    },
    tooltip: {
      trigger: 'axis', backgroundColor: '#192121', borderColor: '#2e3637',
      textStyle: { color: '#dce4e4', fontFamily: 'JetBrains Mono', fontSize: 11 },
      valueFormatter: (value) => value == null ? 'Unavailable' : Number(value).toFixed(2),
    },
    xAxis: {
      type: 'time',
      min: Date.now() - (payload.windowHours || 6) * 60 * 60 * 1000,
      max: Date.now(), boundaryGap: false, splitNumber: 3,
      axisPointer: { label: {
        formatter: chartTimestamp,
      } },
      axisLine: { lineStyle: { color: '#2e3637' } }, axisTick: { show: false },
      axisLabel: {
        color: '#8b9eb0', fontFamily: 'JetBrains Mono', fontSize: 9, hideOverlap: true,
        formatter: payload.windowHours > 6 ? chartDateAndTime : chartClock,
      },
      splitLine: { show: false },
    },
    yAxis: {
      type: 'value', min: 0, splitNumber: 3,
      axisLine: { show: false }, axisTick: { show: false },
      axisLabel: {
        color: '#8b9eb0', fontFamily: 'JetBrains Mono', fontSize: 9,
        formatter: (value) => Number(value).toFixed(value < 10 ? 1 : 0),
      },
      splitLine: { lineStyle: { color: 'rgba(139, 158, 176, 0.12)', type: 'dashed' } },
    },
  });

  const systemLoadOptions = (payload) => ({
    ...hostChartOptions(payload),
    aria: { enabled: true, description: `Host load averages over ${payload.windowHours} hours.` },
    series: [
      { name: '1 min', field: 'oneMinute', color: loadColors[0] },
      { name: '5 min', field: 'fiveMinutes', color: loadColors[1] },
      { name: '15 min', field: 'fifteenMinutes', color: loadColors[2] },
    ].map((definition) => hostSeries(definition, payload.samples || [])),
  });

  const capacityOptions = (payload) => {
    const options = hostChartOptions(payload);
    options.yAxis.max = 100;
    options.yAxis.axisLabel.formatter = (value) => `${value}%`;
    options.tooltip.valueFormatter = (value) => value == null ? 'Unavailable' : `${Number(value).toFixed(1)}%`;
    options.aria = { enabled: true, description: 'Host memory and filesystem usage percentages.' };
    options.series = [
      { name: 'Memory', field: 'memUsedPct', color: '#00ff9d' },
      { name: 'DB disk', field: 'diskUsedPct', color: '#ffcc00' },
      { name: 'Root disk', field: 'rootDiskUsedPct', color: '#c4a0ff' },
    ].map((definition) => hostSeries(definition, payload.samples || []));
    return options;
  };

  const hostWindow = () => document.querySelector('#host-metric-window')?.value || '6h';
  const displayHostCapacity = (latest) => {
    for (const [id, field] of [['host-memory-current', 'memUsedPct'],
      ['host-disk-current', 'diskUsedPct'], ['host-root-disk-current', 'rootDiskUsedPct']]) {
      const target = document.getElementById(id);
      if (target) target.textContent = latest?.[field] == null ? '--' : `${Number(latest[field]).toFixed(1)}%`;
    }
  };

  const refreshSystemLoadChart = async (element, charts) => {
    if (element.dataset.loadPending) return;
    element.dataset.loadPending = 'true';
    const selectedWindow = hostWindow();
    const current = document.querySelector('#system-load-current');
    const metadata = document.querySelector('#system-load-meta');
    try {
      const response = await fetch(`/api/system-load?window=${selectedWindow}`, {
        headers: { Accept: 'application/json' }, cache: 'no-store',
      });
      if (!response.ok) throw new Error(`Metrics request failed (${response.status})`);
      const payload = await response.json();
      if (hostWindow() !== selectedWindow) return;
      const samples = payload.samples || [];
      const latest = payload.latest;
      charts.load.setOption(systemLoadOptions(payload), true);
      charts.capacity.setOption(capacityOptions(payload), true);
      if (current) current.textContent = latest ? Number(latest.oneMinute).toFixed(2) : '--';
      displayHostCapacity(latest);
      if (metadata) metadata.textContent = `${payload.cpuCount || '--'} CPU cores · ${samples.length} points · ${payload.aggregation || 'minute'}`;
      const note = document.querySelector('#host-aggregation-note');
      if (note) note.textContent = payload.aggregation === 'hourly'
        ? 'Hourly averages for load and memory; maximum disk usage. Current values use the latest minute sample.'
        : 'Memory excludes reclaimable cache. Disk includes reserved blocks.';
    } catch (error) {
      if (metadata) metadata.textContent = 'Metrics temporarily unavailable';
      if (current) current.textContent = '--';
      displayHostCapacity(null);
      charts.load.clear();
      charts.capacity.clear();
      console.error(error);
    } finally {
      delete element.dataset.loadPending;
      if (hostWindow() !== selectedWindow) refreshSystemLoadChart(element, charts);
    }
  };

  const initializeSystemLoadChart = () => {
    const element = document.querySelector('#system-load-chart');
    const capacity = document.querySelector('#host-capacity-chart');
    if (!element || !capacity || element.dataset.chartReady) return;
    if (!window.echarts) {
      const metadata = document.querySelector('#system-load-meta');
      if (metadata) metadata.textContent = 'Chart library unavailable';
      return;
    }
    element.dataset.chartReady = 'true';
    const charts = {
      load: window.echarts.init(element, null, { renderer: 'canvas' }),
      capacity: window.echarts.init(capacity, null, { renderer: 'canvas' }),
    };
    systemLoadCharts.set(element, charts);
    refreshSystemLoadChart(element, charts);
    document.querySelector('#host-metric-window')?.addEventListener('change', () => refreshSystemLoadChart(element, charts));
    const resize = () => { charts.load.resize(); charts.capacity.resize(); };
    if ('ResizeObserver' in window) {
      const observer = new ResizeObserver(resize);
      observer.observe(element);
      observer.observe(capacity);
    } else window.addEventListener('resize', resize);
  };

  const runTrendsOptions = (payload, containerWidth = 800) => {
    const compact = containerWidth > 0 && containerWidth < 520;
    const scrollLegend = containerWidth > 0 && containerWidth < 760;
    const rollups = payload.rollups || [];
    const points = (field) => rollups.map((row) => [Date.parse(row.time), row[field]]);
    const gridLineStyle = { color: 'rgba(139, 158, 176, 0.12)', type: 'dashed' };
    const axisLabelBase = { color: '#8b9eb0', fontFamily: 'JetBrains Mono', fontSize: compact ? 9 : 10 };
    const outcomes = [
      ['Succeeded', 'succeeded', '#00ff9d'], ['Failed', 'failed', '#ff657a'],
      ['Timed out', 'timedOut', '#ffcc00'], ['Cancelled', 'cancelled', '#8b9eb0'],
    ].map(([name, field, color]) => ({
      name, type: 'bar', stack: 'outcomes', data: points(field),
      barMaxWidth: 20, itemStyle: { color }, xAxisIndex: 1, yAxisIndex: 1,
    }));
    return {
      useUTC: true,
      backgroundColor: 'transparent',
      textStyle: { color: '#8b9eb0', fontFamily: 'JetBrains Mono' },
      legend: {
        type: scrollLegend ? 'scroll' : 'plain',
        top: 6,
        left: scrollLegend ? 12 : 'center',
        right: scrollLegend ? 12 : undefined,
        itemWidth: 12,
        itemHeight: 8,
        itemGap: compact ? 10 : 12,
        pageIconColor: '#00f5ff',
        pageIconInactiveColor: '#2e3637',
        pageTextStyle: { color: '#8b9eb0', fontFamily: 'JetBrains Mono', fontSize: 10 },
        textStyle: { color: '#dce4e4', fontFamily: 'JetBrains Mono', fontSize: compact ? 10 : 11 },
      },
      tooltip: {
        trigger: 'axis',
        confine: true,
        backgroundColor: '#192121',
        borderColor: '#2e3637',
        textStyle: { color: '#dce4e4', fontFamily: 'JetBrains Mono', fontSize: 11 },
        axisPointer: {
          type: 'line',
          lineStyle: { color: 'rgba(0, 245, 255, 0.35)', type: 'dashed' },
          label: { backgroundColor: '#232b2c', color: '#dce4e4', borderColor: '#2e3637' },
        },
        valueFormatter: (value) => Number(value).toLocaleString('en-GB', { maximumFractionDigits: 1 }),
      },
      axisPointer: { link: [{ xAxisIndex: 'all' }] },
      grid: [
        { left: compact ? 48 : 64, right: compact ? 14 : 22, top: 64, height: '31%' },
        { left: compact ? 48 : 64, right: compact ? 14 : 22, top: '63%', height: '24%' },
      ],
      xAxis: [0, 1].map((gridIndex) => ({
        type: 'time', gridIndex,
        axisLine: { lineStyle: { color: '#2e3637' } },
        axisTick: { show: false },
        splitLine: { show: false },
        axisLabel: {
          ...axisLabelBase,
          hideOverlap: true,
          formatter: chartDateAndTime,
        },
        axisPointer: { label: {
          formatter: chartTimestamp,
        } },
      })),
      yAxis: [
        {
          type: 'value', name: compact ? 'ms' : 'Duration (ms)', min: 0, splitNumber: 4,
          nameTextStyle: { ...axisLabelBase, padding: [0, 0, 4, 0] },
          axisLine: { show: false }, axisTick: { show: false },
          axisLabel: axisLabelBase,
          splitLine: { lineStyle: gridLineStyle },
        },
        {
          type: 'value', name: compact ? 'Runs/h' : 'Attempts / hour', minInterval: 1, splitNumber: 3,
          gridIndex: 1, min: 0,
          nameTextStyle: { ...axisLabelBase, padding: [0, 0, 4, 0] },
          axisLine: { show: false }, axisTick: { show: false },
          axisLabel: axisLabelBase,
          splitLine: { lineStyle: gridLineStyle },
        },
      ],
      series: [
        {
          name: 'Hourly average', type: 'line', showSymbol: true, symbolSize: 5,
          itemStyle: { color: '#00dce5' },
          lineStyle: { color: '#00dce5', width: 2 },
          areaStyle: {
            color: {
              type: 'linear', x: 0, y: 0, x2: 0, y2: 1,
              colorStops: [
                { offset: 0, color: 'rgba(0, 220, 229, 0.14)' },
                { offset: 1, color: 'rgba(0, 220, 229, 0.0)' },
              ],
            },
          },
          emphasis: { focus: 'series' },
          data: rollups.map((row) => [Date.parse(row.time), row.total ? row.durationMsSum / row.total : 0]),
        },
        {
          name: 'Hourly max', type: 'line', symbolSize: 5,
          itemStyle: { color: '#ffcc00' },
          lineStyle: { color: '#ffcc00', width: 2 },
          emphasis: { focus: 'series' },
          data: points('durationMsMax'),
        },
        {
          name: 'Recent attempts', type: 'scatter',
          itemStyle: { color: 'rgba(220, 228, 228, 0.8)' }, symbolSize: 5,
          data: (payload.recentRuns || []).map((run) => [Date.parse(run.time), run.durationMs]),
        },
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
    let lastPayload = null;
    const layoutBucket = (width) => (width > 0 && width < 520 ? 'compact' : width > 0 && width < 760 ? 'medium' : 'wide');
    let lastBucket = layoutBucket(element.clientWidth);
    const observer = new ResizeObserver(() => {
      chart.resize();
      const nowBucket = layoutBucket(element.clientWidth);
      if (lastPayload && nowBucket !== lastBucket) {
        lastBucket = nowBucket;
        chart.setOption(runTrendsOptions(lastPayload, element.clientWidth), true);
      }
    });
    observer.observe(element);
    try {
      const response = await fetch(element.dataset.trendsUrl, {
        headers: { Accept: 'application/json' }, cache: 'no-store',
      });
      if (!response.ok) throw new Error(`Execution trends request failed (${response.status})`);
      const payload = await response.json();
      lastPayload = payload;
      chart.setOption(runTrendsOptions(payload, element.clientWidth), true);
      status.textContent = payload.rollups.length
        ? 'Hourly completion counts and durations · latest 100 retained attempts'
        : 'No executions in the last 90 days';
    } catch (error) {
      status.textContent = 'Execution trends temporarily unavailable';
      console.error(error);
    }
  };

  let lastCopyAnnouncement = '';

  const refreshFormUi = () => {
    for (const kind of document.querySelectorAll('select[data-channel-kind]')) {
      for (const fields of kind.form.querySelectorAll('[data-channel-fields]')) {
        const inactive = fields.dataset.channelFields !== kind.value;
        fields.hidden = inactive;
        fields.disabled = inactive;
      }
    }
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
      synchronizePlacementFields(form);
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
      const status = button.nextElementSibling?.matches('[data-copy-status]')
        ? button.nextElementSibling : null;
      button.dataset.copyReady = 'true';
      const originalLabel = label.textContent;
      let resetTimer;
      let latestRequest = 0;
      const announce = (message) => {
        if (!status) return;
        let next = message;
        if (next === lastCopyAnnouncement) next += '\u00A0';
        lastCopyAnnouncement = next;
        status.textContent = '';
        status.textContent = next;
      };
      button.addEventListener('click', async () => {
        const target = document.getElementById(button.dataset.copyTarget);
        if (!target) return;
        const request = ++latestRequest;
        window.clearTimeout(resetTimer);
        let feedback;
        try {
          if (!navigator.clipboard?.writeText) throw new Error('Clipboard unavailable');
          await navigator.clipboard.writeText(target.textContent || '');
          if (request !== latestRequest) return;
          feedback = 'Copied to clipboard';
        } catch {
          if (request !== latestRequest) return;
          feedback = 'Copy failed; try again';
        }
        label.textContent = feedback;
        announce(feedback);
        // Only the latest click may update or restore feedback. Keep the
        // original label and icon nodes intact across overlapping promises.
        resetTimer = window.setTimeout(() => {
          if (request !== latestRequest) return;
          label.textContent = originalLabel;
          if (status) status.textContent = '';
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

    initializeJobsBatchDelete();
    initializeSystemLoadChart();
    initializeRunTrendsChart();
  };

  const initializeJobsBatchDelete = () => {
    const form = document.getElementById('jobs-batch-delete-form');
    if (!form || form.dataset.batchDeleteReady) return;
    form.dataset.batchDeleteReady = 'true';

    const bar = document.getElementById('jobs-batch-bar');
    const selectAll = document.getElementById('jobs-select-all');
    const countEl = document.querySelector('[data-batch-count]');
    const selectPageBtn = document.querySelector('[data-batch-select-page]');
    const clearBtn = document.querySelector('[data-batch-clear]');
    const triggerBtn = document.querySelector('[data-batch-delete-trigger]');
    const triggerLabel = document.querySelector('[data-batch-delete-label]');
    const dialog = document.getElementById('batch-delete-dialog');
    const dialogTitle = document.getElementById('batch-delete-dialog-title');
    const dialogList = document.getElementById('batch-delete-dialog-list');
    const dialogConfirmLabel = document.querySelector('[data-batch-dialog-confirm-label]');
    const checkboxes = [...document.querySelectorAll('[data-batch-job-checkbox]')];
    const selectable = checkboxes.filter((cb) => !cb.disabled);

    let lastInteractedIndex = -1;
    let confirmed = false;

    const selectedCheckboxes = () => selectable.filter((cb) => cb.checked);
    const groupForm = document.getElementById('jobs-group-form');
    if (groupForm) {
      const { group_choice: choice, group_label: label, group_color: color } = groupForm.elements;
      const syncGroup = () => {
        label.hidden = label.disabled = choice.value !== ':new';
        color.hidden = color.disabled = choice.value === ':remove';
        color.value = choice.selectedOptions[0].dataset.color || 'cyan';
        color.className = 'group-' + color.value;
      };
      choice.addEventListener('change', syncGroup);
      color.addEventListener('change', () => { color.className = 'group-' + color.value; });
      groupForm.addEventListener('formdata', ({ formData }) => {
        for (const cb of selectedCheckboxes()) formData.append('job_ids', cb.value);
      });
      syncGroup();
    }

    const syncSelection = () => {
      const selected = selectedCheckboxes();
      const count = selected.length;
      const allSelected = selectable.length > 0 && count === selectable.length;
      const noun = count === 1 ? 'job' : 'jobs';

      if (groupForm) groupForm.querySelector('button').disabled = count === 0;
      if (countEl) countEl.textContent = `${count} ${noun} selected`;
      if (bar) bar.classList.toggle('has-selection', count > 0);
      if (selectAll) {
        selectAll.disabled = selectable.length === 0;
        selectAll.checked = allSelected;
        selectAll.indeterminate = count > 0 && !allSelected;
      }
      if (selectPageBtn) {
        selectPageBtn.disabled = selectable.length === 0;
        selectPageBtn.textContent = allSelected ? 'Deselect page' : 'Select page';
      }
      if (clearBtn) clearBtn.hidden = count === 0;
      if (triggerBtn) triggerBtn.setAttribute('aria-disabled', count === 0 ? 'true' : 'false');
      if (triggerLabel) {
        triggerLabel.textContent = count > 0 ? `Delete ${count} ${noun}` : 'Delete selected';
      }
      for (const cb of checkboxes) {
        cb.closest('.inventory-row')?.classList.toggle('inventory-row-selected', cb.checked);
      }
    };

    selectable.forEach((cb, index) => {
      cb.addEventListener('click', (event) => {
        if (event.shiftKey && lastInteractedIndex >= 0 && lastInteractedIndex !== index) {
          const [start, end] = lastInteractedIndex < index
            ? [lastInteractedIndex, index]
            : [index, lastInteractedIndex];
          for (let i = start; i <= end; i++) {
            selectable[i].checked = cb.checked;
          }
        }
        lastInteractedIndex = index;
        syncSelection();
      });
      cb.addEventListener('change', syncSelection);
    });

    if (selectAll) {
      selectAll.addEventListener('change', () => {
        const checked = selectAll.checked;
        for (const cb of selectable) cb.checked = checked;
        lastInteractedIndex = -1;
        syncSelection();
      });
    }

    if (selectPageBtn) {
      selectPageBtn.addEventListener('click', () => {
        const select = selectedCheckboxes().length < selectable.length;
        for (const cb of selectable) cb.checked = select;
        lastInteractedIndex = -1;
        syncSelection();
      });
    }

    if (clearBtn) {
      clearBtn.addEventListener('click', () => {
        for (const cb of selectable) cb.checked = false;
        lastInteractedIndex = -1;
        syncSelection();
      });
    }

    if (triggerBtn) {
      triggerBtn.addEventListener('click', (event) => {
        if (triggerBtn.getAttribute('aria-disabled') === 'true') {
          event.preventDefault();
        }
      });
    }

    if (dialog && !dialog.dataset.batchDialogReady) {
      dialog.dataset.batchDialogReady = 'true';
      dialog.addEventListener('close', () => {
        const choice = dialog.returnValue;
        dialog.returnValue = '';
        if (choice === 'confirm' && selectedCheckboxes().length > 0) {
          confirmed = true;
          form.submit();
        }
      });

      if (!('closedBy' in HTMLDialogElement.prototype)) {
        const outside = (event) => {
          const rect = dialog.getBoundingClientRect();
          return event.clientX < rect.left || event.clientX > rect.right ||
            event.clientY < rect.top || event.clientY > rect.bottom;
        };
        let pressedOutside = false;
        dialog.addEventListener('pointerdown', (event) => {
          pressedOutside = outside(event);
        });
        dialog.addEventListener('pointerup', (event) => {
          if (pressedOutside && outside(event)) dialog.close();
          pressedOutside = false;
        });
      }
    }

    form.addEventListener('submit', (event) => {
      if (confirmed) {
        confirmed = false;
        return;
      }
      event.preventDefault();
      const selected = selectedCheckboxes();
      const count = selected.length;
      if (count === 0) return;
      const noun = count === 1 ? 'job' : 'jobs';

      if (dialog && typeof dialog.showModal === 'function') {
        if (dialogTitle) dialogTitle.textContent = `Delete ${count} ${noun}?`;
        if (dialogConfirmLabel) dialogConfirmLabel.textContent = `Delete ${count} ${noun}`;
        if (dialogList) {
          dialogList.replaceChildren();
          const maxPreview = 10;
          selected.slice(0, maxPreview).forEach((cb) => {
            const item = document.createElement('li');
            item.textContent = cb.dataset.jobName || cb.value;
            dialogList.append(item);
          });
          if (count > maxPreview) {
            const more = document.createElement('li');
            more.className = 'confirm-dialog-more';
            more.textContent = `… and ${count - maxPreview} more`;
            dialogList.append(more);
          }
        }
        dialog.returnValue = '';
        dialog.showModal();
      } else if (window.confirm(`Delete ${count} selected ${noun}? This cannot be undone.`)) {
        confirmed = true;
        form.submit();
      }
    });

    syncSelection();
  };

  window.setInterval(() => {
    const element = document.querySelector('#system-load-chart');
    const chart = element ? systemLoadCharts.get(element) : null;
    if (element && chart) refreshSystemLoadChart(element, chart);
  }, 60_000);

  const initializeNavigationDrawer = () => {
    const drawer = document.getElementById('sidebar');
    const openBtn = document.getElementById('drawer-open');
    const closeBtn = document.getElementById('drawer-close');
    const main = document.querySelector('main.app-main');
    if (!drawer || !openBtn || !closeBtn || !main || drawer.dataset.drawerReady) return;
    const scroller = drawer.querySelector('.drawer-scroller');
    const sheet = drawer.querySelector('.drawer-sheet');
    if (!scroller || !sheet) return;
    drawer.dataset.drawerReady = 'true';

    const desktopMedia = window.matchMedia('(min-width: 1024px)');
    const supportsPopover = typeof drawer.showPopover === 'function';
    const supportsScrollTimeline = window.CSS?.supports?.('animation-timeline: scroll()');
    const supportsScrollInitial = window.CSS?.supports?.('scroll-initial-target', 'nearest');
    let isOpen = false;
    let isOpening = false;

    const showLayer = () => {
      if (supportsPopover) {
        try { drawer.showPopover(); } catch {}
      } else {
        drawer.classList.add('drawer-fallback-open');
      }
    };

    const hideLayer = () => {
      if (supportsPopover) {
        try { drawer.hidePopover(); } catch {}
      } else {
        drawer.classList.remove('drawer-fallback-open');
      }
    };

    const onDrawerOpened = () => {
      isOpening = false;
      openBtn.setAttribute('aria-expanded', 'true');
    };

    const onDrawerClosed = (restoreFocus = true) => {
      if (!isOpen) return;
      isOpen = false;
      isOpening = false;
      hideLayer();
      main.inert = false;
      drawer.removeAttribute('aria-modal');
      drawer.style.setProperty('--drawer-backdrop', '0');
      openBtn.setAttribute('aria-expanded', 'false');
      if (restoreFocus && !desktopMedia.matches) openBtn.focus();
    };

    const openDrawer = async () => {
      if (desktopMedia.matches || isOpen) return;
      isOpen = true;
      isOpening = true;
      showLayer();
      main.inert = true;
      drawer.setAttribute('aria-modal', 'true');
      openBtn.setAttribute('aria-expanded', 'true');
      if (!supportsScrollInitial) {
        scroller.scrollTo({ left: scroller.offsetWidth, behavior: 'instant' });
        await new Promise((resolve) =>
          requestAnimationFrame(() => requestAnimationFrame(resolve)));
        if (!isOpen) return;
      }
      if (!supportsScrollTimeline) {
        drawer.style.setProperty('--drawer-backdrop', '1');
      }
      scroller.scrollTo({ left: 0, behavior: 'auto' });
      if (!supportsPopover) closeBtn.focus({ preventScroll: true });
    };

    const closeDrawer = () => {
      if (!isOpen) return;
      isOpening = false;
      if (scroller.offsetWidth === 0 || window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
        onDrawerClosed(true);
        return;
      }
      scroller.scrollTo({ left: scroller.offsetWidth, behavior: 'auto' });
    };

    if (!supportsScrollTimeline) {
      scroller.addEventListener('scroll', () => {
        if (!isOpen || !sheet.offsetWidth) return;
        const ratio = Math.max(0, Math.min(1, 1 - scroller.scrollLeft / sheet.offsetWidth));
        drawer.style.setProperty('--drawer-backdrop', String(ratio));
      }, { passive: true });
    }

    const visibleThreshold = Math.min(0.05, 1 / Math.max(window.innerWidth, 320));
    const observer = new IntersectionObserver(
      (entries) => {
        if (desktopMedia.matches || !isOpen) return;
        const entry = entries.at(-1);
        if (!entry) return;
        if (entry.intersectionRatio === 1) {
          onDrawerOpened();
        } else if (!isOpening && entry.intersectionRatio < visibleThreshold) {
          onDrawerClosed(true);
        }
      },
      { root: drawer, threshold: [visibleThreshold, 1] },
    );
    observer.observe(sheet);

    const syncMode = () => {
      if (desktopMedia.matches) {
        if (isOpen) onDrawerClosed(false);
        drawer.removeAttribute('popover');
        drawer.removeAttribute('role');
        drawer.removeAttribute('aria-modal');
        main.inert = false;
        openBtn.setAttribute('aria-expanded', 'false');
      } else {
        if (supportsPopover && !drawer.hasAttribute('popover')) {
          drawer.setAttribute('popover', 'manual');
        }
        drawer.setAttribute('role', 'dialog');
      }
    };

    syncMode();
    desktopMedia.addEventListener('change', syncMode);

    openBtn.addEventListener('click', openDrawer);
    closeBtn.addEventListener('click', closeDrawer);
    drawer.addEventListener('click', (event) => {
      if (desktopMedia.matches || !isOpen) return;
      if (!sheet.contains(event.target)) closeDrawer();
    });
    document.addEventListener('keydown', (event) => {
      if (event.key === 'Escape' && isOpen && !desktopMedia.matches) {
        event.preventDefault();
        closeDrawer();
      }
    });
  };

  const initializeMobileSearch = () => {
    const toggle = document.getElementById('mobile-search-toggle');
    const searchBox = document.getElementById('topbar-search');
    const topbar = toggle?.closest('.topbar');
    if (!toggle || !searchBox || !topbar || toggle.dataset.searchReady) return;
    toggle.dataset.searchReady = 'true';
    toggle.addEventListener('click', () => {
      const opening = !topbar.classList.contains('search-open');
      topbar.classList.toggle('search-open', opening);
      toggle.setAttribute('aria-expanded', String(opening));
      if (opening) {
        searchBox.querySelector('input')?.focus();
      }
    });
  };

  const initializeInventoryCountdowns = () => {
    const poll = document.getElementById('jobs-runtime-poll');
    const inventory = document.getElementById('jobs-inventory-data');
    if (!poll || !inventory) return;
    const deadlines = new WeakMap();
    const pad = (value) => String(value).padStart(2, '0');
    const update = () => {
      const now = performance.now();
      for (const clock of inventory.querySelectorAll('[data-inventory-next-ms]')) {
        // The server provides a duration so the countdown is independent of clock skew.
        if (!deadlines.has(clock)) deadlines.set(clock, now + Number(clock.dataset.inventoryNextMs));
        const seconds = Math.max(0, Math.floor((deadlines.get(clock) - now) / 1000));
        const hours = Math.floor(seconds / 3600);
        const minutes = Math.floor(seconds / 60) % 60;
        const label = `in ${hours > 0 ? pad(hours) + 'h ' : ''}${pad(minutes)}m ${pad(seconds % 60)}s`;
        if (clock.textContent !== label) clock.textContent = label;
      }
    };
    update();
    poll.addEventListener('htmx:afterSwap', update);
    window.setInterval(update, 1000);
  };

  const initializeLogOrder = () => {
    const group = document.querySelector('.log-order');
    if (!group) return;
    const panel = group.closest('.terminal-panel');
    const [newest, oldest] = group.querySelectorAll('button');

    const reverseEntries = (entries) => {
      entries.append(...Array.from(entries.children).reverse());
    };

    for (const button of [newest, oldest]) {
      button.addEventListener('click', () => {
        if (button.getAttribute('aria-pressed') === 'true') return;
        newest.setAttribute('aria-pressed', String(button === newest));
        oldest.setAttribute('aria-pressed', String(button === oldest));
        reverseEntries(panel.querySelector('.log-entries'));
      });
    }
    panel.addEventListener('htmx:afterSwap', ({ target }) => {
      if (target.matches('.log-entries') && oldest.getAttribute('aria-pressed') === 'true') {
        reverseEntries(target);
      }
    });
  };

  const initializeJobTags = () => {
    const input = document.getElementById('job-tags');
    if (!input) return;

    // Keep the comma-separated form contract, including any unfinished draft.
    const field = input.parentElement;
    const saved = document.createElement('input');
    saved.type = 'hidden';
    saved.name = input.name;
    input.removeAttribute('name');
    const chips = document.createElement('div');
    chips.className = 'tag-chips';
    input.before(saved, chips);
    const list = document.createElement('div');
    list.id = 'tag-options';
    list.setAttribute('role', 'listbox');
    list.setAttribute('aria-label', 'Existing tags');
    input.after(list);
    input.setAttribute('role', 'combobox');
    input.setAttribute('aria-controls', list.id);
    input.setAttribute('aria-autocomplete', 'list');
    input.setAttribute('aria-describedby', 'tag-help');
    field.querySelector('#tag-help').textContent =
      '↑ ↓ to choose · Tab, Space or Enter to accept · Comma to keep exactly what you typed';

    const split = value => value.split(',').map(tag => tag.trim()).filter(Boolean);
    const selected = new Set(split(input.value));
    input.value = '';
    let available = [];
    let active = '';
    let dismissed = false;
    let timer;
    let request;

    const sync = () => {
      saved.value = [...selected, ...split(input.value)].join(', ');
    };

    const showOptions = (direction = 0) => {
      const query = input.value.trim().toLowerCase();
      const options = dismissed || document.activeElement !== input ? [] :
        available.filter(tag => !selected.has(tag) && tag.toLowerCase().startsWith(query));
      const index = options.indexOf(active);
      if (direction && options.length) {
        const start = index < 0 && direction < 0 ? 0 : index;
        active = options[(start + direction + options.length) % options.length];
      } else if (index < 0) {
        active = query ? options.find(tag => tag === input.value.trim()) || options[0] || '' : '';
      }
      list.replaceChildren();
      list.hidden = !options.length;
      input.setAttribute('aria-expanded', String(!list.hidden));
      input.removeAttribute('aria-activedescendant');
      options.forEach((tag, index) => {
        const option = document.createElement('div');
        option.id = 'tag-option-' + index;
        option.setAttribute('role', 'option');
        option.setAttribute('aria-selected', String(active === tag));
        option.textContent = tag;
        option.addEventListener('mousedown', event => event.preventDefault());
        option.addEventListener('click', () => commit(tag));
        list.append(option);
        if (active === tag) input.setAttribute('aria-activedescendant', option.id);
      });
      const current = list.querySelector('[aria-selected="true"]');
      if (current) {
        const offset = current.getBoundingClientRect().top - list.getBoundingClientRect().top;
        if (offset < 0) list.scrollTop += offset;
        else if (offset + current.offsetHeight > list.clientHeight) {
          list.scrollTop += offset + current.offsetHeight - list.clientHeight;
        }
      }
    };

    const render = () => {
      chips.replaceChildren();
      for (const tag of selected) {
        const chip = document.createElement('button');
        chip.type = 'button';
        chip.textContent = tag + ' ×';
        chip.setAttribute('aria-label', 'Remove ' + tag);
        chip.addEventListener('click', () => {
          selected.delete(tag);
          input.focus();
          render();
        });
        chips.append(chip);
      }
      sync();
      showOptions();
    };

    const commit = value => {
      for (const tag of split(value)) selected.add(tag);
      input.value = '';
      active = '';
      dismissed = true;
      render();
    };

    const poll = async () => {
      const controller = new AbortController();
      request = controller;
      try {
        const response = await fetch('/api/job-tags', { signal: controller.signal, cache: 'no-store' });
        if (response.ok) {
          const tags = await response.json();
          if (!controller.signal.aborted && Array.isArray(tags)) {
            available = tags;
            showOptions();
          }
        }
      } catch {
        // Keep the last suggestions and allow manual entry while offline.
      }
      if (!controller.signal.aborted) timer = setTimeout(poll, 10000);
    };

    input.addEventListener('focus', () => {
      dismissed = false;
      showOptions();
      poll();
    });
    input.addEventListener('blur', () => {
      clearTimeout(timer);
      request?.abort();
      commit(input.value);
    });
    input.addEventListener('input', () => {
      active = '';
      dismissed = false;
      sync();
      showOptions();
    });
    input.addEventListener('keydown', event => {
      if (event.isComposing || event.ctrlKey || event.metaKey || event.altKey) return;
      const key = event.key;
      if (key === 'ArrowDown' || key === 'ArrowUp') {
        event.preventDefault();
        dismissed = false;
        showOptions(key === 'ArrowDown' ? 1 : -1);
      } else if (key === 'Escape') {
        dismissed = true;
        showOptions();
      } else if (key === 'Backspace' && !input.value && selected.size) {
        selected.delete([...selected].at(-1));
        render();
      } else if (['Tab', ' ', 'Enter', ','].includes(key)) {
        if (key === 'Tab' && (event.shiftKey || (!active && !input.value))) return;
        event.preventDefault();
        commit(key === ',' ? input.value : active || input.value);
      }
    });
    render();
  };

  const initializeQuietHours = () => {
    const section = document.querySelector('#quiet-hours');
    if (!section) return;
    const field = section.querySelector('[name="quiet_hours"]');
    const list = section.querySelector('#quiet-windows');
    const template = section.querySelector('fieldset');
    const summary = section.querySelector('summary');
    const sync = () => {
      const windows = Array.from(list.children, (row) => {
        const start = row.querySelector('.quiet-start').value;
        const finish = row.querySelector('.quiet-finish');
        finish.setCustomValidity(start === finish.value ? 'Choose different start and end times.' : '');
        const boxes = Array.from(row.querySelectorAll('.quiet-days input'));
        const days = boxes.flatMap((box, i) => box.checked ? [i + 1] : []);
        boxes[0].setCustomValidity(days.length ? '' : 'Select at least one weekday.');
        return {start, finish: finish.value, days, mode: row.querySelector('.quiet-mode').value,
          enabled: row.querySelector('.quiet-enabled').checked};
      });
      field.value = JSON.stringify(windows);
      const count = windows.filter((window) => window.enabled).length;
      summary.textContent = count ? `Quiet hours · ${count} enabled` : 'Quiet hours · Off';
    };
    const add = (data) => {
      const row = template.cloneNode(true);
      row.disabled = row.hidden = false;
      row.querySelector('.quiet-start').value = data.start;
      row.querySelector('.quiet-finish').value = data.finish;
      row.querySelector('.quiet-mode').value = data.mode;
      row.querySelector('.quiet-enabled').checked = data.enabled;
      row.querySelectorAll('.quiet-days input').forEach((box, i) => {
        box.checked = data.days.includes(i + 1);
      });
      row.querySelector('.quiet-remove').addEventListener('click', () => {
        row.remove();
        sync();
      });
      list.append(row);
    };
    JSON.parse(field.value).forEach(add);
    section.querySelector('#quiet-add').addEventListener('click', () => {
      add({start: '03:58', finish: '04:05', days: [1, 2, 3, 4, 5, 6, 7], mode: 'pause', enabled: true});
      sync();
      list.lastElementChild.querySelector('.quiet-start').focus();
    });
    list.addEventListener('input', sync, true);
    list.addEventListener('change', sync, true);
    list.addEventListener('invalid', () => { section.open = true; }, true);
    sync();
  };

  const initializeUi = () => {
    initializeQuietHours();
    initializeNavigationDrawer();
    initializeMobileSearch();
    initializeInventoryCountdowns();
    initializeLogOrder();
    initializeJobTags();
    refreshFormUi();
  };

  // Capture before the event reaches HTMX's form listeners: HTMX serializes
  // immediately on change, including which controls are enabled and run_at.
  document.addEventListener('input', refreshFormUi, true);
  document.addEventListener('change', refreshFormUi, true);
  document.addEventListener('submit', refreshFormUi, true);
  document.addEventListener('htmx:afterSwap', refreshFormUi);
  document.addEventListener('htmx:oobBeforeSwap', (event) => {
    const current = event.target;
    if (!current.hasAttribute('data-inventory-runtime')) return;
    const updated = event.detail.fragment.firstElementChild;
    if (!updated || current.isEqualNode(updated)) {
      event.preventDefault();
      return;
    }
    const previous = current.dataset.inventoryCategory;
    const category = updated.dataset.inventoryCategory;
    if (!category || category === previous) return;
    const row = current.closest('.inventory-row');
    row.classList.replace(`inventory-row-${previous}`, `inventory-row-${category}`);
    row.querySelector('.inventory-state-dot').classList.replace(
      `inventory-state-${previous}`, `inventory-state-${category}`);
  });
  document.addEventListener('htmx:beforeSwap', ({ detail }) => {
    const { target, xhr } = detail;
    const expectedErrors = target?.id === 'playground-result' ? [400, 409] :
      target?.id === 'terminal-result' ? [400, 403, 404, 409] :
      target?.id === 'job-controls' ? [403, 409, 503] : [];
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
  document.addEventListener('DOMContentLoaded', initializeUi);
})();
