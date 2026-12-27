import { SUPABASE_URL, SUPABASE_KEY } from './config.js';
import { METHODS, availableMethods, defaultMethod, readResult } from './methods.js';
import { guidance } from './guidance.js';
import { THEMES, applyTheme } from './themes.js';
import { installSection } from './install.js';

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
const adminLink = (admin) => `#/a/${encodeURIComponent(admin)}`;
const ballotsLink = (admin) => `${adminLink(admin)}/ballots`;
const plural = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`;

function show(title, ...nodes) {
  document.title = title ? `${title} | Flex Vote` : 'Flex Vote';
  app.replaceChildren(...nodes.filter(Boolean));
}

function themeField(current, onchange, help) {
  const pick = h('select', { id: 'theme', 'aria-describedby': 'theme-help', onchange: () => onchange(pick.value) },
    Object.entries(THEMES).map(([value, t]) => h('option', { value, selected: value === current }, t.name)));
  const note = h('p', { id: 'theme-help', class: 'help' }, help);
  return { pick, note, box: h('div', { class: 'field' }, h('label', { for: 'theme' }, 'Theme'), pick, note) };
}

function showError(message, retry) {
  show('Problem', h('h1', {}, 'That didn’t work'), h('p', { role: 'alert' }, message),
    retry && h('button', { class: 'main', onclick: retry }, 'Try again'));
}

// ---------- home ----------

function home() {
  applyTheme('standard');
  const input = h('input', { id: 'code', type: 'text', autocomplete: 'off', autocapitalize: 'none', spellcheck: 'false', required: true });
  const submit = (e) => {
    e.preventDefault();
    const raw = input.value.trim();
    const fromLink = raw.match(/#\/([pa])\/([^/?#\s]+)/);
    if (!raw) return;
    let code = raw;
    if (fromLink) { try { code = decodeURIComponent(fromLink[2]); } catch { code = fromLink[2]; } }
    location.hash = fromLink?.[1] === 'a' ? adminLink(code) : voteLink(code);
  };
  show('', h('h1', {}, 'Settle it with a vote'),
    h('p', {}, 'Open the link your friend sent, or enter the share code here.'),
    h('form', { onsubmit: submit, class: 'stack' },
      h('label', { for: 'code' }, 'Share code or link'), input,
      h('button', { class: 'main' }, 'Open poll')),
    h('h2', {}, 'Start your own'),
    h('p', {}, 'Add some options, then send your friends the link.'),
    h('a', { class: 'main', href: '#/new' }, 'Make a poll'),
    myPolls().length > 0 && h('section', {}, h('h2', {}, 'Polls you made on this device'),
      h('ul', { class: 'mine' }, myPolls().map((p) => h('li', {}, h('a', { href: adminLink(p.admin) }, p.title))))),
    installSection(h));
}

// ---------- making a poll ----------

const myPolls = () => { const list = store.get('mine'); return Array.isArray(list) ? list : []; };
const forgetPoll = (admin) => store.set('mine', myPolls().filter((p) => p.admin !== admin));

function newPage() {
  applyTheme('standard');
  const theme = themeField('standard', applyTheme, 'How the poll looks to everyone. This page shows a preview, and you can change it later.');
  const title = h('input', { id: 'title', type: 'text', maxlength: '120', required: true, autocomplete: 'off' });
  const about = h('textarea', { id: 'about', rows: '2', maxlength: '1000' });
  const options = h('textarea', { id: 'options', rows: '6', required: true, 'aria-describedby': 'options-help', oninput: refresh });
  const helpText = h('p', { id: 'options-help', class: 'help' });
  const seats = h('input', { id: 'seats', type: 'number', inputmode: 'numeric', min: '2', max: '49', value: '2' });
  const seatsRow = h('div', { class: 'field' }, h('label', { for: 'seats' }, 'Number of winners'), seats);
  const depth = h('input', { id: 'depth', type: 'number', inputmode: 'numeric', min: '2', max: '50', 'aria-describedby': 'depth-help', oninput: drawLeast });
  const least = h('select', { id: 'least', 'aria-describedby': 'least-help', onchange: () => { wantedLeast = Number(least.value); } });
  let wantedLeast = 2;
  const method = h('select', { id: 'method', 'aria-describedby': 'method-help', onchange: explain });
  const how = h('p', { id: 'method-help', class: 'help' });
  const depthHelp = h('p', { id: 'depth-help', class: 'help' });
  const leastHelp = h('p', { id: 'least-help', class: 'help' });
  const error = h('p', { class: 'error', role: 'alert' });
  const send = h('button', { class: 'main' }, 'Create poll');
  const kinds = [['SW', 'One winner'], ['MW', 'Several winners'], ['SO', 'Just a ranking']].map(([value, label], i) =>
    h('label', { class: 'choice' }, h('input', { type: 'radio', name: 'kind', value, checked: i === 0, onchange: pickKind }), label));
  const kind = () => form.querySelector('[name=kind]:checked').value;
  const lines = () => options.value.split('\n').map((x) => x.trim()).filter(Boolean);

  function refresh() {
    const n = lines().length;
    helpText.textContent = `Put each option on its own line.${n ? ` ${plural(n, 'option')} so far.` : ''}`;
    drawLeast();
  }
  // Offer 2 up to the most a person can rank, or up to every option if that is blank.
  function drawLeast() {
    const n = lines().length;
    const top = Math.max(2, Math.min(Number(depth.value) || n, n));
    const chosen = Math.min(wantedLeast, top);
    least.replaceChildren(...Array.from({ length: top - 1 }, (_, i) => h('option', { value: i + 2, selected: i + 2 === chosen }, String(i + 2))));
  }
  function explain() {
    const tips = guidance(method.value);
    how.textContent = tips.about || METHODS[method.value].how;
    depthHelp.textContent = tips.max;
    leastHelp.textContent = tips.min;
  }
  function pickKind() {
    const k = kind();
    seatsRow.hidden = k !== 'MW';
    seats.disabled = k !== 'MW';
    method.replaceChildren(...Object.keys(METHODS).filter((c) => c.startsWith(k)).map((c) => h('option', { value: c }, METHODS[c].name)));
    explain();
  }

  async function submit(e) {
    e.preventDefault();
    if (send.disabled) return;
    error.textContent = '';
    send.disabled = true;
    send.textContent = 'Creating…';
    try {
      const made = await rpc('create_poll', {
        p_title: title.value, p_description: about.value, p_options: lines(), p_typekey: method.value,
        p_seat_count: kind() === 'MW' ? Number(seats.value) : null,
        p_max_depth: depth.value ? Number(depth.value) : null,
        p_min_depth: Number(least.value),
        p_theme: theme.pick.value,
      });
      store.set('mine', [{ title: title.value.trim(), admin: made.admin_code }, ...myPolls()]);
      // Replace this page in the history, so Back doesn't return to a filled-in form.
      location.replace(adminLink(made.admin_code));
    } catch (err) {
      error.textContent = err.message;
      send.disabled = false;
      send.textContent = 'Create poll';
    }
  }

  const form = h('form', { onsubmit: submit },
    h('div', { class: 'field' }, h('label', { for: 'title' }, 'What are you deciding?'), title),
    h('div', { class: 'field' }, h('label', { for: 'about' }, 'Description (optional)'), about),
    h('div', { class: 'field' }, h('label', { for: 'options' }, 'Options'), options, helpText),
    h('fieldset', { class: 'field' }, h('legend', {}, 'Result'), kinds),
    seatsRow,
    h('div', { class: 'field' }, h('label', { for: 'method' }, 'Counting method'), method, how),
    h('div', { class: 'field' }, h('label', { for: 'depth' }, 'Most options a person can rank (optional)'), depth, depthHelp),
    h('div', { class: 'field' }, h('label', { for: 'least' }, 'Minimum options a person must rank'), least, leastHelp),
    theme.box,
    error, send);
  show('Make a poll', h('h1', {}, 'Make a poll'), form);
  pickKind();
  refresh();
}

// ---------- managing a poll ----------

const fullLink = (hash) => new URL(hash, location.href).href;

function linkBox(id, label, url, help) {
  const field = h('input', { id, type: 'text', readonly: true, 'aria-describedby': `${id}-help`, onfocus: () => field.select() });
  field.value = url;
  const button = h('button', { type: 'button', class: 'main', 'aria-label': `Copy ${label.toLowerCase()}`, onclick: copy }, 'Copy');
  async function copy() {
    try {
      await navigator.clipboard.writeText(url);
      button.textContent = 'Copied';
      announce(`${label} copied`);
      setTimeout(() => { button.textContent = 'Copy'; }, 2000);
    } catch {
      field.focus();
      announce('Copying is blocked. The link is selected, so you can copy it yourself.');
    }
  }
  return h('div', { class: 'field' }, h('label', { for: id }, label), h('div', { class: 'copy' }, field, button), h('p', { id: `${id}-help`, class: 'help' }, help));
}

function managePage(poll, admin) {
  const error = h('p', { class: 'error', role: 'alert' });
  const buttons = h('div', { class: 'actions' });
  const theme = themeField(poll.theme, saveTheme, 'How the poll looks to everyone. Changes save right away.');

  async function saveTheme(next) {
    applyTheme(next);
    theme.pick.disabled = true;
    theme.note.textContent = 'Saving…';
    try {
      await rpc('set_poll_theme', { p_admin_token: admin, p_theme: next });
      poll.theme = next;
      theme.note.textContent = `Saved. Everyone now sees ${THEMES[next].name}.`;
      announce('Theme saved');
    } catch (err) {
      applyTheme(poll.theme);
      theme.pick.value = poll.theme;
      theme.note.textContent = `The theme wasn’t changed. ${err.message}`;
      announce(theme.note.textContent);
    }
    theme.pick.disabled = false;
    theme.pick.focus({ preventScroll: true });
  }

  async function toggle(e) {
    e.target.disabled = true;
    error.textContent = '';
    try {
      const next = await rpc('set_poll_open', { p_admin_token: admin, p_open: !poll.is_open });
      managePage(next, admin);
      announce(next.is_open ? 'Voting is open' : 'Voting is closed');
      app.focus();
    } catch (err) { error.textContent = err.message; e.target.disabled = false; }
  }

  function askDelete() {
    const keep = h('button', { type: 'button', class: 'plain', onclick: () => { drawButtons(); buttons.querySelector('.danger').focus(); } }, 'Keep poll');
    buttons.replaceChildren(
      h('p', { class: 'ask' }, `Delete “${poll.title}” and its ${plural(poll.ballots, 'ballot')}? This can’t be undone.`),
      h('button', { type: 'button', class: 'main red', onclick: remove }, 'Delete poll'), keep);
    keep.focus();
  }

  async function remove(e) {
    e.target.disabled = true;
    error.textContent = '';
    try {
      await rpc('delete_poll', { p_admin_token: admin });
      forgetPoll(admin);
      applyTheme('standard');
      show('Poll deleted', h('h1', {}, 'Poll deleted'), h('p', {}, `“${poll.title}” and its ballots are gone.`), h('a', { class: 'main', href: '#/' }, 'Go to start'));
      app.focus();
    } catch (err) { error.textContent = err.message; e.target.disabled = false; }
  }

  function drawButtons() {
    buttons.replaceChildren(
      h('button', { type: 'button', class: 'main', onclick: toggle }, poll.is_open ? 'Close voting' : 'Reopen voting'),
      h('a', { class: 'plain', href: ballotsLink(admin) }, 'See ballots'),
      h('a', { class: 'plain', href: resultsLink(poll.share_code) }, 'See results'),
      h('a', { class: 'plain', href: voteLink(poll.share_code) }, 'Go to ballot'),
      h('button', { type: 'button', class: 'plain danger', onclick: askDelete }, 'Delete poll'));
  }

  show(`Manage: ${poll.title}`, h('h1', {}, poll.title),
    h('p', {}, `Voting is ${poll.is_open ? 'open' : 'closed'}. ${plural(poll.ballots, 'ballot')} so far.`),
    linkBox('share', 'Voting link', fullLink(voteLink(poll.share_code)), 'Send this one to everyone who should vote.'),
    linkBox('admin', 'Admin link', fullLink(adminLink(admin)), 'Save this one and keep it private. Anyone who has it can see and delete ballots, and close or delete the poll. It can’t be replaced if you lose it.'),
    theme.box, buttons, error);
  drawButtons();
}

function ballotsPage(data, admin) {
  const { title, ballots } = data;
  const when = new Intl.DateTimeFormat(undefined, { dateStyle: 'medium', timeStyle: 'short' });

  function card(ballot) {
    const who = ballot.name || 'No name';
    const error = h('p', { class: 'error', role: 'alert' });
    const buttons = h('div', { class: 'actions' });

    function drawButton() {
      buttons.replaceChildren(h('button', { type: 'button', class: 'plain danger', 'aria-label': `Delete ballot from ${who}`, onclick: ask }, 'Delete ballot'));
    }
    function ask() {
      const keep = h('button', { type: 'button', class: 'plain', onclick: () => { drawButton(); buttons.querySelector('button').focus(); } }, 'Keep ballot');
      buttons.replaceChildren(
        h('p', { class: 'ask' }, `Delete this ballot from ${ballot.name || 'a voter with no name'}? This can’t be undone.`),
        h('button', { type: 'button', class: 'main red', onclick: remove }, 'Delete ballot'), keep);
      keep.focus();
    }
    async function remove(e) {
      e.target.disabled = true;
      error.textContent = '';
      try {
        await rpc('delete_ballot', { p_admin_token: admin, p_ballot_id: ballot.id });
        const row = buttons.closest('li');
        ballots.splice(ballots.indexOf(ballot), 1);
        row.remove();
        drawCount();
        announce(`Ballot from ${who} deleted`);
        app.focus({ preventScroll: true });
      } catch (err) { error.textContent = err.message; e.target.disabled = false; }
    }

    drawButton();
    return h('li', {}, h('details', {},
      h('summary', {}, h('span', { class: 'who' }, who), h('small', {}, when.format(new Date(ballot.submitted_at)))),
      h('ol', { class: 'ranked' }, ballot.ranking.map((label) => h('li', {}, label))),
      buttons, error));
  }

  const count = h('p', {});
  function drawCount() {
    count.textContent = ballots.length ? `${plural(ballots.length, 'ballot')}, oldest first. Open one to see its ranking.` : 'No ballots yet.';
  }
  drawCount();
  show(`Ballots: ${title}`, h('h1', {}, 'Ballots'), h('p', {}, title), count,
    h('ul', { class: 'ballots' }, ballots.map(card)),
    h('a', { class: 'plain', href: adminLink(admin) }, 'Back to managing this poll'));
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
  const min = Math.min(poll.min_depth || 1, max);

  const name = h('input', { id: 'name', type: 'text', maxlength: '80', autocomplete: 'name', 'aria-describedby': 'name-help', oninput: save });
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
    const short = min - ranking.length;
    count.textContent = `${ranking.length} of ${max} ranked.${short > 0 && min > 1 ? ` Rank at least ${short} more to submit.` : short <= 0 && ranking.length < max ? ' You can stop whenever you like.' : ''}`;
    send.disabled = short > 0;
  }

  async function submit(e) {
    e.preventDefault();
    if (ranking.length < min || send.disabled) return;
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
    h('p', {}, instructions(min, max, poll.options.length)),
    h('form', { onsubmit: submit },
      h('section', { class: 'paper' }, h('h2', {}, 'Your ballot'), picks, count),
      poolTitle, pool,
      h('div', { class: 'stack' }, h('label', { for: 'name' }, 'Your name (optional)'), name,
        h('p', { id: 'name-help', class: 'help' }, 'Whoever runs this poll can see your ballot and the name on it.'), error, send)));
  draw();
}

function instructions(min, max, total) {
  if (min === total) return `Rank all ${total} options, best first.`;
  if (min === max) return `Rank ${max} of the ${total} options, best first.`;
  if (min > 1) return `Rank ${min} to ${max} of the ${total} options, best first.`;
  return max < total ? `Rank up to ${max} of the ${total} options, best first.` : 'Rank the options, best first.';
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

// ---------- routing: #/  #/new  #/p/CODE  #/p/CODE/results  #/a/ADMIN  #/a/ADMIN/ballots ----------

let visit = 0;
async function route() {
  const mine = ++visit;
  const isCurrent = () => mine === visit;
  if (location.hash === '#/new') return newPage();
  const match = location.hash.match(/^#\/([pa])\/([^/]+)(\/results|\/ballots)?\/?$/);
  if (!match) return home();
  let code;
  try { code = decodeURIComponent(match[2]); } catch { code = match[2]; }
  show('', h('p', {}, 'Loading…'));
  try {
    if (match[1] === 'a') {
      const list = match[3] === '/ballots';
      const managed = await rpc(list ? 'get_admin_ballots' : 'get_admin_poll', { p_admin_token: code });
      if (!isCurrent()) return;
      applyTheme(managed?.theme);
      if (managed) return list ? ballotsPage(managed, code) : managePage(managed, code);
      forgetPoll(code);
      return show('Poll not found', h('h1', {}, 'Poll not found'), h('p', {}, 'This admin link is wrong, or the poll was deleted.'), h('a', { class: 'main', href: '#/' }, 'Go to start'));
    }
    const poll = await rpc('get_poll', { p_access_token: code });
    if (!isCurrent()) return;
    applyTheme(poll?.theme);
    if (!poll) {
      return show('Poll not found', h('h1', {}, 'Poll not found'), h('p', {}, 'Check the link or share code, then try again.'), h('a', { class: 'main', href: '#/' }, 'Enter a code'));
    }
    if (match[3] === '/results') await resultsPage(poll, code, isCurrent);
    else votePage(poll, code);
  } catch (err) {
    if (isCurrent()) showError(err.message, route);
  }
}
window.addEventListener('hashchange', async () => { await route(); window.scrollTo(0, 0); app.focus({ preventScroll: true }); });
route();
