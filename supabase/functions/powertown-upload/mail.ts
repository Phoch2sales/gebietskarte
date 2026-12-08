// Gemeinsamer Mail-Baustein für die Powertown-Funktionen (wird beim Bereitstellen in jede Funktion kopiert: scripts/sync-shared.sh).
// Versand über Microsoft Graph, ausschließlich vom Postfach MS_SENDER (tarifcheck@phoch2sales.de).
// Texte = Entwurf „Kundenmails“ (Stand 08.12.2026). Verschickt werden Kundenmails nur, wenn powertown_settings.mail_customers = true.

export const SITE = "https://phoch2sales.github.io/gebietskarte/tarifcheck/";
export const MULTITOOL = "https://phoch2sales.github.io/gebietskarte/";

export async function graphToken(): Promise<string> {
  const tenant = Deno.env.get("MS_TENANT_ID"), id = Deno.env.get("MS_CLIENT_ID"), secret = Deno.env.get("MS_CLIENT_SECRET");
  if (!tenant || !id || !secret) throw new Error("Mail-Zugangsdaten fehlen in den Supabase-Secrets.");
  const r = await fetch(`https://login.microsoftonline.com/${encodeURIComponent(tenant)}/oauth2/v2.0/token`, {
    method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ client_id: id, client_secret: secret, scope: "https://graph.microsoft.com/.default", grant_type: "client_credentials" }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok || !j.access_token) throw new Error(`Anmeldung bei Microsoft fehlgeschlagen (${r.status}: ${j.error || "?"})`);
  return j.access_token;
}

export async function sendMail(to: string, subject: string, html: string): Promise<void> {
  const sender = Deno.env.get("MS_SENDER");
  if (!sender) throw new Error("MS_SENDER fehlt.");
  const token = await graphToken();
  const r = await fetch(`https://graph.microsoft.com/v1.0/users/${encodeURIComponent(sender)}/sendMail`, {
    method: "POST", headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: JSON.stringify({ message: { subject, body: { contentType: "HTML", content: html }, toRecipients: [{ emailAddress: { address: to } }] }, saveToSentItems: true }),
  });
  if (r.status !== 202) throw new Error(`Versand abgelehnt (${r.status}): ${(await r.text().catch(() => "")).slice(0, 200)}`);
}

export const esc = (s: unknown) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));
export const fmtDate = (d: string | Date) => new Date(d).toLocaleDateString("de-DE", { timeZone: "Europe/Berlin", day: "2-digit", month: "2-digit", year: "numeric" });
const PRODUCT: Record<string, string> = { strom: "Strom", gas: "Gas", beides: "Strom und Gas" };
const WAY = (pref: string) => pref === "email" ? "per E-Mail" : "per Anruf";

function button(label: string, href: string) {
  return `<p style="margin:18px 0"><a href="${esc(href)}" style="display:inline-block;background:#0d2c54;color:#ffffff;text-decoration:none;font-weight:bold;padding:12px 20px;border-radius:8px">${esc(label)}</a></p>`;
}
function wrap(body: string, requestDate: string) {
  return `<div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;line-height:1.5;color:#1b2430;max-width:560px">${body}
<p>Viele Grüße<br>Florian Pfeufer<br>P² Sales</p>
<hr style="border:0;border-top:1px solid #d8dee6;margin:24px 0 12px">
<p style="font-size:12px;color:#5b6675">Du bekommst diese E-Mail, weil du am ${esc(requestDate)} auf unserer Tarifcheck-Seite eine Anfrage gestellt hast. Du möchtest keine Mails mehr von uns? Antworte einfach mit „Stopp“ oder schreib an tarifcheck@phoch2sales.de.</p>
<p style="font-size:12px;color:#5b6675">P hoch 2 Sales UG (haftungsbeschränkt) · Königsallee 27 · 40212 Düsseldorf · Sitz: Düsseldorf · Geschäftsführer: Gabriele Pfeufer, Florian Pfeufer · Registergericht: Amtsgericht Düsseldorf, HRB 136851 · USt-IdNr. DE458470080 · Telefon +49 211 238 55 199 · <a href="https://www.phoch2sales.de/impressum" style="color:#5b6675">Impressum</a> · <a href="https://www.phoch2sales.de/datenschutz" style="color:#5b6675">Datenschutz</a></p></div>`;
}

export type LeadForMail = { name: string; product: string; contact_pref: string; created_at: string };
export type Mail = { subject: string; html: string };

