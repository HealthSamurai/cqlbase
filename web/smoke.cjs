// Run against a local console or an explicitly configured deployment.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const {createHash} = require('node:crypto');
const base = new URL(process.env.CQLBASE_URL || 'http://127.0.0.1:8080');
const example = name => fs.readFile('examples/' + name + '.cql', 'utf8');

async function chooseExample(page, name) {
  await page.locator('#examples summary').click();
  await page.locator('#examples').getByRole('link', {name}).click();
  await page.locator('#examples[open]').waitFor({state:'hidden'});
}

async function checkNavigation(page, active) {
  const links = page.locator('#sidebar nav a');
  await links.first().waitFor();
  assert.deepEqual(await links.allTextContents(), ['Query', 'Benchmarks', 'Live Change']);
  assert.equal(await page.locator('#sidebar nav a[aria-current=page]').innerText(), active);
  assert.equal(await page.locator('a[target="_blank"]').count(), 0);
  assert.equal(page.context().pages().length, 1);
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
}

async function checkDataset(page, values) {
  const summary = page.locator('.dataset');
  assert.ok(await summary.isVisible(), 'The current dataset is visible at this width');
  assert.deepEqual(await summary.locator('.metric strong').allTextContents(), values);
  assert.ok(await page.locator('#sidebar').evaluate(el =>
    el.scrollWidth <= el.clientWidth && el.scrollHeight <= el.clientHeight), 'Dataset totals fit without scrolling');
}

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
  await checkNavigation(page, 'Benchmarks');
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
  assert.ok(!('archive' in data));
  assert.equal(await page.locator('a[download]').count(), 0);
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
  assert.doesNotMatch(await page.locator('#guide').textContent(), /Archive|FHIR search over HTTP|Blaze request breakdown/);
  await page.keyboard.press('Escape');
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
  assert.equal(await page.locator('#guide a').count(), 0);
  await page.keyboard.press('Escape');
  await open('cohort', 'calcium_high');
  await page.reload();
  await page.locator('#report').waitFor();
  assert.equal(await scenario.inputValue(), 'calcium_high');
  await page.setViewportSize({width:390,height:844});
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  await page.getByRole('link', {name:'Try in console'}).click();
  await page.locator('.filename').filter({hasText:'Benchmark.cql'}).waitFor({state:'attached'});
  await runExample(page);
  await page.locator('.badge').filter({hasText:/^14$/}).waitFor();
  assert.match(await page.locator('#source').inputValue(), /@2025-01-01/);
  const ids = await page.locator('tbody .patient').evaluateAll(buttons => buttons.map(b => b.value));
  await page.getByLabel('Next page').click();
  await page.locator('footer').filter({hasText:'Page 2 of 2'}).waitFor();
  ids.push(...await page.locator('tbody .patient').evaluateAll(buttons => buttons.map(b => b.value)));
  assert.equal(ids.length, 14);
  const digest = createHash('sha256').update(ids.sort().join('\n') + '\n').digest('hex');
  assert.equal(digest, data.cohorts[1000].queries.calcium_high.ids_sha256);
  console.log('Benchmark samples, mobile, shared scenario links and sandbox cohort digest passed.');
}

