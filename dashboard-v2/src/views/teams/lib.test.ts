import { expect, test } from 'vitest';
import { fixGated, sessRoutine } from '../../model/sessions';
import { rtSum, teamAdmin } from '../../model/teams';
import type { Store } from '../../store/types';
import { budgetOf, newTeamCheck, newTeamReadback, runPr, newTeamErrs, newTeamRecord, teamApply, teamBanner, teamDays, teamDaysBy, teamItemDraft, teamLiveAfter, teamPatch, teamPending, teamProposed, teamRetest, teamTestState, textSize } from './lib';

const rec = { name: 'example', status: 'active', repos: [{ slug: 'example/app', role: 'work' }], caps: { launches_per_day: 40, usd_per_day: 5 },
  access: { open: false, users: ['UEXAMPLE1'], channels: [], jira_prefixes: [] }, jira: { project: 'EX', queue: true, board: '7' }, prompts: { goal_md: 'Example work.' } };
const save = (item: string, edit: (d: Record<string, unknown>) => void = () => {}) => {
  const d = teamItemDraft(item, rec);
  edit(d);
  return teamApply(rec, teamPatch({ item, d }, rec, 'example'));
};

test('a repo commits mode: append is saved, squash leaves no key, and neither needs a new test', () => {
  const set0 = (k: string, v: string) => (d: Record<string, unknown>) => { d.repos = (d.repos as Record<string, unknown>[]).map((r, i) => (i ? r : { ...r, [k]: v })); };
  const app = save('repos', set0('commits', 'append'));
  expect(app.repos).toEqual([{ slug: 'example/app', role: 'work', commits: 'append' }]);
  expect(teamRetest(rec, app)).toBe(false);
  expect(save('repos', set0('commits', 'squash')).repos).toEqual([{ slug: 'example/app', role: 'work' }]);
  expect(teamRetest(rec, save('repos', set0('role', 'dep')))).toBe(true);
});

test('an item form replaces its own keys only, and a key with no input survives', () => {
  expect(save('caps', (d) => { d.usd_per_day = ''; d.runners = '3'; }).caps).toEqual({ launches_per_day: 40, runners: 3 });
  expect(save('jira', (d) => { d.launches_per_day = ''; }).jira).toEqual({ project: 'EX', queue: true, board: '7' });
  expect(save('jira', (d) => { d.secret = true; }).access).toMatchObject({ open: false, jira_prefixes: [] });
  // The Jira pipeline groups: each form keeps the other groups' keys of jira and caps.
  expect(save('runs', (d) => { d.run_minutes = '120'; d.stall_minutes = ''; }).caps).toMatchObject({ launches_per_day: 40, run_minutes: 120 });
  expect(save('merge', (d) => { d.done_status = ' Closed '; d.usage = false; }).jira).toEqual({ project: 'EX', queue: true, board: '7', done_status: 'Closed', usage: false });
  // The access form does not list people: Can start in People does; the stored list survives a save.
  expect(save('access', (d) => { d.uid = 'UEXAMPLE2'; }).access.users).toEqual(['UEXAMPLE1']);
  expect(save('tools', (d) => { d.dflt = true; })).not.toHaveProperty('mcp');
  expect(save('secrets', (d) => { d.jira = 'JIRA'; }).secrets).toEqual({ jira: 'fxa-team-example--JIRA' });
  expect(save('goal', (d) => { d.goal = 'New.'; }).prompts.goal_md).toBe('New.');
});

test('the PR rules save the admin rounds and the quiet window, and an empty input leaves no key', () => {
  const r = { ...rec, pr: { review_rounds: 2, admin_review_rounds: 10 } };
  const pr = (edit: (d: Record<string, unknown>) => void) => {
    const d = teamItemDraft('pr', r);
    edit(d);
    return teamApply(r, teamPatch({ item: 'pr', d }, r, 'example')).pr;
  };
  expect(pr((d) => { d.admin_review_rounds = '12'; d.review_quiet_minutes = '30'; })).toMatchObject({ review_rounds: 2, admin_review_rounds: 12, review_quiet_minutes: 30 });
  expect(pr((d) => { d.admin_review_rounds = ''; })).not.toHaveProperty('admin_review_rounds');
  // The two switches: squash is a key only when on, the rerun only when off.
  expect(pr((d) => { d.squash = true; d.rerun = false; })).toMatchObject({ squash_rebase: true, rerun_infra: false });
  expect(pr(() => {})).not.toHaveProperty('squash_rebase');
  expect(pr(() => {})).not.toHaveProperty('rerun_infra');
  expect(teamItemDraft('pr', r)).toMatchObject({ admin_review_rounds: 10, review_quiet_minutes: '' });
});

test('a change to a key that a runner reads needs a new test; the goal does not', () => {
  expect(teamRetest(rec, save('skills', (d) => { d.skills = ['fxa-verify']; }))).toBe(true);
  expect(teamRetest(rec, save('goal', (d) => { d.goal = 'New.'; }))).toBe(false);
});