export const mails = {
  m1_doi(l: LeadForMail, link: string): Mail {
    return { subject: "Bitte bestätige deine Tarifcheck-Anfrage", html: wrap(
      `<p>Hallo ${esc(l.name)},</p><p>danke für deine Anfrage zum Tarifcheck für ${esc(PRODUCT[l.product] || "Strom und Gas")}.</p>
<p>Bitte bestätige kurz, dass die Anfrage von dir kommt:</p>${button("Ja, die Anfrage ist von mir", link)}
<p>Der Link gilt 7 Tage. Erst nach deiner Bestätigung melden wir uns bei dir.</p>
<p>Du hast nichts angefragt? Dann ignoriere diese Mail einfach. Ohne Bestätigung melden wir uns nicht und löschen die Anfrage nach Ablauf der Frist.</p>`, fmtDate(l.created_at)) };
  },
  m2_upload(l: LeadForMail, link: string, until: string): Mail {
    return { subject: "Danke! Jetzt noch deine Abrechnung – ein Foto reicht", html: wrap(
      `<p>Hallo ${esc(l.name)},</p><p>danke für deine Bestätigung. Damit wir deinen Tarif genau prüfen können, brauchen wir deine letzte Jahresabrechnung.</p>
<p>So geht’s:</p><ol><li>Link öffnen und Abrechnung hochladen</li><li>Foto machen oder Datei auswählen. Am wichtigsten ist die Seite mit Verbrauch und Preisen.</li><li>Auf „Fertig – abschicken“ tippen.</li></ol>
${button("Abrechnung hochladen", link)}
<p>Keine Rechnung zur Hand? Tippe auf „Später nachreichen“. Der Link gilt bis ${esc(fmtDate(until))}, du kannst ihn so oft öffnen, wie du möchtest.</p>
<p>Danach melden wir uns ${WAY(l.contact_pref)}, so wie du es dir gewünscht hast.</p>
<p>Deine Unterlagen liegen in einem geschützten Speicher in der EU und sind nur für P² Sales zur Tarifprüfung sichtbar.</p>`, fmtDate(l.created_at)) };
  },
  m3_received(l: LeadForMail): Mail {
    return { subject: "Deine Abrechnung ist angekommen", html: wrap(
      `<p>Hallo ${esc(l.name)},</p><p>deine Abrechnung ist bei uns angekommen – danke!</p>
<p>Wir schauen sie uns an und melden uns ${WAY(l.contact_pref)}, in der Regel innerhalb von 2 Werktagen. Bis dahin musst du nichts weiter tun.</p>
<p>Wichtig: Gewechselt wird nur, wenn du nach unserem Gespräch ausdrücklich zustimmst.</p>`, fmtDate(l.created_at)) };
  },
  m4_later(l: LeadForMail, link: string, until: string): Mail {
    return { subject: "Alles klar – reich deine Abrechnung einfach später nach", html: wrap(
      `<p>Hallo ${esc(l.name)},</p><p>kein Problem. Sobald du deine Abrechnung zur Hand hast, öffne einfach wieder diesen Link:</p>${button("Abrechnung hochladen", link)}
<p>Er gilt noch bis ${esc(fmtDate(until))}.</p>
<p>Du findest die Abrechnung gar nicht? Dann melden wir uns trotzdem ${WAY(l.contact_pref)} und klären den Rest im Gespräch.</p>`, fmtDate(l.created_at)) };
  },
  m5_reminder(l: LeadForMail, link: string, until: string): Mail {
    return { subject: "Kurze Erinnerung: deine Abrechnung für den Tarifcheck", html: wrap(
      `<p>Hallo ${esc(l.name)},</p><p>du hattest einen Tarifcheck angefragt – danke nochmal! Uns fehlt noch deine letzte Jahresabrechnung. Ein Foto reicht:</p>
${button("Abrechnung hochladen", link)}<p>Der Link gilt bis ${esc(fmtDate(until))}.</p>
<p>Du möchtest doch keinen Tarifcheck mehr? Dann antworte einfach mit „Stopp“. Wir melden uns dann nicht mehr.</p>`, fmtDate(l.created_at)) };
  },
  m6_last(l: LeadForMail, link: string, until: string): Mail {
    return { subject: "Letzte Erinnerung: dein Upload-Link läuft in 2 Tagen ab", html: wrap(
      `<p>Hallo ${esc(l.name)},</p><p>dein Link zum Hochladen der Abrechnung gilt noch bis ${esc(fmtDate(until))}:</p>${button("Abrechnung hochladen", link)}
<p>Das ist unsere letzte Erinnerung per E-Mail. Keine Abrechnung zur Hand? Dann melden wir uns trotzdem ${WAY(l.contact_pref)} und klären den Rest im Gespräch.</p>
<p>Du möchtest keinen Tarifcheck mehr? Antworte einfach mit „Stopp“.</p>`, fmtDate(l.created_at)) };
  },
  m7_revoked(l: LeadForMail, when: string): Mail {
    return { subject: "Bestätigung: Wir melden uns nicht mehr", html: wrap(
      `<p>Hallo ${esc(l.name)},</p><p>wir haben deinen Widerruf vom ${esc(fmtDate(when))} erhalten. Ab jetzt melden wir uns nicht mehr bei dir – weder zu deiner Anfrage noch zu Tarifen oder Aktionen.</p>
<p>Deine Daten löschen wir, soweit wir sie nicht aus rechtlichen Gründen aufbewahren müssen. Den Nachweis über deine Einwilligung und deinen Widerruf heben wir so lange auf, wie es rechtlich nötig ist.</p>`, fmtDate(l.created_at)) };
  },
};