async function checkPopulation(page) {
  await page.setViewportSize({width:1360,height:900});
  await page.goto('/');
  if (!await page.locator('#dataset-picker option[value="million"]').count()) return;
  await page.getByLabel('Dataset', {exact:true}).selectOption('million');
  await page.waitForURL(/dataset=million/);
  await runExample(page);
  await page.locator('.figure strong').filter({hasText:/^620,260$/}).waitFor();
  await checkDataset(page, ['1,000,000','8,910,746','—']);
  const requests = [];
  const track = request => requests.push(request.url());
  page.on('request', track);
  await chooseExample(page, 'Weight distribution');
  await page.locator('#results.ready').waitFor();
  assert.equal(await page.locator('.figure').count(), 0);
  await chooseExample(page, 'Rare code');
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
  for (const path of ['/rows','/patient']) {
    assert.match(await (await page.request.post(path, {form})).text(), /Only population counts/);
  }
  console.log('Million-patient counts, histogram, changed threshold, plan, empty cohort and mobile passed.');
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
    assert.equal(await page.locator('#sidebar a[href*="replay"], #sidebar a[href="/cms130"], #results [action="/export"]').count(), 0);
    await checkNavigation(page, 'Query');
    await page.getByRole('link', {name:'Benchmarks'}).click();
    await page.locator('#report').waitFor();
    await checkNavigation(page, 'Benchmarks');
    await page.getByRole('link', {name:'Live Change'}).click();
    await page.locator('#live-workspace').waitFor();
    await checkNavigation(page, 'Live Change');
    await page.getByRole('link', {name:'Query', exact:true}).click();
    await checkNavigation(page, 'Query');
    await expectText('#pending', 'Edited');
    assert.equal(await source.inputValue(), '// Unsaved edit');
    assert.equal(await page.locator('#results.ready').count(), 1);
    await control('Reset example').click();
    await page.locator('#pending:empty').waitFor({state:'attached'});
    await runExample(page);
    await expectText('.badge', /^129$/);
    await control('Next page').click();
    await expectText('footer', 'Page 2 of 11');
    await control('Last page').click();
    await expectText('footer', 'Page 11 of 11');
    await control('First page').click();
    await expectText('footer', 'Page 1 of 11');
    await control('Search patients').fill('001f311e');
    await expectText('footer', /1–1 of 1/);
    assert.match(await page.locator('.patient').getAttribute('value'), /^001f311e-[\da-f-]+$/);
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
    await chooseExample(page, 'Observation count');
    await runExample(page);
    await expectText('.number', /^0$/);
    assert.deepEqual(await page.locator('.number').allTextContents(), ['2','1','0','1','1']);
    await chooseExample(page, 'Diabetes care gap');
    await page.waitForURL(/example=gap/, {waitUntil:'load'});
    await runExample(page);
    await expectText('.badge', /^4$/);
    assert.deepEqual(await page.locator('.patient').allTextContents(), ['B','C','G','H'].map(id => 'Patient ' + id));
    await control('Query guide').click();
    await expectText('#guide[open]', 'Supported expressions');
    await page.keyboard.press('Escape');
    await page.setViewportSize({width:960,height:844});
    await checkDataset(page, ['12','14','8']);
    await page.goto('/');
    await page.setViewportSize({width:320,height:844});
    await page.reload();
    await checkDataset(page, ['1,000','347,693','—']);
    await page.setViewportSize({width:390,height:844});
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    await checkNavigation(page, 'Query');
    await page.locator('#examples summary').click();
    await page.keyboard.press('Escape');
    assert.equal(await page.locator('#examples[open]').count(), 0);
    await chooseExample(page, 'Missing calcium test');
    await page.waitForURL(/example=missing/, {waitUntil:'load'});
    await runExample(page);
    await expectText('.badge', /^871$/);
    assert.ok(await page.locator('#sidebar nav').isVisible());
    await page.locator('label[for=plan-view]').click();
    await expectText('#plan', 'All patient values');
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    await page.getByRole('link', {name:'Live Change'}).click();
    await page.locator('#live-workspace').waitFor();
    await checkNavigation(page, 'Live Change');
    await page.getByRole('link', {name:'Benchmarks'}).click();
    await page.locator('#report').waitFor();
    await checkNavigation(page, 'Benchmarks');
    await page.getByRole('link', {name:'Query',exact:true}).click();
    await page.locator('#results.ready').waitFor();
    await checkDataset(page, ['1,000','347,693','—']);
    assert.equal(await source.inputValue(), (await example('missing')).trim());
    await page.setViewportSize({width:1360,height:900});
    await checkBenchmarks(page);
    await checkPopulation(page);
    assert.deepEqual(errors, []);
    console.log('HTMX, CQL, ELM, filtering, individual values, clinical examples and mobile passed.');

    const api = page.request;
    for (const path of ['/general.md','/discussions/','/build/demo/fixture.db','/web/query.lisp','/assets/query.lisp']) {
      assert.equal((await api.get(path)).status(), 404, path);
    }
    assert.equal((await api.get('/cms130')).status(), 404);
    for (const path of ['/cms130', '/export']) {
      assert.equal((await api.post(path, {form:{}})).status(), 404, path);
    }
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
