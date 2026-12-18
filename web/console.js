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
  const links = [...document.querySelectorAll('#sidebar nav a[data-example]')];
  const example = $('dataset-picker').elements.example;
  const initial = example.value;
  const empty = $('results').cloneNode(true);

  function select(link) {
    // Drop the previous response even if its query is still running.
    htmx.trigger($('editor'), 'htmx:abort');
    $('results').replaceWith(empty.cloneNode(true));
    document.querySelector('#sidebar [aria-current]')?.removeAttribute('aria-current');
    link.setAttribute('aria-current', 'page');
    example.value = link.dataset.example;
    source.defaultValue = source.value = link.querySelector('template').content.textContent;
    source.setSelectionRange(0, 0);
    source.scrollTo(0, 0);
    document.querySelector('.filename').lastChild.textContent = link.dataset.file + '.cql';
    if (matchMedia('(max-width: 760px)').matches) document.body.classList.remove('toggled');
    paint();
  }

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
  $('toggle').onclick = () => document.body.classList.toggle('toggled');
  $('guide-button').onclick = () => $('guide').showModal();
  document.addEventListener('keydown', e => {
    if (e.key === 'Enter' && e.target.type === 'search') e.preventDefault();
    if (e.key === 'Escape' && matchMedia('(max-width: 760px)').matches) document.body.classList.remove('toggled');
  });
  document.querySelector('main').addEventListener('click', () => {
    if (matchMedia('(max-width: 760px)').matches) document.body.classList.remove('toggled');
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
  window.addEventListener('DOMContentLoaded', openBenchmark);
}

// Generations are rendered by the server. This only chooses which one to request.
function startPlayer() {
  const last = document.querySelectorAll('.event').length - 1;
  const current = () => Number(document.querySelector('.event[aria-current]').dataset.generation);
  let wanted = current(), playing = false, timer;
  function setPlaying(on) {
    playing = on;
    clearTimeout(timer);
    $('play').querySelector('span').textContent = on ? 'Pause' : 'Play';
    $('play').querySelector('use').setAttribute('href', '/assets/icons.svg#' + (on ? 'pause' : 'play'));
  }
  function select(generation) {
    const link = $('event-' + generation);
    wanted = generation;
    if (document.activeElement.matches('.event')) link.focus({preventScroll: true});
    link.click();
  }
  $('play').onclick = () => {
    setPlaying(!playing);
    if (playing) select(wanted === last ? 0 : wanted + 1);
  };
  $('restart').onclick = () => { setPlaying(true); select(0); };
  $('generation').addEventListener('click', e => {
    const link = e.target.closest('.event');
    if (!link || !e.isTrusted) return;
    setPlaying(false);
    wanted = Number(link.dataset.generation);
  });
  document.addEventListener('keydown', e => {
    const step = {ArrowLeft: -1, ArrowRight: 1}[e.key];
    if (!step || e.ctrlKey || e.metaKey || e.altKey || e.shiftKey || e.target.closest('pre')) return;
    e.preventDefault();
    setPlaying(false);
    if (wanted + step >= 0 && wanted + step <= last) select(wanted + step);
  });
  document.addEventListener('htmx:afterSettle', () => {
    // Choices made during a request are dropped by hx-sync. Request the latest one now.
    if (current() !== wanted) return select(wanted);
    $('announce').textContent = $('event-title').textContent + '. ' + $('event-summary').textContent;
    if (!playing) return;
    if (wanted === last) setPlaying(false);
    else timer = setTimeout(() => select(wanted + 1), 2000);
  });
  for (const name of ['responseError', 'sendError', 'timeout'])
    document.addEventListener('htmx:' + name, () => { setPlaying(false); wanted = current(); });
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
    document.querySelector('#sidebar [aria-current]')?.removeAttribute('aria-current');
    paint();
  } catch {
    toast('Could not load the benchmark query.');
  }
}

if (source) startEditor();
if ($('play')) startPlayer();
