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
  $('pending').textContent = source.value.trim() === $('filters')?.elements.source.value.trim() ? '' : 'Edited';
  sync();
}
function sync() {
  $('highlight').scrollTo(source.scrollLeft, source.scrollTop);
  $('lines').scrollTop = source.scrollTop;
}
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
function toast(text) {
  $('toast').textContent = text;
  $('toast').hidden = false;
  setTimeout(() => { $('toast').hidden = true; }, 2500);
}
$('copy').onclick = async () => {
  try { await navigator.clipboard.writeText(source.value); toast('CQL copied'); }
  catch { source.select(); toast('Press Ctrl or ⌘ + C to copy'); }
};
document.addEventListener('htmx:afterSwap', e => {
  if (e.detail.target.id === 'replay-content' && !$('replay').open) $('replay').showModal();
  if (e.detail.target.id === 'person-content') $('person').showModal();
  if (e.detail.target.id === 'results') paint();
});
for (const name of ['responseError', 'sendError', 'timeout'])
  document.addEventListener('htmx:' + name, () => toast('Request failed. Please try again.'));
if (!/Mac|iPhone|iPad/.test(navigator.platform)) document.querySelector('kbd').textContent = 'Ctrl ↵';
paint();
source.parentNode.classList.add("enhanced");

// Only load a named, published query. The sandbox has its own 1,000-patient snapshot.
async function openBenchmark() {
  const params = new URLSearchParams(location.search);
  if (!params.has('bench') || !params.has('case') || !$('editor')) return;
  const original = source.value;
  try {
    const data = await (await fetch('/assets/benchmarks.json')).json();
    const query = data.cohorts[params.get('bench')]?.queries?.[params.get('case')];
    if (typeof query?.cql !== 'string' || $('editor').elements.dataset.value !== 'synthea') {
      return toast('This benchmark is unavailable in this sandbox.');
    }
    if (source.value !== original) return;
    source.defaultValue = source.value = query.cql.replace(/^library \w+ /, 'library Playground ')
      .replace('define InInitialPopulation:', 'define Result:').trim();
    document.querySelector('.filename').lastChild.textContent = 'Benchmark.cql';
    document.querySelector('#sidebar [aria-current]')?.removeAttribute('aria-current');
    paint();
    $('editor').requestSubmit();
  } catch {
    toast('Could not load the benchmark query.');
  }
}
window.addEventListener('DOMContentLoaded', openBenchmark);
