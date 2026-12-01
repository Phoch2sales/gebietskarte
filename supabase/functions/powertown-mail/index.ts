// Supabase Edge Function: powertown-mail
// Versendet E-Mails über Microsoft Graph – ausschließlich vom Postfach MS_SENDER (tarifcheck@phoch2sales.de).
// Die Entra-App "P2 Supabase Mailversand" ist per Exchange-RBAC (Bereich "Nur Tarifcheck") auf genau dieses Postfach beschränkt.
//
// Stand 01.12.2026: nur Aktion "test" (Testmail an die Adresse des angemeldeten Admins).
// Kunden-Mails (DOI-Link, Upload-Link, Erinnerungen) kommen erst nach juristischer Freigabe der Texte dazu.
//
// Sicherheit:
//  * Aufruf nur mit gültiger Anmeldung; nur aktive Admins.
//  * Empfänger der Testmail ist immer die eigene Anmelde-Adresse (kein freier Empfänger).
//  * Jede Aktion wird in powertown_action_log protokolliert.
//
// Geheimnisse (von Florian selbst gesetzt): MS_TENANT_ID, MS_CLIENT_ID, MS_CLIENT_SECRET, MS_SENDER
// Automatisch: SUPABASE_URL, SUPABASE_ANON_KEY, SUPABASE_SERVICE_ROLE_KEY; außerdem ALLOWED_ORIGINS
// Bereitstellen: supabase functions deploy powertown-mail   (JWT-Prüfung bleibt an)

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";

async function graphToken(): Promise<string> {
  const tenant = Deno.env.get("MS_TENANT_ID"), id = Deno.env.get("MS_CLIENT_ID"), secret = Deno.env.get("MS_CLIENT_SECRET");
  if (!tenant || !id || !secret) throw new Error("Mail-Zugangsdaten fehlen in den Supabase-Secrets.");
  const r = await fetch(`https://login.microsoftonline.com/${encodeURIComponent(tenant)}/oauth2/v2.0/token`, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ client_id: id, client_secret: secret, scope: "https://graph.microsoft.com/.default", grant_type: "client_credentials" }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok || !j.access_token) throw new Error(`Anmeldung bei Microsoft fehlgeschlagen (${r.status}: ${j.error || "?"} ${(j.error_description || "").split("\r")[0]})`);
  return j.access_token;
}

export async function sendMail(to: string, subject: string, html: string): Promise<void> {
  const sender = Deno.env.get("MS_SENDER");
  if (!sender) throw new Error("MS_SENDER fehlt.");
  const token = await graphToken();
  const r = await fetch(`https://graph.microsoft.com/v1.0/users/${encodeURIComponent(sender)}/sendMail`, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: JSON.stringify({
      message: { subject, body: { contentType: "HTML", content: html }, toRecipients: [{ emailAddress: { address: to } }] },
      saveToSentItems: true,
    }),
  });
  if (r.status !== 202) {
    const t = await r.text().catch(() => "");
    throw new Error(`Versand abgelehnt (${r.status}): ${t.slice(0, 300)}`);
  }
}

Deno.serve(async (req) => {
  const origin = req.headers.get("origin");
  const allowed = (Deno.env.get("ALLOWED_ORIGINS") || "").split(",").map((s) => s.trim()).filter(Boolean);
  const okOrigin = !!origin && allowed.includes(origin);
  const headers = { ...(okOrigin ? { "Access-Control-Allow-Origin": origin! } : {}), "Vary": "Origin",
    "Access-Control-Allow-Methods": "POST, OPTIONS", "Access-Control-Allow-Headers": "content-type, apikey, authorization, x-client-info",
    "Content-Type": "application/json; charset=utf-8" };
  const out = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers });
  if (req.method === "OPTIONS") return new Response(null, { status: okOrigin ? 204 : 403, headers });
  if (req.method !== "POST" || !okOrigin) return out(403, { ok: false, error: "Nicht erlaubt." });

  const auth = req.headers.get("authorization") || "";
  const url = Deno.env.get("SUPABASE_URL")!;
  const asCaller = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });
  const who = await asCaller.auth.getUser();
  if (who.error || !who.data.user) return out(401, { ok: false, error: "Bitte neu anmelden." });

  const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const me = await admin.from("profiles").select("role,active").eq("id", who.data.user.id).single();
  if (me.error || me.data.role !== "admin" || !me.data.active) return out(403, { ok: false, error: "Nur für Admins." });

  let body: { action?: string };
  try { body = await req.json(); } catch { return out(400, { ok: false, error: "Ungültige Anfrage." }); }

  if (body.action === "test") {
    const to = who.data.user.email;
    if (!to) return out(400, { ok: false, error: "Dein Zugang hat keine E-Mail-Adresse." });
    const when = new Date().toLocaleString("de-DE", { timeZone: "Europe/Berlin" });
    try {
      await sendMail(to, "Testmail P² Sales Tarifcheck",
        `<p>Hallo Florian,</p><p>diese Testmail wurde am ${when} automatisch aus Supabase über Microsoft Graph vom Postfach <b>${Deno.env.get("MS_SENDER")}</b> verschickt.</p><p>Wenn du sie liest, funktioniert der Mailversand.</p>`);
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      console.error("mail test", msg);
      await admin.from("powertown_action_log").insert({ kind: "mail_test", target: to, status: "fehler", created_by: who.data.user.id }).then(() => {}, () => {});
      return out(502, { ok: false, error: msg });
    }
    await admin.from("powertown_action_log").insert({ kind: "mail_test", target: to, status: "ok", created_by: who.data.user.id }).then(() => {}, () => {});
    return out(200, { ok: true, to });
  }
  return out(400, { ok: false, error: "Unbekannte Aktion." });
});
