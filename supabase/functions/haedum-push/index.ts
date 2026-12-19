// 해둠 웹 알림 보내기. pg_cron 이 매시간 부름.
// 그 사람 시간으로 9시가 지나면, '1일 남음' 날부터 할 때까지 매일 아침 알림 한 개 (알림 끈 집안일은 빼고).
import { createClient } from "npm:@supabase/supabase-js@2";
import { sendPush } from "./webpush.ts";

const SUBJECT = "https://niaxcroknit.github.io/haedum/";
const APP_URL = "https://niaxcroknit.github.io/haedum/";

type Due = { id: string; name: string; emoji: string; last: string; cycle: number; left: number };

function message(due: Due[]) {
  if (due.length === 1) {
    const d = due[0];
    const head = `${d.emoji ? d.emoji + " " : ""}${d.name}`;
    if (d.left >= 1) return { title: `${head}, 내일까지 해 주세요`, body: `${d.cycle}일 주기가 내일까지예요` };
    if (d.left === 0) return { title: `${head}, 오늘까지 해 주세요`, body: `${d.cycle}일 주기가 오늘까지예요` };
    return { title: `${head}, ${-d.left}일 지났어요`, body: `${d.cycle}일 주기를 ${-d.left}일 넘겼어요` };
  }
  const names = due.map((d) => d.name);
  return { title: `챙길 집안일 ${due.length}개`, body: names.length > 3 ? names.slice(0, 3).join(", ") + " 외" : names.join(", ") };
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
