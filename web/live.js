// HTMX handles edits and refreshes. The editor overlay never parses or rewrites JSON.
function startJsonEditor() {
  const box = document.getElementById('resource-json');
  if (!box || box.parentNode.classList.contains('enhanced')) return;
  const draft = document.getElementById('json-draft');
  if (draft) box.value = draft.content.textContent;
  const dialog = document.getElementById('watch-dialog');
  const expression = document.getElementById('expression');
  document.getElementById('edit-query').onclick = () => {
    expression.value = document.querySelector('.live-expression').textContent;
    document.getElementById('watch-error')?.remove();
    expression.removeAttribute('aria-invalid');
    dialog.showModal();
    expression.focus();
  };
  document.getElementById('watch-examples').onchange = event => {
    if (event.target.value) expression.value = event.target.value;
    event.target.value = '';
    expression.focus();
  };
  if (document.getElementById('watch-error')) dialog.showModal();
  const mirror = document.getElementById('json-paint');
  const gutter = document.getElementById('json-lines');
  const syncScroll = () => {
    mirror.scrollTo(box.scrollLeft, box.scrollTop);
    gutter.scrollTop = box.scrollTop;
  };
  function paintJson() {
    const tokens = /("(?:\\.|[^"\\])*"|true|false|null|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)/g;
    const parts = box.value.split(tokens);
    mirror.replaceChildren(...parts.map((text, i) => {
      if (!(i % 2)) return text;
      const span = document.createElement('span');
      span.textContent = text;
      span.className = text[0] !== '"' ? 'literal' : /^\s*:/.test(parts[i + 1]) ? 'type' : 'string';
      return span;
    }), '\n');
    gutter.textContent = box.value.split('\n').map((_, i) => i + 1).join('\n');
    document.getElementById('dirty').textContent = box.value === box.defaultValue ? '' : 'Edited';
    syncScroll();
  }
  box.addEventListener('input', paintJson);
  box.addEventListener('scroll', syncScroll);
  box.addEventListener('keydown', e => {
    if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
      e.preventDefault();
      box.form.requestSubmit();
    }
  });
  document.getElementById('move-test')?.addEventListener('click', () => {
    const at = box.value.indexOf('"Patient/C"');
    box.focus();
    if (at < 0) return;
    box.setRangeText('Patient/B', at + 1, at + 10, 'select');
    paintJson();
  });
  paintJson();
  box.parentNode.classList.add('enhanced');
}
document.addEventListener('DOMContentLoaded', startJsonEditor);
document.addEventListener('htmx:afterSwap', startJsonEditor);
// Keep the picker in sync with the loaded editor on a cancelled or failed GET.
document.addEventListener('htmx:confirm', event => {
  const control = event.detail.elt;
  if (!control.closest('.live-tools')) return;
  const box = document.getElementById('resource-json');
  if (box.value !== box.defaultValue && !confirm('Discard your unsaved changes?')) {
    event.preventDefault();
    if (control.matches('select')) control.value = control.querySelector('[selected]').value;
  }
});
document.addEventListener('htmx:afterRequest', event => {
  if (event.detail.successful) return;
  const select = document.querySelector('.live-tools select');
  if (select) select.value = select.querySelector('[selected]').value;
});
document.addEventListener('htmx:responseError', event => {
  const status = event.detail.xhr.status;
  const message = {
    403: 'Session expired or unavailable. Reload to start again.',
    409: 'Another tab changed the database. Copy your edits and reload.',
    413: 'Request too large. Shorten the JSON and try again.',
    503: 'The playground is busy. Please retry in a moment.'
  }[status] || 'Unable to save. Reload to check your database.';
  const intro = document.querySelector('#start-live p');
  if (intro) intro.textContent = message;
  else toast(message);
});
