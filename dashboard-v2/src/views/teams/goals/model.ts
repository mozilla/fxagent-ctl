// The figures and words of the Goals tab, from the rows of GET /api/goals.
import type { Tone } from '../../../ui';

export type Goal = {
  id: string; team: string; state: string; why: string | null; asker: string; text: string; repos: string[]; pr_url: string | null; jira?: string | null;
  mode: string; round: string | null; rounds: { review: number; admin: number; rebase: number }; rounds_max: number; session: string | null;
  cost_usd: number | null; max_usd: number | null; created: number; ended: number | null;
};

// Each state's words and tone, in the order of the state filter.
export const STATES: Record<string, [string, Tone | undefined]> = {
  'needs-you': ['Needs you', 'warn'], working: ['Working', 'info'], round: ['PR round', 'info'], queued: ['Queued', 'info'], 'pr-open': ['PR open', 'ok'],
  merged: ['Merged', 'merged'], done: ['Done', 'ok'], closed: ['PR closed', undefined], stopped: ['Stopped', undefined], failed: ['Failed', 'bad'],
};
export const isLive = (g: Goal) => ['queued', 'working', 'round'].includes(g.state);
const ENDED = ['merged', 'closed', 'done', 'stopped', 'failed'];

// The buttons a goal takes now: the server checks each one again.
export function actsOf(g: Goal): ('stop' | 'round' | 'ready')[] {
  if (isLive(g)) return ['stop'];
  if (ENDED.includes(g.state) || !g.pr_url || g.mode !== 'pr') return g.state === 'needs-you' ? ['stop'] : [];
  return ['round', 'ready', 'stop'];
}

// The command that answers a goal that waits for a person.
export const answerCmd = (g: Goal) => `fxa-agent goal reply ${g.id} "your answer"`;

export const roundsTxt = (g: Goal) => `review ${g.rounds.review} of ${g.rounds_max} · admin ${g.rounds.admin} · rebase ${g.rounds.rebase}`;

const share = (n: number, of: number) => (of ? `${Math.round((n / of) * 100)}%` : '—');
// The last 30 days: goals started, the share with a PR and merged, the share of PRs that needed a feedback round, and the cost of one.
export function figures(gs: Goal[], now: number) {
  const a = gs.filter((g) => g.created >= now - 30 * 86400), pr = a.filter((g) => g.pr_url), merged = a.filter((g) => g.state === 'merged');
  const costed = a.filter((g) => g.cost_usd != null), fed = pr.filter((g) => g.rounds.review + g.rounds.admin > 0);
  return {
    started: a.length, needs: gs.filter((g) => g.state === 'needs-you').length, live: gs.filter(isLive).length,
    pr: share(pr.length, a.length), merged: merged.length, mergedPct: share(merged.length, a.length), fed: share(fed.length, pr.length),
    cost: costed.length ? costed.reduce((x, g) => x + g.cost_usd!, 0) / costed.length : null,
  };
}
