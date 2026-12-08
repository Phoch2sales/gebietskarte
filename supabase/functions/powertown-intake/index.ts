// Supabase Edge Function: powertown-intake
// Nimmt Tarifcheck-Anfragen der Powertown-Landingpage entgegen und legt sie im Powertown-Leadpool ab.
//
// Sicherheit:
//  * Anonyme Besucher haben KEINEN direkten Datenbankzugriff. Nur diese Funktion schreibt (Service-Rolle).
//  * Erlaubte Herkunftsseiten über ALLOWED_ORIGINS (Komma-Liste), Honeypot-Feld, Mindest-Ausfüllzeit,
//    Ratenbegrenzung pro IP-Hash (IP wird nie im Klartext gespeichert).
//  * Doppelte Absendung (gleiche request_id) erzeugt keinen zweiten Datensatz.
//  * Gleiche Person (Telefon/E-Mail) mit offener Anfrage → kein neuer Lead, sondern Eintrag "erneute Anfrage".
//  * Keine automatische Nachricht an den Kunden (außer später der Double-Opt-in-Mail), keine Weitergabe an Dritte.
//  * Jede Einwilligung wird einzeln im Register powertown_consents gespeichert (Art, Textfassung, Zeitpunkt, Herkunft).
//
// Geheimnisse (nur als Function-Secrets, nie im Repository):
//   SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY (stellt Supabase automatisch bereit)
//   ALLOWED_ORIGINS  z. B. "https://phoch2sales.github.io,https://www.phoch2sales.de"
//   IP_HASH_SALT     beliebige lange Zufallszeichenkette
//
// Bereitstellen:  supabase functions deploy powertown-intake --no-verify-jwt

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";

import { CONSENT_VERSION, validate, type Intake } from "./validate.ts";
import { SITE, mails } from "./mail.ts";
import { sendCustomerMail, settings } from "./pt.ts";

const OPEN = ["neu", "doi_ausstehend", "wartet_abrechnung", "abrechnung_eingegangen", "abrechnung_pruefung",
  "vergleich_vorbereitet", "bereit_beratung", "rueckruf_geplant", "kontaktiert", "angebot", "wiedervorlage"];

async function sha256(s: string) {
  const b = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
}

function cors(origin: string | null) {
  const allowed = (Deno.env.get("ALLOWED_ORIGINS") || "").split(",").map((s) => s.trim()).filter(Boolean);
  const ok = !!origin && allowed.includes(origin);
  return {
    ok,
    headers: {
      ...(ok ? { "Access-Control-Allow-Origin": origin! } : {}),
      "Vary": "Origin",
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Access-Control-Allow-Headers": "content-type, apikey, authorization, x-client-info",
      "Content-Type": "application/json; charset=utf-8",
    },
  };
}

