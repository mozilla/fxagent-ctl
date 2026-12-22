import { useEffect, useState } from 'react';
import { getJson } from '../../../live/api';
import { plural } from '../../../format';
import type { J } from '../../../model/base';
import { Card, EmptyBox, Tag } from '../../../ui';

type Skill = { name: string; source: 'team' | 'platform' | 'git'; version: string; description: string; files: { path: string; size: number }[] };
type File = { path: string; size: number; exec: boolean; text: string | null };
// Where a skill's text is kept, in a person's words.
const FROM: Record<Skill['source'], [string, 'info' | 'dim']> = { team: ['this team', 'info'], platform: ['all teams', 'info'], git: ['git', 'dim'] };
const kb = (n: number) => (n < 1024 ? `${n} B` : `${(n / 1024).toFixed(1)} KB`);

// Read-only: the skills that this team's runners get, and each skill's files.
export default function SkillsTab({ team }: { team: J }) {
  const p: string = team.profile, base = `/api/teams/${encodeURIComponent(p)}/skills`;
  const [list, setList] = useState<Skill[] | null>(null);
  const [err, setErr] = useState('');
  const [open, setOpen] = useState('');
  const [files, setFiles] = useState<File[] | string | null>(null);
  const [n, setN] = useState(0);
  useEffect(() => {
    let on = true;
    void getJson<Skill[]>(base).then((g) => { if (on) { if ('data' in g) { setList(g.data); setErr(''); } else setErr(g.error || 'the dashboard did not answer'); } });
    return () => { on = false; };
  }, [base, n]);
  useEffect(() => {
    if (!open) return;
    let on = true;
    void getJson<File[]>(`${base}/${open}`).then((g) => on && setFiles('data' in g ? g.data : g.error || 'the dashboard did not answer'));
    return () => { on = false; };
  }, [base, open]);

  if (err && !list) return <Card><p className="m-0 text-sub">The team skills did not load: {err}</p><button type="button" onClick={() => setN(n + 1)}>Reload</button></Card>;
  if (!list) return <EmptyBox>Loading the team skills…</EmptyBox>;
  const size = (s: Skill) => s.files.reduce((a, f) => a + f.size, 0);
  return (
    <div data-skills className="flex flex-col gap-s4">
      <Card>
        <p className="hint m-0">{plural(list.length, 'skill')} on this team's runners. A runner that starts after a change gets it. The skills in a repo's own .claude/skills folder come with the checkout and are not in this list.</p>
        {list.length === 0 ? <EmptyBox>This team's runners get no skill from the platform.</EmptyBox> : (
          <ul className="sklist">{list.map((s) => (
            <li key={s.name} data-skill={s.name}>
              <div className="skrow">
                <button type="button" aria-expanded={open === s.name} onClick={() => { setFiles(null); setOpen(open === s.name ? '' : s.name); }}>{s.name}</button>
                <Tag label={FROM[s.source][0]} tone={FROM[s.source][1]} sq />
                {s.version && <span className="hint mono">{s.version}</span>}
                <span className="hint skn">{plural(s.files.length, 'file')}, {kb(size(s))}</span>
              </div>
              <p className={open === s.name ? 'skd' : 'skd clamp'}>{s.description || 'No description.'}</p>
              {open === s.name && (files == null ? <p className="hint">Loading the files…</p> : typeof files === 'string' ? <p className="m-0 text-sub">The files did not load: {files}</p>
                : [...files].sort((x, y) => Number(y.path === 'SKILL.md') - Number(x.path === 'SKILL.md')).map((f) => (
                  <details key={f.path} open={f.path === 'SKILL.md'} data-skill-file={f.path}>
                    <summary className="cursor-pointer text-link"><span className="mono">{f.path}</span> <span className="hint">{kb(f.size)}{f.exec ? ', a script' : ''}</span></summary>
                    {f.text == null ? <p className="hint">This file is not text, or it is too large to show.</p> : <pre className="log tall">{f.text}</pre>}
                  </details>
                )))}
            </li>
          ))}</ul>
        )}
      </Card>
    </div>
  );
}
