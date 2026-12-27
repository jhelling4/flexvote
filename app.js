import { SUPABASE_URL, SUPABASE_KEY } from './config.js';
import { METHODS, availableMethods, defaultMethod, readResult } from './methods.js';

const app = document.getElementById('app');
const announce = (text) => { document.getElementById('announce').textContent = text; };

// ---------- helpers ----------

// Build an element. Text always goes in as text, never as HTML.
function h(tag, props = {}, ...kids) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (v == null || v === false) continue;
    if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
    else if (k === 'class') el.className = v;
    else el.setAttribute(k, v === true ? '' : v);
  }
  el.append(...kids.flat().filter((c) => c != null && c !== false));
  return el;
}

const store = {
  get(key) { try { return JSON.parse(localStorage.getItem(`flexvote:${key}`)); } catch { return null; } },
  set(key, value) { try { localStorage.setItem(`flexvote:${key}`, JSON.stringify(value)); } catch { /* private mode */ } },
  remove(key) { try { localStorage.removeItem(`flexvote:${key}`); } catch { /* private mode */ } },
};

async function rpc(name, args) {
  let res;
  try {
    res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${name}`, {
      method: 'POST',
      headers: { apikey: SUPABASE_KEY, 'Content-Type': 'application/json' },
      body: JSON.stringify(args),
    });
  } catch {
    throw new Error('Can’t reach the voting server. Check your connection and try again.');
  }
  const body = await res.json().catch(() => null);
  if (res.ok) return body;
  // P0001 marks messages the database functions wrote for voters.
  if (body?.code === 'P0001') throw new Error(body.message);
  console.error(name, res.status, body);
  throw new Error('The voting server had a problem. Try again in a minute.');
}

const voteLink = (code) => `#/p/${encodeURIComponent(code)}`;
const resultsLink = (code) => `${voteLink(code)}/results`;
const plural = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`;

function show(title, ...nodes) {
  document.title = title ? `${title} | Flex Vote` : 'Flex Vote';
  app.replaceChildren(...nodes.filter(Boolean));
}

function showError(message, retry) {
  show('Problem', h('h1', {}, 'That didn’t work'), h('p', { role: 'alert' }, message),
    retry && h('button', { class: 'main', onclick: retry }, 'Try again'));
}

// ---------- home ----------

function home() {
  const input = h('input', { id: 'code', type: 'text', autocomplete: 'off', autocapitalize: 'none', spellcheck: 'false', required: true });
  const submit = (e) => {
    e.preventDefault();
    const raw = input.value.trim();
    const fromLink = raw.match(/#\/p\/([^/?#\s]+)/);
    if (!raw) return;
    let code = raw;
    if (fromLink) { try { code = decodeURIComponent(fromLink[1]); } catch { code = fromLink[1]; } }
    location.hash = voteLink(code);
  };
  show('', h('h1', {}, 'Settle it with a vote'),
    h('p', {}, 'Open the link your friend sent, or enter the share code here.'),
    h('form', { onsubmit: submit, class: 'stack' },
      h('label', { for: 'code' }, 'Share code or link'), input,
      h('button', { class: 'main' }, 'Open poll')));
}

// ---------- voting ----------

function votePage(poll, code) {
  if (!poll.is_open) {
    return show(poll.title, h('h1', {}, poll.title), h('p', {}, 'Voting has closed.'),
      h('a', { class: 'main', href: resultsLink(code) }, 'See results'));
  }
  if (store.get(`voted:${poll.id}`)) return votedPage(poll, code);

  const byId = new Map(poll.options.map((o) => [o.id, o]));
  const draftKey = `draft:${poll.id}`;
  const draft = store.get(draftKey) || {};
  let ranking = (Array.isArray(draft.ranking) ? draft.ranking : []).filter((id) => byId.has(id)).slice(0, poll.max_depth);
  const max = Math.min(poll.max_depth, poll.options.length);

  const name = h('input', { id: 'name', type: 'text', maxlength: '80', autocomplete: 'name', oninput: save });
  name.value = draft.name || '';
  const picks = h('ol', { class: 'ballot' });
  const pool = h('ul', { class: 'pool' });
  const poolTitle = h('h2', {});
  const count = h('p', { class: 'count' });
  const error = h('p', { class: 'error', role: 'alert' });
  const send = h('button', { class: 'main' }, 'Submit ballot');

  function save() { store.set(draftKey, { ranking, name: name.value }); }

  function change(next, message, focusKey) {
    ranking = next;
    save();
    draw();
    announce(message);
    const target = focusKey && [...app.querySelectorAll('[data-key]')].find((b) => b.dataset.key === focusKey && !b.disabled);
    (target || app.querySelector('.pool button:not(:disabled)') || send).focus({ preventScroll: true });
  }

  function move(i, by) {
    const next = [...ranking];
    [next[i], next[i + by]] = [next[i + by], next[i]];
    const at = i + by;
    const id = ranking[i];
    const dir = by < 0 ? 'up' : 'down';
    const atEnd = by < 0 ? at === 0 : at === next.length - 1;
    change(next, `${byId.get(id).label} is now number ${at + 1}`, `${atEnd ? (by < 0 ? 'down' : 'up') : dir}:${id}`);
  }

  function draw() {
    picks.replaceChildren(...ranking.map((id, i) => {
      const { label } = byId.get(id);
      return h('li', {},
        h('span', { class: 'num', 'aria-hidden': 'true' }, String(i + 1)),
        h('span', { class: 'label' }, label),
        h('span', { class: 'tools' },
          h('button', { type: 'button', 'data-key': `up:${id}`, disabled: i === 0, 'aria-label': `Move ${label} up`, onclick: () => move(i, -1) }, '↑'),
          h('button', { type: 'button', 'data-key': `down:${id}`, disabled: i === ranking.length - 1, 'aria-label': `Move ${label} down`, onclick: () => move(i, 1) }, '↓'),
          h('button', { type: 'button', 'aria-label': `Remove ${label}`, onclick: () => change(ranking.filter((x) => x !== id), `${label} removed`, `add:${id}`) }, '×')));
    }));
    if (!ranking.length) picks.append(h('li', { class: 'empty' }, 'Tap your favorite below to put it first.'));

    const left = poll.options.filter((o) => !ranking.includes(o.id));
    const full = ranking.length >= max;
    poolTitle.textContent = !left.length ? 'Everything is ranked' : full ? 'Your ballot is full' : ranking.length ? 'What’s next?' : 'Pick your favorite';
    pool.replaceChildren(...left.map((o) => h('li', {},
      h('button', { type: 'button', 'data-key': `add:${o.id}`, disabled: full, onclick: () => change([...ranking, o.id], `${o.label} is number ${ranking.length + 1}`) }, o.label))));
    count.textContent = `${ranking.length} of ${max} ranked.${ranking.length < max ? ' You can stop whenever you like.' : ''}`;
    send.disabled = !ranking.length;
  }

  async function submit(e) {
    e.preventDefault();
    if (!ranking.length || send.disabled) return;
    error.textContent = '';
    send.disabled = true;
    send.textContent = 'Submitting…';
    try {
      await rpc('submit_ballot', { p_access_token: code, p_voter_name: name.value, p_ranking: ranking });
      store.set(`voted:${poll.id}`, true);
      store.remove(draftKey);
      votedPage(poll, code, true);
      app.focus();
    } catch (err) {
      error.textContent = err.message;
      send.disabled = false;
      send.textContent = 'Submit ballot';
    }
  }

  show(poll.title, h('h1', {}, poll.title),
    poll.description && h('p', {}, poll.description),
    h('p', {}, max < poll.options.length ? `Rank up to ${max} of the ${poll.options.length} options, best first.` : 'Rank the options, best first.'),
    h('form', { onsubmit: submit },
      h('section', { class: 'paper' }, h('h2', {}, 'Your ballot'), picks, count),
      poolTitle, pool,
      h('div', { class: 'stack' }, h('label', { for: 'name' }, 'Your name (optional)'), name, error, send)));
  draw();
}

function votedPage(poll, code, fresh) {
  show(poll.title, h('h1', {}, fresh ? 'Ballot submitted' : 'You’ve already voted'),
    h('p', {}, fresh ? `Your vote in “${poll.title}” is in.` : `This device has voted in “${poll.title}”.`),
    h('div', { class: 'actions' },
      h('a', { class: 'main', href: resultsLink(code) }, 'See results'),
      h('button', { class: 'plain', onclick: () => { store.remove(`voted:${poll.id}`); votePage(poll, code); app.focus(); } }, 'Let someone else vote on this device')));
}

// ---------- results ----------

function rosette(text) {
  return h('span', { class: 'rosette', 'aria-hidden': 'true' }, h('span', {}, text));
}

async function resultsPage(poll, code, isCurrent) {
  const own = defaultMethod(poll);
  const body = h('div', { class: 'result', 'aria-busy': 'true' }, h('p', {}, 'Counting…'));
  const status = h('p', {});
  const how = h('p', {});
  const group = (label, prefix) => {
    const codes = availableMethods(poll).filter((k) => k.startsWith(prefix));
    return codes.length ? h('optgroup', { label }, codes.map((k) => h('option', { value: k, selected: k === own }, METHODS[k].name + (k === poll.typekey ? ' (this poll)' : '')))) : null;
  };
  const pick = h('select', { id: 'method', onchange: () => count() },
    group('One winner', 'SW'), group(plural(poll.seat_count, 'winner'), 'MW'), group('Ranking only', 'SO'));
  let run = 0;

  async function count() {
    const mine = ++run;
    const k = pick.value;
    how.textContent = METHODS[k].how;
    body.setAttribute('aria-busy', 'true');
    try {
      // Every ballot has exactly one first choice, so those add up to the turnout.
      const [rows, borda] = await Promise.all([
        rpc(`tally_${k.toLowerCase()}`, { p_poll_id: poll.id }),
        rpc('tally_swbo', { p_poll_id: poll.id }),
      ]);
      if (mine !== run || !isCurrent()) return;
      const ballots = borda.reduce((sum, r) => sum + Number(r.first_votes), 0);
      status.textContent = `${plural(ballots, 'ballot')} counted. ${poll.is_open ? 'Voting is still open, so this can change.' : 'Voting has closed.'}`;
      body.replaceChildren(...(ballots ? drawResult(k, rows) : [h('p', {}, 'No votes yet. Results appear here after the first ballot.')]));
    } catch (err) {
      if (mine !== run || !isCurrent()) return;
      body.replaceChildren(h('p', { role: 'alert', class: 'error' }, err.message), h('button', { class: 'plain', onclick: count }, 'Try again'));
    }
    body.removeAttribute('aria-busy');
  }

  show(`Results: ${poll.title}`, h('h1', {}, poll.title), status, body,
    h('section', { class: 'method' }, h('label', { for: 'method' }, 'Counting method'), pick, how,
      !METHODS[poll.typekey] && h('p', {}, 'This poll’s own counting method isn’t available yet, so another one is shown.')),
    h('div', { class: 'actions' },
      h('button', { class: 'plain', onclick: () => route() }, 'Refresh results'),
      poll.is_open && h('a', { class: 'plain', href: voteLink(code) }, 'Go to ballot')));
  await count();
}

function drawResult(code, rows) {
  const { winners, others, rounds } = readResult(code, rows);
  const ranked = METHODS[code].kind === 'order';
  const line = (item) => h('li', {},
    h('span', { class: 'num' }, ranked ? String(item.place) : ''),
    h('span', { class: 'label' }, item.label, item.note && h('small', {}, item.note[0].toUpperCase() + item.note.slice(1))),
    item.value && h('span', { class: 'value' }, item.value));
  const out = [];
  if (winners.length) {
    out.push(h('h2', {}, winners.length === 1 ? 'Winner' : 'Winners'),
      h('ol', { class: `winners${winners.length === 1 ? ' solo' : ''}` }, winners.map((w, i) => h('li', {},
        rosette(String(i + 1)),
        h('span', { class: 'label' }, w.label, w.note && h('small', {}, w.note[0].toUpperCase() + w.note.slice(1))),
        w.value && h('span', { class: 'value' }, w.value)))));
  }
  if (others.length) {
    out.push(h('h2', {}, winners.length ? 'Everything else' : 'Full ranking'),
      h('ol', { class: `others${ranked ? '' : ' unnumbered'}` }, others.map(line)));
  }
  if (rounds.length > 1) {
    out.push(h('details', {}, h('summary', {}, `See all ${rounds.length} rounds`),
      rounds.map((r) => h('section', {}, h('h3', {}, `Round ${r.num}`),
        h('ul', { class: 'round' }, r.rows.map((x) => h('li', { class: x.event ? x.event.toLowerCase() : null },
          h('span', { class: 'label' }, x.label), h('span', { class: 'value' }, x.value), h('span', { class: 'event' }, x.event))))))));
  }
  return out;
}

// ---------- routing: #/  #/p/CODE  #/p/CODE/results ----------

let visit = 0;
async function route() {
  const mine = ++visit;
  const isCurrent = () => mine === visit;
  const match = location.hash.match(/^#\/p\/([^/]+)(\/results)?\/?$/);
  if (!match) return home();
  let code;
  try { code = decodeURIComponent(match[1]); } catch { code = match[1]; }
  show('', h('p', {}, 'Loading…'));
  try {
    const poll = await rpc('get_poll', { p_access_token: code });
    if (!isCurrent()) return;
    if (!poll) {
      return show('Poll not found', h('h1', {}, 'Poll not found'), h('p', {}, 'Check the link or share code, then try again.'), h('a', { class: 'main', href: '#/' }, 'Enter a code'));
    }
    if (match[2]) await resultsPage(poll, code, isCurrent);
    else votePage(poll, code);
  } catch (err) {
    if (isCurrent()) showError(err.message, route);
  }
}
window.addEventListener('hashchange', async () => { await route(); window.scrollTo(0, 0); app.focus({ preventScroll: true }); });
route();
