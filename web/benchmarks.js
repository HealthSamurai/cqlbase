// The page reads the checked samples only. No timing is simulated in the browser.
const $ = id => document.getElementById(id);
const titles = {
  original: 'Calcium test', rare: 'Rare code', frequent: 'Weight recorded', absent: 'Absent code',
  calcium_date: 'Calcium in 2025', calcium_high: 'Calcium ≥ 10 mg/dL in 2025',
  weight_date: 'Weight in 2025', weight_high: 'Weight ≥ 90 kg in 2025'
};
const names = {
  aidbox: 'Aidbox', blaze: 'Blaze',
  cqlbase: 'CQLbase', fhir4ds: 'FHIR4DS'
};
const number = n => n.toLocaleString('en-US');
const precision = n => n >= 100 ? 1 : n >= 1 ? 2 : n >= 0.1 ? 3 : 4;
const format = n => n.toLocaleString('en-US', {maximumFractionDigits: precision(n)});
const median = values => {
  const x = [...values].sort((a, b) => a - b);
  return (x[Math.floor((x.length - 1) / 2)] + x[Math.floor(x.length / 2)]) / 2;
};
function el(tag, text, cls) {
  const item = document.createElement(tag);
  if (text !== undefined) item.textContent = text;
  if (cls) item.className = cls;
  return item;
}

function series(data, mode, size, scenario, key, metric) {
  const first = metric === 'first';
  const run = data.matrix[size][mode][key];
  if (run.pending) return [];
  if (metric === 'rss') return [run.peak_pss_kib ? run.peak_pss_kib / 1024 : run.peak_bytes / 1048576];
  const ns = run.queries[scenario].samples_ns;
  if (!ns) return [];
  return (first ? ns.slice(0, 1) : ns.slice(1, 3)).map(n => n / 1e6);
}

function svg(tag, attributes) {
  const elem = document.createElementNS('http://www.w3.org/2000/svg', tag);
  for (const [k,v] of Object.entries(attributes)) elem.setAttribute(k, v);
  return elem;
}

function plot(rows, unit) {
  const values = rows.flatMap(row => row.samples);
  const baseline = unit !== 'MiB' && rows.length > 1 && rows[0].key === 'cqlbase' ? median(rows[0].samples) : null;
  const log = unit !== 'MiB' && Math.max(...values) / Math.min(...values) > 40;
  const lo = log ? Math.floor(Math.log10(Math.min(...values))) : 0;
  const hi = log ? Math.ceil(Math.log10(Math.max(...values))) : Math.max(...values) * 1.06;
  const intervals = log ? hi - lo : 4;
  const x = n => (100 * ((log ? Math.log10(n) : n) - lo) / (hi - lo)) + '%';
  const ticks = Array.from({length: intervals + 1}, (_, i) => {
    const step = lo + i * (hi - lo) / intervals;
    return log ? 10 ** step : step;
  });
  const chart = $('chart');
  chart.replaceChildren();
  for (const {key, version, samples} of rows) {
    const row = el('div', undefined, 'chart-row');
    const label = el('div', names[key], 'name');
    if (version) label.append(el('small', version));
    const graph = svg('svg', {'class': key, 'aria-hidden': 'true'});
    for (const t of ticks) graph.append(svg('line', {x1:x(t), x2:x(t), y1:0, y2:'100%', class:'grid-line'}));
    const middle = median(samples), low = Math.min(...samples), high = Math.max(...samples);
    if (unit === 'MiB') {
      graph.append(svg('rect', {x:0, y:17, width:x(middle), height:15, rx:3}));
    } else {
      graph.append(svg('line', {x1:0, x2:'100%', y1:24, y2:24, class:'rail'}),
        svg('line', {x1:x(low), x2:x(high), y1:24, y2:24, class:'range'}),
        svg('circle', {cx:x(middle), cy:24, r:6.5}));
    }
    const value = el('strong', format(middle) + ' ' + unit);
    if (samples.length > 1) {
      row.title = 'Range ' + format(low) + '–' + format(high) + ' ' + unit;
      value.setAttribute('aria-label', value.textContent + ', ' + row.title);
    }
    if (baseline) {
      const ratio = (middle / baseline).toLocaleString('en-US', {maximumSignificantDigits: 3});
      value.append(el('small', key === rows[0].key ? 'Reference' : ratio + '×'));
    }
    row.append(label, graph, value);
    chart.append(row);
  }
  const foot = el('div', undefined, 'chart-row');
  const scale = el('div', undefined, 'axis');
  for (const [i, t] of ticks.entries()) {
    // Keep a slot for every power of ten so labels stay on their grid lines.
    const skip = intervals > 4 && i < intervals && (i % 2 || i === intervals - 1);
    scale.append(el('span', skip ? '' : String(+t.toPrecision(2))));
  }
  foot.append(el('span', log ? 'Log scale' : 'Linear scale'), scale, el('span', baseline ? 'vs CQLbase' : unit));
  chart.append(foot);
}

