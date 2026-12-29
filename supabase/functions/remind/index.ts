// Sends the reminders that are due. Called once a minute by the database (03-reminders.sql).
// It makes its own push keys on the first call, so nobody ever has to copy one.
// Deploy with JWT checking off: the caller proves itself with x-remind-secret.
import webpush from "npm:web-push@3.6.7";

type Db = (fn: string, args?: unknown) => Promise<any>;
type Send = (sub: any, payload: string, opts: any) => Promise<unknown>;

export async function handle(req: Request, db: Db, send: Send): Promise<Response> {
  const [cfg] = await db("remind_config");
  if (!cfg || req.headers.get("x-remind-secret") !== cfg.secret) return new Response("no", { status: 401 });
  if (!cfg.public_key) {
    const k = webpush.generateVAPIDKeys();
    await db("remind_config_set", { p_public: k.publicKey, p_private: k.privateKey });
    return Response.json({ keys: "made" });
  }
  const due = await db("remind_take");
  const vapidDetails = { subject: "https://headspace-eight.vercel.app", publicKey: cfg.public_key, privateKey: cfg.private_key };
  let sent = 0;
  await Promise.all(due.map(async (r: any) => {
    try {
      await send(r.sub, JSON.stringify({ id: r.id, title: r.title, body: r.body }),
        { vapidDetails, TTL: 900, urgency: "high", timeout: 8000 });
      sent++;
    } catch (e) {
      const code = (e as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) await db("remind_forget", { p_endpoint: r.sub.endpoint });
      else console.error("push failed", code ?? "no answer");   // never the address or the title
    }
  }));
  return Response.json({ sent });
}

export function database(): Db {
  const url = Deno.env.get("SUPABASE_URL"), key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  return async (fn, args = {}) => {
    const r = await fetch(`${url}/rest/v1/rpc/${fn}`, {
      method: "POST", body: JSON.stringify(args),
      headers: { apikey: key, Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
    });
    if (!r.ok) throw new Error(`${fn} ${r.status}`);
    const t = await r.text();
    return t ? JSON.parse(t) : null;
  };
}

if (import.meta.main) Deno.serve((req) => handle(req, database(), (s, p, o) => webpush.sendNotification(s, p, o)));
