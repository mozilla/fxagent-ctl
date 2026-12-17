import { useEffect, useState } from 'react';
import type { ViewChunk } from '../../app/views';
import { getJson, postJson } from '../../live/api';
import { ago } from '../../format';
import { useApp } from '../../store';
import { Card, EmptyBox, Kv, Tag } from '../../ui';
import '../teams/teams.css';

// A user row of /api/users: the users table joined with each team record's people. known: a row of the users table.
export type User = { email: string; name?: string; slack?: string | null; github?: string | null; google?: string | null;
  status?: string; roles: string[]; known: boolean; teams: Record<string, string[]> };
type Audit = { at: number; actor: string; field: string; old: string | null; new: string | null };
const ROLE_WORD: Record<string, string> = { admin: 'admin', start: 'start', pr: 'PR' };
const GLOBAL = [['operator', 'Operator'], ['viewer', 'Viewer']] as const;
const userHash = (email: string) => `#users//${encodeURIComponent(email)}`;

function useUsers() {
  const [s, set] = useState<{ rows: User[] | null; err: string }>({ rows: null, err: '' });
  const [tick, setTick] = useState(0);
  useEffect(() => {
    let on = true;
    void getJson<User[]>('/api/users').then((g) => on && set('data' in g ? { rows: Array.isArray(g.data) ? g.data : [], err: '' } : { rows: null, err: g.error }));
    return () => { on = false; };
  }, [tick]);
  return { ...s, load: async () => setTick((t) => t + 1) };
}

function teamChips(teams: Record<string, string[]>) {
  const t = Object.entries(teams);
  return t.length ? t.map(([name, roles]) => <Tag key={name} label={`${name}${roles.length ? ` · ${roles.map((r) => ROLE_WORD[r] ?? r).join(', ')}` : ''}`} href={`#teams/${name}/settings`} />)
    : <span className="na">no team</span>;
}

export function UserList({ rows }: { rows: User[] }) {
  const [q, setQ] = useState('');
  const k = q.trim().toLowerCase();
  const shown = rows.filter((u) => !k || [u.email, u.name, u.slack, u.github].some((v) => String(v ?? '').toLowerCase().includes(k)));
  return (
    <Card>
      <div className="stack sm">
        <h2>Users</h2>
        <p className="hint">Each person once, with their Slack user, GitHub login and team roles. A team admin sets roles on the team's Settings page. A disabled user has no role on any team.</p>
        <input className="input" type="search" placeholder="Search by name, email, Slack or GitHub" aria-label="Search users" value={q} onChange={(e) => setQ(e.target.value)} />
        <div className="tppl-box"><table className="ttable tppl" data-users>
          <thead><tr><th scope="col">Person</th><th scope="col">Slack user</th><th scope="col">GitHub</th><th scope="col">Status</th><th scope="col">Teams</th></tr></thead>
          <tbody>
            {shown.map((u) => (
              <tr key={u.email || u.slack || ''}>
                <td data-l="Person">{u.email ? <a href={userHash(u.email)}>{u.name || u.email}</a> : <span className="na">no email</span>}{u.name && <div className="hint mono">{u.email}</div>}</td>
                <td data-l="Slack user" className="mono">{u.slack || <span className="na">none</span>}</td>
                <td data-l="GitHub">{u.github || <span className="na">none</span>}</td>
                <td data-l="Status">{!u.known ? <Tag tone="dim" label="not added" /> : u.status === 'disabled' ? <Tag tone="bad" label="disabled" /> : <Tag tone="ok" label="active" />}
                  {u.roles.map((r) => <Tag key={r} tone="info" label={r} />)}</td>
                <td data-l="Teams">{teamChips(u.teams)}</td>
              </tr>
            ))}
          </tbody>
        </table></div>
        {!shown.length && <p className="hint">Nobody matches.</p>}
      </div>
    </Card>
  );
}

