// The page reads the checked samples only. No timing is simulated in the browser.
const $ = id => document.getElementById(id);
const titles = {
  original: 'Calcium test', rare: 'Rare code', frequent: 'Weight recorded', absent: 'Absent code',
  calcium_date: 'Calcium in 2025', calcium_high: 'Calcium ≥ 10 mg/dL in 2025',
  weight_date: 'Weight in 2025', weight_high: 'Weight ≥ 90 kg in 2025'
};
const names = {
  aidbox: 'Aidbox', blaze: 'Blaze',
  cqlbase: 'CQLbase', fhir4ds: 'FHIR4DS',
  end: 'CQLbase', start: 'Earlier CQLbase', total_ms: 'Total request',
  server_compile_ms: 'Compile CQL', server_evaluation_ms: 'Evaluate', list_request_ms: 'Fetch list'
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
  if (metric === 'rss') {
    if (mode === 'blaze') return [data.measures[size].peak_rss_bytes[scenario] / 1048576];
    if (mode === 'point') return [data.point_peak_kib[key] / 1024];
    if (mode === 'cohort') return [data.cohorts[size].workers[key].max_rss_kib / 1024];
    return [];
  }
  if (mode === 'blaze') {
    const ms = data.measures[size].queries[scenario][key];
    return first ? ms.slice(0, 1) : ms.slice(1);
  }
  if (mode === 'point') {
    const passes = data.point_ns[scenario];
    return [1, 2].flatMap(n => first ? passes[key + n].slice(0, 1) : passes[key + n].slice(1)).map(ns => ns / 5000 / 1000);
  }
  const report = mode === 'search' ? data.searches[size] : data.cohorts[size];
  if (metric === 'disk') return [report.workers[key].database_bytes / 1048576];
  const ns = report.queries[scenario].samples_ns[key];
  return (first ? ns.slice(0, 1) : ns.slice(2)).map(n => n / 1e6);
}

function svg(tag, attributes) {
  const elem = document.createElementNS('http://www.w3.org/2000/svg', tag);
  for (const [k,v] of Object.entries(attributes)) elem.setAttribute(k, v);
  return elem;
}

function plot(rows, unit) {
  const values = rows.flatMap(row => row.samples);
  const baseline = rows.length === 1 || rows[0].key === 'total_ms' ? null : median(rows[0].samples);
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
  for (const t of ticks) scale.append(el('span', String(+t.toPrecision(2))));
  foot.append(el('span', log ? 'Log scale' : 'Linear scale'), scale, el('span', baseline ? 'vs CQLbase' : unit));
  chart.append(foot);
}

function showCode(source) {
  const chunks = source.trim().split(/('.*?'|\b(?:library|version|using|include|called|codesystem|context|define|exists|as|and|where|during)\b)/g);
  $('cql').replaceChildren(...chunks.map((s, i) => i % 2 ? el(s.startsWith("'") ? 'span' : 'b', s) : s));
  $('cql').scrollTop = 0;
}

