// P² Wechselmeister – Schnittstellen zu Stromkreis (egON) und stromschalten.de
// Supabase Edge Function "wechselmeister-sync". Nur für Admins (P²-Login).
// Aktionen: status | sync_tariffs | transfer
// Zugangsdaten liegen ausschließlich als Secrets der Edge Function, nie in der Datenbank oder im Browser:
//   STROMKREIS_API_URL, STROMKREIS_API_KEY        (Stromkreis / egON)
//   STROMSCHALTEN_API_URL, STROMSCHALTEN_API_KEY  (stromschalten.de)
// Sobald die API-Dokumentationen vorliegen, werden nur die mit „ANPASSEN“ markierten Stellen in den Adaptern ergänzt.
// Stand im Repository: aus Supabase übernommen am 01.12.2026, ergänzt um die Prüfung wm_transfer_allowed vor jeder Übermittlung.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.117.2';

const ORIGINS = ['https://phoch2sales.github.io'];

// Einheitliches Format, in das jede Schnittstelle übersetzt wird
export type TariffIn = {
  external_id: string; commodity: 'strom' | 'gas'; name: string; provider: string;
  arbeitspreis_ct: number; grundpreis_monat: number; bonus_eur?: number;
  laufzeit_monate?: number; preisgarantie_monate?: number; oeko?: boolean;
  plz_from?: string | null; plz_to?: string | null; min_kwh?: number | null; max_kwh?: number | null; hinweis?: string;
  provision_eur?: number | null; // Provision, die P² je Abschluss erhält (falls die Schnittstelle sie liefert)
};
const provOf = (t: any) => { const v = t.provision_eur ?? t.provision ?? t.commission ?? t.verguetung; return v === undefined || v === null || v === '' ? null : num(v); };
export type OrderOut = { external_ref: string; status: string; raw?: unknown };

type Adapter = {
  id: 'stromkreis' | 'stromschalten'; name: string; secrets: [string, string];
  fetchTariffs(cfg: { url: string; key: string }): Promise<TariffIn[]>;
  submitOrder(cfg: { url: string; key: string }, order: any): Promise<OrderOut>;
};

async function api(cfg: { url: string; key: string }, path: string, init: RequestInit = {}) {
  const r = await fetch(cfg.url.replace(/\/+$/, '') + path, {
    ...init,
    headers: { Authorization: 'Bearer ' + cfg.key, 'Content-Type': 'application/json', Accept: 'application/json', ...(init.headers || {}) },
    signal: AbortSignal.timeout(20000)
  });
  const text = await r.text();
  let data: any = null; try { data = text ? JSON.parse(text) : null; } catch { data = text; }
  if (!r.ok) throw new Error(`Schnittstelle antwortet mit ${r.status}: ${typeof data === 'string' ? data.slice(0, 200) : JSON.stringify(data).slice(0, 200)}`);
  return data;
}
const num = (v: unknown, d = 0) => { const n = Number(String(v ?? '').replace(',', '.')); return Number.isFinite(n) ? n : d; };
const commodityOf = (v: unknown): 'strom' | 'gas' => /gas/i.test(String(v)) ? 'gas' : 'strom';

// Gemeinsame Übersetzung Auftrag -> Schnittstelle (ANPASSEN an die jeweilige Doku)
function orderPayload(o: any) {
  return {
    reference: o.ref,
    commodity: o.commodity,
    tariff_id: o.tariff?.external_id ?? null,
    customer: { first_name: o.first_name, last_name: o.last_name, email: o.email, phone: o.phone },
    delivery_address: { street: o.street, zip: o.plz, city: o.city },
    consumption_kwh: o.consumption,
    previous_supplier: o.prev_provider || null,
    meter_number: o.meter_no || null,
    consents: { order: o.consent_order, reminder: o.consent_reminder, privacy: o.consent_privacy, optin_at: o.optin_at }
  };
}