function showCode(source) {
  const chunks = source.trim().split(/('.*?'|\b(?:library|version|using|include|called|codesystem|context|define|exists|as|and|where|during)\b)/g);
  $('cql').replaceChildren(...chunks.map((s, i) => i % 2 ? el(s.startsWith("'") ? 'span' : 'b', s) : s));
  $('cql').scrollTop = 0;
}

function showDetails(report, query) {
  const box = $('details');
  box.replaceChildren();
  function section(title, text) { box.append(el('h3', title), el('p', text)); }
  section('What each row measures', 'Each product receives the same data and predicate. Population queries fetch every matching patient ID. Individual queries test the first Patient in the dataset and return one true or false answer. A single fixed subject can be easier or harder to find than the average patient.');
  section('Compare', 'Cold time is the first execution of each query on an open database or running server. File caches are uncontrolled. Warm time is the median of executions two and three on every product. The timer includes reading the answer. Import, server startup and checking answers are outside it.');
  section('One VM · Linux x86-64', 'Each timed workload runs separately on CPU 3 of the same AMD EPYC VM. Each product has a 3,584 MiB limit with swap disabled. The server budgets include the HTTP client. The Aidbox budget also includes PostgreSQL.');
  section('Embedded CQL', 'Both engines prepare the CQL first. CQLbase reads indexed events. FHIR4DS translates CQL to DuckDB SQL over resource JSON. Individual queries use patient_ids and a non-materialized view filtered by patient_ref. Reading the view is timed.');
  section('HTTP services', 'Blaze runs $evaluate-measure with CQL compilation and a List fetch for populations or an individual report for one patient. Aidbox runs equivalent parameterized SQL through /$sql with indexes on coding and subject. Timings include loopback HTTP and response parsing for both services.');
  section('Peak memory', 'Each value covers one process run including the runtime. The memory view shows how many queries each process handled. Longer runs have more opportunities to reach a high peak. CQLbase and FHIR4DS use process peak RSS. Blaze uses the JVM high-water mark. Aidbox uses the largest sampled sum of proportional resident memory (PSS) across the service and PostgreSQL. PSS apportions shared pages. Sampling can miss short spikes.');
  const n = report.files['Patient.ndjson'].rows;
  section('Input and checks', n >= 100000 ?
    'Seeded stress test with ' + number(n) + ' short synthetic histories and three LOINC codes. This distribution is deliberately different from Synthea.' :
    'Synthea 4.0.0, Massachusetts, seed 20261218, ten years of history ending 1 Jan 2026. Only Patient and Observation resources are included.');
  box.append(el('p', 'Patient references are normalized and duplicates rejected. Matched IDs are sorted and checked against independent SHA-256 digests. Date and value filters must hold on the same Observation. Thresholds are synthetic test parameters.'));
  for (const [label, hash] of [['Patient.ndjson', report.files['Patient.ndjson'].sha256],
      ['Observation.ndjson', report.files['Observation.ndjson'].sha256]]) {
    box.append(el('h3', label + ' · SHA-256'), el('code', hash));
  }
  if (query) box.append(el('h3', 'Matched IDs · SHA-256'), el('code', query.ids_sha256));
  if (n === 1000000) {
    section('One million patients', 'FHIR4DS completed 29 population queries before the original nine-round worker timed out at 900 seconds. We verified all 29 results and used the first 24, three full rounds. Peak RSS covers the whole attempt. For this size only, PostgreSQL used 128 MiB work_mem, no parallel gather, no JIT and no hash aggregation. The original plan spent over seven minutes in one query.');
  }
  $('guide').showModal();
}

const products = ['cqlbase', 'blaze', 'aidbox', 'fhir4ds'];
const interfaces = {cqlbase:'Embedded CQL', blaze:'CQL · HTTP', aidbox:'SQL · HTTP', fhir4ds:'CQL → SQL'};
const groups = {
  cohort: ['Population', 'All matching patient IDs'],
  point: ['One patient', 'Same patient and predicate on every product']
};
const failures = {pending:'Pending', timeout:'Timeout', oom:'Out of memory', error:'Request failed', mismatch:'Wrong result'};

