// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, test, vi } from 'vitest';
import { dispatch } from '../../../store';
import SkillsTab from './index';

afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

const list = [
  { name: 'team-check', source: 'team', version: 'aaaaaaaaaaaa', description: 'Use for the check.', files: [{ path: 'SKILL.md', size: 100 }, { path: 'run.sh', size: 2048 }] },
  { name: 'humanizer', source: 'git', version: '', description: '', files: [{ path: 'SKILL.md', size: 1 }] },
];
const files = [{ path: 'SKILL.md', size: 100, exec: false, text: 'the <b>text</b>' }, { path: 'run.sh', size: 2048, exec: true, text: 'echo hi' }, { path: 'logo.png', size: 9, exec: false, text: null }];
const meta = { live: 'aaaaaaaaaaaa', history: [{ version: 'bbbbbbbbbbbb', at: '2026-12-01T00:00:00Z', actor: 'user@example.com', reason: 'first' }, { version: 'aaaaaaaaaaaa', at: '2026-12-02T00:00:00Z', actor: 'user@example.com', reason: 'second' }] };
// Answers by URL; a POST is kept, and answers what `post` gives.
function server(post: () => { status: number; body: unknown } = () => ({ status: 200, body: { ok: true } })) {
  const sent: { url: string; body: unknown }[] = [], got: string[] = [];
  vi.stubGlobal('fetch', async (u: string, init?: RequestInit) => {
    if (init?.method === 'POST') { sent.push({ url: u, body: JSON.parse(String(init.body)) }); const r = post(); return { ok: r.status === 200, status: r.status, headers: { get: () => null }, json: async () => r.body }; }
    got.push(u);
    return { ok: true, status: 200, headers: { get: () => null }, json: async () => (u.endsWith('/skills') ? list : u.endsWith('/history') ? meta : files) };
  });
  return { sent, got };
}
const q = (s: string) => document.querySelector(s) as HTMLElement;

test('the list shows where each skill is kept, and a click shows its files as text', async () => {
  const { got } = server();
  render(<SkillsTab team={{ profile: 'example' }} />);
  fireEvent.click(await screen.findByText('team-check'));
  expect(q('[data-skill="team-check"]').textContent).toContain('this team');
  expect(q('[data-skill="team-check"]').textContent).toContain('2 files, 2.1 KB');
  expect(q('[data-skill="humanizer"]').textContent).toContain('No description.');
  expect((await screen.findByText('the <b>text</b>')).tagName).toBe('PRE');
  expect(q('[data-skill="team-check"] [data-skill-file="logo.png"]').textContent).toContain('not text');
  expect(got).toEqual(['/api/teams/example/skills', '/api/teams/example/skills/team-check', '/api/teams/example/skills/team-check/history']);
});

test('a save posts only the changed files with the base version; a 409 keeps the draft; a script can change, be added and be removed', async () => {
  let status = 409;
  const { sent } = server(() => ({ status, body: status === 200 ? { ok: true } : { error: 'stale' } }));
  render(<SkillsTab team={{ profile: 'example' }} />);
  fireEvent.click(await screen.findByText('team-check'));
  fireEvent.click(await screen.findByText('Edit'));
  expect(document.querySelectorAll('[data-skill-text]').length).toBe(2);
  expect(q('[data-skill-warn]').textContent).toContain('A script runs');
  fireEvent.change(q('[data-skill-text="SKILL.md"]'), { target: { value: 'new text' } });
  fireEvent.change(q('[data-skill-reason]'), { target: { value: 'why' } });
  await act(async () => { fireEvent.click(q('[data-skill-save]')); });
  expect(q('[data-skill-msg]').textContent).toContain('Someone changed this skill');
  expect((q('[data-skill-text="SKILL.md"]') as HTMLTextAreaElement).value).toBe('new text');
  status = 200;
  await act(async () => { fireEvent.click(q('[data-skill-save]')); });
  expect(sent[1]).toEqual({ url: '/api/teams/example/skills/team-check', body: { base: 'aaaaaaaaaaaa', reason: 'why', files: [{ path: 'SKILL.md', text: 'new text' }] } });
  expect(q('[data-skill-msg]').textContent).toContain('Saved team-check');
  fireEvent.click(await screen.findByText('Edit'));
  fireEvent.change(q('[data-skill-path]'), { target: { value: '../x.sh' } });
  expect((q('[data-skill-addfile]') as HTMLButtonElement).disabled).toBe(true);
  fireEvent.change(q('[data-skill-path]'), { target: { value: 'check.sh' } });
  fireEvent.click(q('[data-skill-addfile]'));
  fireEvent.click(q('[data-skill-gone="run.sh"]'));
  await act(async () => { fireEvent.click(q('[data-skill-save]')); });
  expect(sent[2]!.body).toEqual({ base: 'aaaaaaaaaaaa', reason: '', files: [{ path: 'check.sh', text: '#!/usr/bin/env bash\nset -euo pipefail\n' }], remove: ['run.sh'] });
});

