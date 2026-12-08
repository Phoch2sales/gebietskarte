// Supabase Edge Function: powertown-upload
// Nimmt Abrechnungen über einen persönlichen Upload-Link (tarifcheck/upload.html#t=…) entgegen.
//
// Sicherheit:
//  * Kunden haben keinen direkten Zugriff auf Datenbank oder Speicher; nur diese Funktion schreibt (Service-Rolle).
//  * Der Link wird nur als Prüfwert (sha256) in der Datenbank geprüft: gültig 7 Tage, widerrufbar, nach „Fertig“ gesperrt, max. 20 Dateien.
//  * Dateityp wird am Inhalt erkannt (PDF, JPG, PNG, HEIC/HEIF), max. 15 MB; PDFs mit JavaScript/Startaktionen werden abgelehnt.
//  * Ablage im privaten Speicher "powertown-belege"; lesen kann nur ein Admin im MultiTool (kurzlebiger Link).
//  * Ratenbegrenzung pro IP-Prüfwert; IP-Adressen werden nie im Klartext gespeichert.
//  * Antworten enthalten keine Personendaten.
//
// Geheimnisse: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY (automatisch), ALLOWED_ORIGINS, IP_HASH_SALT (wie powertown-intake)
// Bereitstellen:  supabase functions deploy powertown-upload --no-verify-jwt

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import { MAX_BYTES, TOKEN_RE, inspect, riskyPdf, sha256hex, sniff } from "./sniff.ts";
import { SITE, mails, sealToken } from "./mail.ts";
import { alreadySent, mayContact, sendCustomerMail, settings } from "./pt.ts";

function cors(origin: string | null) {
  const allowed = (Deno.env.get("ALLOWED_ORIGINS") || "").split(",").map((s) => s.trim()).filter(Boolean);
  const ok = !!origin && allowed.includes(origin);
  return { ok, headers: { ...(ok ? { "Access-Control-Allow-Origin": origin! } : {}), "Vary": "Origin",
    "Access-Control-Allow-Methods": "POST, OPTIONS", "Access-Control-Allow-Headers": "content-type, apikey, authorization, x-client-info",
    "Content-Type": "application/json; charset=utf-8" } };
}

