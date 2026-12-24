// Black-box check of the live store at /live, through Caddy with TLS verification. Synthetic data only.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const base = new URL(process.env.CQLBASE_URL || 'http://127.0.0.1:8080');

const button = (page, name) => page.getByRole('button', {name, exact:true});
const editor = page => page.locator('textarea#resource-json');
const readResource = async page => JSON.parse(await editor(page).inputValue());
const writeResource = (page, value) => editor(page).fill(JSON.stringify(value, null, 2));
const subject = async page => (await readResource(page)).subject.reference;

async function state(page) {
  const workspace = page.locator('#live-workspace');
  const [generation, count] = [await workspace.getAttribute('data-generation'), await workspace.getAttribute('data-count')];
  assert.match(generation, /^\d+$/, 'data-generation');
  assert.match(count, /^\d+$/, 'data-count');
  return {generation:Number(generation), count:Number(count)};
}

// Run an action that must commit, wait for the new generation and check the cohort size.
async function commits(page, label, count, action) {
  const before = await state(page);
  await action();
  await page.locator(`#live-workspace:not([data-generation="${before.generation}"])`).waitFor();
  const after = await state(page);
  assert.ok(after.generation > before.generation, label + ' must increase the generation');
  assert.equal(after.count, count, label + ' count');
  assert.equal(await page.locator('#live-error').filter({hasText:/\S/}).count(), 0, label + ' must not report an error');
  return after;
}

// Read the stored state in a new tab, so the page under test keeps its own state.
async function stored(context) {
  const page = await context.newPage();
  try {
    await page.goto('/live');
    return {...await state(page), resource:await readResource(page)};
  } finally { await page.close(); }
}

// The label must follow the patient ID with no other patient ID between them.
async function roster(page, patient, label) {
  const text = await page.locator('#live-roster').innerText();
  const row = new RegExp(`\\b${patient}\\b(?:(?!\\b[A-Z]\\b)[\\s\\S])*?\\b(?:${label}|${label.toUpperCase()})\\b`);
  assert.match(text, row, `${patient} should be ${label}`);
}

async function confirmClick(page, name, accept) {
  const dialog = page.waitForEvent('dialog').then(async d => {
    const type = d.type();
    await (accept ? d.accept() : d.dismiss());
    return type;
  });
  const [type] = await Promise.all([dialog, button(page, name).click()]);
  assert.equal(type, 'confirm', name + ' dialog');
}

