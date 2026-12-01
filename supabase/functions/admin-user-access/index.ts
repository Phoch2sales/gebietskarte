// Supabase Edge Function: admin-user-access
// Sperrt oder entsperrt einen MultiTool-Zugang vollständig: Anmeldung (Auth-Bann) und Datenzugriff (profiles.active).
//
// Sicherheit:
//  * Aufruf nur mit gültiger Anmeldung (JWT wird geprüft); nur aktive Admins dürfen sperren.
//  * Eigener Zugang und andere Admins können nicht gesperrt werden (keine Selbstaussperrung).
//  * Jede Aktion wird in powertown_action_log protokolliert (falls vorhanden).
//
// Geheimnisse: SUPABASE_URL, SUPABASE_ANON_KEY, SUPABASE_SERVICE_ROLE_KEY (stellt Supabase automatisch bereit), ALLOWED_ORIGINS
// Bereitstellen:  supabase functions deploy admin-user-access      (JWT-Prüfung bleibt an)

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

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

  let body: { user_id?: string; active?: boolean };
  try { body = await req.json(); } catch { return out(400, { ok: false, error: "Ungültige Anfrage." }); }
  if (!body.user_id || !UUID.test(body.user_id) || typeof body.active !== "boolean") return out(400, { ok: false, error: "Ungültige Anfrage." });
  if (body.user_id === who.data.user.id) return out(400, { ok: false, error: "Den eigenen Zugang kannst du nicht sperren." });
  const target = await admin.from("profiles").select("role,email").eq("id", body.user_id).single();
  if (target.error) return out(404, { ok: false, error: "Zugang nicht gefunden." });
  if (target.data.role === "admin") return out(400, { ok: false, error: "Admins können hier nicht gesperrt werden." });

  // 1. Anmeldung sperren bzw. freigeben (876000 h ≈ 100 Jahre; "none" hebt die Sperre auf)
  const ban = await admin.auth.admin.updateUserById(body.user_id, { ban_duration: body.active ? "none" : "876000h" });
  if (ban.error) { console.error("ban", ban.error.message); return out(500, { ok: false, error: "Anmeldung konnte nicht geändert werden." }); }
  // 2. Datenzugriff sperren bzw. freigeben
  const upd = await admin.from("profiles").update({ active: body.active }).eq("id", body.user_id).select().single();
  if (upd.error) return out(500, { ok: false, error: "Anmeldung geändert, Datenzugriff nicht. Bitte erneut versuchen." });
  // Laufende Anmeldungen: Der Bann verhindert jede Verlängerung; bis zum Ablauf (max. 1 Stunde) sperrt active=false alle Daten.

  await admin.from("powertown_action_log").insert({ kind: body.active ? "zugang_entsperrt" : "zugang_gesperrt", target: target.data.email, status: "ok", created_by: who.data.user.id })
    .then(() => {}, () => {});
  return out(200, { ok: true, profile: upd.data });
});
