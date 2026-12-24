// The server sends only committed changes after this view's cursor.
const monitor = document.getElementById('monitor');
if (monitor) {
  const element = id => document.getElementById(id);
  const pause = element('pause');
  const status = element('stream-status');
  const rows = element('changes');
  const format = number => number.toLocaleString('en-US');
  const value = item => item === 'absent' ? '—' : String(item);
  let cursor = monitor.dataset.cursor;
  let patients = Number(element('patients').textContent.replaceAll(',', ''));
  let paused = false;
  let timer;
  let pending = false;

  function append(batch) {
    element('generation').textContent = format(batch.generation);
    if (batch.matches !== null) element('matches').textContent = format(batch.matches);
    for (const [id, before, after] of batch.changes) {
      if (before === 'absent') patients++;
      if (after === 'absent') patients--;
      const row = rows.insertRow(0);
      for (const text of [format(batch.generation), id, value(before), value(after)])
        row.insertCell().textContent = text;
      if (rows.rows.length > 100) rows.deleteRow(-1);
    }
    element('patients').textContent = format(patients);
    status.textContent = rows.rows.length ? 'Showing up to 100 recent changes since you opened this query.'
      : 'Waiting for a change to a patient’s result.';
  }

  async function poll() {
    if (paused || pending) return;
    pending = true;
    try {
      const response = await fetch('/changes', {
        method: 'POST', body: new URLSearchParams({ name: monitor.dataset.name, cursor })
      });
      if (paused) return;
      if (!response.ok) throw new Error(response.status === 409
        ? 'Change history expired. Reload to subscribe again.' : 'Connection lost. Reload to reconnect.');
      const page = await response.json();
      if (paused) return;
      for (const batch of page.batches) append(batch);
      cursor = page.cursor;
      if (page.batches.length) {
        // Refresh database totals only after a commit, without running a query.
        await htmx.ajax('GET', '/', { target: '.dataset', select: '.dataset', swap: 'outerHTML' });
      }
    } catch (error) {
      element('watching').textContent = 'Disconnected';
      status.textContent = error.message;
      pause.hidden = true;
      paused = true;
    } finally {
      pending = false;
      if (!paused) timer = setTimeout(poll, 1500);
    }
  }

  pause.onclick = () => {
    paused = !paused;
    clearTimeout(timer);
    element('watching').textContent = paused ? 'Paused' : 'Watching';
    pause.textContent = paused ? 'Resume' : 'Pause';
    if (!paused) poll();
  };
  poll();
}
