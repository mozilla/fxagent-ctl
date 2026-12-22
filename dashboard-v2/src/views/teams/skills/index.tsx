import { useCallback, useEffect, useState } from 'react';
import { getJson, postJson } from '../../../live/api';
import { ago, plural } from '../../../format';
import { type J, TEAM_ADMIN } from '../../../model/base';
import { useApp } from '../../../store';
import { Card, EmptyBox, Tag } from '../../../ui';

type Source = 'team' | 'team-git' | 'platform' | 'git' | 'git-only';
type Skill = { name: string; source: Source; version: string; description: string; files: { path: string; size: number }[] };
type File = { path: string; size: number; exec: boolean; text: string | null };
type Meta = { live: string; history: { version: string; at: string; actor: string; reason: string }[] };
type Draft = { name: string; url: string; base: string; isNew: boolean; texts: Record<string, string>; remove: string[]; add: string; reason: string };
// Where a skill's text is kept, in a person's words.
const FROM: Record<Source, [string, 'info' | 'dim']> = { team: ['this team', 'info'], 'team-git': ['this team, in git', 'dim'], platform: ['all teams', 'info'], git: ['all teams, in git', 'dim'], 'git-only': ['git only', 'dim'] };
const kb = (n: number) => (n < 1024 ? `${n} B` : `${(n / 1024).toFixed(1)} KB`);
const NAME = /^[a-z][a-z0-9-]{1,40}$/;
// The file types a page can change; the server has the same list.
const EXT = ['.md', '.sh', '.py', '.json', '.txt'], FILE = /^[A-Za-z0-9._-]+(\/[A-Za-z0-9._-]+)?$/;
const okPath = (p: string) => FILE.test(p) && !p.split('/').some((x) => x === '.' || x === '..') && EXT.some((e) => p.endsWith(e));
const canEdit = (f: File) => f.text != null && okPath(f.path);
const isScript = (p: string) => p.endsWith('.sh') || p.endsWith('.py');
const blank = (name: string) => `---\nname: ${name}\ndescription: Use when \n---\n\n`;
const fail = (g: { error: string; status: number }) => (g.status === 409 ? 'Someone changed this skill since you opened it. Reload, then make your change again.' : g.error || `the dashboard did not answer (${g.status || 'no answer'})`);

