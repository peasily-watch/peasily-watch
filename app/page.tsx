import Link from "next/link";
import { requireUser } from "@/lib/guard";
import { watchDb, type Wall, type Check, type Alert } from "@/lib/db";
import { TopBar } from "./nav";
import { AutoRefresh } from "./auto-refresh";

// Right now · the Watch 0 wall (approved design, rebuilt in w002, 29 Nov 2026).
// Every figure comes from Watch's own database (watch.wall); a figure Watch cannot
// read yet shows "—" and the box says "Not known yet" — never a made-up number.
export const dynamic = "force-dynamic";

type Level = Check["level"];
const IST = "Asia/Kolkata";
const clock = (d: string) => new Date(d).toLocaleTimeString("en-GB", { timeZone: IST, hour: "2-digit", minute: "2-digit", second: "2-digit" });
const hm = (d: string) => new Date(d).toLocaleTimeString("en-GB", { timeZone: IST, hour: "2-digit", minute: "2-digit" });
const ago = (d: string, now: string) => {
  const s = Math.max(0, Math.round((Date.parse(now) - Date.parse(d)) / 1000));
  return s < 90 ? `${s} s ago` : s < 5400 ? `${Math.round(s / 60)} min ago` : `${Math.round(s / 3600)} h ago`;
};
const mins = (s: number) => (s < 90 ? `${s} s` : s < 5400 ? `${Math.round(s / 60)} min` : `${Math.round(s / 3600)} h`);
const human = (t: string | null | undefined) =>
  (t ?? "").replace(/(\d+) seconds/g, (m, n) => (Number(n) < 90 ? m : mins(Number(n))));
const LEVEL: Record<Level, string> = { critical: "CRITICAL", "early warning": "WATCH", ok: "HEALTHY", unknown: "NOT KNOWN YET" };
const cls = (l: string) => l.replace(" ", "-");
const num = (n: number) => n.toLocaleString("en-IN");

function Box({ title, level, big, unit, lines, note }: { title: string; level: Level; big: string; unit: string; lines?: [string, string][]; note?: string }) {
  return (
    <section className={`box ${cls(level)}`}>
      <div className="b-head"><span><i className={`dot ${cls(level)}`} />{title}</span><em>{LEVEL[level]}</em></div>
      <div className="b-big"><b>{big}</b><span>{unit}</span></div>
      {lines && <dl>{lines.map(([k, v]) => <div key={k}><dt>{k}</dt><dd>{v}</dd></div>)}</dl>}
      {note && <p className="b-note">{note}</p>}
    </section>
  );
}

function Problem({ a, title }: { a: Alert; title: string }) {
  return (
    <div className={`prob ${cls(a.level)}`}>
      <i className={`dot ${cls(a.level)}`} />
      <div className="p-text"><b>{title}</b><span> · {human(a.detail)}</span></div>
      <Link href={`/runbook/${a.check_key}`} className="tag">What to do</Link>
      <small className="muted">since {hm(a.opened_at)} · {a.seen_by ? `${a.seen_by} on it` : "nobody yet"}</small>
      {!a.seen_at && <form action="/api/seen" method="post"><input type="hidden" name="id" value={a.id} /><button type="submit">I am on it</button></form>}
    </div>
  );
}

// connections in use, as % of the limit, for the last 60 minutes (one point a minute)
function Hour({ points, max }: { points: { at: string; n: number }[]; max: number | undefined }) {
  if (points.length < 2 || !max) return <p className="muted">Not enough minutes yet.</p>;
  const W = 600, H = 220, y = (pct: number) => H - (pct / 100) * H;
  const pts = points.map((p, i) => `${((i / (points.length - 1)) * W).toFixed(1)},${y((100 * p.n) / max).toFixed(1)}`).join(" ");
  return (
    <div className="hour">
      <div className="h-axis"><span>100%</span><span>50%</span><span>0%</span></div>
      <svg viewBox={`0 0 ${W} ${H}`} preserveAspectRatio="none" role="img" aria-label="Connections in use, last 60 minutes">
        {[0, 50, 100].map((g) => <line key={g} x1="0" x2={W} y1={y(g)} y2={y(g)} className="grid" />)}
        <line x1="0" x2={W} y1={y(80)} y2={y(80)} className="alertline" />
        <text x={W - 4} y={y(80) - 6} textAnchor="end" className="alerttext">alert at 80%</text>
        <polyline points={pts} className="conn" />
      </svg>
      <div className="h-foot"><span>{hm(points[0].at)}</span><span><i className="dot" /> connections in use · server CPU comes with Phase B</span><span>now</span></div>
    </div>
  );
}

