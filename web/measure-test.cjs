// Black-box check of the live CMS130 measure at /cms130. Synthetic data only.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const base = new URL(process.env.CQLBASE_URL || 'https://cqlbase.5-222-102-166.sslip.io');
const tiles = page => page.locator('#patient-grid button');
const states = page => tiles(page).evaluateAll(all => all.map(b => b.dataset.state));
const selected = page => tiles(page).evaluateAll(all => all.findIndex(b => b.getAttribute('aria-pressed') === 'true'));
const field = (page, name) => page.locator('form:has(#screening-action)').locator(`input[name="${name}"]`).inputValue();

// Check the attributes, rate, patient tiles and commit log against one another.
async function shows(page, generation, numerator, label) {
  const workspace = page.locator(`#measure-workspace[data-generation="${generation}"]`);
  await workspace.waitFor();
  // A new tab can start rendering the full page before the last tile arrives.
  await workspace.locator('#patient-grid button').nth(63).waitFor();
  for (const [name, value] of Object.entries({numerator, eligible:37, excluded:20}))
    assert.equal(await workspace.getAttribute('data-' + name), String(value), `${label} data-${name}`);
  assert.equal((await page.locator('#screening-rate').innerText()).trim(), (100 * numerator / 37).toFixed(2) + '%', label);
  const counts = {gap:0, screened:0, excluded:0, outside:0};
  for (const kind of await states(page)) counts[kind]++;
  assert.deepEqual(counts, {gap:37 - numerator, screened:numerator, excluded:20, outside:7}, label + ' tiles');
  const pressed = await tiles(page).evaluateAll(all => all.map(b => b.getAttribute('aria-pressed')).sort());
  assert.deepEqual(pressed, [...Array(63).fill('false'), 'true'], label + ' selects one patient');
  const log = await page.locator('#measure-log').textContent();
  for (let n = 1; n <= generation; n++) assert.match(log, new RegExp(`G${n}(?!\\d)`), `${label} log G${n}`);
  assert.doesNotMatch(log, new RegExp(`G${generation + 1}(?!\\d)`), label + ' log has no later commit');
}

