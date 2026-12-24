// Run against a local console or an explicitly configured deployment.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const site = process.env.CQLBASE_SITE || 'http://127.0.0.1:8000/';
const base = new URL(process.env.CQLBASE_URL || 'http://127.0.0.1:8080');
const example = name => fs.readFile('examples/' + name + '.cql', 'utf8');

async function chooseExample(page, name) {
  await page.locator('#examples summary').click();
  await page.locator('#examples').getByRole('link', {name}).click();
  await page.locator('#examples[open]').waitFor({state:'hidden'});
}

async function checkBenchmarks(page) {
  await page.goto('index.html?size=1000000&mode=cohort&case=weight_high');
  await page.getByRole('link', {name:'Compare with ClickHouse SQL'}).click();
  assert.equal(await page.locator('#sidebar [aria-current]').innerText(), 'CQL vs SQL');
  const control = JSON.parse(await fs.readFile('../bench/dashboard/weight/results.json', 'utf8'));
  assert.equal(await page.getByLabel('Measured CQL').textContent(), (await example('weight')).trim());
  assert.match(await page.getByLabel('Measured SQL').textContent(), /SELECT DISTINCT patient_id[\s\S]*amount >= 90\.0/);
  assert.equal(await page.locator('.match strong').innerText(), control.patients.toLocaleString('en-US') + ' patients');
  assert.deepEqual(await page.locator('.timing strong').allTextContents(),
    ['cqlbase', 'chdb'].map(k => (control[k].warm_median_ns.ids / 1e9).toFixed(2) + ' s'));
  await page.getByText('Show ClickHouse table definition').click();
  await page.getByLabel('ClickHouse table definition').waitFor();
  await page.getByRole('link', {name:'Benchmarks', exact:true}).click();
  await page.locator('#report').waitFor();
  const data = await (await page.request.get('benchmarks.json')).json();
  const metric = page.getByLabel('Metric', {exact:true});
  const scenario = page.getByLabel('Scenario', {exact:true});
  const stat = page.getByLabel('Compare', {exact:true});
  assert.deepEqual(await stat.locator('option').allTextContents(), ['Warm time', 'Cold time', 'Peak memory']);
  const sizeButton = n => page.locator('#sizes button[value="' + n + '"]');
  const currentSize = () => page.locator('#sizes [aria-pressed=true]').getAttribute('value');
  const selectSize = n => sizeButton(n).click();
  const chart = page.locator('#chart');
  assert.ok(!('archive' in data));
  assert.equal(await page.locator('a[download]').first().getAttribute('href'), 'sample.ndjson.gz');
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
  console.log('Benchmark samples, mobile layout and shared scenario links passed.');
}

async function checkConsole(page) {
  await page.goto('/');
  assert.deepEqual(await page.locator('nav a').allTextContents(), ['Query', 'Live Queries']);
  assert.deepEqual(await page.locator('.metric strong').allTextContents(), ['1,000','9,202','0']);
  await chooseExample(page, 'Calcium test');
  assert.equal(await page.locator('#results .badge').count(), 0);
  await page.locator('#run').click();
  await page.locator('#results .badge').filter({hasText: /^200$/}).waitFor();
  await page.getByLabel('Next page').click();
  await page.locator('footer').filter({hasText: 'Page 2 of 17'}).waitFor();
  await page.locator('.patient').first().click();
  await page.locator('#person[open]').waitFor();
  await page.keyboard.press('Escape');
  await page.getByLabel('Output').selectOption('summary');
  await page.locator('#run').click();
  await page.locator('.figure strong').filter({hasText: /^200$/}).waitFor();
  await chooseExample(page, 'Observation count');
  await page.locator('#run').click();
  await page.locator('.bins').waitFor();
  assert.equal(await page.locator('.bins progress').count(), 6);
  for (const width of [1151, 961, 761, 701, 390, 320]) {
    await page.setViewportSize({width, height: 800});
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'width ' + width);
  }
  await page.locator('nav a[href="/live"]').click();
  await page.locator('.new').waitFor();
  await page.evaluate(() => document.fonts.ready);
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  console.log('Local queries, pagination, summaries and mobile layout passed.');
}

(async () => {
  const browser = await chromium.launch();
  try {
    for (const [url, check] of [[base.href, checkConsole], [site, checkBenchmarks]]) {
      const page = await browser.newPage({baseURL: url, viewport: {width: 1360, height: 900}});
      const errors = [];
      page.on('pageerror', err => errors.push(err.message));
      page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
      page.setDefaultTimeout(7500);
      await check(page);
      assert.deepEqual(errors, []);
      await page.close();
    }
  } finally { await browser.close(); }
})().catch(err => { console.error(err); process.exitCode = 1; });
