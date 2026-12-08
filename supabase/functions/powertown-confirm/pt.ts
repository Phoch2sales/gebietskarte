// Gemeinsame Hilfen für Powertown-Funktionen (wird mit scripts/sync-shared.sh in jede Funktion kopiert).
import type { SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import { type Mail, sendMail } from "./mail.ts";

export type Settings = { mail_inbox: boolean; inbox_checked_at: string | null; mail_customers: boolean; notify_florian: boolean; notify_email: string | null; owner_id: string | null; cron_last_daily: string | null };

export async function settings(db: SupabaseClient): Promise<Settings> {
  const r = await db.from("powertown_settings").select("*").eq("id", 1).maybeSingle();
  return (r.data as Settings) || { mail_inbox: false, inbox_checked_at: null, mail_customers: false, notify_florian: false, notify_email: null, owner_id: null, cron_last_daily: null };
}

// Mails 2–6 nur mit gültiger Kontakt-Einwilligung (E-Mail oder Telefon – siehe Prüffrage 2 im Prüfpaket)
export async function mayContact(db: SupabaseClient, leadId: string): Promise<boolean> {
  for (const kind of ["email_kontakt", "telefon_beratung"]) {
    const r = await db.rpc("powertown_valid_consent", { p_lead: leadId, p_kind: kind });
    if (!r.error && r.data) return true;
  }
  return false;
}

export async function alreadySent(db: SupabaseClient, leadId: string, tag: string): Promise<boolean> {
  const r = await db.from("powertown_lead_events").select("id", { count: "exact", head: true }).eq("lead_id", leadId).eq("kind", "mail").like("note", tag + "%");
  return (r.count || 0) > 0;
}

// Kundenmail senden und protokollieren. tag z. B. "Mail 2" – steht am Anfang der Protokollnotiz (keine Personendaten).
export async function sendCustomerMail(db: SupabaseClient, lead: { id: string; email: string | null }, tag: string, m: Mail): Promise<boolean> {
  if (!lead.email) return false;
  try {
    await sendMail(lead.email, m.subject, m.html);
    await db.from("powertown_lead_events").insert({ lead_id: lead.id, kind: "mail", note: `${tag} gesendet: ${m.subject}`, created_by: null });
    return true;
  } catch (e) {
    console.error("mail", tag, e instanceof Error ? e.message.slice(0, 200) : "?");
    await db.from("powertown_lead_events").insert({ lead_id: lead.id, kind: "notiz", note: `${tag} konnte nicht gesendet werden – bitte prüfen.`, created_by: null }).then(() => {}, () => {});
    return false;
  }
}

export async function florianAddress(db: SupabaseClient, s: Settings): Promise<string | null> {
  if (s.notify_email) return s.notify_email;
  if (!s.owner_id) return null;
  const u = await db.auth.admin.getUserById(s.owner_id);
  return u.data?.user?.email || null;
}
