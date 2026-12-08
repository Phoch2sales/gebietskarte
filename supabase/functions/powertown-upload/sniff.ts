// Prüft Dateien am Inhalt (nicht am Namen oder an der Angabe des Browsers).
export const MAX_BYTES = 15 * 1024 * 1024;
export const TOKEN_RE = /^[0-9a-f]{64}$/;

export type Kind = { mime: string; ext: string };

export function sniff(b: Uint8Array): Kind | null {
  const s = (o: number, t: string) => [...t].every((c, i) => b[o + i] === c.charCodeAt(0));
  if (b.length >= 5 && s(0, "%PDF-")) return { mime: "application/pdf", ext: "pdf" };
  if (b.length >= 3 && b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff) return { mime: "image/jpeg", ext: "jpg" };
  if (b.length >= 8 && [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a].every((x, i) => b[i] === x)) return { mime: "image/png", ext: "png" };
  if (b.length >= 12 && s(4, "ftyp")) {
    const brand = String.fromCharCode(...b.slice(8, 12));
    if (["heic", "heix", "hevc", "hevx", "heim", "heis"].includes(brand)) return { mime: "image/heic", ext: "heic" };
    if (["mif1", "msf1"].includes(brand)) return { mime: "image/heif", ext: "heif" };
  }
  return null;
}

// PDF mit eingebettetem JavaScript oder automatischen Aktionen ablehnen (einfache Vorprüfung, kein Virenscanner)
export function riskyPdf(b: Uint8Array): boolean {
  const txt = new TextDecoder("latin1").decode(b.length > 4_000_000 ? b.slice(0, 4_000_000) : b);
  return /\/JavaScript|\/JS\s*[(<]|\/Launch|\/EmbeddedFile|\/OpenAction\s*<<[^>]*\/S\s*\/JavaScript/.test(txt);
}

export async function sha256hex(b: Uint8Array): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", b as BufferSource);
  return [...new Uint8Array(d)].map((x) => x.toString(16).padStart(2, "0")).join("");
}

// ------------------------------------------------------------------------------------------------
// Erweiterte Inhaltsprüfung (Punkt 7). Kein Virenscanner, aber prüft genau die Wege, über die Dateien Schaden anrichten:
//  * PDF: aktive Inhalte (JavaScript, Startaktionen, eingebettete Dateien, Formular-Übermittlung, XFA, Flash/RichMedia),
//         auch in komprimierten Bereichen und in verschleierter Schreibweise (#xx in Namen).
//  * Bilder: Aufbau wird geprüft; angehängte fremde Daten (ZIP, PDF, Programme, Skripte) werden erkannt.
// Ergebnis: "sauber" (bestanden), "ausstehend" (nicht prüfbar, z. B. verschlüsselte PDF) oder Ablehnung.
export type Inspect = { verdict: "sauber" | "ausstehend" | "ablehnen"; note: string };

const RISKY_PDF = /\/(JavaScript|JS|Launch|RichMedia|XFA|SubmitForm|ImportData|GoToE|GoToR|Sound|Movie)\b/;
const EMBEDDED_PDF = /\/EmbeddedFiles?\b/;  // z. B. E-Rechnung (ZUGFeRD) – nicht ablehnen, aber Sichtprüfung
const FOREIGN = [ [0x50, 0x4b, 0x03, 0x04], [0x25, 0x50, 0x44, 0x46], [0x7f, 0x45, 0x4c, 0x46], [0x3c, 0x73, 0x63, 0x72, 0x69, 0x70, 0x74], [0x3c, 0x3f, 0x70, 0x68, 0x70], [0x4d, 0x5a, 0x90, 0x00] ];

