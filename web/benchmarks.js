// The page reads the checked samples only. No timing is simulated in the browser.
const $ = id => document.getElementById(id);
const titles = {
  original: 'Calcium test', rare: 'Rare code', frequent: 'Weight recorded', absent: 'Absent code',
  calcium_date: 'Calcium in 2025', calcium_high: 'Calcium ≥ 10 mg/dL in 2025',
  weight_date: 'Weight in 2025', weight_high: 'Weight ≥ 90 kg in 2025'
};
const names = {
  aidbox: 'Aidbox', blaze: 'Blaze',
  cqlbase: 'CQLbase', rocks: 'RocksDB adapter', duckdb: 'DuckDB SQL', fhir4ds: 'FHIR4DS',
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
  if (mode === 'search') return data.searches[size].queries[scenario].samples_ns[key].slice(2).map(ns => ns / 1e6);
  if (mode === 'blaze') return data.blaze.queries[scenario][key];
  if (mode === 'point') {
    const passes = data.point_ns[scenario];
    return [1, 2].flatMap(n => passes[key + n].slice(1)).map(ns => ns / 5000 / 1000);
  }
  const report = data.cohorts[size];
  if (metric === 'rss') return [report.workers[key].max_rss_kib / 1024];
  if (metric === 'disk') return [report.workers[key].database_bytes / 1048576];
  const ns = report.queries[scenario].samples_ns[key];
  return (metric === 'first' ? ns.slice(0, 1) : ns.slice(2)).map(n => n / 1e6);
}

function svg(tag, attributes) {
  const elem = document.createElementNS('http://www.w3.org/2000/svg', tag);
  for (const [k,v] of Object.entries(attributes)) elem.setAttribute(k, v);
  return elem;
}