export const ADAPTERS: Record<string, Adapter> = {
  stromkreis: {
    id: 'stromkreis', name: 'Stromkreis (egON)', secrets: ['STROMKREIS_API_URL', 'STROMKREIS_API_KEY'],
    async fetchTariffs(cfg) {
      const data = await api(cfg, '/tariffs'); // ANPASSEN: Endpunkt laut egON-Doku
      const list: any[] = Array.isArray(data) ? data : (data?.tariffs || data?.items || []);
      return list.map(t => ({ // ANPASSEN: Feldnamen laut egON-Doku
        external_id: String(t.id ?? t.tariff_id), commodity: commodityOf(t.commodity ?? t.sparte), name: String(t.name ?? t.tariff_name ?? ''),
        provider: String(t.provider ?? t.supplier ?? t.versorger ?? ''), arbeitspreis_ct: num(t.arbeitspreis_ct ?? t.energy_price_ct),
        grundpreis_monat: num(t.grundpreis_monat ?? t.base_price_month), bonus_eur: num(t.bonus_eur ?? t.bonus),
        laufzeit_monate: num(t.laufzeit_monate ?? t.term_months, 12), preisgarantie_monate: num(t.preisgarantie_monate ?? t.price_guarantee_months, 12),
        oeko: !!(t.oeko ?? t.green), plz_from: t.plz_from ?? null, plz_to: t.plz_to ?? null,
        provision_eur: provOf(t) // ANPASSEN: Feldname der Provision laut egON-Doku
      }));
    },
    async submitOrder(cfg, o) {
      const data = await api(cfg, '/orders', { method: 'POST', body: JSON.stringify(orderPayload(o)) }); // ANPASSEN
      return { external_ref: String(data?.id ?? data?.order_id ?? data?.reference ?? ''), status: String(data?.status ?? 'übermittelt'), raw: data };
    }
  },
  stromschalten: {
    id: 'stromschalten', name: 'stromschalten.de', secrets: ['STROMSCHALTEN_API_URL', 'STROMSCHALTEN_API_KEY'],
    async fetchTariffs(cfg) {
      const data = await api(cfg, '/tariffs'); // ANPASSEN: Endpunkt laut stromschalten-Doku
      const list: any[] = Array.isArray(data) ? data : (data?.tariffs || data?.items || []);
      return list.map(t => ({ // ANPASSEN: Feldnamen laut stromschalten-Doku
        external_id: String(t.id), commodity: commodityOf(t.commodity ?? t.type), name: String(t.name ?? ''),
        provider: String(t.provider ?? t.supplier ?? ''), arbeitspreis_ct: num(t.arbeitspreis_ct ?? t.work_price_ct),
        grundpreis_monat: num(t.grundpreis_monat ?? t.base_price_month), bonus_eur: num(t.bonus_eur ?? t.bonus),
        laufzeit_monate: num(t.laufzeit_monate ?? t.duration_months, 12), preisgarantie_monate: num(t.preisgarantie_monate ?? t.guarantee_months, 12),
        oeko: !!(t.oeko ?? t.eco), plz_from: t.plz_from ?? null, plz_to: t.plz_to ?? null,
        provision_eur: provOf(t) // ANPASSEN: Feldname der Provision laut stromschalten-Doku
      }));
    },
    async submitOrder(cfg, o) {
      const data = await api(cfg, '/orders', { method: 'POST', body: JSON.stringify(orderPayload(o)) }); // ANPASSEN
      return { external_ref: String(data?.id ?? data?.order_id ?? ''), status: String(data?.status ?? 'übermittelt'), raw: data };
    }
  }
};

function cfgOf(a: Adapter) {
  const url = Deno.env.get(a.secrets[0]) || '', key = Deno.env.get(a.secrets[1]) || '';
  return url && key ? { url, key } : null;
}
function needCfg(a: Adapter) {
  const c = cfgOf(a);
  if (!c) throw new Error(`${a.name} ist noch nicht eingerichtet: Secrets ${a.secrets.join(' und ')} fehlen in Supabase.`);
  return c;
}
const validTariff = (t: TariffIn) => t.external_id && t.name && t.arbeitspreis_ct > 0 && t.arbeitspreis_ct < 200 && t.grundpreis_monat >= 0 && t.grundpreis_monat < 500;