function findSeq(b: Uint8Array, seq: number[], from = 0): number {
  outer: for (let i = from; i <= b.length - seq.length; i++) { for (let j = 0; j < seq.length; j++) if (b[i + j] !== seq[j]) continue outer; return i; }
  return -1;
}
const hasForeign = (b: Uint8Array) => FOREIGN.some((s) => findSeq(b, s) >= 0);
const unescapeNames = (t: string) => t.replace(/\/[^\s/<>\[\]()]+/g, (n) => n.replace(/#([0-9a-fA-F]{2})/g, (_, h) => String.fromCharCode(parseInt(h, 16))));

async function inflate(data: Uint8Array): Promise<Uint8Array | null> {
  // entpackt so viel wie möglich – auch wenn am Ende Restbytes stehen (häufig bei PDF-Bereichen)
  let end = data.length; while (end > 0 && (data[end - 1] === 0x0a || data[end - 1] === 0x0d)) end--;
  const parts: Uint8Array[] = []; let n = 0;
  try {
    const ds = new DecompressionStream("deflate"); const w = ds.writable.getWriter();
    w.write(data.subarray(0, end) as unknown as Uint8Array<ArrayBuffer>).catch(() => {}); w.close().catch(() => {});
    const r = ds.readable.getReader();
    while (true) { const { value, done } = await r.read(); if (done) break; parts.push(value); n += value.length; if (n > 20_000_000) { r.cancel(); break; } }
  } catch { /* Restbytes oder kaputte Daten: Bisheriges trotzdem prüfen */ }
  if (!n) return null;
  const out = new Uint8Array(n); let o = 0; for (const p of parts) { out.set(p.subarray(0, Math.min(p.length, n - o)), o); o += p.length; if (o >= n) break; }
  return out;
}

export async function inspect(b: Uint8Array, mime: string): Promise<Inspect> {
  if (mime === "application/pdf") {
    const latin = new TextDecoder("latin1");
    const txt = latin.decode(b);
    if (RISKY_PDF.test(unescapeNames(txt))) return { verdict: "ablehnen", note: "PDF mit aktiven Inhalten" };
    let embedded = EMBEDDED_PDF.test(unescapeNames(txt));
    if (/\/Encrypt\b/.test(txt)) return { verdict: "ausstehend", note: "PDF ist verschlüsselt – Inhalt nicht prüfbar, bitte nur nach Sichtprüfung öffnen" };
    // komprimierte Bereiche entpacken und ebenfalls prüfen (höchstens 300 Bereiche)
    const re = /stream\r?\n/g; let m: RegExpExecArray | null; let count = 0;
    while ((m = re.exec(txt)) && count < 300) {
      const start = m.index + m[0].length, end = txt.indexOf("endstream", start);
      if (end < 0) break;
      count++;
      const raw = await inflate(b.subarray(start, end));
      const inner = raw ? unescapeNames(latin.decode(raw)) : "";
      if (RISKY_PDF.test(inner)) return { verdict: "ablehnen", note: "PDF mit aktiven Inhalten (versteckt)" };
      if (EMBEDDED_PDF.test(inner)) embedded = true;
      re.lastIndex = end;
    }
    if (embedded) return { verdict: "ausstehend", note: "PDF enthält eingebettete Dateien (z. B. E-Rechnung) – bitte erst nach Sichtprüfung öffnen" };
    return { verdict: "sauber", note: `Inhaltsprüfung bestanden (PDF, ${count} Bereiche geprüft) – kein Virenscanner` };
  }
  if (mime === "image/jpeg") {
    let eoi = -1; for (let i = b.length - 2; i >= Math.max(0, b.length - 65536); i--) if (b[i] === 0xff && b[i + 1] === 0xd9) { eoi = i; break; }
    if (eoi < 0) return { verdict: "ablehnen", note: "JPG unvollständig" };
    if (hasForeign(b.subarray(eoi + 2))) return { verdict: "ablehnen", note: "JPG mit angehängten fremden Daten" };
    return { verdict: "sauber", note: "Inhaltsprüfung bestanden (JPG) – kein Virenscanner" };
  }
  if (mime === "image/png") {
    let p = 8, sawEnd = false;
    while (p + 8 <= b.length) {
      const len = (b[p] << 24 | b[p + 1] << 16 | b[p + 2] << 8 | b[p + 3]) >>> 0;
      const type = String.fromCharCode(b[p + 4], b[p + 5], b[p + 6], b[p + 7]);
      p += 12 + len;
      if (type === "IEND") { sawEnd = true; break; }
      if (len > b.length) break;
    }
    if (!sawEnd) return { verdict: "ablehnen", note: "PNG unvollständig" };
    if (hasForeign(b.subarray(p))) return { verdict: "ablehnen", note: "PNG mit angehängten fremden Daten" };
    return { verdict: "sauber", note: "Inhaltsprüfung bestanden (PNG) – kein Virenscanner" };
  }
  // HEIC/HEIF: Aufbau ist komplex; fremde Dateien darin erkennen, sonst Sichtprüfung
  if (hasForeign(b)) return { verdict: "ablehnen", note: "HEIC mit fremden Daten" };
  return { verdict: "sauber", note: "Inhaltsprüfung bestanden (HEIC, nur Grundprüfung) – kein Virenscanner" };
}
