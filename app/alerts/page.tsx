import Link from "next/link";
import { requireUser } from "@/lib/guard";
import { watchDb, type Wall, type Check } from "@/lib/db";
import { TopBar } from "../nav";

// Alerts and on call (Watch 4, w002): what is open, who is on call each day,
// how an alert climbs, and every check with its runbook.
export const dynamic = "force-dynamic";

const IST = "Asia/Kolkata";
const hm = (d: string) => new Date(d).toLocaleString("en-IN", { timeZone: IST, weekday: "short", hour: "numeric", minute: "2-digit" });
const DAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"];
const cls = (l: string) => l.replace(" ", "-");
const LEVEL: Record<Check["level"], string> = { critical: "critical", "early warning": "early warning", ok: "fine", unknown: "not known yet" };

export default async function AlertsPage({ searchParams }: { searchParams: Promise<{ saved?: string; err?: string; f?: string }> }) {
  const who = await requireUser();
  const sp = await searchParams;
  const { data, error } = await watchDb().rpc("wall");
  if (error || !data) return <main className="w0"><TopBar active="alerts" who={who} /><p className="bad">The Watch database did not answer: {error?.message}</p></main>;
  const w = data as Wall;
  const open = w.alerts.filter((a) => !a.closed_at);
  const title = (k: string) => w.checks.find((c) => c.key === k)?.title ?? k;
  const filter = sp.f === "problems" || sp.f === "fine" ? sp.f : "all";
  const order = { critical: 0, "early warning": 1, unknown: 2, ok: 3 } as const;
  const rows = [...w.checks].sort((x, y) => order[x.level] - order[y.level] || x.title.localeCompare(y.title))
    .filter((c) => filter === "all" || (filter === "problems" ? c.level === "critical" || c.level === "early warning" : c.level === "ok"));
  const today = ((new Date(new Date(w.now).toLocaleString("en-US", { timeZone: IST })).getDay() + 6) % 7) + 1; // 1 Monday ... 7 Sunday

  return (
    <main className="w0">
      <TopBar active="alerts" who={who} />
      <div className="pagehead"><h1 className="page-title">Alerts and on call</h1><span className="muted">Who is told, how, and when it climbs</span></div>
      {sp.saved && <p className="msg ok">Saved.</p>}
      {sp.err && <p className="msg bad">{sp.err}</p>}

      <section className="panel">
        <div className="sec-head"><h2>Open now</h2><small className="muted">{open.length ? `${open.length} open` : ""}</small></div>
        {open.length === 0 && <p className="all-clear">Nothing needs action.</p>}
        <table className="tbl">
          <tbody>
            {open.map((a) => (
              <tr key={a.id}>
                <td className="mono">{hm(a.opened_at)}</td>
                <td><b>{title(a.check_key)}</b><br /><small className="muted">{a.detail}</small></td>
                <td><span className={`pill ${cls(a.level)}`}>{a.level}</span></td>
                <td>{a.seen_by ? `${a.seen_by} is on it` : "nobody yet"}</td>
                <td className="right"><Link href={`/runbook/${a.check_key}`}>What to do</Link>{" "}
                  {!a.seen_at && <form action="/api/seen" method="post" className="inline"><input type="hidden" name="id" value={a.id} /><button type="submit">I am on it</button></form>}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </section>

      <section className="panel">
        <div className="sec-head"><h2>How an alert climbs</h2></div>
        <div className="climb">
          <div><small>1 · AT ONCE</small><b>Telegram</b><span>to the group, naming who is on call, with &quot;I am on it&quot;</span></div>
          <div><small>2 · EVERY FEW MINUTES</small><b>Repeat</b><span>critical only, until someone taps &quot;I am on it&quot;</span></div>
          <div><small>3 · AFTER 15 MIN</small><b>The backup person</b><span>named in the group: {w.oncall?.backup ?? "—"} today</span></div>
          <div><small>LATER · PHASE C</small><b>Phone call</b><span>when nobody answers in 5 minutes</span></div>
        </div>
      </section>

      <section className="panel">
        <div className="sec-head"><h2>On call</h2><small className="muted">India time · now: {w.oncall?.person ?? "—"} until {w.oncall?.until}</small></div>
        <table className="tbl rota">
          <thead><tr><th>Day</th><th>8 AM to 10 PM</th><th>10 PM to 8 AM</th><th>Backup</th><th /></tr></thead>
          <tbody>
            {w.rota.map((r) => (
              <tr key={r.day} className={r.day === today ? "is-today" : ""}>
                <td><b>{DAYS[r.day - 1]}</b></td>
                {(["day_person", "night_person", "backup"] as const).map((k) => (
                  <td key={k}>
                    <select name={k} form={`rota-${r.day}`} defaultValue={r[k]} aria-label={`${DAYS[r.day - 1]} ${k}`}>
                      {w.people.map((p) => <option key={p} value={p}>{p}</option>)}
                    </select>
                  </td>
                ))}
                <td className="right"><form id={`rota-${r.day}`} action="/api/oncall" method="post"><input type="hidden" name="day" value={r.day} /><button type="submit" className="ghost">Save</button></form></td>
              </tr>
            ))}
          </tbody>
        </table>
      </section>

      <section className="panel">
        <div className="sec-head">
          <h2>Every check</h2>
          <nav className="filter" aria-label="Filter checks">
            <Link href="/alerts" className={filter === "all" ? "on" : ""}>All</Link>
            <Link href="/alerts?f=problems" className={filter === "problems" ? "on" : ""}>Problems</Link>
            <Link href="/alerts?f=fine" className={filter === "fine" ? "on" : ""}>Fine</Link>
          </nav>
        </div>
        <div className="chks">
          {rows.map((c) => (
            <div key={c.key} className="chk"><i className={`dot ${cls(c.level)}`} /><div><Link href={`/runbook/${c.key}`}>{c.title}</Link><small>{LEVEL[c.level]}{c.detail ? ` · ${c.detail}` : ""}</small></div></div>
          ))}
        </div>
      </section>

      {(w.snapshot?.data?.slowest?.length ?? 0) > 0 && (
        <section className="panel">
          <div className="sec-head"><h2>Slowest database work</h2><small className="muted">average time per call · moves to the Database page in Phase B</small></div>
          <table className="tbl">
            <thead><tr><th>What</th><th className="right">Calls</th><th className="right">Average</th></tr></thead>
            <tbody>
              {w.snapshot!.data!.slowest!.slice(0, 10).map((x) => (
                <tr key={x.what}><td>{x.what}</td><td className="right mono">{x.calls.toLocaleString("en-IN")}</td><td className="right mono">{x.mean_ms} ms</td></tr>
              ))}
            </tbody>
          </table>
        </section>
      )}
    </main>
  );
}