// The skills that this team's runners get. A team admin edits the files of the team's own skills here.
export default function SkillsTab({ team }: { team: J }) {
  const p: string = team.profile, base = `/api/teams/${encodeURIComponent(p)}/skills`;
  // A platform admin also changes a skill of every team; its writes have their own route.
  const plat = useApp((s) => !!TEAM_ADMIN(s).admin);
  const urlOf = (s: Skill) => (s.source === 'team' || s.source === 'team-git' ? `${base}/${s.name}` : `/api/skills/${s.name}`);
  const [list, setList] = useState<Skill[] | null>(null);
  const [err, setErr] = useState('');
  const [open, setOpen] = useState('');
  const [files, setFiles] = useState<File[] | string | null>(null);
  const [meta, setMeta] = useState<Meta | null>(null);
  const [d, setD] = useState<Draft | null>(null);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<{ text: string; ok: boolean } | null>(null);
  const [arm, setArm] = useState(false);
  const [newName, setNewName] = useState('');

  const take = (g: Awaited<ReturnType<typeof getJson<Skill[]>>>) => { if ('data' in g) { setList(g.data); setErr(''); } else setErr(g.error || 'the dashboard did not answer'); };
  const load = useCallback(async () => take(await getJson<Skill[]>(base)), [base]);
  const loadOne = useCallback(async (name: string, hist: string) => {
    setFiles(null); setMeta(null);
    const g = await getJson<File[]>(`${base}/${name}`);
    setFiles('data' in g ? g.data : g.error || 'the dashboard did not answer');
    if (hist) { const h = await getJson<Meta>(hist); if ('data' in h) setMeta(h.data); }
  }, [base]);
  // Only a stored skill has a history; a team admin cannot read that of a skill of every team.
  const histOf = (s: Skill) => (s.source === 'team' || (s.source === 'platform' && plat) ? `${urlOf(s)}/history` : '');
  useEffect(() => {
    let on = true;
    void getJson<Skill[]>(base).then((g) => on && take(g));
    return () => { on = false; };
  }, [base]);

  const pick = (s: Skill) => {
    setD(null); setArm(false); setMsg(null);
    if (open === s.name) { setOpen(''); return; }
    setOpen(s.name); void loadOne(s.name, histOf(s));
  };
  // After a change: the list again, and the open skill if it is still there.
  const after = async (name: string, text: string) => {
    setD(null); setArm(false); setMsg({ text, ok: true });
    const g = await getJson<Skill[]>(base);
    if (!('data' in g)) return;
    setList(g.data);
    const s = g.data.find((x) => x.name === name);
    if (s) { setOpen(name); void loadOne(name, histOf(s)); } else setOpen('');
  };
  const post = async (url: string, body: unknown, name: string, done: string) => {
    if (busy) return;
    setBusy(true);
    const g = await postJson<J>(url, body);
    setBusy(false);
    if ('data' in g) await after(name, done); else setMsg({ text: fail(g), ok: false });
  };
  const save = () => {
    if (!d) return;
    const was = Array.isArray(files) ? files : [];
    const changed = Object.entries(d.texts).filter(([path, text]) => !d.remove.includes(path) && (d.isNew || was.find((f) => f.path === path)?.text !== text)).map(([path, text]) => ({ path, text }));
    const remove = d.remove.filter((path) => was.some((f) => f.path === path));
    if (!changed.length && !remove.length) { setMsg({ text: 'Nothing changed.', ok: false }); return; }
    void post(d.url, { base: d.base, reason: d.reason, files: changed, ...(remove.length ? { remove } : {}) }, d.name, `Saved ${d.name}. A runner that starts now gets it.`);
  };

  if (err && !list) return <Card><p className="m-0 text-sub">The team skills did not load: {err}</p><button type="button" onClick={() => void load()}>Reload</button></Card>;
  if (!list) return <EmptyBox>Loading the team skills…</EmptyBox>;
  const size = (s: Skill) => s.files.reduce((a, f) => a + f.size, 0);
  const taken = list.some((s) => s.name === newName);
  const form = d && (
    <div className="skform" data-skill-form>
      {Object.keys(d.texts).map((path) => {
        const gone = d.remove.includes(path);
        return (
          <div key={path} className="skfield">
            <div className="skrow">
              <label htmlFor={`sk-${path}`} className="mono">{path}</label>
              {isScript(path) && <Tag label="script" tone="warn" sq />}
              {path !== 'SKILL.md' && <label className="skgone"><input type="checkbox" data-skill-gone={path} checked={gone} onChange={() => setD({ ...d, remove: gone ? d.remove.filter((x) => x !== path) : [...d.remove, path] })} /> Remove this file</label>}
            </div>
            {!gone && <textarea id={`sk-${path}`} className="input mono" rows={path === 'SKILL.md' ? 16 : 8} spellCheck={false} data-skill-text={path} value={d.texts[path]} onChange={(e) => setD({ ...d, texts: { ...d.texts, [path]: e.target.value } })} />}
          </div>
        );
      })}
      <div className="skrow">
        <input className="input mono sknew" data-skill-path aria-label="The name of a new file" placeholder="check.sh" value={d.add} onChange={(e) => setD({ ...d, add: e.target.value.trim() })} />
        <button type="button" data-skill-addfile disabled={!okPath(d.add) || d.add in d.texts} onClick={() => setD({ ...d, add: '', texts: { ...d.texts, [d.add]: d.add.endsWith('.sh') ? '#!/usr/bin/env bash\nset -euo pipefail\n' : '' } })}>Add a file</button>
        <span className="hint">A file name that ends in {EXT.join(', ')}. One folder at most.</span>
      </div>
      {Object.keys(d.texts).some((x) => isScript(x) && !d.remove.includes(x)) && <p className="m-0 text-sub" data-skill-warn>A script runs on this team's runners, with the access that they have. The save checks its syntax only.</p>}
      <label className="skfield"><span>Why this change <span className="hint">· shows in the history</span></span>
        <input className="input" data-skill-reason maxLength={200} value={d.reason} onChange={(e) => setD({ ...d, reason: e.target.value })} />
      </label>
      <p className={d.url.startsWith('/api/skills/') ? 'm-0 text-sub font-semibold' : 'hint m-0'} data-skill-scope>{d.url.startsWith('/api/skills/') ? 'This skill is for all teams: the save changes it for each team whose runners get it.' : 'Only this team gets this skill.'} The save goes live at once, with no review. A runner that starts after it gets the new files.</p>
      <div className="skrow">
        <button type="button" data-skill-save disabled={busy} onClick={save}>{busy ? 'Saving…' : 'Save'}</button>
        <button type="button" disabled={busy} onClick={() => { setD(null); setMsg(null); }}>Cancel</button>
      </div>
    </div>
  );
  return (
    <div data-skills className="flex flex-col gap-s4">
      <Card>
        <p className="hint m-0">{plural(list.length, 'skill')} on this team's runners. A runner that starts after a change gets it. The skills in a repo's own .claude/skills folder come with the checkout and are not in this list.</p>
        <p className={msg && !msg.ok ? 'm-0 text-sub font-semibold text-warn' : 'hint m-0'} data-skill-msg role="status">{msg?.text ?? ''}</p>
        {list.length === 0 ? <EmptyBox>This team's runners get no skill from the platform.</EmptyBox> : (
          <ul className="sklist">{list.map((s) => {
            const mine = s.source === 'team' || s.source === 'team-git', on = open === s.name;
            const can = mine || (plat && s.source !== 'git-only'), stored = s.source === 'team' || s.source === 'platform';
            return (
              <li key={s.name} data-skill={s.name}>
                <div className="skrow">
                  <button type="button" className="skname" aria-expanded={on} onClick={() => pick(s)}>{s.name}</button>
                  <Tag label={FROM[s.source][0]} tone={FROM[s.source][1]} sq />
                  {s.version && <span className="hint mono">{s.version}</span>}
                  <span className="hint skn">{plural(s.files.length, 'file')}, {kb(size(s))}</span>
                </div>
                <p className={on ? 'skd' : 'skd clamp'}>{s.description || 'No description.'}</p>
                {on && (files == null ? <p className="hint">Loading the files…</p> : typeof files === 'string' ? <p className="m-0 text-sub">The files did not load: {files}</p> : d?.name === s.name ? form : (
                  <>
                    <div className="skrow skact">
                      {can ? <button type="button" data-skill-edit onClick={() => { setMsg(null); setD({ name: s.name, url: urlOf(s), base: s.version, isNew: false, reason: '', remove: [], add: '', texts: Object.fromEntries(files.filter(canEdit).map((f) => [f.path, f.text ?? ''])) }); }}>Edit</button>
                        : <span className="hint">{s.source === 'git-only' ? 'The host runs the scripts of this skill, so it changes only in git.' : 'This skill is for all teams. A platform admin changes it.'}</span>}
                      {can && stored && <button type="button" data-skill-rm disabled={busy} onClick={() => (arm ? void post(`${urlOf(s)}/delete`, {}, s.name, `Removed the saved version of ${s.name}.`) : setArm(true))}>{arm ? 'Remove: are you sure?' : s.source === 'platform' ? 'Go back to the git copy' : 'Remove the saved version'}</button>}
                    </div>
                    {[...files].sort((x, y) => Number(y.path === 'SKILL.md') - Number(x.path === 'SKILL.md')).map((f) => (
                      <details key={f.path} open={f.path === 'SKILL.md'} data-skill-file={f.path}>
                        <summary className="cursor-pointer text-link"><span className="mono">{f.path}</span> <span className="hint">{kb(f.size)}{f.exec ? ', a script' : ''}</span></summary>
                        {f.text == null ? <p className="hint">This file is not text, or it is too large to show.</p> : <pre className="log tall">{f.text}</pre>}
                      </details>
                    ))}
                    {meta && meta.history.length > 0 && (
                      <details data-skill-history>
                        <summary className="cursor-pointer text-link">History <span className="hint">{plural(meta.history.length, 'change')}</span></summary>
                        <ul className="skhist">{[...meta.history].reverse().map((h, i) => (
                          <li key={i}>
                            <span className="mono">{h.version || 'removed'}</span>
                            <span className="hint">{ago((Date.now() - Date.parse(h.at)) / 1000)} · {h.actor}{h.reason ? ` · ${h.reason}` : ''}</span>
                            {h.version === meta.live ? <Tag label="live" tone="ok" /> : h.version && can && <button type="button" data-skill-revert={h.version} disabled={busy} onClick={() => void post(`${urlOf(s)}/revert`, { version: h.version }, s.name, `${s.name} is at version ${h.version} again.`)}>Make live</button>}
                          </li>
                        ))}</ul>
                      </details>
                    )}
                  </>
                ))}
              </li>
            );
          })}</ul>
        )}
      </Card>
      <Card>
        <h3 className="m-0">Add a team skill</h3>
        {d?.isNew ? form : (
          <div className="skrow skact">
            <input className="input mono sknew" data-skill-new aria-label="The name of the new skill" placeholder="skill-name" value={newName} onChange={(e) => setNewName(e.target.value.trim())} />
            <button type="button" data-skill-add disabled={!NAME.test(newName) || taken} onClick={() => { setOpen(''); setMsg(null); setD({ name: newName, url: `${base}/${newName}`, base: '', isNew: true, reason: '', remove: [], add: '', texts: { 'SKILL.md': blank(newName) } }); }}>Write it</button>
            <span className="hint">{taken ? 'This team has a skill with this name.' : 'Lower-case letters, digits and -. Only this team gets it.'}</span>
          </div>
        )}
      </Card>
    </div>
  );
}
