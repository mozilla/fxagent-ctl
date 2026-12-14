import { useCallback, useEffect, useState } from 'react';
import { ago, plural, prHref, usd } from '../../../format';
import { latest, postJson } from '../../../live/api';
import type { J } from '../../../model/base';
import { sessHref } from '../../../model/sessions';
import { Card, EmptyBox, StatTile, Tag } from '../../../ui';
import { actsOf, answerCmd, figures, type Goal, roundsTxt, STATES } from './model';

const enc = encodeURIComponent, LABEL = { stop: 'Stop', round: 'One more round', ready: 'Mark ready' } as const;

// The goals of one team. The team page shows this tab to a team admin only, and the server checks it again.
export default function GoalsTab({ team }: { team: string }) {
  const [goals, setGoals] = useState<Goal[] | null>(null), [at, setAt] = useState(0), [err, setErr] = useState('');
  const [state, setState] = useState(''), [asker, setAsker] = useState('');
  const [busy, setBusy] = useState(''), [arm, setArm] = useState(''), [msg, setMsg] = useState<{ text: string; ok: boolean } | null>(null);
  const load = useCallback(() => latest<{ goals?: Goal[] }>(`goals:${team}`, `/api/goals?team=${enc(team)}&limit=500`).then((g) => {
    if (!g) return;
    if ('data' in g && Array.isArray(g.data.goals)) { setGoals(g.data.goals); setAt(Date.now() / 1000); setErr(''); } else setErr('error' in g ? g.error : 'the answer has no goals');
  }), [team]);
  useEffect(() => {
    void load();
    const t = setInterval(() => { if (!document.hidden) void load(); }, 15000);
    return () => clearInterval(t);
  }, [load]);

  async function act(g: Goal, a: keyof typeof LABEL) {
    if (a === 'stop' && arm !== g.id) { setArm(g.id); setMsg({ text: `Stop ${g.id}? Click Stop again. Its PR stays open.`, ok: false }); return; }
    setArm(''); setBusy(g.id);
    const r = await postJson<J>(`/api/goals/${enc(g.id)}/${a}`, {});
    setBusy('');
    setMsg('data' in r ? { text: `${g.id}: ${a === 'stop' ? 'stopped' : a === 'round' ? 'one more round is queued' : 'the PR is ready for review'}.`, ok: true } : { text: r.error, ok: false });
    void load();
  }

  if (!goals) return err ? <Card><p className="unknown">Goals unknown: {err}</p><button type="button" onClick={() => void load()}>Retry</button></Card> : <p className="hint">loading goals…</p>;
  if (!goals.length) return <EmptyBox>No goals yet. A team admin starts one with <span className="mono">fxa-agent goal start "…" --team {team}</span>.</EmptyBox>;
  const f = figures(goals, at), askers = [...new Set(goals.map((g) => g.asker))].sort();
  const rows = goals.filter((g) => (!state || g.state === state) && (!asker || g.asker === asker));
  return (
    <div className="stack" data-goals>
      {err && <p className="unknown">last refresh failed: {err}</p>}
      <p role="status" className={msg && !msg.ok ? 'unknown' : 'hint'}>{msg?.text ?? ''}</p>
      <div className="tkpis">
        <StatTile label="Needs you" value={f.needs} sub={`${f.live} at work now`} tone={f.needs ? 'warn' : undefined} />
        <StatTile label="Started, 30 days" value={f.started} sub={`${f.pr} got a PR`} />
        <StatTile label="Merged, 30 days" value={f.merged} sub={`${f.mergedPct} of the goals started`} />
        <StatTile label="Cost per goal" value={f.cost == null ? '—' : usd(f.cost)} sub={`${f.fed} of PRs needed a feedback round`} />
      </div>
      <Card>
        <h2>Goals<span className="n">{rows.length}</span></h2>
        <div className="row">
          <select className="input inline" aria-label="State" value={state} onChange={(e) => setState(e.target.value)}>
            <option value="">All states</option>
            {Object.entries(STATES).map(([k, [l]]) => <option key={k} value={k}>{l}</option>)}
          </select>
          <select className="input inline" aria-label="Started by" value={asker} onChange={(e) => setAsker(e.target.value)}>
            <option value="">Everyone</option>
            {askers.map((x) => <option key={x}>{x}</option>)}
          </select>
        </div>
        <div className="tscroll">
          <table className="ttable">
            <thead><tr>{['Goal', 'State', 'PR', 'Rounds', 'Cost', 'Actions'].map((x) => <th key={x} scope="col">{x}</th>)}</tr></thead>
            <tbody>{rows.map((g) => {
              const [l, tone] = STATES[g.state] ?? [g.state, undefined], pr = prHref(g.pr_url), sh = sessHref(g.session);
              return (
                <tr key={g.id} data-goal={g.id}>
                  <td>
                    <span className="key">{g.id}</span> {g.text.length > 160 ? `${g.text.slice(0, 160)}…` : g.text}
                    <div className="na">{g.asker} · {ago(Math.max(0, Math.round(at - g.created)))} · {g.repos.join(', ')}{sh && <> · <a className="lnk" href={sh}>session</a></>}</div>
                  </td>
                  <td>
                    <Tag label={l} tone={tone} run={g.state === 'working' || g.state === 'round'} />
                    {g.why && <div className="na">{g.why}</div>}
                    {g.state === 'needs-you' && <div className="na">Answer it: <span className="mono">{answerCmd(g)}</span></div>}
                  </td>
                  <td>{pr ? <a className="key" href={pr} target="_blank" rel="noreferrer">#{pr.split('/').pop()}</a> : <span className="na">none</span>}</td>
                  <td>{roundsTxt(g)}</td>
                  <td className="num">{g.cost_usd == null ? '—' : usd(g.cost_usd)}</td>
                  <td><div className="row">{actsOf(g).map((a) => (
                    <button key={a} type="button" disabled={busy === g.id} aria-label={`${LABEL[a]} ${g.id}`} onClick={() => void act(g, a)}>{LABEL[a]}</button>
                  ))}</div></td>
                </tr>
              );
            })}</tbody>
          </table>
        </div>
        {!rows.length && <p className="empty">No goal matches these filters.</p>}
        {goals.length >= 500 && <p className="hint">The newest {plural(goals.length, 'goal')} show here.</p>}
      </Card>
    </div>
  );
}