export default async function RightNow() {
  const who = await requireUser();
  const { data, error } = await watchDb().rpc("wall");
  if (error || !data) return <main className="w0"><p className="bad">The Watch database did not answer: {error?.message}</p></main>;
  const w = data as Wall;
  const s = w.snapshot?.ok ? w.snapshot.data : null;
  const ck = (k: string) => w.checks.find((c) => c.key === k);
  const lv = (k: string): Level => ck(k)?.level ?? "unknown";
  const worst = (...keys: string[]): Level =>
    (["critical", "early warning", "ok", "unknown"] as const).find((l) => keys.some((k) => lv(k) === l)) ?? "unknown";
  const titleOf = (k: string) => ck(k)?.title ?? k;

  const open = w.alerts.filter((a) => !a.closed_at)
    .sort((x, y) => (x.level === "critical" ? 0 : 1) - (y.level === "critical" ? 0 : 1) || Date.parse(x.opened_at) - Date.parse(y.opened_at));
  const nCrit = open.filter((a) => a.level === "critical").length;
  const nWarn = open.length - nCrit;

  const lastHealth = w.health.at(-1);
  const c = s?.connections;
  const q = s?.queues;
  const jobs = (s?.jobs ?? []).filter((j) => j.active);
  const failedToday = jobs.reduce((t, j) => t + (j.failed_24h ?? 0), 0);
  const slowest = jobs.reduce((t, j) => Math.max(t, j.last_s ?? 0), 0);
  const late = lv("job-missed") === "ok" ? "none" : (ck("job-missed")?.detail ?? "").replace(/^late: /, "");
  const diskGb = s?.database ? s.database.size_bytes / 1073741824 : null;
  const diskLimit = 8;
  const growWeek = s?.database && w.size_week_ago ? s.database.size_bytes - w.size_week_ago : null;
  const fullIn = diskGb != null && growWeek && growWeek > 0
    ? Math.round(((diskLimit * 0.8 - diskGb) * 1073741824) / growWeek) : null;
  const svc = w.services ?? {};
  const services: [string, boolean | null][] = [
    ["Hosting", svc.health == null ? null : svc.health === 200],
    ["GitHub", svc.commits == null ? null : svc.commits === 200],
    ["Telegram", svc.tg == null ? null : svc.tg === 200],
    ["Address records", svc.domain == null ? null : svc.domain === 200],
  ];
  const known = services.filter(([, ok]) => ok !== null);
  const backupMin = w.backup?.started && w.backup?.ended ? Math.max(1, Math.round((Date.parse(w.backup.ended) - Date.parse(w.backup.started)) / 60000)) : null;

  // what will become a problem, before users notice (trends and dates)
  const trends: { title: string; text: string; tag: string; level: Level }[] = [];
  if (q && q.email.waiting > 0) trends.push({ title: "Emails waiting", text: `${q.email.waiting} waiting, oldest ${mins(q.email.oldest_s)}.`, tag: lv("email-slow") === "ok" ? "watching" : "late", level: lv("email-slow") });
  if (diskGb != null) trends.push({ title: "Database disk", text: `${Math.round((100 * diskGb) / diskLimit)}% used${growWeek != null ? `, growing about ${Math.round(growWeek / 1048576)} MB a week` : ""}.`, tag: fullIn != null ? `80% in ~${fullIn > 104 ? `${Math.round(fullIn / 52)} years` : `${fullIn} weeks`}` : "room to spare", level: lv("db-disk") });
  for (const k of ["token-expiry", "domain-expiry", "github-storage", "email-quota"]) {
    const x = ck(k);
    if (x) trends.push({ title: x.title, text: `${x.detail ?? ""}.`, tag: x.level === "ok" ? "fine" : x.level === "critical" ? "act now" : "plan it", level: x.level });
  }
  if (w.conn_peak_7d && c) trends.push({ title: "Connections at the busiest minute", text: `Peak ${w.conn_peak_7d.n} of ${c.max} in the last 7 days, ${new Date(w.conn_peak_7d.at).toLocaleString("en-IN", { timeZone: IST, weekday: "short", hour: "numeric", minute: "2-digit" })}.`, tag: w.conn_peak_7d.n < c.max * 0.6 ? "room to spare" : "watching", level: w.conn_peak_7d.n < c.max * 0.8 ? "ok" : "early warning" });
  const order = { critical: 0, "early warning": 1, unknown: 2, ok: 3 } as const;
  trends.sort((a, b) => order[a.level] - order[b.level]);

  const quiet = w.quiet_until && Date.parse(w.quiet_until) > Date.parse(w.now) ? w.quiet_until : null;

  return (
    <main className="w0">
      <AutoRefresh seconds={30} />
      <TopBar active="wall" who={who} right={
        <div className="clock"><b>{clock(w.now)}</b><small className="muted">Checked every minute · read {w.snapshot ? ago(w.snapshot.at, w.now) : "never"} · on call: {w.oncall?.person ?? "nobody set"}</small></div>
      } />

      <div className="w0-row1">
        <section className={`status ${nCrit ? "critical" : nWarn ? "early-warning" : "ok"}`}>
          <i className={`dot big ${nCrit ? "critical" : nWarn ? "early-warning" : ""}`} />
          <div>
            <b>{nCrit ? `${nCrit} critical` : nWarn ? `${nWarn} early warning${nWarn > 1 ? "s" : ""}` : "All fine"}</b>
            <small>{nCrit ? `${nWarn} early warning${nWarn === 1 ? "" : "s"} as well` : `${nCrit} critical`}{quiet ? ` · quiet after a delivery until ${hm(quiet)}` : ""}</small>
          </div>
        </section>
        <section className="probs">
          {open.length === 0 ? <p className="all-clear">Nothing needs action.</p> : open.slice(0, 3).map((a) => <Problem key={a.id} a={a} title={titleOf(a.check_key)} />)}
          {open.length > 3 && <Link href="/alerts" className="more">{open.length - 3} more open · Alerts and on call</Link>}
        </section>
        <section className="oncall">
          <div className="oc-head"><b>On call now</b><small className="muted">Telegram, then the backup after 15 min</small></div>
          <div className="oc-who"><b>{w.oncall?.person ?? "—"}</b><span>until {w.oncall?.until}</span></div>
          <small className="muted">Backup {w.oncall?.backup ?? "—"} · next {w.oncall?.next ?? "—"} · <Link href="/alerts">change</Link></small>
        </section>
      </div>

      <div className="boxes">
        <Box title="Website" level={worst("website-down", "website-slow")}
          big={lastHealth?.status === 200 && lastHealth.ms != null ? `${(lastHealth.ms / 1000).toFixed(2)}s` : lastHealth ? "Down" : "—"} unit="page speed"
          lines={[["Up today", w.uptime_today != null ? `${w.uptime_today}%` : "—"], ["Errors, last hour", "—"], ["Outside checks", lastHealth ? `${lastHealth.status === 200 ? 1 : 0} of 1` : "—"]]} />
        <Box title="Database server" level="unknown" big="—" unit="CPU"
          lines={[["Memory", "—"], ["Disk used", diskGb != null ? `${Math.round((100 * diskGb) / diskLimit)}%` : "—"], ["Disk waits", "—"]]}
          note="CPU, memory and disk waits come with Phase B." />
        <Box title="Database load" level={worst("db-connections", "db-blocking", "db-long-query", "db-open-change")}
          big={s ? `${s.blocked?.length ?? 0}` : "—"} unit="blocked"
          lines={[["Connections", c ? `${c.total} of ${c.max}` : "—"], ["Waiting for one", c?.waiting_on_lock != null ? `${c.waiting_on_lock}` : "—"], ["Over 30 seconds", c?.running_over_30_s != null ? `${c.running_over_30_s}` : "—"]]} />
        <Box title="Background jobs" level={worst("job-failed", "job-missed")}
          big={jobs.length ? `${jobs.filter((j) => j.last_status !== "failed").length}` : "—"} unit={jobs.length ? `of ${jobs.length} fine` : "jobs"}
          lines={[["Failed today", jobs.length ? `${failedToday}` : "—"], ["Slowest last run", jobs.length ? `${slowest}s` : "—"], ["Late", jobs.length ? late : "—"]]} />
        <Box title="Messages" level={worst("email-slow", "email-failed", "telegram-stuck", "phone-alerts-stuck", "email-quota")}
          big={q ? (q.email.waiting ? mins(q.email.oldest_s) : "0") : "—"} unit={q && !q.email.waiting ? "emails waiting" : "oldest email"}
          lines={[["Emails waiting", q ? num(q.email.waiting) : "—"], ["Telegram waiting", q ? num(q.telegram.waiting) : "—"], ["Phone alerts waiting", q ? num(q.phone.waiting) : "—"]]} />
        <Box title="Sign-in" level={s?.sign_ins ? "ok" : "unknown"} big={s?.sign_ins ? num(s.sign_ins.today) : "—"} unit="sign-ins today"
          lines={[["With password", s?.sign_ins ? num(s.sign_ins.password) : "—"], ["With PIN", s?.sign_ins ? num(s.sign_ins.pin) : "—"], ["Failed PIN tries", "—"]]} />

        <Box title="Outlets and POS" level={s?.pos ? "ok" : "unknown"} big={s?.pos ? `${s.pos.counters_billing_last_30_min}` : "—"} unit={s?.pos ? `of ${s.pos.counters} billing` : "counters"}
          lines={[["Bills, last 30 min", s?.pos ? num(s.pos.bills_last_30_min) : "—"], ["Counters quiet", s?.pos ? `${s.pos.counters - s.pos.counters_billing_last_30_min}` : "—"], ["Outlets open", "—"]]} />
        <Box title="Phone apps" level="unknown" big="—" unit="crashes today" note="Crash reports come with Phase C (our own small reporter)." />
        <Box title="Outside services" level={known.length === 0 ? "unknown" : known.every(([, ok]) => ok) ? "ok" : "early warning"}
          big={known.length ? `${known.filter(([, ok]) => ok).length}` : "—"} unit={`of ${known.length} answering`}
          lines={services.slice(0, 3).map(([n, ok]) => [n, ok == null ? "—" : ok ? "fine" : "not answering"])} />
        <Box title="Backups" level={ck("db-backup")?.level ?? "unknown"}
          big={w.backup?.ended ? hm(w.backup.ended) : "—"} unit={w.backup?.conclusion === "success" ? "last night" : w.backup?.conclusion ?? "last run"}
          lines={[["Took", backupMin ? `${backupMin} min` : "—"], ["Kept", "7 days"], ["Last restore test", "not yet"]]} />
        <Box title="Database wear" level={worst("db-deadlock", "db-disk")} big={s?.database ? `${s.database.cache_hit_pct}%` : "—"} unit="cache hits"
          lines={[["Deadlocks, ever", s?.database ? num(s.database.deadlocks_total) : "—"], ["Database size", diskGb != null ? `${Math.round(diskGb * 1024)} MB` : "—"], ["80% disk in", fullIn != null ? (fullIn > 104 ? `~${Math.round(fullIn / 52)} years` : `~${fullIn} weeks`) : "—"]]} />
        <Box title="Client health" level="unknown" big="—" unit="calls today" note="Who to call and why comes with Phase B." />
      </div>

      <div className="w0-bottom">
        <section className="panel">
          <div className="sec-head"><h2>Before users notice</h2><small className="muted">trends and dates that will become problems</small></div>
          {trends.length === 0 && <p className="muted">Nothing to watch yet.</p>}
          {trends.slice(0, 6).map((t) => (
            <div key={t.title} className={`trend ${cls(t.level)}`}><i className={`dot ${cls(t.level)}`} /><div><b>{t.title}</b><small>{t.text}</small></div><em>{t.tag}</em></div>
          ))}
        </section>
        <section className="panel">
          <div className="sec-head"><h2>Last 60 minutes</h2><small className="muted">database connections</small></div>
          <Hour points={w.connections} max={c?.max} />
        </section>
        <section className="panel">
          <div className="sec-head"><h2>Today</h2><small className="muted">what happened</small></div>
          {w.today.length === 0 && <p className="muted">Nothing yet today.</p>}
          <ol className="today">
            {w.today.map((e, i) => (
              <li key={i}><time>{hm(e.at)}</time><i className={`dot ${e.kind === "alert" ? (e.text.startsWith("Critical") ? "critical" : "early-warning") : e.kind === "delivery" ? "unknown" : ""}`} /><span>{e.kind === "delivery" ? <><b>Delivery:</b> {e.text}</> : e.text}</span></li>
            ))}
          </ol>
        </section>
      </div>
    </main>
  );
}
