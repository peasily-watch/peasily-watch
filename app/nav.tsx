import Link from "next/link";

// The Watch 0 top bar (w002): name, the pages, and who is signed in.
// Pages come in phases: Right now, Alerts and on call, History and Settings today;
// Database, Background jobs and the rest arrive with Phase B, so no menu item
// leads to an empty page.
export type Page = "wall" | "alerts" | "history" | "settings";
const ITEMS: [Page, string, string][] = [
  ["wall", "/", "Right now"],
  ["alerts", "/alerts", "Alerts and on call"],
  ["history", "/history", "History"],
  ["settings", "/settings", "Settings"],
];

export function Nav({ active }: { active: Page }) {
  return (
    <nav className="topnav" aria-label="Watch pages">
      {ITEMS.map(([k, href, label]) => (
        <Link key={k} href={href} className={active === k ? "on" : ""} aria-current={active === k ? "page" : undefined}>{label}</Link>
      ))}
    </nav>
  );
}

export function Logo() {
  return <Link href="/" className="logo" aria-label="Peasily Watch, Right now"><i aria-hidden="true" /><span className="lw">peasily<em>·watch</em></span></Link>;
}

// top bar used on every page; `right` holds the clock on the wall
export function TopBar({ active, who, right }: { active: Page; who: string; right?: React.ReactNode }) {
  return (
    <header className="w0-top">
      <Logo />
      <Nav active={active} />
      <div className="w0-right">{right}<small className="muted">Signed in as {who}</small></div>
    </header>
  );
}

// kept for History and Settings: the top bar, then the page title
export function PageHead({ title, sub, who, active }: { title: string; sub?: string; who: string; active: Page }) {
  return (
    <>
      <TopBar active={active} who={who} />
      <div className="pagehead"><h1 className="page-title">{title}</h1>{sub && <span className="muted">{sub}</span>}</div>
    </>
  );
}

// older pages imported Who; it now renders the same top bar
export function Who({ who, active }: { who: string; active: Page }) {
  return <TopBar active={active} who={who} />;
}