Deno.serve(async (req) => {
  const c = cors(req.headers.get("origin"));
  const out = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: c.headers });
  if (req.method === "OPTIONS") return new Response(null, { status: c.ok ? 204 : 403, headers: c.headers });
  if (req.method !== "POST") return out(405, { ok: false, error: "Nur POST." });
  if (!c.ok) return out(403, { ok: false, error: "Herkunft nicht erlaubt." });
  if (Number(req.headers.get("content-length") || 0) > MAX_BYTES + 100_000) return out(413, { ok: false, error: "Die Datei ist zu groß (höchstens 15 MB)." });

  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

  // Ratenbegrenzung: max. 40 Aufrufe pro IP-Prüfwert und Stunde
  const ip = (req.headers.get("x-forwarded-for") || "").split(",")[0].trim() || "unbekannt";
  const ipHash = await sha256hex(new TextEncoder().encode((Deno.env.get("IP_HASH_SALT") || "") + "upload:" + ip));
  const since = new Date(Date.now() - 3600_000).toISOString();
  const hits = await db.from("powertown_intake_hits").select("id", { count: "exact", head: true }).eq("ip_hash", ipHash).gte("created_at", since);
  if ((hits.count || 0) >= 40) return out(429, { ok: false, error: "Zu viele Versuche. Bitte versuche es später noch einmal." });
  await db.from("powertown_intake_hits").insert({ ip_hash: ipHash });

  let form: FormData;
  try { form = await req.formData(); } catch { return out(400, { ok: false, error: "Ungültige Anfrage." }); }
  const token = String(form.get("token") || ""), action = String(form.get("action") || "upload");
  if (!TOKEN_RE.test(token)) return out(400, { ok: false, error: "Der Link ist unvollständig." });

  const chk = await db.rpc("powertown_upload_check", { p_token: token });
  if (chk.error) { console.error("upload_check", chk.error.code); return out(500, { ok: false, error: "Bitte versuche es gleich noch einmal." }); }
  const linkId = chk.data as string | null;
  if (!linkId) return out(410, { ok: false, error: "Der Link ist abgelaufen, wurde schon abgeschlossen oder ist ungültig." });
  const link = await db.from("powertown_upload_links").select("lead_id,files_count,expires_at").eq("id", linkId).single();
  if (link.error) return out(500, { ok: false, error: "Bitte versuche es gleich noch einmal." });

  // Upload-Link für die Erinnerungen verschlüsselt ablegen (einmalig)
  await db.from("powertown_upload_links").update({ token_enc: await sealToken(token) }).eq("id", linkId).is("token_enc", null);
  const customerMail = async (tag: string, make: (l: { name: string; product: string; contact_pref: string; created_at: string }) => { subject: string; html: string }) => {
    const s = await settings(db);
    if (!s.mail_customers) return;
    const lead = await db.from("powertown_leads").select("id,name,email,product,contact_pref,created_at").eq("id", link.data.lead_id).single();
    if (lead.error || !await mayContact(db, lead.data.id) || await alreadySent(db, lead.data.id, tag)) return;
    await sendCustomerMail(db, lead.data, tag, make(lead.data));
  };

  if (action === "status") return out(200, { ok: true, files: link.data.files_count, expires_at: link.data.expires_at });
  if (action === "finish") {
    const f = await db.rpc("powertown_upload_finish", { p_token: token });
    if (f.error) return out(500, { ok: false, error: "Bitte versuche es gleich noch einmal." });
    if ((f.data as { files?: number }).files) await customerMail("Mail 3", (l) => mails.m3_received(l));
    return out(200, f.data);
  }
  if (action === "later") {
    const l = await db.rpc("powertown_upload_later", { p_token: token });
    if (l.error) return out(500, { ok: false, error: "Bitte versuche es gleich noch einmal." });
    await customerMail("Mail 4", (x) => mails.m4_later(x, SITE + "upload.html#t=" + token, link.data.expires_at));
    return out(200, l.data);
  }
  if (action !== "upload") return out(400, { ok: false, error: "Ungültige Anfrage." });

  const file = form.get("file");
  if (!(file instanceof File)) return out(400, { ok: false, error: "Bitte wähle eine Datei aus." });
  if (file.size < 1 || file.size > MAX_BYTES) return out(413, { ok: false, error: "Die Datei ist zu groß (höchstens 15 MB)." });
  const bytes = new Uint8Array(await file.arrayBuffer());
  const kind = sniff(bytes);
  if (!kind) return out(415, { ok: false, error: "Bitte nur PDF oder Fotos (JPG, PNG, HEIC) hochladen." });
  if (kind.mime === "application/pdf" && riskyPdf(bytes)) return out(415, { ok: false, error: "Diese PDF-Datei können wir aus Sicherheitsgründen nicht annehmen. Bitte schick ein Foto der Abrechnung." });
  const check = await inspect(bytes, kind.mime);
  if (check.verdict === "ablehnen") return out(415, { ok: false, error: "Diese Datei können wir aus Sicherheitsgründen nicht annehmen. Bitte mach einfach ein Foto der Abrechnung." });

  const path = `${link.data.lead_id}/${crypto.randomUUID()}.${kind.ext}`;
  const up = await db.storage.from("powertown-belege").upload(path, bytes, { contentType: kind.mime, upsert: false });
  if (up.error) { console.error("storage", up.error.message); return out(500, { ok: false, error: "Hochladen fehlgeschlagen. Bitte versuche es noch einmal." }); }
  const reg = await db.rpc("powertown_upload_register", { p_token: token, p_path: path, p_mime: kind.mime, p_size: bytes.length, p_sha256: await sha256hex(bytes) });
  if (reg.error) {
    await db.storage.from("powertown-belege").remove([path]);   // nichts Verwaistes liegen lassen
    console.error("register", reg.error.code);
    return out(410, { ok: false, error: "Der Link ist nicht mehr gültig." });
  }
  await db.from("powertown_documents").update({ scan_status: check.verdict, scan_note: check.note }).eq("storage_path", path);
  return out(200, { ok: true, files: link.data.files_count + 1 });
});
