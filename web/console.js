// HTMX handles requests and swaps. Editor work stays in the browser.
const $ = id => document.getElementById(id);
const source = $('source');
const colors = /(\/\/[^\n]*|'(?:[^']|'')*'|\b(?:library|version|using|include|called|codesystem|context|define|exists|not|and|or|is|null|true|false|as|where|during)\b|\b(?:Observation|Condition|Patient|Code|Interval|Count|FHIR|FHIRHelpers|LOINC|ICD)\b|@[\d.:TZ-]+|\b\d+(?:\.\d+)?\b)/g;
function paint() {
  const tokens = source.value.split(colors).map((text, i) => {
    if (i % 2 === 0) return text;
    const span = document.createElement('span');
    span.className = text.startsWith('//') ? 'comment' : text.startsWith("'") ? 'string'
      : /^[@0-9]/.test(text) ? 'literal' : /^[A-Z]/.test(text) ? 'type' : 'keyword';
    span.textContent = text;
    return span;
  });
  $('highlight').replaceChildren(...tokens, '\n');
  $('lines').textContent = source.value.split('\n').map((_, i) => i + 1).join('\n');
  const baseline = $('filters')?.elements.source.value ?? source.defaultValue;
  $('pending').textContent = source.value.trim() === baseline.trim() ? '' : 'Edited';
  sync();
}
function sync() {
  $('highlight').scrollTo(source.scrollLeft, source.scrollTop);
  $('lines').scrollTop = source.scrollTop;
}
function toast(text) {
  $('toast').textContent = text;
  $('toast').hidden = false;
  setTimeout(() => { $('toast').hidden = true; }, 2500);
}
for (const name of ['responseError', 'sendError', 'timeout'])
  if (name !== 'responseError' || !document.body.classList.contains('live'))
    document.addEventListener('htmx:' + name, () => toast('Request failed. Please try again.'));

function startExamples() {
  const menu = $('examples');
  const links = [...menu.querySelectorAll('a[data-example]')];
  const example = $('dataset-picker').elements.example;
  const initial = example.value;
  const empty = $('results').cloneNode(true);

  function select(link) {
    // Drop the previous response even if its query is still running.
    htmx.trigger($('editor'), 'htmx:abort');
    $('results').replaceWith(empty.cloneNode(true));
    document.querySelector('#examples [aria-current]')?.removeAttribute('aria-current');
    link.setAttribute('aria-current', 'true');
    example.value = link.dataset.example;
    source.defaultValue = source.value = link.querySelector('template').content.textContent;
    source.setSelectionRange(0, 0);
    source.scrollTo(0, 0);
    document.querySelector('.filename').lastChild.textContent = link.dataset.file + '.cql';
    menu.open = false;
    paint();
  }

  document.addEventListener('click', event => {
    if (!menu.contains(event.target)) menu.open = false;
  });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && menu.open) {
      menu.open = false;
      menu.querySelector('summary').focus();
    }
  });
  for (const link of links) link.addEventListener('click', event => {
    if (event.button || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    if (new URL(link.href).searchParams.get('dataset') !== $('editor').elements.dataset.value) return;
    event.preventDefault();
    if (location.href !== link.href) history.pushState(null, '', link.href);
    select(link);
  });
  window.addEventListener('popstate', () => {
    const params = new URLSearchParams(location.search);
    const link = links.find(item => item.dataset.example === (params.get('example') || initial));
    if (!link || params.has('bench')) return location.reload();
    select(link);
  });
}

function startEditor() {
  startExamples();
  source.addEventListener('scroll', sync);
  source.addEventListener('input', paint);
  document.addEventListener('selectionchange', () => {
    const left = source.value.slice(0, source.selectionStart);
    $('position').textContent = 'Ln ' + left.split('\n').length + ', Col ' + (left.length - left.lastIndexOf('\n'));
  });
  source.addEventListener('keydown', e => {
    if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
      e.preventDefault();
      if (!$('run').disabled) $('editor').requestSubmit();
    }
  });
  $('editor').onreset = () => requestAnimationFrame(paint);
  $('dataset-picker').onchange = e => e.currentTarget.requestSubmit();
  $('guide-button').onclick = () => $('guide').showModal();
  document.addEventListener('keydown', e => {
    if (e.key === 'Enter' && e.target.type === 'search') e.preventDefault();
  });
  $('copy').onclick = async () => {
    try { await navigator.clipboard.writeText(source.value); toast('CQL copied'); }
    catch { source.select(); toast('Press Ctrl or ⌘ + C to copy'); }
  };
  document.addEventListener('htmx:afterSwap', e => {
    if (e.detail.target.id === 'person-content') $('person').showModal();
    if (e.detail.target.id === 'results') paint();
  });
  if (!/Mac|iPhone|iPad/.test(navigator.platform)) document.querySelector('kbd').textContent = 'Ctrl ↵';
  paint();
  source.parentNode.classList.add("enhanced");
  window.addEventListener('DOMContentLoaded', async () => {
    const resume = location.hash === '#resume';
    if (resume) history.replaceState(null, '', location.pathname + location.search);
    await openBenchmark();
    if (!resume || source.value !== source.defaultValue) return;
    try {
      const draft = sessionStorage.getItem('cqlbase.draft');
      if (draft !== null && sessionStorage.getItem('cqlbase.search') === location.search) {
        source.value = draft;
        paint();
      }
    } catch { /* The example is still available without storage. */ }
  });
}

// Only load a named, published query. The sandbox has its own 1,000-patient snapshot.
async function openBenchmark() {
  const params = new URLSearchParams(location.search);
  if (!params.has('bench') || !params.has('case')) return;
  const original = source.value, url = location.href;
  try {
    const data = await (await fetch('/assets/benchmarks.json')).json();
    const query = data.cohorts[params.get('bench')]?.queries?.[params.get('case')];
    if (typeof query?.cql !== 'string' || $('editor').elements.dataset.value !== 'synthea') {
      return toast('This benchmark is unavailable in this sandbox.');
    }
    if (location.href !== url || source.value !== original) return;
    source.defaultValue = source.value = query.cql.replace(/^library \w+ /, 'library Playground ')
      .replace('define InInitialPopulation:', 'define Result:').trim();
    document.querySelector('.filename').lastChild.textContent = 'Benchmark.cql';
    document.querySelector('#examples [aria-current]')?.removeAttribute('aria-current');
    paint();
  } catch {
    toast('Could not load the benchmark query.');
  }
}

if (source) startEditor();