function plot(rows, unit) {
  const values = rows.flatMap(row => row.samples);
  const baseline = rows[0].key === 'total_ms' ? null : median(rows[0].samples);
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

function showDetails(mode, report, query) {
  const box = $('details');
  box.replaceChildren();
  function section(title, text) { box.append(el('h3', title), el('p', text)); }
  if (mode === 'cohort') {
    section('Population · prepared queries', 'Each process opens one database and prepares eight queries. A timer includes execution and fetching the matching patient IDs. Startup, import, translation, JSON output and verification are outside it. The first two passes warm the process. The median uses the next seven. A worker that hits the memory limit or the 900 s process deadline receives no ranking.');
    section('Same inputs and limits', 'Linux x86-64 on AMD EPYC. Each process runs separately on CPU ' + report.cpu + ' with a 3,584 MiB memory limit and no swap. Both DuckDB connections use one thread. File caches are uncontrolled. First pass means the first call for each query in sequence on an open database.');
    section('Storage and memory', 'CQLbase reads indexed event rows. The Snappy RocksDB adapter reads a projection of those rows and uses the same predicate code. FHIR4DS translates CQL over full resource JSON. DuckDB SQL runs a hand-written equivalent on typed columns. Peak RSS covers all eight queries and the runtime. Storage measures logical file sizes.');
  } else if (mode === 'search') {
    section('FHIR search · three HTTP endpoints', 'Each client requests matching Patient IDs with the same reverse chain, LOINC system and code, _elements=id and _count=' + report.files['Patient.ndjson'].rows + '. Timing includes loopback HTTP, fetching all pages, parsing each Bundle and extracting IDs. Each endpoint gets two warmup rounds and seven timed rounds. The starting endpoint rotates.');
    section('Shared host and limits', 'Docker on Linux arm64 under OrbStack. Each deployment shares the same two logical CPUs, with a 4 GiB limit and swap disabled. Requests run one at a time. Aidbox has 3 GiB plus 1 GiB for PostgreSQL 18.7. Blaze has a 2 GiB JVM heap. The servers can return different amounts of metadata.');
    section('What each endpoint does', 'The benchmark-only CQLbase adapter compiles the equivalent CQL on each request and returns minimal Patient entries. It supports just this search shape. Blaze and Aidbox run their FHIR search APIs. Aidbox uses Basic authentication, a multicolumn GIN index on patient and resource, custom plans and enable_material=off. The other endpoints run without authentication.');
    section('Equivalent CQL', query.cql);
  } else if (mode === 'point') {
    section('One patient · 5,000 lookups per pass', 'Each process visits every patient in a permuted order. Each answer is checked against the source after timing. The chart shows the median of 14 pass averages in microseconds per lookup, seven after warmup in each of two processes. The controls are an earlier file reader and the Snappy RocksDB adapter.');
    section('Execution', 'Prepared queries, one open handle, CPU 3, 4 GiB limit and no swap. The same 5,000-patient input was used in this separate run. FHIR4DS and SQL lack matched point measurements.');
  } else {
    section('Blaze · subject list', 'A separate server test on the 1,000-patient export. Each query uses a new JVM, CPUs 2 and 3 and a 2 GiB Java heap. After the first request and two warmups, the runner takes seven measurements.');
    section('Request boundaries', 'Each total includes a loopback $evaluate-measure POST, compilation, evaluation, fetching the List and parsing the result. Compilation and evaluation come from server metrics. Each median is calculated independently. HTTP overhead is included only in the total. These timings are kept separate from prepared local queries.');
  }
  const n = report.files['Patient.ndjson'].rows;
  section('Input and checks', n >= 100000 ?
    'Seeded stress test with ' + number(n) + ' short synthetic histories and three LOINC codes. This distribution is deliberately different from Synthea.' :
    'Synthea 4.0.0, Massachusetts, seed 20261218, ten years of history ending 1 Jan 2026. Only Patient and Observation resources are included.');
  box.append(el('p', 'Patient references are normalized and duplicates rejected. Matched IDs are sorted and checked against independent SHA-256 digests. Date and value filters must hold on the same Observation. Thresholds are synthetic test parameters.'));
  for (const [label, hash] of [['Patient.ndjson', report.files['Patient.ndjson'].sha256],
      ['Observation.ndjson', report.files['Observation.ndjson'].sha256], ['Matched IDs', query.ids_sha256]]) {
    box.append(el('h3', label + ' · SHA-256'), el('code', hash));
  }
  $('guide').showModal();
}

function start(data) {
  const params = new URLSearchParams(location.search);
  $('scale').textContent = '· Up to ' + number(Math.max(...Object.keys(data.cohorts))) + ' patients';
  let mode = ['point', 'blaze', 'search'].includes(params.get('mode')) ? params.get('mode') : 'cohort';
  let size = params.get('size');
  if (!Object.hasOwn(data.cohorts, size)) size = data.cohorts[10000] ? '10000' : '5000';
  let scenario = params.get('case') || 'original';
  let metric = ['first', 'disk', 'rss'].includes(params.get('metric')) ? params.get('metric') : 'time';
  let searchSize = Object.hasOwn(data.searches, size) ? size : '1000';
  function datasetOption(s) {
    const profile = +s >= 100000 ? 'Stress' : 'Synthea';
    return new Option(profile + ' · ' + number(+s) + ' patients', s);
  }
  function render() {
    const cohort = mode === 'cohort', blaze = mode === 'blaze', search = mode === 'search';
    const chosen = cohort ? size : search ? searchSize : mode === 'point' ? '5000' : '1000';
    const report = data.cohorts[chosen];
    const study = search ? data.searches[chosen] : blaze ? data.blaze : report;
    const cases = Object.keys(titles).filter(k => study.queries[k]);
    if (!cases.includes(scenario)) scenario = 'original';
    const query = report.queries[scenario];
    if (!cohort) metric = 'time';
    const keys = cohort ? Object.keys(report.workers) : search ? ['cqlbase', 'blaze', 'aidbox'] :
      blaze ? Object.keys(data.blaze.queries[scenario]) : ['end', 'start', 'rocks'];
    const versions = cohort ? Object.fromEntries(keys.map(k => [k, report.workers[k].version])) :
      search ? {...study.versions, cqlbase: 'Adapter · ' + study.versions.cqlbase} :
      blaze ? {} : {end:'45b8672', start:'7c5da89', rocks:'8.9.1'};
    const unit = mode === 'point' ? 'µs' : 'ms';
    const resource = ['rss', 'disk'].includes(metric);
    const first = metric === 'first';
    const samples = (name, key, field) => series(data, mode, chosen, name, key, field);
    document.querySelectorAll('[data-mode]').forEach(button => button.setAttribute('aria-pressed', button.dataset.mode === mode));
    $('dataset').replaceChildren(...Object.keys(search ? data.searches : data.cohorts).map(datasetOption));
    $('dataset').value = chosen;
    $('dataset').disabled = !cohort && !search;
    $('scenario').replaceChildren(...cases.map(k => new Option(titles[k], k)));
    $('scenario').value = scenario;
    $('metric').value = metric;
    $('metric').parentElement.hidden = !cohort;
    const obs = report.files['Observation.ndjson'];
    $('volume').textContent = number(obs.rows) + ' Observations · ' + format((obs.bytes + report.files['Patient.ndjson'].bytes) / 1048576) + ' MiB input';
    $('result').replaceChildren(el('b', number(query.patients)), 'of ' + number(+chosen) + ' patients matched');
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
    $('open').href = '/?dataset=synthea&bench=' + chosen + '&case=' + scenario;
    $('open').querySelector('span').textContent = search ? 'Try equivalent CQL' : 'Try in console';
    $('method').onclick = () => showDetails(mode, report, query);
    plot(keys.map(key => ({key, version: versions[key], samples: samples(scenario, key, metric)})), resource ? 'MiB' : unit);
    $('caption').textContent = search ?
      'Median of seven complete HTTP searches after two warmups. CQLbase uses a benchmark adapter that compiles CQL per request. Aidbox and Blaze use FHIR search. ' +
      (study.queries[scenario].pages?.blaze > 1 ? 'Blaze returned ' + study.queries[scenario].pages.blaze + ' pages. Each other endpoint returned one.' : 'Each endpoint returned one page.') :
      blaze ?
      'Blaze ' + data.blaze.version + ' · Seven warm HTTP requests. Each dot is a median. Total includes compilation, evaluation and list retrieval.' :
      mode === 'point' ? 'Each dot is the median of 14 pass averages. Each pass checks all 5,000 patients in shuffled order. Lines show the range.' :
      {time:'Median of seven runs after two warmup passes. Colored lines show the range. Each reader uses one CPU and returns patient IDs.',
       first:'First call per query on one open database. The OS file cache was left in place.',
       rss:'Peak resident memory for the complete process across all eight queries, including the runtime.',
       disk:'Logical size of the whole database. FHIR4DS retains full JSON. The other readers use projections.'}[metric];
    const limits = cohort ? Object.entries(report.incomplete || {}) : [];
    $('limits').hidden = !limits.length;
    $('limits').textContent = limits.map(([key, run]) => names[key] +
      (run.outcome === 'oom' ? ' reached the 3,584 MiB memory limit.' : ' reached the 900 s worker deadline.') +
      ' Incomplete runs are excluded.').join(' ');
    const cols = el('tr');
    cols.append(el('th', 'Scenario'), el('th', 'Matches'));
    for (const key of keys) {
      const col = el('th');
      col.append(el('span', '', key), names[key]);
      cols.append(col);
    }
    $('columns').replaceChildren(cols);
    $('columns').closest('table').classList.toggle('search', search);
    $('cases').replaceChildren();
    for (const name of cases) {
      const q = report.queries[name];
      const tr = el('tr', undefined, name === scenario ? 'selected' : '');
      const title = el('th');
      title.scope = 'row';
      const button = el('button', titles[name]);
      button.setAttribute('aria-pressed', name === scenario);
      title.append(button, el('code', q.code === 'absent-synthetic-control' ? 'Control' : q.code));
      tr.append(title, el('td', number(q.patients)));
      const values = keys.map(k => median(samples(name, k, first ? 'first' : 'time')));
      for (const time of values) {
        const cell = el('td', undefined, !blaze && time === Math.min(...values) ? 'best' : '');
        cell.append(el('span', format(time)));
        tr.append(cell);
      }
      tr.onclick = () => {
        scenario = name;
        if (resource) metric = 'time';
        render();
        $('scenario').focus({preventScroll:true});
        document.querySelector('.plot').scrollIntoView({block:'nearest'});
      };
      $('cases').append(tr);
    }
    $('table-title').textContent = search ? 'FHIR Patient search' : blaze ? 'Subject-list requests' : 'All scenarios';
    $('summary').textContent = (first ? 'First pass' : 'Median time') + ' · ' + unit + (search ? ' per search' : blaze ? ' per request' : mode === 'point' ? ' per lookup' : ' per cohort');
    $('note').textContent = blaze ? 'Server timings include a different workload from embedded readers. Component medians do not sum to the total.' :
      search ? 'Each deployment used the same two CPUs and a 4 GiB budget on one ARM64 host. Auth and response metadata differ. See Methodology for Aidbox indexing and adapter limits.' :
      'Green marks the lowest observed time in each row. Small differences may reflect run-to-run variation. Select a row to inspect the query.';
    history.replaceState(null, '', '?' + new URLSearchParams({mode, size:chosen, case:scenario, metric}));
  }
  $('dataset').onchange = e => {
    if (mode === 'search') searchSize = e.target.value;
    else size = e.target.value;
    render();
  };
  $('scenario').onchange = e => { scenario = e.target.value; render(); };
  $('metric').onchange = e => { metric = e.target.value; render(); };
  document.querySelectorAll('[data-mode]').forEach(button => {
    button.onclick = () => { mode = button.dataset.mode; render(); };
  });
  render();
  $('report').hidden = false;
  $('status').hidden = true;
}

fetch('benchmarks.json').then(response => response.json()).then(start).catch(error => {
  $('status').textContent = 'Benchmark samples could not be loaded. Reload the page to retry.';
  console.error(error);
});
