// Text shown on the Make a poll page. The results page uses the shorter
// explanations in methods.js instead.
const ABOUT = {
  SWBO: 'This model rewards candidates that are both ranked high and ranked often. In a divided group, this model will help you find a winner that, amongst the broadly acceptable options, has the most enthusiastic support (e.g., Ordering a pizza that everybody is fine with, but prioritizing the one with the loudest support).',
  SWCO: 'This model compares candidates against each other 1-on-1, finding the candidate that is preferable against the highest number of others in head-to-head contests. In a divided group, this model will help you find the winner that is the most collectively palatable to your group (e.g., Ordering a pizza that everybody is fine with).',
  SWBU: 'This model reaches from the top-down into ballots until a candidate has been ranked by more than half the group. In a divided group, this model will help you find a winner that most people genuinely like (e.g., Ordering the one pizza that’s near the top of most people’s lists).',
  SWBA: 'This model rewards candidates who gain ballot strength when intensely-but-narrowly supported candidates are dropped. In a divided group, this model will help you find a winner that finds the consensus beneath the divisions (e.g., Ordering a pizza for a very stubbornly opinionated group of pizza enthusiasts).',
  SWIT: 'This model drops the candidate with the fewest votes each round, moving those votes to each voter’s next choice. In a divided group, this model will help you pick a winner with the most committed core of support (e.g., Ordering a pizza that represents the most passionate subgroup).',
  SWIB: 'This model drops the candidate with the lowest Borda score each round, moving that candidate’s votes to each voter’s next choice. In a divided group, this model will help you pick a winner with a committed core of support while giving consensus options a fighting chance (e.g., Ordering a pizza that represents a passionate subgroup while making sure pepperoni is a legitimate contender).',
  SWIC: 'This model drops the candidate with the most last-place rankings each round, moving that candidate’s votes to each voter’s next choice. In a divided group, this model will help you pick a winner with a committed core of support while avoiding a strongly disliked option (e.g., Ordering a pizza that represents a passionate subgroup while not allowing a group of pranksters to order pineapple and anchovies for everyone).',
  MWBO: 'This model rewards candidates that are both ranked high and ranked often. In a divided group, this model will help you build a roster of winners that, amongst the broadly acceptable options, favors those with the most enthusiastic support (e.g., Ordering pizzas that everybody is fine with, but prioritizing the ones with the loudest support).',
  MWCO: 'This model compares candidates against each other 1-on-1, finding the candidates that are preferable against the highest number of others in head-to-head contests. In a divided group, this model will help you build a roster of winners that are the most collectively palatable to your group (e.g., Ordering pizzas that everybody is fine with).',
  MWBU: 'This model reaches from the top-down into ballots to find the candidates that are most often ranked in the top handful of spots. In a divided group, this model will help you build a roster of winners that are each genuinely well-liked by at least a sizeable minority of your group (e.g., Ordering pizzas that make different overlapping subgroups happy).',
  MWBA: 'This model rewards candidates who gain ballot strength when intensely-but-narrowly supported candidates are dropped. In a divided group, this model will help you build a roster of winners that finds the consensus beneath the divisions (e.g., Ordering pizzas for a very stubbornly opinionated group of pizza enthusiasts).',
  MWST: 'This model seeks out blocks of committed support, specifically seeking out the candidates that most strongly represent those blocks. Use this model when you want a roster of options that proportionately represents the interests of a divided group (e.g., Ordering an array of specialty and unique pizzas and fully letting the freak flags fly).',
  MWSB: 'This model seeks out blocks of committed support, but protects candidates with cross-block acceptability. Use this model when you want a roster of options that proportionately represents a divided group, while still giving broadly acceptable candidates a fighting chance against strongly supported block candidates (e.g., Ordering an array of specialty and unique pizzas but leaving room for pepperoni to squeeze onto the list).',
  MWSC: 'This model seeks out blocks of committed support, but weeds out candidates that are specifically disliked on a wide and/or intense basis. Use this model when you want a roster of options that proportionately represents a divided group but which avoids including strongly disliked options (e.g., Ordering an array of specialty and unique pizzas but preventing a handful of weirdos from sneaking a pineapple-and-anchovies pie into the mix).',
};

const LEAVE_BLANK = 'leave blank';
const BELOW_ALL = 'set lower than number of candidates';
const ALL = 'set equal to number of candidates';
const SAME_AS_MAX = 'set equal to maximum';

// Recommended [maximum, minimum] by counting method. Ranking-only polls use ALL.
const LIMITS = {
  BO: [LEAVE_BLANK, BELOW_ALL],
  CO: [LEAVE_BLANK, ALL],
  BU: [BELOW_ALL, SAME_AS_MAX],
  BA: [LEAVE_BLANK, BELOW_ALL],
  IT: [BELOW_ALL, SAME_AS_MAX],
  IB: [LEAVE_BLANK, BELOW_ALL],
  IC: [LEAVE_BLANK, ALL],
  ST: [BELOW_ALL, SAME_AS_MAX],
  SB: [LEAVE_BLANK, BELOW_ALL],
  SC: [LEAVE_BLANK, ALL],
};

export function guidance(code) {
  const [max, min] = code.startsWith('SO') ? [LEAVE_BLANK, ALL] : LIMITS[code.slice(2)];
  return {
    about: ABOUT[code],
    max: `Leaving blank allows voters to rank all candidates. Recommendation: ${max}`,
    min: `Recommendation: ${min}`,
  };
}