test('history makes an old version live; remove asks twice; a skill of all teams has no edit; a new skill posts with no base', async () => {
  const { sent } = server();
  render(<SkillsTab team={{ profile: 'example' }} />);
  fireEvent.click(await screen.findByText('team-check'));
  await screen.findByText('Edit');
  expect(document.querySelector('[data-skill-revert="aaaaaaaaaaaa"]')).toBeNull();
  await act(async () => { fireEvent.click(await screen.findByText('Make live')); });
  expect(sent[0]).toEqual({ url: '/api/teams/example/skills/team-check/revert', body: { version: 'bbbbbbbbbbbb' } });
  await screen.findByText('Edit');
  fireEvent.click(q('[data-skill-rm]'));
  expect(sent.length).toBe(1);
  await act(async () => { fireEvent.click(q('[data-skill-rm]')); });
  expect(sent[1]!.url).toBe('/api/teams/example/skills/team-check/delete');
  fireEvent.click(screen.getByText('humanizer'));
  await screen.findByText('This skill is for all teams. A platform admin changes it.');
  expect(document.querySelector('[data-skill-edit]')).toBeNull();
  fireEvent.change(q('[data-skill-new]'), { target: { value: 'humanizer' } });
  expect((q('[data-skill-add]') as HTMLButtonElement).disabled).toBe(true);
  fireEvent.change(q('[data-skill-new]'), { target: { value: 'my-skill' } });
  fireEvent.click(q('[data-skill-add]'));
  await act(async () => { fireEvent.click(q('[data-skill-save]')); });
  expect(sent[2]!.url).toBe('/api/teams/example/skills/my-skill');
  expect((sent[2]!.body as { base: string; files: { path: string }[] }).base).toBe('');
  expect((sent[2]!.body as { files: { path: string; text: string }[] }).files[0]!.text).toContain('name: my-skill');
});

test('a platform admin saves a skill of all teams to its own route, with a warning; a git-only skill has no edit', async () => {
  const { sent, got } = server();
  list.push({ name: 'fxa-vm-handoff', source: 'git-only', version: '', description: '', files: [] });
  dispatch({ event: 'viewer', data: { user: 'user@example.com', admin: true, teams: [] } });
  render(<SkillsTab team={{ profile: 'example' }} />);
  fireEvent.click(await screen.findByText('humanizer'));
  fireEvent.click(await screen.findByText('Edit'));
  expect(q('[data-skill-scope]').textContent).toContain('for all teams');
  fireEvent.change(q('[data-skill-text="SKILL.md"]'), { target: { value: 'for all' } });
  await act(async () => { fireEvent.click(q('[data-skill-save]')); });
  expect(sent[0]).toEqual({ url: '/api/skills/humanizer', body: { base: '', reason: '', files: [{ path: 'SKILL.md', text: 'for all' }] } });
  // A git copy has no history to read.
  expect(got.some((u) => u.includes('/api/skills/'))).toBe(false);
  fireEvent.click(screen.getByText('fxa-vm-handoff'));
  await screen.findByText('The host runs the scripts of this skill, so it changes only in git.');
  expect(document.querySelector('[data-skill-edit]')).toBeNull();
  dispatch({ event: 'viewer', data: { user: 'user@example.com', admin: false, teams: ['example'] } });
});