export function UserPage({ u, admin, reload }: { u: User; admin: boolean; reload: () => Promise<void> }) {
  const [f, setF] = useState({ name: u.name ?? '', github: u.github ?? '', roles: u.roles });
  const [msg, setMsg] = useState<{ ok: boolean; text: string } | null>(null);
  const [log, setLog] = useState<Audit[] | null>(null);
  const [now, setNow] = useState(0);
  useEffect(() => {
    if (admin && u.known) void getJson<Audit[]>(`/api/users/${encodeURIComponent(u.email)}/audit`).then((g) => { setNow(Date.now() / 1000); setLog('data' in g && Array.isArray(g.data) ? g.data : []); });
  }, [u, admin]);
  const save = async (body: Record<string, unknown>, done: string) => {
    setMsg(null);
    const r = await postJson(`/api/users/${encodeURIComponent(u.email)}`, body);
    setMsg('data' in r ? { ok: true, text: done } : { ok: false, text: r.error });
    if ('data' in r) await reload();
  };
  const off = u.status === 'disabled';
  return (
    <div className="stack">
      <p><a href="#users">All users</a></p>
      <Card>
        <div className="stack sm">
          <h2 id="user-h" tabIndex={-1}>{u.name || u.email}</h2>
          <Kv label="Email" value={u.email} />
          <Kv label="Slack user" value={u.slack || 'none'} na={!u.slack} />
          <Kv label="Status" value={!u.known ? 'not added yet' : off ? 'disabled' : 'active'} />
          <Kv label="Platform admin" value="from the TEAM_ADMINS setting on the host, not set here" />
          <h3>Teams</h3>
          <div className="row">{teamChips(u.teams)}</div>
        </div>
      </Card>
      {admin && (
        <Card>
          <div className="stack sm">
            <h3>{u.known ? 'Change this user' : 'Add this user'}</h3>
            <label>Name <input className="input" value={f.name} onChange={(e) => setF({ ...f, name: e.target.value })} /></label>
            <label>GitHub login <input className="input" value={f.github} placeholder="login" onChange={(e) => setF({ ...f, github: e.target.value })} /></label>
            {GLOBAL.map(([k, w]) => (
              <label key={k} className="tcheck"><input type="checkbox" checked={f.roles.includes(k)}
                onChange={(e) => setF({ ...f, roles: e.target.checked ? [...f.roles, k] : f.roles.filter((r) => r !== k) })} /> {w}</label>
            ))}
            <p className="hint">Save looks up the Slack user from the email. The Slack user and GitHub login belong to one person only.</p>
            <div className="row tsave">
              <button type="button" onClick={() => void save({ name: f.name, github: f.github, roles: f.roles }, 'Saved.')}>{u.known ? 'Save changes' : 'Add user'}</button>
              {u.known && <button type="button" onClick={() => void save({ lookup: true }, 'Slack user found again.')}>Find Slack user again</button>}
              {u.known && (off
                ? <button type="button" onClick={() => void save({ status: 'active' }, 'Enabled. Their team roles are back.')}>Enable</button>
                : <button type="button" onClick={() => { if (confirm(`Disable ${u.email}? Their team roles stop on every team and their running sessions stop.`)) void save({ status: 'disabled' }, 'Disabled.'); }}>Disable</button>)}
            </div>
            {msg && <p className={msg.ok ? 'hint' : 'err'} role="status">{msg.text}</p>}
          </div>
        </Card>
      )}
      {log && (
        <Card>
          <div className="stack sm">
            <h3>Changes</h3>
            {log.length ? <ul className="hint">{log.map((a, i) => <li key={i}>{ago(now - a.at)}: {a.actor} {a.field === 'created' ? 'added the user' : `set ${a.field} from ${a.old ?? 'none'} to ${a.new ?? 'none'}`}</li>)}</ul>
              : <p className="hint">No changes yet.</p>}
          </div>
        </Card>
      )}
    </div>
  );
}

function Main() {
  const sel = useApp((s) => s.route.sel), admin = useApp((s) => s.viewer?.admin === true);
  const { rows, err, load } = useUsers();
  if (err) return <EmptyBox>{err === 'not a team admin' ? 'Only a platform admin or a team admin sees users.' : `Users did not load: ${err}`}</EmptyBox>;
  if (!rows) return <EmptyBox>loading users…</EmptyBox>;
  const u = sel ? rows.find((r) => r.email === sel.toLowerCase()) : null;
  if (sel && !u) return <EmptyBox>No user {sel}. <a href="#users">All users</a></EmptyBox>;
  return <div className="tpage">{u ? <UserPage key={JSON.stringify(u)} u={u} admin={admin} reload={load} /> : <UserList rows={rows} />}</div>;
}

const chunk: ViewChunk = { Main };
export default chunk;
