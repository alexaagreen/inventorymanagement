// inventory-ledger v0.17.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
//
// Error codes → HTTP status (spec §6.0) and Norwegian/English user-facing text for the UI.
// Isomorphic: no server imports, safe in React.

export const STATUS_BY_CODE = {
  VALIDATION: 400,
  UNAUTHORIZED: 401,
  ITEM_NOT_FOUND: 404,
  LOCATION_NOT_FOUND: 404,
  PO_NOT_FOUND: 404,
  SUPPLIER_NOT_FOUND: 404,
  LOT_NOT_FOUND: 404,
  NOT_FOUND: 404,
  METHOD_NOT_ALLOWED: 405,
  DUPLICATE_REF: 409,
  LAYER_CONSUMED: 409,
  PO_LOCKED: 409,
  ALREADY_REVERSED: 409,
  LANDED_COST_POSTED: 409,
  LOT_CONFLICT: 409,
  RECONCILE_RUNNING: 409,
  IMMUTABLE: 409,
  ATTACHMENT_TOO_LARGE: 413,
  UNSUPPORTED_MEDIA_TYPE: 415,
  INSUFFICIENT_STOCK: 422,
  COST_REQUIRED: 422,
  LOT_REQUIRED: 422,
  ITEM_NOT_PURCHASABLE: 422,
  OVER_RECEIPT: 422,
  PO_STATUS_INVALID: 422,
  UPSTREAM: 502,
  INTERNAL: 500,
};

export class InventoryError extends Error {
  constructor(code, message, details = {}, status) {
    super(message);
    this.name = 'InventoryError';
    this.code = code;
    this.details = details || {};
    this.status = status || STATUS_BY_CODE[code] || 500;
  }
  toJSON() {
    return { error: { code: this.code, message: this.message, details: this.details } };
  }
}

/** Converts a pg error from inv._raise() (P0001 "CODE: text", detail=json) into an InventoryError. */
export function fromPgError(err) {
  if (err instanceof InventoryError) return err;
  if (err && err.code === 'P0001') {
    const m = /^([A-Z_]+):\s*([\s\S]*)$/.exec(err.message || '');
    if (m) {
      let details = {};
      try { details = err.detail ? JSON.parse(err.detail) : {}; } catch { details = { detail: err.detail }; }
      return new InventoryError(m[1], m[2], details);
    }
  }
  // Invalid input rejected by Postgres itself (uuid, number, date, enum)
  if (err && ['22P02', '22007', '22008', '22003', '23502', '23514'].includes(err.code)) {
    return new InventoryError('VALIDATION', err.message, { pg_code: err.code });
  }
  return new InventoryError('INTERNAL', err?.message || 'Internal error', {}, 500);
}