// Benachrichtigung an Florian: nur Anfrage-Nummer und Art, keine Namen oder Kontaktdaten.
const KIND: Record<string, string> = {
  neue_anfrage: "Neue Anfrage", doi_bestaetigt: "Anfrage bestätigt (Double-Opt-in)", abrechnung_eingegangen: "Abrechnung eingegangen",
  abrechnung_spaeter: "Kunde reicht die Abrechnung später nach", abrechnung_fehlt: "Abrechnung fehlt seit 2 Tagen", beratungsbereit: "Bereit zur Beratung",
  rueckruf_faellig: "Rückruf fällig", frist: "Kündigungsfrist naht", wiedervorlage: "Wiedervorlage fällig", widerruf: "Widerruf eingegangen",
  antwort: "Kunde hat geantwortet – bitte in Outlook (tarifcheck@) lesen", antwort_unbekannt: "Mail von unbekannter Adresse in tarifcheck@",
};
export function digest(items: { kind: string; lead_ref: string | null; created_at: string }[]): Mail {
  const rows = items.map((n) => `<tr><td style="padding:4px 10px 4px 0">${esc(new Date(n.created_at).toLocaleString("de-DE", { timeZone: "Europe/Berlin", dateStyle: "short", timeStyle: "short" }))}</td><td style="padding:4px 10px 4px 0"><b>${esc(KIND[n.kind] || n.kind)}</b></td><td style="padding:4px 0">#${esc(n.lead_ref || "–")}</td></tr>`).join("");
  const first = items.length === 1 ? (KIND[items[0].kind] || items[0].kind) + " #" + (items[0].lead_ref || "") : `${items.length} neue Hinweise`;
  return { subject: `Powertown: ${first}`, html: `<div style="font-family:Arial,Helvetica,sans-serif;font-size:14px;color:#1b2430"><p>Hallo Florian,</p><p>im Powertown-CRM gibt es Neues:</p><table style="border-collapse:collapse">${rows}</table>${button("Im MultiTool öffnen", MULTITOOL)}<p style="font-size:12px;color:#5b6675">Diese Mail enthält bewusst keine Namen oder Kontaktdaten. Details siehst du nur im MultiTool (Reiter Powertown).</p></div>` };
}

// Upload-Link verschlüsselt ablegen/lesen (AES-GCM, Schlüssel aus dem Service-Schlüssel abgeleitet)
async function aesKey(): Promise<CryptoKey> {
  const base = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
  const raw = await crypto.subtle.digest("SHA-256", new TextEncoder().encode("powertown-upload-link-v1:" + base));
  return crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
}
const b64 = (u: Uint8Array) => btoa(String.fromCharCode(...u));
const unb64 = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
export async function sealToken(tok: string): Promise<string> {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, await aesKey(), new TextEncoder().encode(tok)));
  return b64(iv) + "." + b64(ct);
}
export async function openToken(s: string): Promise<string | null> {
  try { const [iv, ct] = s.split("."); return new TextDecoder().decode(await crypto.subtle.decrypt({ name: "AES-GCM", iv: unb64(iv) }, await aesKey(), unb64(ct))); }
  catch { return null; }
}
export async function sha256hex(s: string): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(d)].map((x) => x.toString(16).padStart(2, "0")).join("");
}
