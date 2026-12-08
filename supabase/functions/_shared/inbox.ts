// Antworten im Postfach tarifcheck@ lesen und dem passenden Lead zuordnen (ohne KI).
//  * Nur Lesen (Exchange-Rolle „Application Mail.Read“, beschränkt auf tarifcheck@). Nichts wird gelöscht, verschoben oder als gelesen markiert.
//  * Zuordnung über die Absenderadresse. Im Verlauf: „Kunde hat geantwortet“ mit Betreff. Inhalt bleibt in Outlook.
//  * Eindeutiges „Stopp“ (am Anfang der Antwort oder im Betreff) → alle Kontakt-/Werbe-Einwilligungen widerrufen.
//  * Abwesenheitsnotizen werden nur vermerkt.
import type { SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import { graphToken } from "./mail.ts";

const STOP = /^(re:\s*|aw:\s*|wg:\s*|fw:\s*)*\s*(stopp?|stop!?|abmelden|abmeldung|widerruf|keine (weiteren )?(e-?mails|mails|nachrichten|anrufe)|bitte (nicht mehr|keine) (kontaktieren|melden|anrufen|schreiben))\b/i;
const AUTO = /^(automatische antwort|automatic reply|abwesen|out of office|abwesenheitsnotiz|undeliverable|unzustellbar|delivery status)/i;

type Msg = { id: string; subject: string | null; bodyPreview: string | null; receivedDateTime: string; from?: { emailAddress?: { address?: string } } };

export async function processInbox(db: SupabaseClient, since: string | null): Promise<{ read: number; matched: number; stopped: number; unknown: number; until: string }> {
  const sender = Deno.env.get("MS_SENDER")!;
  const token = await graphToken();
  const start = since || new Date(Date.now() - 86_400_000).toISOString();
  const url = `https://graph.microsoft.com/v1.0/users/${encodeURIComponent(sender)}/mailFolders/inbox/messages?` + new URLSearchParams({
    "$filter": `receivedDateTime gt ${start}`, "$orderby": "receivedDateTime asc", "$top": "50",
    "$select": "id,subject,bodyPreview,receivedDateTime,from" });
  const r = await fetch(url, { headers: { Authorization: `Bearer ${token}` } });
  if (!r.ok) throw new Error(`Postfach lesen fehlgeschlagen (${r.status})`);
  const list = ((await r.json()).value || []) as Msg[];
  let matched = 0, stopped = 0, unknown = 0, until = start;
  for (const m of list) {
    until = m.receivedDateTime;
    const from = (m.from?.emailAddress?.address || "").trim().toLowerCase();
    if (!from || from === sender.toLowerCase()) continue;
    const subject = (m.subject || "").slice(0, 150);
    const lead = await db.from("powertown_leads").select("id,ref").eq("email", from).order("created_at", { ascending: false }).limit(1).maybeSingle();
    if (!lead.data) { unknown++; await db.from("powertown_notifications").insert({ kind: "antwort_unbekannt", lead_ref: null }); continue; }
    matched++;
    const auto = AUTO.test(subject);
    const firstLine = (m.bodyPreview || "").replace(/\s+/g, " ").trim().slice(0, 120);
    const isStop = !auto && (STOP.test(firstLine) || STOP.test(subject.replace(/^(re|aw|wg|fw):\s*/gi, "")));
    await db.from("powertown_lead_events").insert({ lead_id: lead.data.id, kind: "notiz", created_by: null,
      note: (auto ? "Automatische Antwort eingegangen: " : "Kunde hat geantwortet: ") + (subject || "(ohne Betreff)") + (isStop ? " – als „Stopp“ erkannt" : "") });
    if (isStop) {
      const cons = await db.from("powertown_consents").select("id").eq("lead_id", lead.data.id).is("revoked_at", null)
        .in("kind", ["email_kontakt", "telefon_beratung", "whatsapp_kontakt", "werbung"]);
      for (const c of cons.data || []) await db.rpc("powertown_revoke_consent", { p_consent: c.id, p_via: "Antwort-Mail „Stopp“" });
      stopped++;
    } else if (!auto) {
      await db.from("powertown_notifications").insert({ kind: "antwort", lead_ref: lead.data.ref });
    }
  }
  return { read: list.length, matched, stopped, unknown, until };
}
