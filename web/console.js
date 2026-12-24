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
  if ($('toast'))
    document.addEventListener('htmx:' + name, () => toast('Request failed. Please try again.'));

function startExamples() {
  const menu = $('examples');
  const links = [...menu.querySelectorAll('a[data-example]')];
  const initial = links[0].dataset.example;
  const empty = $('results').cloneNode(true);

  function select(link) {
    // Drop the previous response even if its query is still running.
    htmx.trigger($('editor'), 'htmx:abort');
    $('results').replaceWith(empty.cloneNode(true));
    document.querySelector('#examples [aria-current]')?.removeAttribute('aria-current');
    link.setAttribute('aria-current', 'true');
    $('definition').value = 'Result';
    source.defaultValue = source.value = link.querySelector('template').content.textContent;
    source.setSelectionRange(0, 0);
    source.scrollTo(0, 0);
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
    event.preventDefault();
    if (location.href !== link.href) history.pushState(null, '', link.href);
    select(link);
  });
  window.addEventListener('popstate', () => {
    const params = new URLSearchParams(location.search);
    const link = links.find(item => item.dataset.example === (params.get('example') || initial));
    if (!link) return location.reload();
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
  $('save')?.addEventListener('click', () => {
    if (!$('editor').reportValidity()) return;
    $('save-error').textContent = '';
    $('save-dialog').showModal();
  });
}

$('guide-button').onclick = () => $('guide').showModal();
if (source) startEditor();
