// One entry per counting function in the database (tally_<code>).
// kind 'order'  = the function returns a finished ranking.
// kind 'rounds' = the function returns every round of an elimination count.
const pts = (n) => `${n} ${Number(n) === 1 ? 'point' : 'points'}`;
const votes = (n) => `${+Number(n).toFixed(2)} ${Number(n) === 1 ? 'vote' : 'votes'}`;
const lasts = (n) => `${+Number(n).toFixed(2)} last-place`;

export const METHODS = {
  SWBO: { name: 'Borda', kind: 'order', field: 'borda_score', show: pts, how: 'Higher rankings earn more points. The most points wins.' },
  SWCO: { name: 'Condorcet', kind: 'order', how: 'Every option is compared head to head with every other one. The one that beats the rest wins.' },
  SWBU: { name: 'Bucklin', kind: 'order', field: 'bucklin_total', show: votes, how: 'First choices are counted, then second choices are added, and so on until something has a majority.' },
  SWBA: { name: 'Baldwin', kind: 'rounds', field: 'borda_score', show: pts, how: 'The option with the fewest ranking points is knocked out each round until one is left.' },
  SWIT: { name: 'Instant runoff', kind: 'rounds', field: 'votes', show: votes, how: 'The option with the fewest votes is knocked out each round, and its votes move to each voter’s next choice.' },
  SWIB: { name: 'Instant runoff, Baldwin style', kind: 'rounds', field: 'borda_score', show: pts, how: 'Like instant runoff, but the option with the fewest ranking points is knocked out.' },
  SWIC: { name: 'Instant runoff, Coombs style', kind: 'rounds', field: 'lastplace', show: lasts, low: true, how: 'Like instant runoff, but the option with the most last places is knocked out.' },
  MWBO: { name: 'Borda', kind: 'order', field: 'borda_score', show: pts, how: 'Higher rankings earn more points. The top scorers win.' },
  MWCO: { name: 'Condorcet', kind: 'order', how: 'Every option is compared head to head with every other one, and the strongest ones win.' },
  MWBU: { name: 'Bucklin', kind: 'order', field: 'bucklin_total', show: votes, how: 'First choices are counted, then lower choices are added until enough options reach the quota.' },
  MWBA: { name: 'Baldwin', kind: 'rounds', field: 'borda_score', show: pts, how: 'The option with the fewest ranking points is knocked out each round until only the winners are left.' },
  MWST: { name: 'Single transferable vote', kind: 'rounds', field: 'cv', show: votes, how: 'Options win by reaching a quota. Spare votes, and votes for knocked-out options, move to each voter’s next choice.' },
  MWSB: { name: 'Transferable vote, Baldwin style', kind: 'rounds', field: 'cv', show: votes, how: 'Like single transferable vote, but the option with the fewest ranking points is knocked out.' },
  MWSC: { name: 'Transferable vote, Coombs style', kind: 'rounds', field: 'cv', show: votes, how: 'Like single transferable vote, but the option with the most last places is knocked out.' },
  SOBO: { name: 'Borda', kind: 'order', field: 'borda_score', show: pts, how: 'Higher rankings earn more points. This is a ranking only, with no winner.' },
  SOCO: { name: 'Condorcet', kind: 'order', how: 'Options are ordered by who beats whom head to head. This is a ranking only, with no winner.' },
};

export function availableMethods(poll) {
  return Object.keys(METHODS).filter((k) => !k.startsWith('MW') || poll.seat_count >= 2 || k === poll.typekey);
}

// The count to show first: the poll's own, or a stand-in if it isn't built yet.
export function defaultMethod(poll) {
  if (METHODS[poll.typekey]) return poll.typekey;
  return poll.typekey.startsWith('MW') && poll.seat_count >= 1 ? 'MWCO' : 'SWCO';
}

// Turn either kind of result into { winners, others, rounds }.
export function readResult(code, rows) {
  const m = METHODS[code];
  if (m.kind === 'order') {
    const items = rows.map((r) => ({
      label: r.label,
      place: Number(r.rank_position),
      value: m.field && r[m.field] != null ? m.show(r[m.field]) : '',
      note: r.tiebreak_note || '',
      won: Boolean(r.is_winner),
    }));
    return { winners: items.filter((i) => i.won), others: items.filter((i) => !i.won), rounds: [] };
  }

  const rounds = new Map();
  for (const r of rows) {
    if (!rounds.has(r.round_num)) rounds.set(r.round_num, []);
    rounds.get(r.round_num).push(r);
  }
  const best = (a, b) => (Number(b[m.field] ?? 0) - Number(a[m.field] ?? 0)) * (m.low ? -1 : 1);
  const list = [...rounds.entries()].sort((a, b) => a[0] - b[0]).map(([num, rs]) => ({ num, rows: rs.sort(best) }));

  const winners = [];
  const out = [];
  const settled = new Set();
  for (const { num, rows: rs } of list) {
    const gone = [];
    for (const r of rs) {
      const e = r.event || '';
      if (e === 'winner' || e.startsWith('elected')) {
        winners.push({ label: r.label, value: '', note: list.length > 1 ? `Won in round ${num}` : '' });
        settled.add(r.option_id);
      } else if (e.includes('eliminated')) {
        gone.push({ label: r.label, value: '', note: `Out in round ${num}` });
        settled.add(r.option_id);
      }
    }
    out.unshift(...gone);
  }
  const last = list.length ? list[list.length - 1].rows : [];
  const standing = last.filter((r) => !settled.has(r.option_id)).map((r) => ({ label: r.label, value: '', note: 'Still in at the end' }));

  return {
    winners,
    others: [...standing, ...out],
    rounds: list.map(({ num, rows: rs }) => ({
      num,
      rows: rs.map((r) => ({
        label: r.label,
        value: r[m.field] == null ? '' : m.show(r[m.field]),
        event: !r.event ? '' : r.event.includes('eliminated') ? 'Out' : 'Wins',
      })),
    })),
  };
}