function cors(origin: string | null) {
  const o = origin && ORIGINS.includes(origin) ? origin : ORIGINS[0];
  return { 'Access-Control-Allow-Origin': o, 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type', 'Access-Control-Allow-Methods': 'POST, OPTIONS', 'Vary': 'Origin' };
}
const json = (b: unknown, s: number, h: Record<string, string>) => new Response(JSON.stringify(b), { status: s, headers: { ...h, 'Content-Type': 'application/json' } });

export async function handle(req: Request, deps = { createClient }) {
  const h = cors(req.headers.get('Origin'));
  if (req.method === 'OPTIONS') return new Response('ok', { headers: h });
  if (req.method !== 'POST') return json({ error: 'Nur POST' }, 405, h);
  try {
    const url = Deno.env.get('SUPABASE_URL')!, anon = Deno.env.get('SUPABASE_ANON_KEY')!, service = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
    const userDb = deps.createClient(url, anon, { global: { headers: { Authorization: req.headers.get('Authorization') || '' } }, auth: { persistSession: false } });
    const { data: u } = await userDb.auth.getUser();
    if (!u || !u.user) return json({ error: 'Nicht angemeldet' }, 401, h);
    const { data: adm } = await userDb.rpc('is_admin');
    if (adm !== true) return json({ error: 'Nur für Admins' }, 403, h);
    const db = deps.createClient(url, service, { auth: { persistSession: false } });
    const body = await req.json().catch(() => ({}));
    const action = String(body.action || '');

    if (action === 'status') {
      const { data: rows } = await db.from('wm_integrations').select('*');
      return json({ integrations: Object.values(ADAPTERS).map(a => {
        const r = (rows || []).find((x: any) => x.id === a.id) || {};
        return { id: a.id, name: a.name, configured: !!cfgOf(a), secrets: a.secrets, enabled: !!r.enabled, mode: r.mode || 'test', last_sync_at: r.last_sync_at || null, last_status: r.last_status || '' };
      }) }, 200, h);
    }

    const a = ADAPTERS[String(body.provider || '')];
    if (!a) return json({ error: 'Unbekannte Schnittstelle' }, 400, h);

    if (action === 'sync_tariffs') {
      const cfg = needCfg(a);
      let list: TariffIn[] = [];
      try { list = await a.fetchTariffs(cfg); }
      catch (e) { await db.from('wm_integrations').update({ last_status: 'Fehler: ' + String((e as Error).message).slice(0, 250) }).eq('id', a.id); throw e; }
      const good = list.filter(validTariff);
      let n = 0, np = 0;
      for (const t of good) {
        const row = { source: a.id, external_id: t.external_id, commodity: t.commodity, name: t.name.slice(0, 80), provider: (t.provider || '').slice(0, 80),
          arbeitspreis_ct: t.arbeitspreis_ct, grundpreis_monat: t.grundpreis_monat, bonus_eur: t.bonus_eur || 0,
          laufzeit_monate: t.laufzeit_monate ?? 12, preisgarantie_monate: t.preisgarantie_monate ?? 12, oeko: !!t.oeko,
          plz_from: t.plz_from || null, plz_to: t.plz_to || null, min_kwh: t.min_kwh ?? null, max_kwh: t.max_kwh ?? null,
          hinweis: (t.hinweis || '').slice(0, 300), demo: false, updated_at: new Date().toISOString() };
        const { data: saved, error } = await db.from('wm_tariffs').upsert(row, { onConflict: 'source,external_id' }).select('id').single();
        if (error) continue;
        n++;
        const pv = t.provision_eur;
        if (saved && pv !== null && pv !== undefined && pv >= 0 && pv < 5000) {
          const { error: pe } = await db.from('wm_tariff_provision').upsert({ tariff_id: saved.id, provision_eur: Math.round(pv * 100) / 100, updated_at: new Date().toISOString() }, { onConflict: 'tariff_id' });
          if (!pe) np++;
        }
      }
      const msg = `${n} von ${list.length} Tarifen übernommen` + (np ? `, ${np} mit Provision` : '') + (list.length - good.length ? `, ${list.length - good.length} unvollständig übersprungen` : '');
      await db.from('wm_integrations').update({ last_sync_at: new Date().toISOString(), last_status: msg }).eq('id', a.id);
      return json({ ok: true, imported: n, total: list.length, message: msg }, 200, h);
    }

    if (action === 'transfer') {
      const id = String(body.order_id || '');
      if (!/^[0-9a-f-]{36}$/.test(id)) return json({ error: 'Auftrag fehlt' }, 400, h);
      const { data: o } = await db.from('wm_orders').select('*').eq('id', id).single();
      if (!o) return json({ error: 'Auftrag nicht gefunden' }, 404, h);
      if (o.kind !== 'auftrag' || !o.tariff) return json({ error: 'Nur Aufträge mit gewähltem Tarif können übermittelt werden.' }, 400, h);
      if (!o.consent_order) return json({ error: 'Der Kunde hat den Wechselauftrag nicht bestätigt.' }, 400, h);
      // Freigabe-Pflicht (wechselmeister_freigabe.sql): nur mit bestätigter, nicht widerrufener Freigabe für genau diesen Tarif
      const { data: allowed, error: ae } = await db.rpc('wm_transfer_allowed', { p_order: id });
      if (ae || allowed !== true) return json({ error: 'Keine bestätigte Wechselfreigabe des Kunden für genau diesen Tarif. Übermittlung gesperrt.' }, 403, h);
      if (['uebermittelt', 'aktiv'].includes(o.status) && !body.force) return json({ error: 'Dieser Auftrag wurde bereits übermittelt.' }, 409, h);
      const cfg = needCfg(a);
      const log = Array.isArray(o.transfer_log) ? o.transfer_log : [];
      try {
        const res = await a.submitOrder(cfg, o);
        log.push({ at: new Date().toISOString(), provider: a.id, ok: true, status: res.status, external_ref: res.external_ref });
        await db.from('wm_orders').update({ status: 'uebermittelt', transfer_target: a.id, external_ref: res.external_ref || null, transfer_at: new Date().toISOString(), transfer_log: log }).eq('id', id);
        return json({ ok: true, external_ref: res.external_ref, status: res.status }, 200, h);
      } catch (e) {
        log.push({ at: new Date().toISOString(), provider: a.id, ok: false, error: String((e as Error).message).slice(0, 300) });
        await db.from('wm_orders').update({ transfer_log: log }).eq('id', id);
        throw e;
      }
    }
    return json({ error: 'Unbekannte Aktion' }, 400, h);
  } catch (e) {
    return json({ error: e instanceof Error ? e.message : 'Fehler' }, 500, h);
  }
}

if (!Deno.env.get('WM_TEST')) Deno.serve(req => handle(req));
