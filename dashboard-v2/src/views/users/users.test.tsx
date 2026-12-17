// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, test, vi } from 'vitest';
import { format, parse } from '../../router';
import { UserList, UserPage, type User } from './index';

afterEach(() => { cleanup(); vi.unstubAllGlobals(); });
const a: User = { email: 'a@example.com', name: 'A', slack: 'U0AAAAAA1', github: 'aa', status: 'active', roles: [], known: true, teams: { crew: ['admin', 'pr'] } };

test('a user link round-trips through the hash, and a bad one goes to the list', () => {
  const r = parse('#users//a%40example.com');
  expect([r.view, r.sel, format(r)]).toEqual(['users', 'a@example.com', '#users//a%40example.com']);
  expect(parse('#users//not-an-email').sel).toBe('');
});

test('the list shows each person with their status and team roles, and search narrows it', () => {
  render(<UserList rows={[a, { email: 'b@example.com', roles: [], known: false, teams: {} }]} />);
  expect(screen.getByText('crew · admin, PR')).toBeTruthy();
  expect(screen.getByText('not added')).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Search users'), { target: { value: 'aa' } });
  expect(screen.queryByText('b@example.com')).toBeNull();
});

test('a platform admin disables a user after a confirm; a team admin sees no edit', async () => {
  const posts: unknown[] = [];
  vi.stubGlobal('confirm', () => true);
  vi.stubGlobal('fetch', vi.fn(async (_u: string, init?: RequestInit) => {
    if (init?.method === 'POST') posts.push(JSON.parse(String(init.body)));
    return { ok: true, status: 200, headers: { get: () => null }, json: async () => (init?.method === 'POST' ? { ok: true } : []) };
  }));
  const reload = vi.fn(async () => {});
  render(<UserPage u={a} admin reload={reload} />);
  await act(async () => { fireEvent.click(screen.getByText('Disable')); });
  expect([posts, reload.mock.calls.length]).toEqual([[{ status: 'disabled' }], 1]);
  cleanup();
  render(<UserPage u={a} admin={false} reload={reload} />);
  expect(screen.queryByText('Disable')).toBeNull();
});