function answer(runs, name) {
  return Object.values(runs).map(run => run.queries[name].answer).find(v => typeof v === 'boolean');
}

function start(data) {
  const params = new URLSearchParams(location.search);
  const sizes = Object.keys(data.cohorts);
  const table = $('columns').closest('table');
  $('scale').textContent = '· Up to ' + number(Math.max(...sizes)) + ' patients';
  for (const key of products) {
    const th = el('th');
    th.scope = 'col';
    th.append(el('span', '', key), names[key], el('small', interfaces[key]));
    $('columns').append(th);
  }
  const stat = $('stat');
  stat.value = ['first', 'rss'].includes(params.get('stat')) ? params.get('stat') : 'time';
  for (const n of sizes) {
    const button = el('button', +n >= 1000000 ? +n / 1e6 + 'M' : +n / 1000 + 'k');
    button.value = n;
    button.setAttribute('aria-label', number(+n) + ' patients');
    button.onclick = () => { size = n; table.parentElement.scrollTo(0, 0); matrix(); };
    $('sizes').append(button);
  }
  let mode = params.get('mode') || 'cohort';
  let size = params.get('size');
  const ready = n => Object.values(data.matrix[n]).every(group => products.every(key => !group[key].pending));
  if (!sizes.includes(size)) size = mode === 'point' ? '5000' :
    ready('100000') ? '100000' : '1000';
  let scenario = params.get('case') || 'original';
  let metric = ['first', 'rss'].includes(params.get('metric')) ? params.get('metric') : 'time';

  function selection(detail = {}) {
    return new URLSearchParams({size, stat:stat.value, ...detail});
  }

  function matrix() {
    for (const button of $('sizes').children) button.setAttribute('aria-pressed', button.value === size);
    const report = data.cohorts[size];
    const obs = report.files['Observation.ndjson'];
    $('volume').textContent = (+size >= 100000 ? 'Stress' : 'Synthea') + ' · ' + number(+size) +
      ' patients · ' + number(obs.rows) + ' Observations · ' + format((obs.bytes + report.files['Patient.ndjson'].bytes) / 1048576) + ' MiB';
    const studies = data.matrix[size];
    const modes = ['cohort', 'point'];
    const memory = stat.value === 'rss';
    $('table-title').textContent = stat.selectedOptions[0].textContent;
    $('summary').textContent = {
      time:'Median of runs 2 and 3 · lower is faster',
      first:'First execution · file caches were not cleared',
      rss:'Peak per group · Aidbox PSS, others RSS'
    }[stat.value];
    $('method').onclick = () => showDetails(report);
    const scrollTop = table.parentElement.scrollTop;
    table.classList.toggle('memory', memory);
    table.querySelectorAll('tbody').forEach(body => body.remove());
    for (const group of modes) {
      const [label, description] = groups[group];
      const body = table.createTBody();
      body.id = group;
      const band = body.insertRow();
      band.className = 'band';
      const heading = el('th');
      heading.scope = 'rowgroup';
      heading.colSpan = products.length + 2;
      heading.append(el('b', label + ' · ' + (memory ? 'MiB' : 'ms')),
                     el('span', memory ? 'One peak across all eight tests' : description));
      band.append(heading);
      const cases = Object.keys(titles);
      for (const name of cases) {
        const tr = body.insertRow();
        const title = el('th');
        title.scope = 'row';
        const button = el('button', titles[name]);
        button.setAttribute('aria-haspopup', 'dialog');
        title.append(button);
        tr.dataset.case = name;
        tr.onclick = () => {
          mode = group;
          scenario = name;
          metric = stat.value;
          inspect();
        };
        tr.append(title, el('td', group === 'point' ? String(answer(studies.point, name)) :
          number(report.queries[name].patients)));
        const results = new Map();
        for (const key of products) {
          if (memory && name !== cases[0]) continue;
          const cell = tr.insertCell();
          const values = series(data, group, size, name, key, stat.value);
          if (!values.length) {
            if (memory) cell.rowSpan = cases.length;
            cell.className = studies[group][key].pending ? 'pending' : 'failed';
            cell.textContent = failures[studies[group][key].queries[name].outcome];
            continue;
          }
          const value = median(values);
          cell.append(el('span', format(value)));
          if (memory) {
            cell.rowSpan = cases.length;
            const run = studies[group][key];
            const calls = run.original_worker?.verified_queries ??
              Object.values(run.queries).reduce((total, q) => total + (q.samples_ns?.length || 0), 0);
            cell.append(el('small', (key === 'aidbox' ? 'PSS' : 'RSS') + ' · ' + calls + ' calls'));
          } else {
            results.set(cell, value);
            cell.title = 'Range ' + format(Math.min(...values)) + '–' + format(Math.max(...values)) + ' ms';
          }
        }
        const low = Math.min(...results.values());
        if (results.size > 1) for (const [cell, value] of results) if (value === low) cell.className = 'best';
      }
    }
    table.parentElement.scrollTop = scrollTop;
    $('fastest').hidden = memory;
    $('boundary').textContent = memory ? 'Aidbox includes PostgreSQL. Shared pages count proportionally.' :
      'Same VM · 1 CPU · 3,584 MiB per product · HTTP included for Blaze and Aidbox.';
    const failed = table.querySelectorAll('.failed').length;
    const pending = products.filter(key => modes.some(g => studies[g][key].pending));
    $('limits').hidden = !failed && !pending.length;
    $('limits').textContent = [
      pending.length ? 'Pending verification · ' + pending.map(k => names[k]).join(', ') + '. Refresh for new results.' : '',
      failed ? failed + ' failed tests excluded from timing comparisons.' : ''
    ].join(' ');
    history.replaceState(null, '', '?' + selection());
  }

  function inspect() {
    const report = data.cohorts[size];
    $('test-title').textContent = groups[mode][0] + ' · ' + number(+size) + '-patient dataset';
    const cases = Object.keys(titles);
    if (!cases.includes(scenario)) scenario = 'original';
    const query = report.queries[scenario];
    $('sql-study').hidden = !(mode === 'cohort' && +size === 1000000 && scenario === 'weight_high');
    const runs = data.matrix[size][mode];
    $('scenario').replaceChildren(...cases.map(k => new Option(titles[k], k)));
    $('scenario').value = scenario;
    $('metric').value = metric;
    if (mode === 'point') $('result').replaceChildren(el('b', String(answer(runs, scenario))), ' for the selected patient');
    else $('result').replaceChildren(el('b', number(query.patients)), 'of ' + number(+size) + ' patients matched');
    const source = query.cql;
    showCode(source);
    $('copy').onclick = async () => {
      try {
        await navigator.clipboard.writeText(source);
        $('copy').querySelector('span').textContent = 'Copied';
        setTimeout(() => { $('copy').querySelector('span').textContent = 'Copy CQL'; }, 1500);
      } catch {
        const range = document.createRange();
        range.selectNodeContents($('cql'));
        getSelection().removeAllRanges();
        getSelection().addRange(range);
      }
    };
    $('open').href = '/?dataset=synthea&bench=' + size + '&case=' + scenario;
    $('test-method').onclick = () => showDetails(report, query);
    const rows = products.map(key => ({key, version: runs[key].version, samples: series(data, mode, size, scenario, key, metric)}));
    const measured = rows.filter(r => r.samples.length);
    if (measured.length) plot(measured, metric === 'rss' ? 'MiB' : 'ms');
    else $('chart').replaceChildren();
    for (const {key, samples} of rows) {
      if (!samples.length) $('chart').append(el('p', names[key] + ' · ' + failures[runs[key].queries[scenario].outcome], runs[key].pending ? 'pending' : 'failed'));
    }
    $('caption').textContent =
      {time:'Median of executions two and three. Lines show the range. Blaze and Aidbox include HTTP. CQLbase and FHIR4DS use prepared queries.',
       first:'First call per query. File caches were left in place. Blaze and Aidbox include HTTP.',
       rss:'Peak over the complete run. The table shows call counts. Aidbox includes PostgreSQL and uses sampled PSS. Other products use peak RSS.'}[metric];

    history.replaceState(null, '', '?' + selection({mode, case:scenario, metric}));
    if (!$('inspect').open) $('inspect').showModal();
  }
  $('inspect').onclose = () => history.replaceState(null, '', '?' + selection());
  stat.onchange = matrix;
  $('scenario').onchange = e => { scenario = e.target.value; inspect(); };
  $('metric').onchange = e => { metric = e.target.value; inspect(); };
  matrix();
  $('report').hidden = false;
  $('status').hidden = true;
  if (params.has('case') && ['cohort','point'].includes(mode)) inspect();
}

fetch('benchmarks.json').then(response => response.json()).then(start).catch(error => {
  $('status').textContent = 'Benchmark samples could not be loaded. Reload the page to retry.';
  console.error(error);
});