function showDetails(modes, report, query) {
  const box = $('details');
  box.replaceChildren();
  function section(title, text) { box.append(el('h3', title), el('p', text)); }
  section('Coverage', 'Each row compares a single interface. N/A means the product was connected through a different interface in this study. A dash means no sample was collected. Incomplete means the entire worker hit a resource limit.');
  section('Which sizes were tested?', 'Prepared CQL queries cover all five exports. FHIR search and Blaze measure evaluation cover 1,000 Synthea and 100,000 stress patients. The separate one-patient study used 5,000 Synthea patients. The HTTP search study collected timings only.');
  if (modes.includes('cohort')) {
    section('Population · prepared queries', 'Each process opens one database and prepares eight queries. A timer includes execution and fetching the matching patient IDs. Startup, import, translation, JSON output and verification are outside it. The first two passes warm the process. The median uses the next seven. A worker that hits the memory limit or the 900 s process deadline receives no ranking.');
    section('Same inputs and limits', 'Linux x86-64 on AMD EPYC. Each process runs separately on CPU ' + report.cpu + ' with a 3,584 MiB memory limit and no swap. FHIR4DS uses one thread. File caches are uncontrolled. Cold time means the first call for each query in sequence on an open database.');
    section('Storage and memory', 'CQLbase reads indexed event rows. FHIR4DS translates CQL over full resource JSON. Peak RSS covers all eight queries and the runtime. Storage measures logical file sizes.');
  }
  if (modes.includes('search')) {
    section('FHIR search · three HTTP endpoints', 'Each client requests matching Patient IDs with the same reverse chain, LOINC system and code, _elements=id and _count=' + report.files['Patient.ndjson'].rows + '. Timing includes loopback HTTP, fetching all pages, parsing each Bundle and extracting IDs. Each endpoint gets two warmup rounds and seven timed rounds. The starting endpoint rotates. Cold time uses the first complete search. Peak RSS was not recorded.');
    section('Shared host and limits', 'Docker on Linux arm64 under OrbStack. Each deployment shares the same two logical CPUs, with a 4 GiB limit and swap disabled. Requests run one at a time. Aidbox has 3 GiB plus 1 GiB for PostgreSQL 18.7. Blaze has a 2 GiB JVM heap. The servers can return different amounts of metadata.');
    section('What each endpoint does', 'The benchmark-only CQLbase adapter compiles the equivalent CQL on each request and returns minimal Patient entries. It supports just this search shape. Blaze and Aidbox run their FHIR search APIs. Aidbox uses Basic authentication, a multicolumn GIN index on patient and resource, custom plans and enable_material=off. The other endpoints run without authentication.');
    if (query) section('Equivalent CQL', query.cql);
  }
  if (modes.includes('point')) {
    section('One patient · 5,000 lookups per pass', 'Each process visits every patient in a permuted order. Each answer is checked against the source after timing. Warm timing uses the median of 14 pass averages in microseconds per lookup, seven after warmup in each of two processes. First pass uses the median of their two first averages. The chart also shows an earlier CQLbase build.');
    section('Execution', 'Prepared queries, one open handle, CPU 3, 4 GiB limit and no swap. The same 5,000-patient input was used in this separate run. Peak RSS is the higher of two process peaks across all eight tests.');
  }
  if (modes.includes('blaze')) {
    section('Blaze · subject list', 'A separate server test on the selected export. Each query uses a new JVM, CPUs 2 and 3 and a 2 GiB Java heap. Cold time uses the first request. Two further warmups precede seven measurements. Peak memory is the process high-water mark including JVM startup and all requests for that test.');
    section('Request boundaries', 'Each total includes a loopback $evaluate-measure POST, compilation, evaluation, fetching the List and parsing the result. Compilation and evaluation come from server metrics. Each median is calculated independently. HTTP overhead is included only in the total. These timings are kept separate from prepared local queries.');
  }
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
  $('guide').showModal();
}


// Only results in the same row share a workload and a timing boundary.
const products = ['cqlbase', 'blaze', 'aidbox', 'fhir4ds'];
const groups = {
  search: ['FHIR search', 'All pages · 2 CPUs · 4 GiB · CQLbase uses a benchmark adapter', 'ms'],
  cohort: ['Population', 'Prepared queries · 1 CPU · 3,584 MiB', 'ms'],
  point: ['One patient', 'Prepared queries · per lookup', 'µs'],
  blaze: ['Blaze CQL', '$evaluate-measure · includes List retrieval', 'ms'],
};
// This describes the deployments measured here, not all features of a product.
const embedded = ['cqlbase', 'fhir4ds'];
const http = ['cqlbase', 'blaze', 'aidbox'];
const interfaces = {search: http, cohort: embedded, point: embedded, blaze: ['blaze', 'aidbox']};
const memoryScope = {
  search: 'Peak RSS was not recorded for these HTTP searches',
  cohort: 'One process peak across all eight tests, including the runtime',
  point: 'Highest process peak across two runs of all eight tests',
  blaze: 'Separate server process for each test, including JVM startup'
};