test('who may change a team: a platform admin, or an admin that the team record names', () => {
  const as = (admin: boolean, teams: string[]) => ({ viewer: { user: 'user@example.com', admin, teams } }) as unknown as Store;
  expect(teamAdmin(as(true, []), 'example')).toBe(true);
  expect(teamAdmin(as(false, ['example']), 'example')).toBe(true);
  expect(teamAdmin(as(false, ['other']), 'example')).toBe(false);
});

test("a team's record admin sees the team's routine summary and dependency fixes; others do not", () => {
  const as = (teams: string[]) => ({ viewer: { user: 'user@example.com', admin: false, teams }, teamsUi: { summary: { data: { teams: { example: { routines: 2 } } } } } }) as unknown as Store;
  const fix = { key: 'agent-fix1', profile: 'example', fix_pr: '12', fix_trigger: 'manual' };
  expect(rtSum(as(['example']), 'example')).toEqual({ routines: 2 });
  expect(rtSum(as(['other']), 'example')).toBeNull();
  expect([fixGated(as(['example']), fix), sessRoutine(as(['example']), fix)]).toEqual([false, 'Dependency fix: #12 (Run now)']);
  expect([fixGated(as(['other']), fix), sessRoutine(as(['other']), fix)]).toEqual([true, 'Dependency fix']);
});

test('the proposed view puts each pending value in place: null removes a key, and jira keeps the keys of the team', () => {
  const held = { ...rec, mcp: ['jira'], pending: { repos: [{ slug: 'example/new', role: 'work' }], mcp: null, jira: { project: 'NEW' } } };
  const p = teamProposed(held);
  expect(p).not.toHaveProperty('pending');
  expect(p).not.toHaveProperty('mcp');
  expect(p.repos).toEqual([{ slug: 'example/new', role: 'work' }]);
  expect(p.jira).toEqual({ board: '7', project: 'NEW' });
  expect(held.jira).toEqual(rec.jira);
  // A team with no approval yet has its repos only in pending.
  expect(teamProposed({ name: 'new-one', status: 'draft', pending: { repos: [{ slug: 'example/new', role: 'work' }] } }).repos).toHaveLength(1);
  expect(teamProposed(rec)).toEqual(rec);
  expect(teamProposed({ ...rec, jira: { project: 'EX' }, pending: { jira: {} } })).not.toHaveProperty('jira');
});

test('the pending rows name the live value and the asked value in plain words', () => {
  const rows = teamPending({ ...rec, pending: { repos: [{ slug: 'example/new', role: 'work' }], mcp: null, jira: { project: 'NEW', queue: true }, stack: { kind: 'fxa' } } });
  expect(rows).toEqual([
    { k: 'repos', label: 'Repos', live: 'example/app (work)', asked: 'example/new (work)' },
    { k: 'mcp', label: 'Tools', live: 'not set', asked: 'not set' },
    { k: 'jira', label: 'Jira queue', live: 'project: EX; queue: true', asked: 'project: NEW; queue: true' },
    { k: 'stack', label: 'Stack', live: 'not set', asked: 'kind: fxa' },
  ]);
  expect(teamPending(rec)).toEqual([]);
});

test("a team admin's platform change needs no new test, since it waits; a change to the skills does", () => {
  const repos = save('repos', (d) => { d.repos = [{ slug: 'example/other', role: 'work' }]; });
  expect(teamRetest(rec, teamLiveAfter(rec, repos, true))).toBe(true);
  expect(teamRetest(rec, teamLiveAfter(rec, repos, false))).toBe(false);
  expect(teamRetest(rec, teamLiveAfter(rec, save('skills', (d) => { d.skills = ['fxa-verify']; }), false))).toBe(true);
});

test('the instructions, the release and the PR title key: each form saves its keys, and an empty input removes its key', () => {
  expect(save('prompts', (d) => { d.claude_md = 'Rules.'; }).prompts).toEqual({ goal_md: 'Example work.', claude_md: 'Rules.' });
  const r = { ...rec, prompts: { goal_md: '', claude_md: 'Old.', guide_md: 'Guide.' }, release: { workflow: 'release-stage.yml', smoke_workflow: 'smoke.yml' }, pr: { title_key: true } };
  const on = (item: string, edit: (d: Record<string, unknown>) => void) => { const d = teamItemDraft(item, r); edit(d); return teamApply(r, teamPatch({ item, d }, r, 'example')); };
  expect(on('prompts', (d) => { d.claude_md = ''; }).prompts).toEqual({ goal_md: '', guide_md: 'Guide.' });
  expect(on('release', (d) => { d.smoke_workflow = ''; }).release).toEqual({ workflow: 'release-stage.yml' });
  expect(on('release', (d) => { d.workflow = ' '; })).not.toHaveProperty('release');
  expect(save('release', (d) => { d.workflow = 'release-stage.yml'; }).release).toEqual({ workflow: 'release-stage.yml' });
  expect(teamItemDraft('pr', r).title_key).toBe(true);
  expect(on('pr', (d) => { d.title_key = false; }).pr).not.toHaveProperty('title_key');
  expect(save('pr', (d) => { d.title_key = true; }).pr).toMatchObject({ title_key: true });
});

