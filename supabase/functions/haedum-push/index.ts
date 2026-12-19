// 해둠 웹 알림 보내기. pg_cron 이 매시간 부름.
// 그 사람 시간으로 9시가 지났고, 오늘이 '1일 남음'인 집안일이 (매일 하는 일은 '오늘까지') 있으면 알림 한 개를 보냄.
import { createClient } from "npm:@supabase/supabase-js@2";
import { sendPush } from "./webpush.ts";

const SUBJECT = "https://niaxcroknit.github.io/haedum/";
const APP_URL = "https://niaxcroknit.github.io/haedum/";

type Due = { id: string; name: string; emoji: string; last: string; cycle: number };

function message(due: Due[]) {
  if (due.length === 1) {
    const d = due[0];
    const when = d.cycle === 1 ? "오늘" : "내일";
    return { title: `${d.emoji ? d.emoji + " " : ""}${d.name}, ${when}까지 해 주세요`, body: `${d.cycle}일 주기가 ${when}까지예요` };
  }
  const names = due.map((d) => d.name);
  return { title: `곧 할 때 되는 집안일 ${due.length}개`, body: names.length > 3 ? names.slice(0, 3).join(", ") + " 외" : names.join(", ") };
}

Deno.serve(async (req) => {
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const { data: cfg, error: cfgErr } = await db.rpc("haedum_push_config");
  if (cfgErr || !cfg?.jwk || !cfg?.cron) return new Response("config missing", { status: 500 });
  if (req.headers.get("x-cron-secret") !== cfg.cron) return new Response("forbidden", { status: 403 });

  const body = await req.json().catch(() => ({}));
  const { data: rows, error } = await db.rpc("haedum_push_due");
  if (error) return new Response(error.message, { status: 500 });
  if (body?.dryRun) return Response.json({ dryRun: true, due: (rows ?? []).length });

  let sent = 0, gone = 0, failed = 0;
  const reasons: string[] = [];
  for (const r of rows ?? []) {
    const due = r.due as Due[];
    let status = 0;
    try {
      const res = await sendPush({ endpoint: r.endpoint, p256dh: r.p256dh, auth: r.auth },
        { ...message(due), tag: "haedum-due", url: APP_URL }, cfg.jwk, SUBJECT);
      status = res.status;
      if (res.reason) reasons.push(`${new URL(r.endpoint).host} ${status} ${res.reason}`);
    } catch (e) { status = 0; reasons.push(String(e).slice(0, 200)); }
    if (status >= 200 && status < 300) sent++; else if (status === 404 || status === 410) gone++; else failed++;
    await db.rpc("haedum_push_result", { p_token_hash: r.token_hash, p_status: status, p_due: due });
  }
  return Response.json({ checked: (rows ?? []).length, sent, gone, failed, reasons: reasons.slice(0, 5) });
});
