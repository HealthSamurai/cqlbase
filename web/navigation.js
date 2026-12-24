// Keep the query in this tab when visiting another section. Never put CQL in a URL.
(() => {
  const nav = document.querySelector('#sidebar nav');
  const query = nav.querySelector('a[href="/"]');
  if (query.hasAttribute('aria-current')) {
    nav.addEventListener('click', event => {
      const link = event.target.closest('a');
      if (!link || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      if (link === query) return event.preventDefault();
      const editor = document.getElementById('source');
      try {
        sessionStorage.setItem('cqlbase.search', location.search);
        if (editor.value === editor.defaultValue) sessionStorage.removeItem('cqlbase.draft');
        else sessionStorage.setItem('cqlbase.draft', editor.value);
      } catch { /* Navigation still works when browser storage is disabled. */ }
    });
  } else {
    try {
      const search = sessionStorage.getItem('cqlbase.search');
      if (search !== null) {
        query.search = search;
        query.hash = 'resume';
      }
    } catch { /* Use the default query link. */ }
  }
})();
