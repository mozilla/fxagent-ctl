// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, test, vi } from 'vitest';
import GoalsTab from './index';
import { actsOf, figures, type Goal } from './model';

const now = Math.floor(Date.now() / 1000);
const goal = (id: string, x: Partial<Goal> = {}): Goal => ({ id, team: 'example', state: 'working', why: null, asker: 'ann@example.com', text: `Goal text of ${id}`, repos: ['example/app'],
  pr_url: null, mode: 'pr', round: null, rounds: { review: 0, admin: 0, rebase: 0 }, rounds_max: 2, session: null, cost_usd: null, max_usd: 10, created: now - 60, ended: null, ...x });
const PR = 'https://github.com/example/app/pull/7';
const GOALS = [goal('g-4'), goal('g-3', { state: 'needs-you', why: 'the review cap is used', pr_url: PR, asker: 'bob@example.com', cost_usd: 2, rounds: { review: 2, admin: 0, rebase: 1 } }),
  goal('g-2', { state: 'merged', pr_url: PR, cost_usd: 4 }), goal('g-1', { state: 'failed', created: now - 40 * 86400 })];

afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

test('the figures count 30 days, and the buttons follow the state', () => {
  expect(figures(GOALS, now)).toEqual({ started: 3, needs: 1, live: 1, pr: '67%', merged: 1, mergedPct: '33%', fed: '50%', cost: 3 });
  expect(GOALS.map(actsOf)).toEqual([['stop'], ['round', 'ready', 'stop'], [], []]);
  expect(actsOf(goal('g-5', { state: 'needs-you' }))).toEqual(['stop']);
});

test('the tab filters, gives one more round, and stops only on a second click', async () => {
  const posts: string[] = [];
  vi.stubGlobal('fetch', vi.fn(async (url: string, init?: RequestInit) => {
    if (init?.method === 'POST') posts.push(url);
    return { ok: true, status: 200, headers: { get: () => null }, json: async () => (init?.method === 'POST' ? {} : { goals: GOALS }) };
  }));
  render(<GoalsTab team="example" />);
  expect(await screen.findByText(/Goal text of g-4/)).toBeTruthy();
  expect(screen.getByText('fxa-agent goal reply g-3 "your answer"')).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Started by'), { target: { value: 'bob@example.com' } });
  expect(screen.queryByText(/Goal text of g-4/)).toBeNull();
  await act(async () => { fireEvent.click(screen.getByLabelText('One more round g-3')); });
  await act(async () => { fireEvent.click(screen.getByLabelText('Stop g-3')); });
  expect(posts).toEqual(['/api/goals/g-3/round']);
  await act(async () => { fireEvent.click(screen.getByLabelText('Stop g-3')); });
  expect(posts).toEqual(['/api/goals/g-3/round', '/api/goals/g-3/stop']);
});
