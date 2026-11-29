import { NextResponse, type NextRequest } from "next/server";
import { COOKIE, verify } from "@/lib/auth";
import { watchDb } from "@/lib/db";

// "Save" on one weekday of the on-call table. The database checks the names
// again (watch.set_oncall) and records who changed what.
export async function POST(req: NextRequest) {
  const who = verify(req.cookies.get(COOKIE)?.value);
  if (!who) return NextResponse.json({ error: "sign in" }, { status: 401 });
  const f = await req.formData();
  const day = Number(f.get("day"));
  const { error } = await watchDb().rpc("set_oncall", {
    p_day: day, p_day_person: String(f.get("day_person") ?? ""), p_night: String(f.get("night_person") ?? ""),
    p_backup: String(f.get("backup") ?? ""), p_by: who,
  });
  const to = error ? `/alerts?err=${encodeURIComponent(error.message.slice(0, 120))}` : "/alerts?saved=1";
  return NextResponse.redirect(new URL(to, req.url), 303);
}