function start(data) {
  const params = new URLSearchParams(location.search);
  const sizes = Object.keys(data.cohorts);
  const table = $('columns').closest('table');
  $('scale').textContent = '· Up to ' + number(Math.max(...sizes)) + ' patients';
  for (const key of products) {
    const th = el('th');
    th.scope = 'col';
    th.append(el('span', '', key), names[key]);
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
  if (!sizes.includes(size)) size = mode === 'point' ? '5000' : ['blaze','search'].includes(mode) ? '1000' : '100000';
  let scenario = params.get('case') || 'original';
  let metric = ['first', 'disk', 'rss'].includes(params.get('metric')) ? params.get('metric') : 'time';

  function selection(detail = {}) {
    return new URLSearchParams({size, stat:stat.value, ...detail});
  }

  function matrix() {
    for (const button of $('sizes').children) button.setAttribute('aria-pressed', button.value === size);
    const report = data.cohorts[size];
    const obs = report.files['Observation.ndjson'];
    $('volume').textContent = (+size >= 100000 ? 'Stress' : 'Synthea') + ' · ' + number(+size) +
      ' patients · ' + number(obs.rows) + ' Observations · ' + format((obs.bytes + report.files['Patient.ndjson'].bytes) / 1048576) + ' MiB';
    const studies = {
      search: data.searches[size]?.queries, cohort: report.queries,
      point: size === '5000' && data.point_ns, blaze: data.measures[size]?.queries
    };
    const modes = Object.keys(studies).filter(k => studies[k]);
    const memory = stat.value === 'rss';
    $('table-title').textContent = stat.selectedOptions[0].textContent;
    $('summary').textContent = {
      time:'Median after warmup · lower is faster',
      first:'First execution · file caches were not cleared',
      rss:'Peak resident memory · MiB'
    }[stat.value];
    $('method').onclick = () => showDetails(modes, report);
    const scrollTop = table.parentElement.scrollTop;
    table.classList.toggle('memory', memory);
    table.querySelectorAll('tbody').forEach(body => body.remove());
    for (const group of modes) {
      const [label, description, unit] = groups[group];
      const body = table.createTBody();
      body.id = group;
      const band = body.insertRow();
      band.className = 'band';
      const heading = el('th');
      heading.scope = 'rowgroup';
      heading.colSpan = products.length + 2;
      heading.append(el('b', label + ' · ' + (memory ? 'MiB' : unit)),
                     el('span', memory ? memoryScope[group] : description));
      band.append(heading);
      const cases = Object.keys(titles).filter(k => studies[group][k]);
      const shared = memory && (group === 'cohort' || group === 'point');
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
        tr.append(title, el('td', number(report.queries[name].patients)));
        const results = new Map();
        for (const key of products) {
          const reader = group === 'point' ? (key === 'cqlbase' && 'end') :
            group === 'blaze' ? (key === 'blaze' && 'total_ms') :
            studies[group][name].samples_ns[key] && key;
          // Each shared worker has a single high-water mark. Span the rows
          // instead of attributing the same peak to every individual test.
          if (shared && reader && name !== cases[0]) continue;
          const cell = tr.insertCell();
          const values = reader && series(data, group, size, name, reader, stat.value);
          if (values?.length) {
            const value = median(values);
            cell.append(el('span', format(value)));
            if (shared) {
              cell.rowSpan = cases.length;
              cell.append(el('small', 'All ' + cases.length + ' tests'));
            }
            if (!memory) {
              results.set(cell, value);
              cell.title = 'Range ' + format(Math.min(...values)) + '–' + format(Math.max(...values)) + ' ' + unit;
            }
          } else {
            const failed = group === 'cohort' && report.incomplete?.[key];
            const other = !interfaces[group].includes(key);
            cell.className = failed ? 'failed' : 'missing';
            cell.textContent = failed ? 'Incomplete' : other ? 'N/A' : '—';
            cell.title = failed ? 'The worker hit its resource limit' :
              other ? 'Different interface in this study' :
              memory && group === 'search' ? memoryScope.search : 'This combination was not measured';
          }
        }
        const low = Math.min(...results.values());
        if (results.size > 1) for (const [cell, value] of results) if (value === low) cell.className = 'best';
      }
    }
    table.parentElement.scrollTop = scrollTop;
    const limits = Object.entries(report.incomplete || {}).filter(([key]) => products.includes(key));
    $('fastest').hidden = !table.querySelector('.best');
    $('limits').hidden = !limits.length;
    $('limits').textContent = limits.map(([key, run]) => names[key] +
      (run.outcome === 'oom' ? ' reached the 3,584 MiB memory limit.' : ' reached the 900 s worker deadline.') +
      ' Incomplete runs are excluded.').join(' ');
    history.replaceState(null, '', '?' + selection());
  }

  function inspect() {
    const cohort = mode === 'cohort', blaze = mode === 'blaze', search = mode === 'search';
    const report = data.cohorts[size];
    const study = search ? data.searches[size] : blaze ? data.measures[size] : report;
    $('test-title').textContent = groups[mode][0] + ' · ' + number(+size) + ' patients';
    const cases = Object.keys(titles).filter(k => study.queries[k]);
    if (!cases.includes(scenario)) scenario = 'original';
    const query = report.queries[scenario];
    if (!cohort && metric === 'disk') metric = 'time';
    const keys = cohort ? products.filter(key => report.workers[key]) : search ? http :
      blaze ? (metric === 'rss' ? ['blaze'] : Object.keys(study.queries[scenario])) : ['end', 'start'];
    const versions = cohort ? Object.fromEntries(keys.map(k => [k, report.workers[k].version])) :
      search ? {...study.versions, cqlbase: 'Adapter · ' + study.versions.cqlbase} :
      blaze ? {blaze:study.version} : {end:'45b8672', start:'7c5da89'};
    const unit = mode === 'point' ? 'µs' : 'ms';
    const resource = ['rss', 'disk'].includes(metric);
    $('scenario').replaceChildren(...cases.map(k => new Option(titles[k], k)));
    $('scenario').value = scenario;
    for (const option of $('metric').options) option.hidden = !cohort && option.value === 'disk';
    $('metric').value = metric;
    $('result').replaceChildren(el('b', number(query.patients)), 'of ' + number(+size) + ' patients matched');
    const source = search ? 'GET /fhir' + study.queries[scenario].path : query.cql;
    $('query-label').textContent = search ? 'FHIR search' : 'Query';
    const copyLabel = search ? 'Copy request' : 'Copy CQL';
    $('copy').querySelector('span').textContent = copyLabel;
    if (search) {
      $('cql').textContent = decodeURIComponent(source).replace('?', '?\n  ').replaceAll('&', '\n  &');
    } else {
      showCode(source);
    }
    $('copy').onclick = async () => {
      try {
        await navigator.clipboard.writeText(source);
        $('copy').querySelector('span').textContent = 'Copied';
        setTimeout(() => { $('copy').querySelector('span').textContent = mode === 'search' ? 'Copy request' : 'Copy CQL'; }, 1500);
      } catch {
        const range = document.createRange();
        range.selectNodeContents($('cql'));
        getSelection().removeAllRanges();
        getSelection().addRange(range);
      }
    };
    $('open').href = '/?dataset=synthea&bench=' + size + '&case=' + scenario;
    $('open').querySelector('span').textContent = search ? 'Try equivalent CQL' : 'Try in console';
    $('test-method').onclick = () => showDetails([mode], report, query);
    if (search && metric === 'rss') $('chart').replaceChildren(el('p', memoryScope.search + '.'));
    else plot(keys.map(key => ({key, version: versions[key], samples: series(data, mode, size, scenario, key, metric)})), resource ? 'MiB' : unit);
    $('caption').textContent = metric === 'rss' && !cohort ?
      (search ? 'Choose cold or warm time to inspect HTTP timings.' : memoryScope[mode] + '.') :
      metric === 'first' && !cohort ?
      (search ? 'First complete HTTP search, including all pages. CQLbase uses a benchmark adapter.' :
       blaze ? 'First $evaluate-measure request and List retrieval after server startup.' :
       'Median of the first pass averages from two processes. Each pass checks all 5,000 patients.') : search ?
      'Median of seven complete HTTP searches after two warmups. CQLbase uses a benchmark adapter that compiles CQL per request. Aidbox and Blaze use FHIR search. ' +
      (study.queries[scenario].pages?.blaze > 1 ? 'Blaze returned ' + study.queries[scenario].pages.blaze + ' pages. Each other endpoint returned one.' : 'Each endpoint returned one page.') :
      blaze ?
      'Blaze ' + study.version + ' · Seven warm HTTP requests. Each dot is a median. Total includes compilation, evaluation and list retrieval.' :
      mode === 'point' ? 'Each dot is the median of 14 pass averages. Each pass checks all 5,000 patients in shuffled order. Lines show the range.' :
      {time:'Median of seven runs after two warmup passes. Colored lines show the range. Each reader uses one CPU and returns patient IDs.',
       first:'First call per query on one open database. The OS file cache was left in place.',
       rss:'Peak resident memory for the complete process across all eight queries, including the runtime.',
       disk:'Logical size of the whole database. FHIR4DS retains full JSON. CQLbase uses indexed event rows.'}[metric];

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
  if (params.has('case') && ['cohort','point','search','blaze'].includes(mode) && $(mode)) inspect();
}

fetch('benchmarks.json').then(response => response.json()).then(start).catch(error => {
  $('status').textContent = 'Benchmark samples could not be loaded. Reload the page to retry.';
  console.error(error);
});
