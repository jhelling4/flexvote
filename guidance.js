// Per-method wording and ranking limits. The last two letters of a method's
// code say how it counts, whatever the number of winners.
const FAMILIES = {
  IT: 'traditional', ST: 'traditional',
  IC: 'coombs', SC: 'coombs',
  IB: 'baldwinRunoff', SB: 'baldwinRunoff',
  BO: 'borda', BU: 'bucklin', BA: 'baldwin', CO: 'condorcet',
};
const family = (code) => FAMILIES[code.slice(2)];

const ABOUT = {
  borda: 'This method rewards candidates with points based on their ranking position on each ballot. This rewards candidates for both being ranked often AND being ranked high. Use this model if you want broad acceptability and subgroup popularity to both play a role in the outcome.',
  bucklin: 'This method reaches from the top down into ballots to investigate which candidates appear in the top portion of ballots most often. Use this model if you want enthusiastic popularity to be the primary factor influencing the outcome.',
  baldwin: 'This method investigates which candidates rise to the top of Borda rankings when intensely-but-narrowly supported candidates are dropped from the field. Use this model if you want an outcome where subgroup popularity is tempered by broad acceptability.',
  condorcet: 'This method compares all candidates against each other 1-on-1, then ranks them based on which candidates defeat the highest number of other candidates in head-to-head contests. This rewards candidates who are widely considered to be palatable when compared to the alternatives. Use this model if you want broad acceptability to be the sole factor determining the outcome.',
  traditional: 'This method progresses in rounds, where the candidate with the fewest votes is eliminated, and their votes are transferred to their voters’ next preferred options. This rewards the most committed and cohesive blocks of support in the voter group. Use this model to find the largest and loudest minority(ies) in the group, with no guardrails.',
  coombs: 'This method progresses in rounds, where the candidate with the most last-place votes is eliminated, and their votes are transferred to their voters’ next preferred options. This rewards the most committed and cohesive blocks of support in the voter group while weeding out broadly disliked options. Use this model to find the largest and loudest minority(ies) in the group, without allowing intensely unpopular candidates to win.',
  baldwinRunoff: 'This method progresses in rounds, where the candidate with the lowest Borda score is eliminated, and their votes are transferred to their voters’ next preferred options. This rewards the most committed and cohesive blocks of support in the voter group while still giving consensus candidates a fighting chance. Use this model to find the largest and loudest minority(ies) in the group, while leaving room for broadly acceptable candidates to win.',
};
export const aboutMethod = (code) => ABOUT[family(code)];

// How many options a ballot can hold. create_poll in the database applies the
// same rules, so change both together. Each range is [lowest, highest]; when
// the two match, the poll maker has no choice.
export function minRange(code, candidates, winners) {
  const f = family(code);
  if (f === 'condorcet') return [Math.min(10, candidates), candidates];
  if (f === 'coombs') return [Math.min(Math.max(10, winners + 1), candidates), candidates];
  const only = f === 'borda' ? Math.max(2, winners) : winners + 1;
  return [only, only];
}
export function maxRange(code, candidates, min) {
  const f = family(code);
  if (f === 'coombs') return [min, min];
  if (f === 'bucklin' || f === 'traditional') return [Math.max(Math.floor(candidates / 2), min), candidates];
  return [candidates, candidates];
}

// What voters read above their ballot.
export function voterInstructions(code, min, max, total) {
  const f = family(code);
  if (f === 'coombs' && min === max) return `You must rank ${min} candidates.`;
  if (min === total) return 'You must rank all candidates.';
  if (min === max) return `You must rank ${min} candidates.`;
  if (f === 'bucklin' || f === 'traditional') return `You may rank ${max} candidates, but you must rank at least ${min} candidates. Rank your favorites, and after ranking ${min}, exclude any actively disliked candidates.`;
  if (max === total && f === 'condorcet') return `You must rank at least ${min} candidates, but you may rank them all. It is recommended that you still rank your preferences even amongst actively disliked candidates.`;
  if (max === total && f !== 'coombs') return `You may rank all candidates, but you must rank at least ${min}. Include candidates you support (or at least consider to be acceptable), and exclude candidates that you actively dislike.`;
  // Polls made before these rules can have other limits.
  return `You may rank up to ${max} candidates, but you must rank at least ${min}.`;
}
