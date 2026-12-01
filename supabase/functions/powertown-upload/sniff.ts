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
  const d = await crypto.subtle.digest("SHA-256", b);
  return [...new Uint8Array(d)].map((x) => x.toString(16).padStart(2, "0")).join("");
}