async function main() {
  const browser = await chromium.launch();
  try {
    const errors = [];
    const open = async context => {
      const page = await context.newPage();
      page.on('pageerror', e => errors.push(e.message));
      page.on('console', m => { if (/Content Security Policy/i.test(m.text())) errors.push(m.text()); });
      assert.equal((await page.goto('/live')).status(), 200);
      return page;
    };
    const options = {baseURL:base.href, viewport:{width:1360, height:900}};
    const context = await browser.newContext(options);
    const otherContext = await browser.newContext(options);
    const page = await open(context);
    const other = await open(otherContext);
    for (const p of [page, other]) {
      assert.deepEqual(await state(p), {generation:0, count:2});
      const resource = await readResource(p);
      assert.equal(resource.resourceType + '/' + resource.id, 'Observation/test');
      assert.equal(resource.subject.reference, 'Patient/C');
    }
    const original = await readResource(page);
    const corrected = {...original, subject:{...original.subject, reference:'Patient/B'}};

    const first = await commits(page, 'update', 2, async () => {
      await writeResource(page, corrected);
      await button(page, 'Save changes').click();
    });
    assert.equal(first.generation, 1);
    await roster(page, 'B', 'Entered');
    await roster(page, 'C', 'Left');
    await page.reload();
    assert.deepEqual(await state(page), first, 'reload keeps the store');
    assert.equal(await subject(page), 'Patient/B');
    await other.reload();
    assert.deepEqual(await state(other), {generation:0, count:2}, 'another browser has its own store');
    assert.equal(await subject(other), 'Patient/C');
    console.log('Update, roster, reload and browser isolation passed.');

    const stale = await open(context);
    const text = '</textarea><img src=x onerror="window.injected=1"><script>window.injected=1</script>&lt;b&gt; "\'';
    const annotated = {...corrected, note:[{text}]};
    const second = await commits(page, 'note', 2, async () => {
      await writeResource(page, annotated);
      await button(page, 'Save changes').click();
    });
    for (const revisit of [false, true]) {
      if (revisit) await page.goto('/live');
      assert.deepEqual(await readResource(page), annotated, 'note survives unchanged');
      assert.equal(await page.locator('img[src="x"]').count(), 0, 'note must not create elements');
      assert.equal(await page.evaluate(() => window.injected), undefined, 'note must not run');
    }
    await writeResource(stale, original);
    const [rejected] = await Promise.all([
      stale.waitForResponse(r => r.request().method() === 'POST' && new URL(r.url()).pathname === '/live'),
      button(stale, 'Save changes').click(),
    ]);
    assert.equal(rejected.status(), 409, 'stale revision');
    await stale.locator('#toast').filter({hasText:'Another tab'}).waitFor();
    assert.deepEqual(await stored(context), {...second, resource:annotated}, 'stale tab must not overwrite');
    await stale.close();

    const invalid = '{"resourceType":"Observation",';
    await editor(page).fill(invalid);
    await button(page, 'Save changes').click();
    await page.locator('#live-error').filter({hasText:/\S/}).waitFor();
    assert.equal(await editor(page).inputValue(), invalid, 'invalid JSON stays in the editor');
    assert.ok(await editor(page).isEditable());
    assert.deepEqual(await stored(context), {...second, resource:annotated}, 'invalid JSON must not commit');
    await commits(page, 'repaired JSON', 2, async () => {
      await writeResource(page, corrected);
      await button(page, 'Save changes').click();
    });
    console.log('Inert text, stale tab and invalid JSON passed.');

    const hidden = (p, name) => p.locator('form:has(#resource-json)').locator(`input[name="${name}"]`).inputValue();
    const form = {action:'update', key:'Observation/test', json:JSON.stringify(annotated),
      csrf:await hidden(page, 'csrf'), revision:await hidden(page, 'revision')};
    const alien = await hidden(other, 'csrf');
    assert.ok(form.csrf && alien && form.csrf !== alien, 'each browser has its own token');
    const { csrf, ...missing } = form;
    const sameOrigin = {Origin:base.origin, 'Sec-Fetch-Site':'same-origin'};
    const crossSite = {Origin:'https://attacker.example', 'Sec-Fetch-Site':'cross-site'};
    const post = async (fields, headers) => (await context.request.post('/live', {form:fields, headers})).status();
    const beforePost = await stored(context);
    assert.equal(await post(missing, sameOrigin), 403, 'missing token');
    assert.equal(await post({...form, csrf:alien}, sameOrigin), 403, 'token from another browser');
    assert.equal(await post(form, crossSite), 403, 'cross-site request');
    assert.deepEqual(await stored(context), beforePost, 'forbidden requests must not commit');
    assert.ok(await post(form, sameOrigin) < 400, 'the same form with its own token is accepted');
    const afterPost = await stored(context);
    assert.ok(afterPost.generation > beforePost.generation);
    assert.deepEqual(afterPost.resource, annotated);
    await page.goto('/live');
    console.log('Request forgery checks passed.');

    for (const width of [390, 320]) {
      await page.setViewportSize({width, height:844});
      await page.goto('/live');
      assert.ok(await button(page, 'Save changes').isVisible());
      assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), `overflow at ${width}px`);
    }
    await page.setViewportSize(options.viewport);

    await button(page, 'New resource').click();
    await button(page, 'Create resource').waitFor();
    assert.equal(typeof (await readResource(page)).resourceType, 'string', 'template is a resource');
    const created = await commits(page, 'create', 3, async () => {
      await writeResource(page, {...original, id:'live-test-new'});
      await button(page, 'Create resource').click();
    });
    await roster(page, 'C', 'Entered');
    assert.equal((await readResource(page)).id, 'live-test-new', 'the created resource is selected');
    await confirmClick(page, 'Delete resource', false);
    const kept = await stored(context);
    assert.deepEqual({generation:kept.generation, count:kept.count}, created, 'a dismissed delete must not commit');
    const deleted = await commits(page, 'delete', 2, () => confirmClick(page, 'Delete resource', true));
    await roster(page, 'C', 'Left');

    await confirmClick(page, 'Reset', false);
    assert.equal((await stored(context)).generation, deleted.generation, 'a dismissed reset must not commit');
    await confirmClick(page, 'Reset', true);
    await page.locator('#live-workspace[data-generation="0"][data-count="2"]').waitFor();
    assert.deepEqual(await stored(context), {generation:0, count:2, resource:original}, 'reset restores the data');
    assert.equal(await post(form, sameOrigin), 409, 'the old revision must stay invalid after reset');
    await page.locator('#move-test').click();
    assert.equal(await subject(page), 'Patient/B');
    assert.deepEqual(await state(page), {generation:0, count:2}, 'shortcut only edits the draft');
    await commits(page, 'reference shortcut', 2, () => button(page, 'Save changes').click());
    await page.locator('.live-log summary').first().click();
    for (const [label, id] of [['Before', 'C'], ['After', 'B']]) {
      const version = page.getByLabel('FHIR JSON, ' + label).first();
      assert.equal(JSON.parse(await version.innerText()).subject.reference, 'Patient/' + id);
    }
    await page.getByLabel('FHIR resource', {exact:true}).selectOption('Patient/A');
    await page.locator('#live-form [name=key][value="Patient/A"]').waitFor({state:'attached'});
    await confirmClick(page, 'Delete resource', true);
    await page.locator('#live-error').filter({hasText:'linked resources'}).waitFor();
    assert.deepEqual(await state(page), {generation:1, count:2});
    await button(page, 'New resource').click();
    await page.getByLabel('Resource template').selectOption('Patient');
    await page.locator('#live-form [name=new][value="Patient"]').waitFor({state:'attached'});
    assert.equal((await readResource(page)).resourceType, 'Patient');
    await commits(page, 'new patient', 2, () => button(page, 'Create resource').click());
    await commits(page, 'delete unlinked patient', 2, () => confirmClick(page, 'Delete resource', true));
    await confirmClick(page, 'Reset', true);
    await page.locator('#live-workspace[data-generation="0"]').waitFor();
    const editQuery = button(page, 'Edit query');
    const applyQuery = button(page, 'Apply query');
    const expression = page.getByLabel('CQL expression', {exact:true});
    const active = page.locator('.live-expression');
    const previous = await active.textContent();
    await editor(page).fill(JSON.stringify(corrected));
    await editQuery.click();
    await expression.fill('Count([Observation])');
    await applyQuery.click();
    await page.locator('#watch-error').filter({hasText:'true or false'}).waitFor();
    assert.equal(await active.textContent(), previous, 'a rejected rule leaves the subscription intact');
    assert.equal(await expression.inputValue(), 'Count([Observation])');
    await page.getByLabel('Query examples').selectOption({label:'Missing calcium test'});
    const missingRule = await expression.inputValue();
    assert.match(missingRule, /^not exists/);
    await applyQuery.click();
    await active.filter({hasText:missingRule}).waitFor();
    assert.deepEqual(await state(page), {generation:0, count:1});
    await roster(page, 'B', 'true');
    assert.equal(await subject(page), 'Patient/B', 'the resource draft stays editable');
    assert.equal(await page.locator('#dirty').innerText(), 'Edited');
    await commits(page, 'missing calcium after edit', 1, () => button(page, 'Save changes').click());
    await roster(page, 'B', 'Left');
    await roster(page, 'C', 'Entered');
    await page.reload();
    assert.equal(await active.textContent(), missingRule);
    assert.deepEqual(await state(page), {generation:1, count:1});
    await page.setViewportSize({width:320,height:740});
    await editQuery.click();
    assert.ok(await page.locator('#watch-dialog').evaluate(el => el.scrollWidth <= el.clientWidth));
    await expression.fill('Count([Observation]) >= 1');
    await applyQuery.click();
    await active.filter({hasText:'Count([Observation]) >= 1'}).waitFor();
    assert.deepEqual(await state(page), {generation:0, count:2});
    assert.equal(await subject(page), 'Patient/B', 'applying CQL preserves saved data');
    await roster(page, 'B', 'true');
    assert.equal(await page.locator('.live-log summary').count(), 0, 'new rule has its own timeline');
    await other.reload();
    assert.equal(await other.locator('.live-expression').textContent(), previous, 'rule is session-local');
    await confirmClick(page, 'Reset', true);
    await active.filter({hasText:previous}).waitFor();
    assert.equal(await subject(page), 'Patient/C');
    console.log('Live CQL editing, validation, draft, membership changes and isolation passed.');
    assert.deepEqual(errors, []);
    console.log('Mobile layout, create, delete and reset passed.');
  } finally { await browser.close(); }
}
main().catch(e => { console.error(e); process.exitCode = 1; });
