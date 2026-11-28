import Link from "next/link";

// Wall · History · Settings, shown under the signed-in name
export function Nav({ active }: { active: "wall" | "history" | "settings" }) {
  const items = [["wall", "/", "Wall"], ["history", "/history", "History"], ["settings", "/settings", "Settings"]] as const;
  return (
    <nav className="topnav" aria-label="Watch pages">
      {items.map(([k, href, label]) => (
        <Link key={k} href={href} className={active === k ? "on" : ""} aria-current={active === k ? "page" : undefined}>{label}</Link>
      ))}
    </nav>
  );
}

// the name and the menu, right side of a page header
export function Who({ who, active }: { who: string; active: "wall" | "history" | "settings" }) {
  return (
    <div className="who">
      <span className="muted">Signed in as</span>
      <b>{who}</b>
      <Nav active={active} />
    </div>
  );
}

// header for History and Settings: title on the left, name and menu on the right
export function PageHead({ title, sub, who, active }: { title: string; sub?: string; who: string; active: "wall" | "history" | "settings" }) {
  return (
    <header className="pagehead">
      <div><h1 className="page-title">{title}</h1>{sub && <span className="muted">{sub}</span>}</div>
      <Who who={who} active={active} />
    </header>
  );
}
