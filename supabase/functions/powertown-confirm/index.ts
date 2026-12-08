// Supabase Edge Function: powertown-confirm
// Bestätigung des Double-Opt-in über tarifcheck/bestaetigen.html#t=…
// Ruft powertown_confirm_doi auf (erzeugt dabei den Upload-Link), legt den Upload-Link verschlüsselt ab
// (für die Erinnerungen) und verschickt Mail 2 – nur wenn Kundenmails freigeschaltet sind und eine Kontakt-Einwilligung vorliegt.
//
// Geheimnisse: wie powertown-mail (MS_*), dazu ALLOWED_ORIGINS. Bereitstellen: supabase functions deploy powertown-confirm --no-verify-jwt

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import { SITE, mails, sealToken, sha256hex } from "./mail.ts";
import { mayContact, sendCustomerMail, settings } from "./pt.ts";

const TOKEN_RE = /^[0-9a-f]{64}$/;

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  const allowed = (Deno.env.get("ALLOWED_ORIGINS") || "").split(",").map((s) => s.trim()).filter(Boolean);
  const ok = !!origin && allowed.includes(origin);
  const headers = { ...(ok ? { "Access-Control-Allow-Origin": origin! } : {}), "Vary": "Origin", "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "content-type, apikey, authorization, x-client-info", "Content-Type": "application/json; charset=utf-8" };
  const out = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers });
  if (req.method === "OPTIONS") return new Response(null, { status: ok ? 204 : 403, headers });
  if (req.method !== "POST" || !ok) return out(403, { ok: false });

  let tok = "";
  try { tok = String((await req.json()).token || ""); } catch { /* leer */ }
  if (!TOKEN_RE.test(tok)) return out(200, { ok: false });

  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const hash = await sha256hex(tok);
  const lead = await db.from("powertown_leads").select("id,name,email,product,contact_pref,created_at").eq("doi_token_hash", hash).maybeSingle();
  const r = await db.rpc("powertown_confirm_doi", { p_token: tok });
  if (r.error) { console.error("confirm", r.error.code); return out(500, { ok: false }); }
  const res = r.data as { ok: boolean; upload?: string; expired?: boolean };
  if (!res.ok || !lead.data) return out(200, res);

  if (res.upload) {
    const link = await db.from("powertown_upload_links").update({ token_enc: await sealToken(res.upload) })
      .eq("token_hash", await sha256hex(res.upload)).select("expires_at").maybeSingle();
    const s = await settings(db);
    if (s.mail_customers && link.data && await mayContact(db, lead.data.id)) {
      await sendCustomerMail(db, lead.data, "Mail 2", mails.m2_upload(lead.data, SITE + "upload.html#t=" + res.upload, link.data.expires_at));
    }
  }
  return out(200, res);
});