Deno.serve(async (req) => {
  const c = cors(req.headers.get("origin"));
  const out = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: c.headers });
  if (req.method === "OPTIONS") return new Response(null, { status: c.ok ? 204 : 403, headers: c.headers });
  if (req.method !== "POST") return out(405, { ok: false, error: "Nur POST." });
  if (!c.ok) return out(403, { ok: false, error: "Herkunft nicht erlaubt." });
  if (Number(req.headers.get("content-length") || 0) > 8000) return out(413, { ok: false, error: "Anfrage zu groß." });

  let body: Intake;
  try { body = await req.json(); } catch { return out(400, { ok: false, error: "Ungültige Anfrage." }); }
  const v = validate(body);
  if ("error" in v) return v.spam ? out(200, { ok: true }) : out(422, { ok: false, error: v.error }); // Bots bekommen keine Rückmeldung

  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

  // Schalter im MultiTool (Einstellungen): Solange geschlossen, wird nichts angenommen oder gespeichert.
  const st = await db.from("powertown_settings").select("intake_open").eq("id", 1).maybeSingle();
  if (!st.data || !st.data.intake_open) return out(503, { ok: false, error: "Der Tarifcheck ist gerade noch nicht geöffnet. Bitte versuche es in ein paar Tagen wieder." });

  // Ratenbegrenzung: max. 5 Anfragen pro IP-Hash und Stunde
  const ip = (req.headers.get("x-forwarded-for") || "").split(",")[0].trim() || "unbekannt";
  const ipHash = await sha256((Deno.env.get("IP_HASH_SALT") || "") + ip);
  const since = new Date(Date.now() - 3600_000).toISOString();
  const hits = await db.from("powertown_intake_hits").select("id", { count: "exact", head: true }).eq("ip_hash", ipHash).gte("created_at", since);
  if ((hits.count || 0) >= 5) return out(429, { ok: false, error: "Zu viele Anfragen. Bitte versuche es später noch einmal." });
  await db.from("powertown_intake_hits").insert({ ip_hash: ipHash });

  const row = v.row;
  const evidence = { source: row.source, reel: row.reel_id, campaign: row.utm_campaign, ip_sha256: ipHash };
  const saveConsents = (lead: { id: string; ref: string }) => db.from("powertown_consents").insert(v.consents.map((kind) => ({
    lead_id: lead.id, lead_ref: lead.ref, kind, text_version: CONSENT_VERSION, method: "formular", source: "Powertown-Tarifcheck-Formular",
    subject: { name: row.name, phone: row.phone, email: row.email }, evidence, created_by: null })));
  // Doppelte Absendung desselben Formulars
  if (row.request_id) {
    const same = await db.from("powertown_leads").select("id").eq("request_id", row.request_id).maybeSingle();
    if (same.data) return out(200, { ok: true });
  }
  // Gleiche Person mit noch offener Anfrage → kein neuer Datensatz
  const prev = await db.from("powertown_leads").select("id,status").eq("dedupe_key", row.dedupe_key).in("status", OPEN)
    .order("created_at", { ascending: false }).limit(1).maybeSingle();
  if (prev.data) {
    await db.from("powertown_lead_events").insert({ lead_id: prev.data.id, kind: "erneute_anfrage", channel: row.source as string,
      note: `Erneute Anfrage über ${row.source}${row.reel_id ? " (Reel " + row.reel_id + ")" : ""}${row.message ? ": " + row.message : ""}`, created_by: null });
    // neue Einwilligungen werden zusätzlich gespeichert (Nachweis je Erteilung)
    const lead = await db.from("powertown_leads").select("id,ref").eq("id", prev.data.id).single();
    if (lead.data) await saveConsents(lead.data);
    return out(200, { ok: true });
  }

  const ins = await db.from("powertown_leads").insert(row).select("id,ref").single();
  if (ins.error) {
    if (ins.error.code === "23505") return out(200, { ok: true }); // request_id gleichzeitig zweimal: schon gespeichert
    console.error("powertown-intake insert", ins.error.code); // keine Personendaten ins Protokoll
    return out(500, { ok: false, error: "Deine Anfrage konnte gerade nicht gespeichert werden. Bitte versuche es gleich noch einmal oder schreib uns per E-Mail." });
  }
  const cons = await saveConsents(ins.data);
  if (cons.error) console.error("powertown-intake consents", cons.error.code);
  await db.from("powertown_lead_events").insert({ lead_id: ins.data.id, kind: "eingang", channel: row.source as string,
    note: [row.reel_id && "Reel " + row.reel_id, row.utm_campaign && "Kampagne " + row.utm_campaign].filter(Boolean).join(" · ") || null, created_by: null });
  // Mail 1: Bestätigungslink (Double-Opt-in) – nur wenn Kundenmails freigeschaltet sind (Einstellungen im MultiTool)
  const s = await settings(db);
  if (s.mail_customers && row.email) {
    const doi = await db.rpc("powertown_issue_doi", { p_lead: ins.data.id });
    if (!doi.error && typeof doi.data === "string") {
      const lead = { name: row.name as string, product: row.product as string, contact_pref: row.contact_pref as string, created_at: new Date().toISOString() };
      await sendCustomerMail(db, { id: ins.data.id, email: row.email as string }, "Mail 1", mails.m1_doi(lead, SITE + "bestaetigen.html#t=" + doi.data));
    } else console.error("issue_doi", doi.error?.code);
  }
  return out(200, { ok: true });
});