async function select(page, index) {
  if (await selected(page) !== index) await tiles(page).nth(index).click();
  await tiles(page).nth(index).and(page.locator('[aria-pressed="true"]')).waitFor();
  const text = (await page.locator('#procedure-json').textContent()).trim(), resource = JSON.parse(text);
  assert.ok(text.includes('\n'), 'FHIR JSON is pretty-printed');
  assert.equal(resource.resourceType + ' ' + resource.status, 'Procedure completed');
  const patient = (await field(page, 'patient')).replace(/^Patient\//, '');
  assert.equal(resource.subject.reference, 'Patient/' + patient, 'JSON follows the selected patient');
}

async function toggle(page, inserting, generation, numerator, label) {
  const [now, next] = inserting ? ['Add', 'Remove'] : ['Remove', 'Add'];
  const button = name => page.getByRole('button', {name:name + ' colonoscopy', exact:true});
  assert.equal(await field(page, 'action'), inserting ? 'insert' : 'delete', label + ' action');
  await button(now).click();
  await shows(page, generation, numerator, label);
  await button(next).waitFor();
}

async function reset(page, accept) {
  const dialog = page.waitForEvent('dialog').then(async d => {
    await (accept ? d.accept() : d.dismiss());
    return d.type();
  });
  const [type] = await Promise.all([dialog, page.locator('#measure-reset').click()]);
  assert.equal(type, 'confirm', 'reset asks for confirmation');
}

async function main() {
  const browser = await chromium.launch();
  try {
    const errors = [], options = {baseURL:base.href, viewport:{width:1360, height:900}};
    const context = await browser.newContext(options), otherContext = await browser.newContext(options);
    for (const c of [context, otherContext]) {
      c.on('weberror', e => errors.push(e.error().message));
      c.on('console', m => { if (/Content Security Policy/i.test(m.text())) errors.push(m.text()); });
    }
    const open = async (c, path = '/cms130') => {
      const page = await c.newPage();
      assert.equal((await page.goto(path)).status(), 200, path);
      return page;
    };
    // Read the store in a new tab, so the page under test keeps its own state.
    const stored = async (generation, numerator, label) => {
      const page = await open(context);
      await shows(page, generation, numerator, label);
      await page.close();
    };
    const home = await open(context, '/'), live = await open(context, '/live');
    const source = await home.locator('#source').inputValue();
    const playground = live.locator('#live-workspace[data-generation="0"][data-count="2"]');
    await playground.waitFor();
    const page = await open(context), other = await open(otherContext);
    for (const p of [page, other]) await shows(p, 0, 8, 'initial');
    const gap = await selected(page), excluded = (await states(page)).indexOf('excluded');
    assert.equal((await states(page))[gap], 'gap', 'a patient with a gap is selected first');
    await select(page, gap);
    const evidence = page.locator('#case-evidence');
    await evidence.locator(':scope > summary').click();
    assert.doesNotMatch(await evidence.innerText(), /Colonoscopy Performed/);
    await evidence.getByText(/^Procedure\//).first().click();
    assert.match(await evidence.innerText(), /2016-12-31T23:59/);
    await toggle(page, true, 1, 9, 'insert');
    assert.match(await evidence.textContent(), /Colonoscopy PerformedProcedure\/demo-colonoscopy/);
    assert.equal((await states(page))[gap], 'screened');
    await page.reload();
    await shows(page, 1, 9, 'reload');
    await other.reload();
    await shows(other, 0, 8, 'another browser has its own store');
    await select(page, gap);
    await toggle(page, false, 2, 8, 'delete');
    await select(page, excluded);
    assert.match(await evidence.textContent(), /Has Palliative Care in the Measurement Period/);
    await toggle(page, true, 3, 8, 'excluded insert');
    assert.equal((await states(page))[excluded], 'excluded', 'exclusion wins over the raw numerator');
    assert.equal(await page.locator('.raw-values code').last().innerText(), 'true');
    assert.match(await page.locator('#measure-log').innerText(), /Numerator false → true/);
    console.log('Toggle, reload, browser isolation and excluded patient passed.');
    await select(page, gap);
    const stale = await open(context);
    await select(stale, gap);
    await toggle(page, true, 4, 9, 'first tab');
    const [rejected] = await Promise.all([
      stale.waitForResponse(r => r.request().method() === 'POST' && new URL(r.url()).pathname === '/cms130'),
      stale.locator('#screening-action').click()]);
    assert.equal(rejected.status(), 409, 'stale revision');
    await stored(4, 9, 'stale tab must not commit');
    const form = {}, alien = await field(other, 'csrf');
    for (const name of ['csrf', 'revision', 'patient', 'action']) form[name] = await field(page, name);
    assert.ok(form.csrf && alien && form.csrf !== alien, 'each browser has its own token');
    const {csrf, ...missing} = form, sameOrigin = {Origin:base.origin, 'Sec-Fetch-Site':'same-origin'};
    const crossSite = {Origin:'https://attacker.example', 'Sec-Fetch-Site':'cross-site'};
    const post = async (fields, headers) => (await context.request.post('/cms130', {form:fields, headers})).status();
    assert.equal(await post(missing, sameOrigin), 403, 'missing token');
    assert.equal(await post({...form, csrf:alien}, sameOrigin), 403, 'token from another browser');
    assert.equal(await post(form, crossSite), 403, 'cross-site request');
    await stored(4, 9, 'forbidden requests must not commit');
    assert.ok(await post(form, sameOrigin) < 400, 'the same form with its own token is accepted');
    console.log('Stale tab and request forgery checks passed.');
    await page.setViewportSize({width:320, height:844});
    await page.reload();
    await shows(page, 5, 8, 'accepted delete at 320px');
    assert.ok(await page.locator('#screening-action').isVisible());
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), 'overflow at 320px');
    await reset(page, false);
    await stored(5, 8, 'a dismissed reset must not commit');
    await reset(page, true);
    await shows(page, 0, 8, 'reset');
    await stored(0, 8, 'stored reset');
    assert.equal(await post(form, sameOrigin), 409, 'the old revision stays invalid after reset');
    await live.reload();
    await playground.waitFor();
    await home.reload();
    assert.equal(await home.locator('#source').inputValue(), source, 'console is unchanged');
    const link = home.getByRole('link', {name:'Live CMS130'});
    assert.equal(await link.getAttribute('href'), '/cms130');
    const [popup] = await Promise.all([home.waitForEvent('popup'), link.click()]);
    await popup.waitForLoadState('domcontentloaded');
    await shows(popup, 0, 8, 'console link');
    assert.deepEqual(errors, []);
    console.log('Mobile layout, reset, console and Live Playground passed.');
  } finally { await browser.close(); }
}
main().catch(e => { console.error(e); process.exitCode = 1; });
