// Run against the complete synthetic console behind Caddy, with TLS verification.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const {createHash} = require('node:crypto');
const base = new URL(process.env.CQLBASE_URL || 'https://cqlbase.5-222-102-166.sslip.io');
const example = name => fs.readFile('examples/' + name + '.cql', 'utf8');

async function runExample(page) {
  await page.locator('.code.enhanced #source').waitFor();
  await page.locator('#results.ready').waitFor();
  assert.equal(await page.locator('#results .badge, #plan, #elm, #filters').count(), 0);
  assert.equal(await page.locator('#pending').textContent(), '');
  await page.locator('#run').click();
}

async function checkBenchmarks(page) {
  await page.goto('/assets/benchmarks.html?size=1000000&mode=cohort&case=weight_high');
  await page.getByRole('link', {name:'Compare with ClickHouse SQL'}).click();
  const control = JSON.parse(await fs.readFile('../bench/dashboard/weight/results.json', 'utf8'));
  assert.equal(await page.getByLabel('Measured CQL').textContent(), (await example('weight')).trim());
  assert.match(await page.getByLabel('Measured SQL').textContent(), /SELECT DISTINCT patient_id[\s\S]*amount >= 90\.0/);
  assert.equal(await page.locator('.match strong').innerText(), control.patients.toLocaleString('en-US') + ' patients');
  assert.deepEqual(await page.locator('.timing strong').allTextContents(),
    ['cqlbase', 'chdb'].map(k => (control[k].warm_median_ns.ids / 1e9).toFixed(2) + ' s'));
  await page.getByText('Show ClickHouse table definition').click();
  await page.getByLabel('ClickHouse table definition').waitFor();
  await page.goto('/');
  await page.getByRole('link', {name:'Benchmarks'}).click();
  await page.locator('#report').waitFor();
  const data = await (await page.request.get('/assets/benchmarks.json')).json();
  const metric = page.getByLabel('Metric', {exact:true});
  const scenario = page.getByLabel('Scenario', {exact:true});
  const stat = page.getByLabel('Compare', {exact:true});
  assert.deepEqual(await stat.locator('option').allTextContents(), ['Warm time', 'Cold time', 'Peak memory']);
  const sizeButton = n => page.locator('#sizes button[value="' + n + '"]');
  const currentSize = () => page.locator('#sizes [aria-pressed=true]').getAttribute('value');
  const selectSize = n => sizeButton(n).click();
  const chart = page.locator('#chart');
  assert.ok(data.archive.prepared[100000].workers.rocks && data.archive.prepared[100000].workers.duckdb);
  assert.equal(data.protocol.cpu, 3);
  assert.equal(data.protocol.memory_mib, 3584);
  const columns = ['cqlbase', 'blaze', 'aidbox', 'fhir4ds'];
  assert.deepEqual(await page.locator('#columns th').evaluateAll(cells => cells.map(c =>
    Array.from(c.childNodes).filter(node => node.nodeType === 3).map(node => node.textContent).join(''))),
    ['Test', 'Result', 'CQLbase', 'Blaze', 'Aidbox', 'FHIR4DS']);
  const ready100k = Object.values(data.matrix[100000]).every(group => columns.every(k => !group[k].pending));
  assert.equal(await currentSize(), ready100k ? '100000' : '1000');
  assert.equal(await page.locator('#inspect').isVisible(), false);
  assert.ok(await page.locator('.scroll').evaluate(el => el.scrollWidth <= el.clientWidth));
  const open = (group, name) => page.locator('#' + group + ' [data-case="' + name + '"] button').click();
  const close = () => page.getByRole('button', {name:'Close test'}).click();
  function near(value, expected, label) {
    const shown = parseFloat(value.replaceAll(',', ''));
    assert.ok(Math.abs(shown - expected) <= Math.max(0.000051, expected * 0.005), label);
  }
  const outcomes = {error:'Request failed', mismatch:'Wrong result', timeout:'Timeout', oom:'Out of memory'};
  assert.deepEqual(Object.keys(data.matrix), ['1000','5000','10000','100000','1000000']);
  for (const [size, report] of Object.entries(data.cohorts)) {
    await selectSize(size);
    const cases = Object.keys(report.queries);
    for (const by of ['time','first','rss']) {
      await stat.selectOption(by);
      const table = await page.locator('tbody').evaluateAll(groups => groups.map(body => ({
        mode:body.id,
        rows:Array.from(body.querySelectorAll('tr[data-case]'), tr => ({
          name:tr.dataset.case, expected:tr.cells[1].textContent,
          cells:Array.from(tr.cells).slice(2).map(c => [c.textContent, c.rowSpan])
        }))
      })));
      assert.deepEqual(table.map(g => g.mode), ['cohort','point']);
      for (const {mode, rows} of table) {
        const runs = data.matrix[size][mode];
        assert.deepEqual(rows.map(row => row.name), cases);
        for (const [i, row] of rows.entries()) {
          const label = [size,mode,row.name,by].join(' ');
          const expected = mode === 'cohort' ? report.queries[row.name].patients.toLocaleString('en-US') :
            String(columns.map(k => runs[k].queries[row.name].answer).find(v => typeof v === 'boolean'));
          assert.equal(row.expected, expected, label);
          assert.equal(row.cells.length, by === 'rss' && i ? 0 : columns.length, label);
          for (const [col, [text, span]] of row.cells.entries()) {
            const run = runs[columns[col]], test = run.queries[row.name];
            assert.equal(span, by === 'rss' ? 8 : 1);
            if (run.pending) {
              assert.equal(text, 'Pending', label);
            } else if (by === 'rss') {
              near(text, run.peak_pss_kib ? run.peak_pss_kib / 1024 : run.peak_bytes / 1048576, label);
              assert.match(text, columns[col] === 'aidbox' ? /PSS/ : /RSS/);
            } else if (test.outcome) {
              assert.equal(text, outcomes[test.outcome], label);
            } else {
              assert.ok([3, 9].includes(test.samples_ns.length));
              const ns = by === 'first' ? test.samples_ns[0] : (test.samples_ns[1] + test.samples_ns[2]) / 2;
              near(text, ns / 1e6, label + ' ' + columns[col]);
            }
          }
        }
      }
    }
    for (const group of ['cohort', 'point']) {
      await open(group, 'original');
      assert.equal(await metric.inputValue(), 'rss');
      assert.equal(await chart.locator('rect').count(), columns.filter(k => !data.matrix[size][group][k].pending).length);
      await metric.selectOption('time');
      for (const [name, query] of Object.entries(report.queries)) {
        await scenario.selectOption(name);
        assert.equal(await page.locator('#cql').textContent(), query.cql.trim());
        const runs = data.matrix[size][group];
        const successes = columns.filter(k => !runs[k].queries[name].outcome);
        assert.equal(await chart.locator('circle').count(), successes.length);
        for (const k of successes) {
          const samples = runs[k].queries[name].samples_ns;
          near(await chart.locator('svg.' + k + ' + strong').textContent(),
            (samples[1] + samples[2]) / 2 / 1e6, group + ' ' + name + ' ' + k);
        }
      }
      await metric.selectOption('first');
      assert.match(await page.locator('#caption').textContent(), /First call/);
      await page.locator('#test-method').click();
      assert.ok((await page.locator('#guide').textContent()).includes(report.queries.weight_high.ids_sha256));
      await page.keyboard.press('Escape');
      await close();
    }
  }
  await stat.selectOption('time');
  await selectSize('100000');
  await page.locator('#method').click();
  await page.getByRole('link', {name:'FHIR search over HTTP'}).click();
  await page.locator('#inspect[open]').waitFor();
  await scenario.selectOption('frequent');
  await page.reload();
  await page.locator('#inspect[open]').waitFor();
  assert.equal(await currentSize(), '100000');
  assert.match(await page.locator('#caption').textContent(), /10 pages/);
  assert.match(await chart.textContent(), /Blaze.+Aidbox/);
  await close();
  await page.setViewportSize({width:375,height:820});
  const scroll = page.locator('.scroll');
  const label = page.locator('#cohort [data-case=original] th');
  const left = (await label.boundingBox()).x;
  assert.ok(await scroll.evaluate(el => el.scrollWidth <= el.clientWidth));
  await page.setViewportSize({width:320,height:820});
  await scroll.evaluate(el => { el.scrollLeft = el.scrollWidth; });
  assert.equal((await label.boundingBox()).x, left);
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  await selectSize('1000');
  await page.locator('#method').click();
  await page.getByRole('link', {name:'Blaze request breakdown'}).click();
  await page.locator('#inspect[open]').waitFor();
  assert.match(await chart.textContent(), /128.7 ms/);
  await close();
  await open('cohort', 'calcium_high');
  await page.reload();
  await page.locator('#report').waitFor();
  assert.equal(await scenario.inputValue(), 'calcium_high');
  await page.setViewportSize({width:390,height:844});
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  await page.getByRole('link', {name:'Try in console'}).click();
  await page.locator('.filename').filter({hasText:'Benchmark.cql'}).waitFor();
  await runExample(page);
  await page.locator('.badge').filter({hasText:/^14$/}).waitFor();
  assert.match(await page.locator('#source').inputValue(), /@2025-01-01/);
  const [download] = await Promise.all([page.waitForEvent('download'), page.getByLabel('Export CSV').click()]);
  const csv = await fs.readFile(await download.path(), 'utf8');
  const ids = csv.trim().split('\r\n').slice(1).map(row => row.split(',')[0].replace(/^Patient\//, ''));
  const digest = createHash('sha256').update(ids.sort().join('\n') + '\n').digest('hex');
  assert.equal(digest, data.cohorts[1000].queries.calcium_high.ids_sha256);
  console.log('Benchmark samples, mobile, shared scenario links and sandbox cohort digest passed.');
}

async function checkPopulation(page) {
  await page.setViewportSize({width:1360,height:900});
  await page.goto('/');
  if (!await page.locator('#dataset-picker option[value="million"]').count()) return;
  await page.getByRole('link', {name:'1M patient queries'}).click();
  await runExample(page);
  await page.locator('.figure strong').filter({hasText:/^620,260$/}).waitFor();
  assert.match(await page.locator('.dataset').innerText(), /8,910,746/);
  const requests = [];
  const track = request => requests.push(request.url());
  page.on('request', track);
  await page.getByRole('link', {name:'Weight distribution'}).click();
  await page.locator('#results.ready').waitFor();
  assert.equal(await page.locator('.figure').count(), 0);
  await page.getByRole('link', {name:'Rare code'}).click();
  await page.goBack();
  assert.equal(await page.locator('#source').inputValue(), (await example('distribution')).trim());
  assert.equal(await page.locator('.filename').innerText(), 'Distribution.cql');
  await page.goForward();
  assert.match(await page.locator('#source').inputValue(), /2857-1/);
  await page.goBack();
  page.off('request', track);
  assert.deepEqual(requests, [], 'Selecting local examples and browsing history must not send requests');
  await runExample(page);
  await page.locator('.bins').waitFor();
  const buckets = page.locator('.bins div span:last-child');
  // Group the independently checked 2025 FHIR observations by patient, including zeros.
  assert.deepEqual(await buckets.allTextContents(), ['379,740','344,900','179,433','69,992','20,307','5,628']);
  assert.match(await page.locator('.summary').textContent(), /1,024,273 matching observations/);
  const source = page.locator('#source');
  const original = await source.inputValue();
  const run = async (cql, count) => {
    await source.fill(cql);
    await page.locator('#run').click();
    await page.locator('.figure strong').filter({hasText:new RegExp('^' + count + '$')}).waitFor();
  };
  await run(original.replace('90.0', '91.0'), '406,626');
  assert.deepEqual(await buckets.allTextContents(), ['593,374','300,013','86,057','17,559','2,649','348']);
  await run(original + ' >= 2', '275,360');
  assert.equal(await page.locator('.bins').count(), 0);
  await page.locator('label[for=plan-view]').click();
  const plan = JSON.parse(await page.locator('#plan pre').textContent());
  assert.equal(plan.mode, 'count');
  assert.equal(plan.minimumEvents, 2);
  assert.equal(plan.reads[0].postings, 8000399);
  await run(original.replace('90.0', '100.0'), '0');
  assert.equal(await buckets.first().textContent(), '1,000,000');

  // Exercise several million-patient reads on the same small SBCL heap.
  // Include the separate path for totals from the patient table.
  const totals = original.split('define Result:')[0] + 'define Result: Count([Observation])';
  await run(totals, '1,000,000');
  assert.match(await page.locator('.summary').textContent(), /8,910,746 matching observations/);
  const responses = await Promise.all(Array.from({length:3}, () =>
    page.request.post('/query', {form:{dataset:'million',source:original}})));
  for (const response of responses) {
    assert.equal(response.status(), 200);
    const html = await response.text();
    assert.match(html, /<strong>620,260<\/strong>/);
    assert.match(html, /<strong>1,024,273<\/strong>/);
  }
  await page.setViewportSize({width:390,height:844});
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  await page.setViewportSize({width:1360,height:900});
  const form = {dataset:'million',source:original};
  for (const path of ['/rows','/patient','/export']) {
    assert.match(await (await page.request.post(path, {form})).text(), /Only population counts/);
  }
  console.log('Million-patient counts, histogram, changed threshold, plan, empty cohort and mobile passed.');
}

async function checkFeed(page, errors) {
  page.on('pageerror', err => errors.push(err.message));
  page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
  page.setDefaultTimeout(18000);
  const play = page.locator('#play'), restart = page.getByRole('button', {name:'Restart'});
  const selected = n => page.locator('#event-' + n + '[aria-current=step]').waitFor();
  const json = async css => JSON.parse(await page.locator(css + ' pre').first().textContent());
  const changes = () => page.locator('.member:has(.change)').evaluateAll(rows => rows.map(row =>
    [row.querySelector('strong').textContent, row.querySelector('.change').textContent,
     ...Array.from(row.querySelectorAll('.value'), v => v.textContent)].join(' ')));

  // The correction changes two members while the size stays the same.
  await selected(3);
  assert.equal(new URL(page.url()).search, '?replay=3');
  assert.deepEqual(await changes(), ['Patient B Entered false true', 'Patient C Left true false']);
  assert.match(await page.locator('#event-summary').textContent(), /2 patients in cohort.*1 entered, 1 left\. The total stays at 2\./);
  const before = await json('.before'), after = await json('.after');
  assert.equal(before.subject.reference, 'Patient/C');
  assert.deepEqual(after, {...before, status:'corrected', subject:{reference:'Patient/B'}});
  assert.equal(await page.locator('.before .differs').count(), 2);
  assert.equal(await page.locator('.after .differs').count(), 2);
  assert.deepEqual(await page.locator('.chart-value').allTextContents(), ['1','1','2','2','1']);

  // Every event can be selected directly and has a shareable address.
  for (const [n, patients, members, rows, versions] of [
    [0, '1 patient in', 3, [], 4], [1, '1 patient in', 4, ['Patient D Added absent false'], 1],
    [2, '2 patients in', 4, ['Patient C Entered false true'], 1],
    [4, '1 patient in', 4, ['Patient A Left true absent'], 2]]) {
    await page.locator('#event-' + n).click();
    await selected(n);
    await page.waitForURL('**/?replay=' + n);
    assert.ok((await page.locator('#event-summary').textContent()).startsWith(patients));
    assert.equal(await page.locator('.member').count(), members);
    assert.deepEqual(await changes(), rows);
    assert.equal(await page.locator('.versions pre').count(), versions);
  }
  await page.reload();
  await selected(4);
  await page.locator('.resource summary').first().click();
  assert.equal(await page.locator('.resource[open]').count(), 1);

  // Arrow keys stop at both ends. A fast sequence settles on the last choice.
  await page.locator('#event-4').focus();
  await page.keyboard.press('ArrowRight');
  await page.keyboard.press('ArrowLeft');
  await page.keyboard.press('ArrowLeft');
  await selected(2);
  await page.waitForFunction(() => document.activeElement.id === 'event-2');
  await page.waitForFunction(() => document.querySelector('#announce').textContent.includes('New test for C'));

  // Play, pause, resume and reach the end. Restart plays from the beginning.
  await play.click();
  await selected(3);
  assert.equal(await play.textContent(), 'Pause');
  await play.click();
  assert.equal(await play.textContent(), 'Play');
  await page.waitForTimeout(2500);
  await selected(3);
  await play.click();
  await selected(4);
  await page.locator('#play').filter({hasText:'Play'}).waitFor();
  await restart.click();
  await selected(0);
  await selected(1);
  await page.locator('#event-3').click();
  await selected(3);
  assert.equal(await play.textContent(), 'Play');

  // A failed request stops playback and leaves the page usable.
  const known = errors.length;
  await page.route('**/?replay=4', route => route.abort());
  await play.click();
  await page.locator('#toast').filter({hasText:'Request failed'}).waitFor();
  assert.equal(await play.textContent(), 'Play');
  await selected(3);
  await page.unroute('**/?replay=4');
  errors.length = known;

  for (const width of [390, 320]) {
    await page.setViewportSize({width, height:844});
    for (const n of [0, 1, 2, 3, 4]) {
      await page.locator('#event-' + n).click();
      await selected(n);
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), width + ' ' + n);
    }
    assert.ok(await play.isVisible() && await restart.isVisible());
  }
  console.log('Change feed membership, FHIR versions, selection, keyboard, playback, failure and mobile passed.');
}

