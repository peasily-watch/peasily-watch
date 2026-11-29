import { NextResponse, type NextRequest } from "next/server";
import { timingSafeEqual } from "node:crypto";
import { watchDb } from "@/lib/db";

// w003 · "I am on it" in Telegram, answered at once. Telegram calls this address only
// when someone presses the button (no traffic otherwise). Telegram proves it is
// Telegram with the secret set once by Manish (TELEGRAM_WEBHOOK_SECRET, Vercel only);
// anything without it is refused. The bot token (TELEGRAM_BOT_TOKEN) is Watch's own
// key, in Vercel settings only, never in code. Until both are set, Watch's database
// keeps reading the presses once a minute instead (watch.tg_poll).
export const dynamic = "force-dynamic";

const send = (method: string, body: object) =>
  fetch(`https://api.telegram.org/bot${process.env.TELEGRAM_BOT_TOKEN}/${method}`, {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
  });

export async function POST(req: NextRequest) {
  const secret = process.env.TELEGRAM_WEBHOOK_SECRET ?? "";
  const got = req.headers.get("x-telegram-bot-api-secret-token") ?? "";
  if (!secret || !process.env.TELEGRAM_BOT_TOKEN || got.length !== secret.length || !timingSafeEqual(Buffer.from(got), Buffer.from(secret))) {
    return new NextResponse(null, { status: 401 });
  }
  const u = await req.json().catch(() => null);
  const q = u?.callback_query;
  if (!q || typeof q.data !== "string" || !q.data.startsWith("ack:")) return NextResponse.json({ ok: true });

  const id = Number(q.data.slice(4));
  const who = [q.from?.first_name, q.from?.last_name].filter(Boolean).join(" ").slice(0, 60) || "Telegram";
  const title = Number.isInteger(id) && id > 0 ? ((await watchDb().rpc("telegram_ack", { p_id: id, p_who: who })).data as string | null) : null;

  await Promise.all([
    send("answerCallbackQuery", { callback_query_id: q.id, text: title ? "Thanks, repeats stopped" : "Already taken or fixed" }),
    title && q.message?.chat?.id ? send("sendMessage", { chat_id: q.message.chat.id, text: `🙋 ${who} is on it · ${title}` }) : null,
  ]);
  return NextResponse.json({ ok: true });
}
