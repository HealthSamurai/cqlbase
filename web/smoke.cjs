// Run against the complete synthetic console behind Caddy, with TLS verification.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const base = new URL(process.env.CQLBASE_URL || 'https://cqlbase.5-222-102-166.sslip.io');
const example = name => fs.readFile('examples/' + name + '.cql', 'utf8');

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
    await page.getByText('ELM', {exact: true}).click();
    await expectText('#elm', 'translatorVersion');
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
    await page.getByText('Missing calcium test', {exact:true}).click();
    await expectText('.badge', /^871$/);
    assert.equal(await page.locator('aside').isVisible(), false);
    assert.deepEqual(errors, []);
    console.log('HTMX, CQL, ELM, filtering, CSV, individual values, clinical examples and mobile passed.');

    const api = page.request;
    for (const path of ['/general.md','/discussions/','/build/demo/fixture.db','/web/query.lisp','/assets/query.lisp']) {
      assert.equal((await api.get(path)).status(), 404, path);
    }
    const form = {dataset:'fixture',source:await example('calcium')};
    assert.equal((await api.post('/query',{data:form})).status(),415);
    assert.equal((await api.post('/query',{form,headers:{'Sec-Fetch-Site':'cross-site'}})).status(),403);
    const post = async fields => (await api.post('/query',{form:{...form,...fields}})).text();
    assert.match(await post({dataset:'unknown'}), /Choose a dataset/);
    assert.match(await post({source:await example('diagnosis')}), /no Condition coverage/);
    assert.match(await post({source:form.source+'\ninclude Unknown called Unknown'}), /supplied FHIR model/);
    assert.match(await post({source:form.source.replace(/exists .*/, 'true')}), /unsupported ELM node Literal/i);
    assert.match(await post({source:form.source.replace('exists', 'broken')}), /Could not translate/);
    assert.match(await post({source:form.source.replace('17861-6','absent-synthetic-control')}), /No matching patients/);
    assert.equal((await api.post('/query',{form:{...form,source:'a'.repeat(18000)}})).status(),413);
    console.log('Route boundaries, request size, unsupported CQL and absent results passed.');
  } finally { await browser.close(); }
}
main().catch(e => { console.error(e); process.exitCode = 1; });
