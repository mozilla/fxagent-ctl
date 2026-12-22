// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterAll, expect, test, vi } from 'vitest';
import SkillsTab from './index';

afterAll(() => { cleanup(); vi.unstubAllGlobals(); });

test('the skills table shows where each skill is kept, and a click shows its files', async () => {
  const list = [
    { name: 'team-check', source: 'team', version: 'aaaaaaaaaaaa', description: 'Use for the check.', files: [{ path: 'SKILL.md', size: 100 }, { path: 'run.sh', size: 2048 }] },
    { name: 'humanizer', source: 'git', version: '', description: '', files: [{ path: 'SKILL.md', size: 1 }] },
  ];
  const files = [{ path: 'SKILL.md', size: 100, exec: false, text: 'the <b>text</b>' }, { path: 'logo.png', size: 9, exec: false, text: null }];
  const urls: string[] = [];
  vi.stubGlobal('fetch', async (u: string) => { urls.push(u); return { ok: true, status: 200, headers: { get: () => null }, json: async () => (u.endsWith('/skills') ? list : files) }; });
  render(<SkillsTab team={{ profile: 'example' }} />);
  fireEvent.click(await screen.findByText('team-check'));
  expect(document.querySelector('[data-skill="team-check"]')!.textContent).toContain('this team');
  expect(document.querySelector('[data-skill="team-check"]')!.textContent).toContain('2 files, 2.1 KB');
  expect(document.querySelector('[data-skill="humanizer"]')!.textContent).toContain('No description.');
  // A file's text is shown as text, never as markup.
  expect((await screen.findByText('the <b>text</b>')).tagName).toBe('PRE');
  expect(document.querySelector('[data-skill="team-check"] [data-skill-file="SKILL.md"]')).not.toBeNull();
  expect(document.querySelector('[data-skill-file="logo.png"]')!.textContent).toContain('not text');
  expect(urls).toEqual(['/api/teams/example/skills', '/api/teams/example/skills/team-check']);
});