async function main() {
  const browser = await chromium.launch();
  const page = await browser.newPage({ baseURL: base.href, viewport: {width: 1360, height: 900} });
  const errors = [];
  page.on('pageerror', err => errors.push(err.message));
  page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
  page.setDefaultTimeout(18000);
  const control = label => page.getByLabel(label, { exact: true });
  const expectText = (css, text) => page.locator(css).filter({hasText: text}).first().waitFor();
  const source = page.locator('#source');
  try {
    const response = await page.goto('/');
    assert.equal(response.status(), 200);
    assert.ok(response.headers()['content-security-policy'].includes("script-src 'self'"));
    assert.doesNotMatch(await response.text(), /id=['"](?:filters|plan|elm)['"]/);
    await runExample(page);
    await expectText('.badge', /^129$/);
    assert.equal(await page.locator('tbody tr').count(), 12);
    await source.fill('// Unsaved edit');
    const [feed] = await Promise.all([page.waitForEvent('popup'), page.getByRole('link', {name:'Change feed'}).click()]);
    await checkFeed(feed, errors);
    await feed.close();
    assert.equal(await source.inputValue(), '// Unsaved edit');
    await control('Reset example').click();
    await control('Next page').click();
    await expectText('footer', 'Page 2 of 11');
    await control('Last page').click();
    await expectText('footer', 'Page 11 of 11');
    await control('First page').click();
    await expectText('footer', 'Page 1 of 11');
    await control('Search patients').fill('001f311e');
    await expectText('footer', /1–1 of 1/);
    const [download] = await Promise.all([page.waitForEvent('download'), control('Export CSV').click()]);
    const csv = await fs.readFile(await download.path(), 'utf8');
    assert.match(csv, /^patient,result\r\nPatient\/001f311e-[\da-f-]+,true\r\n$/);
    await page.locator('.patient').first().click();
    await expectText('#person[open]', 'Patient/001f311e');
    await page.keyboard.press('Escape');
    await page.locator('label[for=plan-view]').click();
    await expectText('#plan', 'All patient values');
    const plan = JSON.parse(await page.locator('#plan pre').textContent());
    assert.equal(plan.mode, 'values');
    assert.equal(plan.patients, 1000);
    assert.equal(plan.reads[0].code, '17861-6');
    assert.ok(plan.reads[0].postings >= 129);
    await page.getByText('ELM', {exact: true}).click();
    await expectText('#elm', 'CQLbase');
    await page.locator('label[for=table-view]').click();
    await source.fill((await example('calcium')).replace('17861-6', '14804-9'));
    await source.press('Control+Enter');
    await expectText('.badge', /^11$/);
    await source.fill('define Result: true');
    await page.locator('#run').click();
    await expectText('#results[role=alert]', 'first three lines');
    assert.equal(await source.inputValue(), 'define Result: true');
    await control('Reset example').click();
    await page.locator('#run').click();
    await expectText('.badge', /^129$/);
    await control('Dataset').selectOption('fixture');
    await page.waitForURL(/dataset=fixture/, {waitUntil:'load'});
    await runExample(page);
    await expectText('.badge', /^2$/);
    assert.deepEqual(await page.locator('.patient').allTextContents(), ['Patient A','Patient D']);
    await control('Patient filter').selectOption('all');
    await expectText('footer', '1–5 of 5');
    assert.equal(await page.locator('.false').count(), 3);
    await source.fill((await example('calcium')).replace('  exists', '  null or exists'));
    await page.locator('#run').click();
    await expectText('footer', '1–2 of 2');
    await control('Patient filter').selectOption('all');
    await expectText('.unknown', 'null');
    assert.equal(await page.locator('.unknown').count(), 3);
    await page.getByText('Observation count', {exact:true}).click();
    await runExample(page);
    await expectText('.number', /^0$/);
    assert.deepEqual(await page.locator('.number').allTextContents(), ['2','1','0','1','1']);
    await page.getByText('Diabetes care gap', {exact:true}).click();
    await page.waitForURL(/example=gap/, {waitUntil:'load'});
    await runExample(page);
    await expectText('.badge', /^4$/);
    assert.deepEqual(await page.locator('.patient').allTextContents(), ['B','C','G','H'].map(id => 'Patient ' + id));
    await control('Query guide').click();
    await expectText('#guide[open]', 'Supported expressions');
    await page.keyboard.press('Escape');
    await page.setViewportSize({width:390,height:844});
    await page.goto('/');
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    await control('Toggle sidebar').click();
    assert.ok(await page.getByRole('link', {name:'Change feed'}).isVisible());
    await page.getByText('Missing calcium test', {exact:true}).click();
    await page.waitForURL(/example=missing/, {waitUntil:'load'});
    await runExample(page);
    await expectText('.badge', /^871$/);
    assert.equal(await page.locator('aside').isVisible(), false);
    await page.locator('label[for=plan-view]').click();
    await expectText('#plan', 'All patient values');
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    await page.setViewportSize({width:1360,height:900});
    await checkBenchmarks(page);
    await checkPopulation(page);
    assert.deepEqual(errors, []);
    console.log('HTMX, CQL, ELM, filtering, CSV, individual values, clinical examples and mobile passed.');

    const api = page.request;
    for (const path of ['/general.md','/discussions/','/build/demo/fixture.db','/web/query.lisp','/assets/query.lisp']) {
      assert.equal((await api.get(path)).status(), 404, path);
    }
    for (const step of ['5', '-1', '', '3x']) {
      assert.equal((await api.get('/?replay=' + step)).status(), 404, 'replay ' + step);
    }
    assert.equal((await api.post('/?replay=3', {form:{}})).status(), 404);
    assert.match(await (await api.get('/?replay=1')).text(), /^<!DOCTYPE html>/);
    assert.doesNotMatch(await (await api.get('/?replay=1', {headers:{'HX-Request':'true'}})).text(), /<html/);
    const form = {dataset:'fixture',source:await example('calcium')};
    assert.equal((await api.post('/query',{data:form})).status(),415);
    assert.equal((await api.post('/query',{form,headers:{'Sec-Fetch-Site':'cross-site'}})).status(),403);
    const post = async fields => (await api.post('/query',{form:{...form,...fields}})).text();
    const calciumCounts = {...form, source:form.source.replace(/exists (.*)/, 'Count($1)')};
    const values = text => Array.from(text.matchAll(/class=['"]number['"]>(\d+)<\/span>/g), m => Number(m[1]));
    assert.deepEqual(values(await post(calciumCounts)), [2,0,0,1,0]);
    const detail = await api.post('/patient', {form:{...calciumCounts, patient:'B'}});
    assert.deepEqual(values(await detail.text()), [0]);
    assert.match(await post({dataset:'unknown'}), /Choose a dataset/);
    assert.match(await post({source:await example('diagnosis')}), /no Condition coverage/);
    assert.match(await post({source:form.source+'\ninclude Unknown called Unknown'}), /supplied FHIR model/);
    assert.match(await post({source:form.source.replace(/exists .*/, 'Now()')}), /Could not translate this CQL.*CQL \d+:\d+/i);
    assert.match(await post({source:form.source.replace('exists', 'broken')}), /Could not translate/);
    assert.match(await post({source:form.source.replace('17861-6','absent-synthetic-control')}), /No matching patients/);
    assert.equal((await api.post('/query',{form:{...form,source:'a'.repeat(18000)}})).status(),413);
    console.log('Route boundaries, request size, unsupported CQL and absent results passed.');
  } finally { await browser.close(); }
}
main().catch(e => { console.error(e); process.exitCode = 1; });
