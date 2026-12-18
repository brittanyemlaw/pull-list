(() => {
  const onList = Boolean(document.querySelector('.board'));
  const desktop = location.protocol === 'pull-list:';
  const layers = () => [...document.querySelectorAll('.layer')];
  const top = () => layers().pop();
  let moving = null;
  let revision = 0;

  function showError(error) {
    let banner = document.querySelector('#error');
    if (!banner) {
      banner = document.createElement('p');
      banner.id = 'error';
      banner.className = 'notice error';
      banner.setAttribute('role', 'alert');
      (top() || document.querySelector('main') || document.body).prepend(banner);
    }
    banner.textContent = error.message;
  }

  async function post(path, data) {
    revision++;
    const response = await fetch(path, { method: 'POST', body: new URLSearchParams(data) });
    if (!response.ok) throw Error(await response.text());
    return response;
  }

  if (document.querySelector('.signin[data-waiting]')) {
    setInterval(async () => {
      if (document.querySelector('details[open]')) return;
      try {
        const response = await fetch('/');
        const next = new DOMParser().parseFromString(await response.text(), 'text/html');
        if (!next.querySelector('.signin[data-waiting]')) return location.reload();
        document.querySelector('main').replaceWith(next.querySelector('main'));
      } catch (error) { showError(error); }
    }, 1800);
  }

  const updateGroups = () => {
    const rows = [...document.querySelectorAll('.board > li')];
    const query = document.querySelector('#find')?.value.trim().toLowerCase();
    const matches = new Set();
    const ancestors = [];
    if (query) {
      for (const row of rows) {
        ancestors.length = Number(row.dataset.depth);
        ancestors.push(row);
        if (!row.dataset.key) continue;
        const key = row.dataset.key.toLowerCase();
        if (key === query || key.endsWith('#' + query.replace(/^#/, '')) ||
            row.querySelector('.subject').textContent.toLowerCase().includes(query)) {
          ancestors.forEach(parent => matches.add(parent));
        }
      }
    }
    let hiddenBelow = null;
    for (const row of rows) {
      const depth = Number(row.dataset.depth);
      if (hiddenBelow !== null && depth <= hiddenBelow) hiddenBelow = null;
      row.hidden = query ? !matches.has(row) : hiddenBelow !== null;
      row.draggable = Boolean(row.dataset.key && !query);
      const toggle = row.querySelector('.disclosure');
      if (!toggle || row.hidden) continue;
      const collapsed = !query && localStorage.getItem(toggle.dataset.group) === 'closed';
      toggle.disabled = Boolean(query);
      toggle.setAttribute('aria-expanded', String(!collapsed));
      if (collapsed) hiddenBelow = depth;
    }
    if (rows.length) document.querySelector('#empty').hidden = !query || matches.size > 0;
  };
  if (onList) updateGroups();

  const swap = html => {
    const next = new DOMParser().parseFromString(html, 'text/html');
    if (!next.querySelector('.board')) return location.replace('/');
    const y = scrollY;
    const find = document.querySelector('#find');
    const focused = find === document.activeElement;
    const value = find.value;
    document.body.replaceChildren(...next.body.childNodes);
    const replacement = document.querySelector('#find');
    replacement.value = value;
    if (focused) replacement.focus({ preventScroll: true });
    updateGroups();
    scrollTo(0, y);
  };

  const fill = (layer, href, html) => {
    const page = new DOMParser().parseFromString(html, 'text/html');
    if (!page.querySelector('main.item')) return false;
    const y = layer.scrollTop;
    layer.replaceChildren(...page.body.querySelectorAll('header, main'));
    layer.dataset.href = href;
    layer.scrollTop = y;
    return true;
  };

  setInterval(async () => {
    const layer = top();
    if (!layer || document.hidden || !layer.querySelector('main[data-poll]')) return;
    const typing = [...layer.querySelectorAll('textarea')].some(t => t.value || t === document.activeElement);
    if (typing || layer.style.transform) return;
    try {
      const response = await fetch(layer.dataset.href, { credentials: 'same-origin' });
      if (response.ok) fill(layer, layer.dataset.href, await response.text());
    } catch (error) { showError(error); }
  }, 3000);

  const open = async href => {
    try {
      const response = await fetch(href, { credentials: 'same-origin' });
      const page = new DOMParser().parseFromString(await response.text(), 'text/html');
      if (!page.querySelector('main.item')) return location.assign(href);
      const layer = document.createElement('div');
      layer.className = 'layer';
      layer.dataset.href = href;
      layer.append(...page.body.querySelectorAll('header, main'));
      layer.style.transform = 'translateX(100%)';
      document.body.append(layer);
      layer.getBoundingClientRect();
      layer.style.transition = 'transform .22s ease-out';
      layer.style.transform = '';
    } catch (error) {
      location.assign(href);
    }
  };

  const close = layer => {
    layer.style.transition = 'transform .2s ease-in';
    layer.style.transform = 'translateX(100%)';
    setTimeout(() => {
      layer.remove();
    }, 190);
  };

  async function board(action, fields = {}) {
    try {
      const response = await post('/board', { action, ...fields });
      swap(await response.text());
    } catch (error) { showError(error); }
  }

  async function pickEmoji(key) {
    const dialog = document.createElement('dialog');
    dialog.className = 'picker';
    dialog.innerHTML = `<form method="dialog"><input type="search" aria-label="Find emoji" placeholder="Find emoji" autofocus>
      <button value="clear">Clear</button><button value="cancel">Close</button></form><section></section>`;
    document.body.append(dialog);
    const search = dialog.querySelector('input');
    const section = dialog.querySelector('section');
    dialog.addEventListener('close', () => {
      const value = dialog.returnValue;
      dialog.remove();
      if (value && value !== 'cancel') board('emoji', { key, emoji: value === 'clear' ? '' : value });
    });
    const load = async () => {
      const query = search.value;
      try {
        const response = await fetch('/emoji?q=' + encodeURIComponent(query));
        const groups = await response.json();
        if (search.value !== query) return;
        section.replaceChildren();
        for (const [name, ...entries] of groups) {
          const heading = document.createElement('h3');
          heading.textContent = name;
          section.append(heading);
          for (const emoji of entries) {
            const button = document.createElement('button');
            button.textContent = emoji;
            button.onclick = () => dialog.close(emoji);
            section.append(button);
          }
        }
      } catch (error) { section.textContent = error.message; }
    };
    search.oninput = load;
    dialog.showModal();
    await load();
  }

  document.addEventListener('keydown', async e => {
    if (document.querySelector('dialog[open]')) return;
    if (e.key === 'Escape') {
      if (top()) close(top());
      else if (onList) {
        document.querySelector('#find').value = '';
        updateGroups();
      } else if (document.querySelector('.item')) location.replace('/');
    }
    if (!(e.metaKey || e.ctrlKey) || !onList) return;
    const key = e.key.toLowerCase();
    if (key === 'f' && !top()) { e.preventDefault(); document.querySelector('#find').select(); }
    if (key === 'r' && !top()) { e.preventDefault(); board('refresh'); }
    if (key === 'h' && e.shiftKey && desktop) {
      e.preventDefault();
      try { swap(await (await post('/desktop/redact')).text()); }
      catch (error) { showError(error); }
    }
  });

  if (onList) {
    document.addEventListener('input', e => { if (e.target.id === 'find') updateGroups(); });
    document.addEventListener('change', e => {
      if (e.target.id === 'sort') board('sort', { mode: e.target.value });
    });
    document.addEventListener('contextmenu', e => {
      const row = e.target.closest('li[data-key]');
      if (row) { e.preventDefault(); open(row.querySelector('.more').getAttribute('href')); }
    });
    document.addEventListener('dblclick', e => {
      if (!e.target.closest('button, a')) e.target.closest('li[data-key]')?.querySelector('.title').click();
    });
    document.addEventListener('dragstart', e => {
      const row = e.target.closest('li[data-key]');
      if (!row?.draggable || e.target.closest('a')) return;
      moving = row;
      e.dataTransfer.setData('text/plain', row.dataset.key);
      e.dataTransfer.effectAllowed = 'move';
    });
    function target(e) {
      const row = e.target.closest('li[data-key]');
      return moving && row && row !== moving && row.dataset.depth === moving.dataset.depth ? row : null;
    }
    document.addEventListener('dragover', e => {
      document.querySelector('.drop')?.classList.remove('drop');
      const row = target(e);
      if (row) { e.preventDefault(); row.classList.add('drop'); }
    });
    document.addEventListener('drop', e => {
      const row = target(e);
      if (!row) return;
      e.preventDefault();
      const rect = row.getBoundingClientRect();
      board('move', { key: moving.dataset.key, target: row.dataset.key, after: e.clientY > rect.top + rect.height / 2 ? '1' : '0' });
    });
    document.addEventListener('dragend', () => {
      moving = null;
      document.querySelector('.drop')?.classList.remove('drop');
    });
    let start = null, pull = 0;
    const limit = 70;
    const bar = () => document.getElementById('ptr');
    addEventListener('touchstart', e => { if (scrollY <= 0 && !top()) start = e.touches[0].clientY; }, { passive: true });
    addEventListener('touchmove', e => {
      if (start === null) return;
      pull = Math.max(0, e.touches[0].clientY - start);
      bar().style.height = Math.min(pull / 2, limit) + 'px';
      bar().textContent = pull > limit * 2 ? 'Release to reload' : 'Pull to reload';
    }, { passive: true });
    addEventListener('touchend', () => {
      if (start === null) return;
      start = null;
      if (pull > limit * 2) {
        bar().textContent = 'Reloading…';
        board('refresh');
      } else {
        bar().style.height = '0px';
      }
      pull = 0;
    });

    setInterval(async () => {
      const blocked = () => document.hidden || top() || moving || document.querySelector('dialog[open], #find:focus, #sort:focus');
      if (blocked()) return;
      const before = revision;
      try {
        const response = await fetch('/', { credentials: 'same-origin' });
        const html = await response.text();
        if (before === revision && !blocked() && response.ok) swap(html);
      } catch (error) { showError(error); }
    }, desktop ? 4000 : 60000);
  }

  let from = null, dx = 0, dragged = null;
  addEventListener('touchstart', e => {
    const x = e.touches[0].clientX;
    dragged = x < 28 ? top() : null;
    from = dragged ? x : null;
    dx = 0;
    if (dragged) dragged.style.transition = 'none';
  }, { passive: true });
  addEventListener('touchmove', e => {
    if (!dragged) return;
    dx = Math.max(0, e.touches[0].clientX - from);
    dragged.style.transform = `translateX(${dx}px)`;
  }, { passive: true });
  addEventListener('touchend', () => {
    if (!dragged) return;
    const layer = dragged;
    dragged = null;
    if (dx > 90) {
      close(layer);
    } else {
      layer.style.transition = 'transform .18s';
      layer.style.transform = '';
    }
  });

  document.addEventListener('click', e => {
    const row = e.target.closest('li[data-key]');
    if (e.target.closest('#refresh')) return board('refresh');
    if (row && e.target.closest('.work')) return board('working', { key: row.dataset.key });
    if (row && e.target.closest('.pick')) return pickEmoji(row.dataset.key);
    if (row && e.target.closest('.title')) post('/board', { key: row.dataset.key, action: 'seen' }).catch(showError);
    const copy = e.target.closest('[data-copy]');
    if (copy) navigator.clipboard.writeText(copy.dataset.copy).then(() => { copy.textContent = 'Copied'; }).catch(showError);
    const toggle = e.target.closest('button.disclosure');
    if (toggle) {
      if (toggle.getAttribute('aria-expanded') === 'true') localStorage.setItem(toggle.dataset.group, 'closed');
      else localStorage.removeItem(toggle.dataset.group);
      updateGroups();
      return;
    }
    const back = e.target.closest('a.back');
    if (back) {
      e.preventDefault();
      const layer = back.closest('.layer');
      if (layer) close(layer); else location.replace('/');
      return;
    }
    const link = e.target.closest('a[href^="/item"], a[href^="/actions"]');
    if (link && onList) { e.preventDefault(); open(link.getAttribute('href')); }
  });

  document.addEventListener('submit', async e => {
    const form = e.target;
    if (!form.matches('form.act, header form, .signin form')) return;
    e.preventDefault();
    if (form.getAttribute('action') === '/desktop/cancel-build' &&
        !confirm('Stop the local build and clear its status? For a cloud build, cancel it on the task page that opens.')) return;
    const data = new FormData(form);
    if (e.submitter && e.submitter.name) data.set(e.submitter.name, e.submitter.value);
    const button = e.submitter || form.querySelector('button');
    if (button) button.disabled = true;
    try {
      const response = await post(form.getAttribute('action'), data);
      const url = new URL(response.url);
      if (url.pathname === '/pair') return location.assign(url);
      const html = await response.text();
      const layer = form.closest('.layer');
      if (layer && url.pathname !== '/' && fill(layer, url.pathname + url.search, html)) return;
      if (!onList) return location.replace(response.url);
      swap(html);
    } catch (error) {
      if (button) button.disabled = false;
      showError(error);
    }
  });
})();