test('the test state: running and failed win, a pass needs the tested generation or an active team', () => {
  expect(teamTestState({ test: null })).toBe('none');
  expect(teamTestState({ test: { result: 'running' } })).toBe('running');
  expect(teamTestState({ test: { tested: '5', generation: '5' } })).toBe('passed');
  expect(teamTestState({ test: { tested: '4', generation: '5' } })).toBe('none');
  expect(teamTestState({ test: { tested: '4', generation: '5' }, access: { status: 'active' } })).toBe('passed');
});

test('New team: the client rules, the record, and the server lines mapped to the fields', () => {
  expect(Object.keys(newTeamCheck({ name: 'Bad Name', repo: 'nope', stack: '', goal: '' }))).toEqual(['name', 'repo', 'stack']);
  expect(newTeamRecord({ name: 'new-one', repo: 'example/new', stack: 'fxa', goal: 'x' }).repos).toEqual([{ slug: 'example/new', role: 'work', default: true }, { slug: 'mozilla/fxa', role: 'dep' }]);
  expect(newTeamErrs('ERROR: new-one.json: repos[0]: no such repo\nERROR: something else')).toEqual({ errs: { repo: 'repos[0]: no such repo' }, summary: 'something else' });
  expect(newTeamErrs('ERROR: name is reserved').errs).toEqual({ name: 'name is reserved' });
  expect(newTeamErrs('ERROR: the name relay is taken: choose another name').errs).toEqual({ name: 'the name relay is taken: choose another name' });
  const d = { name: 'new-one', repo: 'example/new', stack: 'none', goal: 'x' };
  expect(newTeamReadback(d)).toContain('Next, you test it, and it turns on');
  expect(newTeamReadback(d, true)).toContain('a platform admin approves it');
});

test('the budget tones, the banner order with "and N more", the 30 days, and the byte count', () => {
  expect(budgetOf({ budget: { month_usd: 9.5, month_cap: 10 } })).toMatchObject({ kind: 'cap', tone: 'warn' });
  expect(budgetOf({ budget: { month_usd: 10, month_cap: 10 } })).toMatchObject({ tone: 'bad' });
  expect(budgetOf({ budget_error: 'x' })).toEqual({ kind: 'error' });
  const b = teamBanner({ profile: 'example', issues: [{ text: 'spend cap reached' }, { text: 'nobody can start it' }] }, true, { failed: 1 });
  expect(b).toMatchObject({ head: 'The team reached its spend cap', act: null, more: 2 });
  expect(teamBanner({ profile: 'example', issues: [] }, true, null)).toBeNull();
  const at = Date.UTC(2026, 10, 3, 12), ds = teamDays([{ profile: 'example', t0: at / 1000 - 60, usd: 2, src: 'slack' }, { profile: 'example', t0: at / 1000 - 86400 * 2, usd: 3, src: 'pass' }, { t0: at / 1000, usd: 1 }], 'example', at);
  expect(ds).toHaveLength(30);
  expect(ds.at(-1)).toMatchObject({ n: 1, slack: 2, pipe: 0 });
  expect(ds.at(-3)).toMatchObject({ n: 1, slack: 0, pipe: 3 });
  expect(textSize('é', 2560)).toBe('2 of 2560');
  expect(textSize('x'.repeat(2400), 2560)).toBe('2400 of 2560 bytes, 160 left');
});

test('teamDaysBy gives each team the counts of teamDays, in one pass over the rows', () => {
  const at = Date.UTC(2026, 10, 3, 12), s = at / 1000;
  const rows = [{ profile: 'a', t0: s - 60 }, { profile: 'a', t0: s - 86400 * 2 }, { profile: 'b', at: new Date(at - 86400000 * 29.5).toISOString() }, { t0: s - 10 }, { profile: 'a', t0: s - 86400 * 31 }, { profile: 'a', t0: s + 60 }];
  const by = teamDaysBy(rows, at);
  for (const p of ['a', 'b', 'fxa', 'none']) expect(by(p)).toEqual(teamDays(rows, p, at).map((d) => d.n));
});

test('a run that made a PR names its number and links its repo, not PR #true', () => {
  expect(runPr({ pr: true, prn: 123456789, prr: 'example/app' }, 'other/repo')).toEqual({ label: 'PR #123456789', href: 'https://github.com/example/app/pull/123456789' });
  expect(runPr({ pr: true, prn: 7 }, 'other/repo')).toEqual({ label: 'PR #7', href: 'https://github.com/other/repo/pull/7' });
  expect(runPr({ pr: true }, 'other/repo')).toEqual({ label: 'PR', href: '' });
  expect(runPr({ pr: false }, 'other/repo')).toBeNull();
});
