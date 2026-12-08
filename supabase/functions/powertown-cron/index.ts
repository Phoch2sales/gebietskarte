// Supabase Edge Function: powertown-cron
// Wird alle 10 Minuten vom Zeitplan (pg_cron, siehe supabase/powertown_mail_automatik.sql) aufgerufen.
// Aufgaben:
//  1. einmal täglich: Fristen/Rückrufe/Wiedervorlagen vormerken (powertown_plan_notifications) und Löschfristen anwenden (powertown_purge)
//  2. Erinnerungen an Kunden: Mail 5 (2 Tage nach Bestätigung) und Mail 6 (5 Tage nach Bestätigung), solange keine Abrechnung da ist
//  3. Widerruf-Bestätigung an Kunden (Mail 7)
//  4. Sammel-Benachrichtigung an Florian (nur Anfrage-Nummer und Art, keine Namen)
//  5. (vor 2.) Antworten im Postfach tarifcheck@ dem Lead zuordnen, „Stopp“ als Widerruf eintragen (Schalter mail_inbox)
// Kundenmails nur, wenn powertown_settings.mail_customers = true.
// Aufruf nur mit dem Service-Schlüssel (Authorization: Bearer …). Bereitstellen: supabase functions deploy powertown-cron --no-verify-jwt

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import { SITE, digest, mails, openToken, sendMail } from "./mail.ts";
import { alreadySent, florianAddress, mayContact, sendCustomerMail, settings } from "./pt.ts";
import { processInbox } from "./inbox.ts";

const DAY = 86_400_000;

Deno.serve(async (req) => {
  const out = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
  const auth = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  if (req.method !== "POST" || !key || auth !== key) return out(401, { ok: false });

  const db = createClient(Deno.env.get("SUPABASE_URL")!, key, { auth: { persistSession: false } });
  const s = await settings(db);
  const report: Record<string, number | string> = {};
  const today = new Date().toLocaleDateString("sv-SE", { timeZone: "Europe/Berlin" });

  // 1) Tageslauf
  if (s.cron_last_daily !== today) {
    const p = await db.rpc("powertown_plan_notifications"); report.vorgemerkt = p.error ? "Fehler" : Number(p.data);
    const g = await db.rpc("powertown_purge"); report.geloescht = g.error ? "Fehler" : Number(g.data);
    await db.from("powertown_settings").update({ cron_last_daily: today }).eq("id", 1);
  }

  // 1b) Antworten der Kunden zuordnen (vor den Erinnerungen, damit ein „Stopp“ sofort wirkt)
  if (s.mail_inbox) {
    try {
      const ib = await processInbox(db, s.inbox_checked_at);
      await db.from("powertown_settings").update({ inbox_checked_at: ib.until }).eq("id", 1);
      report.antworten = ib.matched; report.stopp = ib.stopped; report.unbekannt = ib.unknown;
    } catch (e) { console.error("inbox", e instanceof Error ? e.message.slice(0, 200) : "?"); report.antworten = "Fehler"; }
  }

  if (s.mail_customers) {
    // 2) Erinnerungen
    const cand = await db.from("powertown_leads").select("id,name,email,product,contact_pref,created_at,doi_confirmed_at")
      .eq("status", "wartet_abrechnung").eq("docs_status", "fehlt").not("doi_confirmed_at", "is", null).not("email", "is", null)
      .lt("doi_confirmed_at", new Date(Date.now() - 2 * DAY).toISOString()).limit(200);
    let n5 = 0, n6 = 0;
    for (const l of cand.data || []) {
      const age = Date.now() - new Date(l.doi_confirmed_at).getTime();
      const tag = age >= 5 * DAY ? "Mail 6" : "Mail 5";
      if (tag === "Mail 5" && await alreadySent(db, l.id, "Mail 5")) continue;
      if (tag === "Mail 6" && await alreadySent(db, l.id, "Mail 6")) continue;
      if (!await mayContact(db, l.id)) continue;
      const link = await db.from("powertown_upload_links").select("token_enc,expires_at").eq("lead_id", l.id).is("revoked_at", null).is("finished_at", null)
        .gt("expires_at", new Date().toISOString()).order("created_at", { ascending: false }).limit(1).maybeSingle();
      if (!link.data?.token_enc) continue;
      const tok = await openToken(link.data.token_enc);
      if (!tok) continue;
      const url = SITE + "upload.html#t=" + tok;
      const m = tag === "Mail 6" ? mails.m6_last(l, url, link.data.expires_at) : mails.m5_reminder(l, url, link.data.expires_at);
      if (await sendCustomerMail(db, l, tag, m)) tag === "Mail 6" ? n6++ : n5++;
    }
    report.erinnerung1 = n5; report.erinnerung2 = n6;

    // 3) Widerruf bestätigen (nur wenn keine Kontakt-Einwilligung mehr gilt)
    const rev = await db.from("powertown_notifications").select("lead_ref,created_at").eq("kind", "widerruf").gt("created_at", new Date(Date.now() - 2 * DAY).toISOString());
    let n7 = 0;
    for (const r of rev.data || []) {
      const l = await db.from("powertown_leads").select("id,name,email,product,contact_pref,created_at").eq("ref", r.lead_ref).maybeSingle();
      if (!l.data || await mayContact(db, l.data.id) || await alreadySent(db, l.data.id, "Mail 7")) continue;
      if (await sendCustomerMail(db, l.data, "Mail 7", mails.m7_revoked(l.data, r.created_at))) n7++;
    }
    report.widerruf = n7;
  }

  // 4) Sammel-Benachrichtigung an Florian
  if (s.notify_florian) {
    const to = await florianAddress(db, s);
    const open = await db.from("powertown_notifications").select("id,kind,lead_ref,created_at,attempts").is("sent_at", null).lt("attempts", 5).order("created_at").limit(100);
    if (to && open.data && open.data.length) {
      const ids = open.data.map((x) => x.id);
      try {
        const m = digest(open.data);
        await sendMail(to, m.subject, m.html);
        await db.from("powertown_notifications").update({ sent_at: new Date().toISOString() }).in("id", ids);
        report.hinweise = ids.length;
      } catch (e) {
        console.error("digest", e instanceof Error ? e.message.slice(0, 200) : "?");
        for (const x of open.data) await db.from("powertown_notifications").update({ attempts: x.attempts + 1 }).eq("id", x.id);
        report.hinweise = "Fehler";
      }
    }
  }
  await db.from("powertown_action_log").insert({ kind: "cron", target: null, status: "ok", detail: JSON.stringify(report).slice(0, 500), created_by: null }).then(() => {}, () => {});
  return out(200, { ok: true, ...report });
});
