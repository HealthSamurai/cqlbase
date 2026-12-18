// Run against the complete synthetic console behind Caddy, with TLS verification.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const {createHash} = require('node:crypto');
const base = new URL(process.env.CQLBASE_URL || 'https://cqlbase.5-222-102-166.sslip.io');
const example = name => fs.readFile('examples/' + name + '.cql', 'utf8');

async function checkBenchmarks(page) {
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
  assert.ok(data.cohorts[100000].workers.rocks && data.cohorts[100000].workers.duckdb);
  const columns = ['cqlbase', 'blaze', 'aidbox', 'fhir4ds'];
  assert.deepEqual(await page.locator('#columns th').allTextContents(),
    ['Test', 'Matches', 'CQLbase', 'Blaze', 'Aidbox', 'FHIR4DS']);
  assert.equal(await currentSize(), '100000');
  assert.equal(await page.locator('#inspect').isVisible(), false);
  assert.ok(await page.locator('.scroll').evaluate(el => el.scrollWidth <= el.clientWidth));
  const open = (group, name) => page.locator('#' + group + ' [data-case="' + name + '"] button').click();
  const close = () => page.getByRole('button', {name:'Close test'}).click();
  function near(value, expected, label) {
    const shown = parseFloat(value.replaceAll(',', ''));
    assert.ok(Math.abs(shown - expected) <= Math.max(0.000051, expected * 0.005), label);
  }
  for (const [size, report] of Object.entries(data.cohorts)) {
    await selectSize(size);
    assert.equal(await page.locator('#limits').isVisible(), Boolean(report.incomplete));
    assert.equal(await page.locator('#search [data-case]').count(), data.searches[size] ? 4 : 0);
    assert.equal(await page.locator('#cohort [data-case]').count(), 8);
    for (const [group, study] of [['cohort', report], ['search', data.searches[size]]]) {
      if (!study) continue;
      await open(group, 'original');
      assert.equal(await metric.isVisible(), true);
      for (const [name, query] of Object.entries(study.queries)) {
        await scenario.selectOption(name);
        const source = await page.locator('#cql').textContent();
        if (group === 'search') assert.equal(source.replace(/\n +/g, ''), 'GET /fhir' + decodeURIComponent(query.path));
        else assert.equal(source, query.cql.trim());
        assert.equal(await page.locator('#result b').textContent(), query.patients.toLocaleString('en-US'));
        const row = page.locator('#' + group + ' [data-case="' + name + '"]');
        const [count, ...values] = await row.locator('td').allTextContents();
        assert.equal(count, query.patients.toLocaleString('en-US'));
        const times = [];
        for (const [index, reader] of columns.entries()) {
          const samples = query.samples_ns[reader];
          if (!samples) {
            assert.equal(values[index], study.incomplete?.[reader] ? 'Incomplete' : 'N/A');
            continue;
          }
          const median = samples.slice(2).sort((a,b) => a-b)[3] / 1e6;
          times.push(median);
          const label = [group, size, reader, name].join(' ');
          near(values[index], median, 'table ' + label);
          near(await chart.locator('svg.' + reader + ' + strong').textContent(), median, 'chart ' + label);
        }
        assert.equal(await chart.locator('circle').count(), times.length);
        if (times.length > 1) near(await row.locator('.best').first().textContent(), Math.min(...times), group + ' fastest');
        else assert.equal(await row.locator('.best').count(), 0);
      }
      await close();
    }
    const tests = () => page.locator('tbody [data-case] th').allTextContents();
    const names = await tests();
    for (const timing of ['first', 'rss', 'time']) {
      await stat.selectOption(timing);
      assert.deepEqual(await tests(), names);
      assert.equal(await currentSize(), size);
      assert.equal(await page.locator('#sizes button:enabled').count(), Object.keys(data.cohorts).length);
      if (timing !== 'rss') continue;
      assert.equal(await page.locator('.best').count(), 0);
      assert.equal(await page.locator('#search td:not(:nth-child(2)):not(.missing)').count(), 0);
      if (data.searches[size]) assert.deepEqual(
        (await page.locator('#search [data-case=original] td').allTextContents()).slice(1), ['—','—','—','N/A']);
      for (const [i, key] of columns.entries()) {
        if (!report.workers[key]) continue;
        const peak = page.locator('#cohort [data-case=original] td').nth(i+1);
        assert.equal(await peak.getAttribute('rowspan'), '8');
        near(await peak.textContent(), report.workers[key].max_rss_kib / 1024, key + ' RSS');
      }
      if (data.measures[size]) {
        for (const [name, bytes] of Object.entries(data.measures[size].peak_rss_bytes)) {
          near(await page.locator('#blaze [data-case="' + name + '"] td').nth(2).textContent(),
               bytes / 1048576, size + ' Blaze RSS ' + name);
        }
        await open('blaze', 'original');
        assert.equal(await metric.inputValue(), 'rss');
        assert.equal(await chart.locator('rect').count(), 1);
        await close();
        await open('search', 'original');
        assert.match(await chart.textContent(), /not recorded/);
        await close();
      }
      if (size === '5000') {
        near(await page.locator('#point td[rowspan]').textContent(), data.point_peak_kib.end / 1024, 'lookup RSS');
      }
    }
  }
  await selectSize('100000');
  await stat.selectOption('first');
  near(await page.locator('#search [data-case=original] td').nth(2).textContent(),
    data.searches[100000].queries.original.samples_ns.blaze[0] / 1e6, 'first Blaze search');
  assert.deepEqual(Object.keys(data.measures), ['1000', '100000']);
  for (const [size, study] of Object.entries(data.measures)) {
    await selectSize(size);
    for (const timing of ['first', 'time']) {
      await stat.selectOption(timing);
      for (const [name, query] of Object.entries(study.queries)) {
        const expected = timing === 'first' ? query.total_ms[0] : query.total_ms.slice(1).sort((a,b) => a-b)[3];
        near(await page.locator('#blaze [data-case="' + name + '"] td').nth(2).textContent(),
          expected, size + ' Blaze CQL ' + timing + ' ' + name);
      }
    }
    await open('blaze', 'original');
    await page.reload();
    await page.locator('#inspect[open]').waitFor();
    assert.equal(await currentSize(), size);
    assert.equal(await stat.inputValue(), 'time');
    assert.equal(await chart.locator('circle').count(), 4);
    await close();
  }
  await selectSize('100000');
  await stat.selectOption('first');
  await open('cohort', 'weight_high');
  assert.equal(await metric.inputValue(), 'first');
  near(await chart.locator('svg.cqlbase + strong').textContent(),
    data.cohorts[100000].queries.weight_high.samples_ns.cqlbase[0] / 1e6, 'first CQLbase population');
  await metric.selectOption('rss');
  assert.equal(await chart.locator('rect').count(), 2);
  assert.match(await page.locator('#caption').textContent(), /complete process/);
  await metric.selectOption('disk');
  assert.match(await page.locator('#caption').textContent(), /whole database/);
  await metric.selectOption('first');
  assert.match(await page.locator('#caption').textContent(), /First call/);
  await page.locator('#test-method').click();
  assert.ok((await page.locator('#guide').textContent()).includes(data.cohorts[100000].queries.weight_high.ids_sha256));
  await page.keyboard.press('Escape');
  await close();
  await stat.selectOption('time');
  await selectSize('5000');
  await open('point', 'weight_high');
  assert.match(await chart.textContent(), /10.52 µs/);
  assert.equal(await chart.locator('circle').count(), 2);
  assert.equal(await page.locator('#point [data-case=weight_high] td').nth(1).textContent(), '10.52');
  await close();
  await selectSize('100000');
  await open('search', 'frequent');
  await page.reload();
  await page.locator('#inspect[open]').waitFor();
  assert.equal(await currentSize(), '100000');
  assert.match(await page.locator('#caption').textContent(), /10 pages/);
  assert.match(await chart.textContent(), /Blaze.+Aidbox/);
  await close();
  await page.setViewportSize({width:375,height:820});
  const scroll = page.locator('.scroll');
  const label = page.locator('#search [data-case=original] th');
  const left = (await label.boundingBox()).x;
  assert.ok(await scroll.evaluate(el => el.scrollWidth <= el.clientWidth));
  await page.setViewportSize({width:320,height:820});
  await scroll.evaluate(el => { el.scrollLeft = el.scrollWidth; });
  assert.equal((await label.boundingBox()).x, left);
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  await selectSize('1000');
  await open('blaze', 'original');
  assert.equal(await page.locator('#blaze .best').count(), 0);
  assert.equal(await page.locator('#blaze [data-case=original] td').nth(2).textContent(), '128.7');
  assert.match(await chart.textContent(), /128.7 ms/);
  await close();
  await open('cohort', 'calcium_high');
  await page.reload();
  await page.locator('#report').waitFor();
  assert.equal(await scenario.inputValue(), 'calcium_high');
  await page.setViewportSize({width:390,height:844});
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  await page.getByRole('link', {name:'Try in console'}).click();
  await page.locator('.badge').filter({hasText:/^14$/}).waitFor();
  assert.match(await page.locator('#source').inputValue(), /@2025-01-01/);
  const [download] = await Promise.all([page.waitForEvent('download'), page.getByLabel('Export CSV').click()]);
  const csv = await fs.readFile(await download.path(), 'utf8');
  const ids = csv.trim().split('\r\n').slice(1).map(row => row.split(',')[0].replace(/^Patient\//, ''));
  const digest = createHash('sha256').update(ids.sort().join('\n') + '\n').digest('hex');
  assert.equal(digest, data.cohorts[1000].queries.calcium_high.ids_sha256);
  console.log('Benchmark samples, mobile, shared scenario links and sandbox cohort digest passed.');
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
    assert.equal(await page.locator('.badge').textContent(), '129');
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
    await expectText('.number', /^0$/);
    assert.deepEqual(await page.locator('.number').allTextContents(), ['2','1','0','1','1']);
    await page.getByText('Diabetes care gap', {exact:true}).click();
    await page.waitForURL(/example=gap/, {waitUntil:'load'});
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
    await expectText('.badge', /^871$/);
    assert.equal(await page.locator('aside').isVisible(), false);
    await page.locator('label[for=plan-view]').click();
    await expectText('#plan', 'All patient values');
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    await page.setViewportSize({width:1360,height:900});
    await checkBenchmarks(page);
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