const TEXT = {
  // Intentionally Norwegian: user-facing strings for shops whose UI is in Norwegian.
  no: {
    INSUFFICIENT_STOCK: (d) => d.on_hand != null
      ? `Ikke nok på lager (${Number(d.on_hand)} ${d.lot ? `i batch ${d.lot} ` : ''}på ${d.location || 'lokasjonen'}, prøvde å ta ${Number(d.requested)})`
      : 'Ikke nok på lager',
    COST_REQUIRED: (d) => `Varen ${d.sku || ''} har ingen kosthistorikk — oppgi enhetskost`.replace('  ', ' '),
    OVER_RECEIPT: (d) => `Mer enn bestilt: ${d.sku || ''} bestilt ${Number(d.qty_ordered)}, mottatt ${Number(d.qty_received)}`,
    LAYER_CONSUMED: () => 'Varene fra denne bevegelsen er allerede solgt eller flyttet — lag en justering i stedet',
    ALREADY_REVERSED: () => 'Dette er allerede reversert',
    LANDED_COST_POSTED: (d) => `Varemottaket har fordelt frakt/toll (${d.landed_costs || 'landed cost'}) — reverser den først`,
    PO_LOCKED: () => 'Innkjøpsordren er låst for endringer',
    PO_STATUS_INVALID: () => 'Ugyldig statusendring for innkjøpsordren',
    ITEM_NOT_FOUND: (d) => (d.supplier_sku || d.gtin) && !d.sku
      ? `Leverandørvaren ${d.supplier_sku || d.gtin}${d.description ? ` (${d.description})` : ''} er ikke koblet til en av våre varer — velg SKU`
      : `Fant ikke varen ${d.sku || ''}`.trim(),
    LOCATION_NOT_FOUND: (d) => `Fant ikke lokasjonen ${d.location || ''}`.trim(),
    SUPPLIER_NOT_FOUND: (d) => `Fant ikke leverandøren ${d.supplier || ''}`.trim(),
    RECONCILE_RUNNING: () => 'En ordreavstemming kjører allerede — vent til den er ferdig',
    ITEM_NOT_PURCHASABLE: (d) => `${d.sku || 'Varen'} kan ikke bestilles (${d.status === 'deprecated' ? 'utgått' : 'ikke kjøp inn'}). Endre status på varen først`,
    LOT_REQUIRED: (d) => `${d.sku || 'Varen'} er batchstyrt — oppgi batchnummer eller utløpsdato`,
    LOT_NOT_FOUND: (d) => `Fant ikke batch ${d.lot || d.lot_id || ''}${d.sku ? ` for ${d.sku}` : ''}`.replace('  ', ' '),
    LOT_CONFLICT: (d) => d.given
      ? `Batch ${d.lot || ''} er registrert med utløpsdato ${d.expires_on || '(ingen)'}, ikke ${d.given} — rett batchen eller bruk et annet batchnummer`
      : `Batch ${d.lot || ''} finnes allerede${d.sku ? ` for ${d.sku}` : ''}`,
    ATTACHMENT_TOO_LARGE: (d) => `Filen er for stor${d.max_bytes ? ` (maks ${Math.floor(Number(d.max_bytes) / 1048576 * 10) / 10} MB)` : ''} — legg den ved som lenke i stedet`,
    UNSUPPORTED_MEDIA_TYPE: (d) => `Filtypen ${d.content_type || ''} kan ikke legges ved — bruk PDF, bilde, XML, CSV eller Excel`.replace('  ', ' '),
    UNAUTHORIZED: () => 'Du er ikke logget inn',
    fallback: 'Noe gikk galt',
  },
  en: {
    INSUFFICIENT_STOCK: (d) => d.on_hand != null
      ? `Not enough stock (${Number(d.on_hand)} ${d.lot ? `in lot ${d.lot} ` : ''}on ${d.location || 'location'}, tried to take ${Number(d.requested)})`
      : 'Not enough stock',
    COST_REQUIRED: (d) => `${d.sku || 'This item'} has no cost history — enter a unit cost`,
    OVER_RECEIPT: (d) => `More than ordered: ${d.sku || ''} ordered ${Number(d.qty_ordered)}, already received ${Number(d.qty_received)}`,
    LAYER_CONSUMED: () => 'Stock from this movement has already been sold or moved — make an adjustment instead',
    ALREADY_REVERSED: () => 'This has already been reversed',
    LANDED_COST_POSTED: (d) => `This receipt has landed cost allocated (${d.landed_costs || 'landed cost'}) — reverse that first`,
    PO_LOCKED: () => 'This purchase order is locked for changes',
    PO_STATUS_INVALID: () => 'That status change is not allowed for this purchase order',
    ITEM_NOT_FOUND: (d) => (d.supplier_sku || d.gtin) && !d.sku
      ? `Supplier item ${d.supplier_sku || d.gtin}${d.description ? ` (${d.description})` : ''} is not linked to one of our SKUs — choose the SKU`
      : `Item ${d.sku || ''} not found`.replace('  ', ' '),
    LOCATION_NOT_FOUND: (d) => `Location ${d.location || ''} not found`.replace('  ', ' '),
    SUPPLIER_NOT_FOUND: (d) => `Supplier ${d.supplier || ''} not found`.replace('  ', ' '),
    RECONCILE_RUNNING: () => 'An order reconcile is already running — wait for it to finish',
    ITEM_NOT_PURCHASABLE: (d) => `${d.sku || 'This item'} cannot be ordered (${d.status === 'deprecated' ? 'deprecated' : 'do not purchase'}). Change the item status first`,
    LOT_REQUIRED: (d) => `${d.sku || 'This item'} is lot tracked — enter a lot number or an expiry date`,
    LOT_NOT_FOUND: (d) => `Lot ${d.lot || d.lot_id || ''} not found${d.sku ? ` for ${d.sku}` : ''}`.replace('  ', ' '),
    LOT_CONFLICT: (d) => d.given
      ? `Lot ${d.lot || ''} is registered with expiry ${d.expires_on || '(none)'}, not ${d.given} — correct the lot or use another lot number`
      : `Lot ${d.lot || ''} already exists${d.sku ? ` for ${d.sku}` : ''}`,
    ATTACHMENT_TOO_LARGE: (d) => `The file is too large${d.max_bytes ? ` (max ${Math.floor(Number(d.max_bytes) / 1048576 * 10) / 10} MB)` : ''} — attach it as a link instead`,
    UNSUPPORTED_MEDIA_TYPE: (d) => `Files of type ${d.content_type || ''} cannot be attached — use PDF, image, XML, CSV or Excel`.replace('  ', ' '),
    UNAUTHORIZED: () => 'You are not signed in',
    fallback: 'Something went wrong',
  },
};

/**
 * User-facing text for an error from the API. `err` is { code, message, details }.
 * lang: 'no' (default) or 'en'.
 */
export function userMessage(err, lang = 'no') {
  const t = TEXT[lang] || TEXT.no;
  const d = err?.details || {};
  const f = t[err?.code];
  if (f) return f(d);
  if (err?.code === 'VALIDATION') return err.message || (lang === 'en' ? 'Invalid input' : 'Ugyldig input');
  return err?.message || t.fallback;
}
