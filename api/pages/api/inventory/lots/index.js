// inventory-ledger v0.14.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { route, qList, qBool, qLimit } from '../../../../lib/inventory/handler';
import { listLots } from '../../../../lib/inventory/queries';
import { InventoryError } from '../../../../lib/inventory/errors';
import { exportFormat, sendExport, cols } from '../../../../lib/inventory/export';

// GET /api/inventory/lots?by=lot|location&skus=&q=&status=expired,expiring,ok,no_expiry&within_days=&location=&in_stock=&limit=&cursor=&format=csv|xlsx|pdf
// Lots (batches) with their expiry date, earliest first (spec §6.11). Default: lots with stock.
//   status        expired = past its date · expiring = within `lot_expiring_days` (30) · ok · no_expiry
//   within_days   lots that expire within N days (already expired included) — "what must be sold or written off"
//   by=location   one row per lot × location (where it physically is); location= implies it
//   in_stock=false  also lots that are empty (by=lot)
// Lots are created by receiving goods with { lot?, expires_on? } — there is no POST here.
export default route({
  GET: async (req, res, ctx) => {
    const { query } = ctx;
    const fmt = exportFormat(query);
    let within = null;
    if (query.within_days != null && query.within_days !== '') {
      within = Number(query.within_days);
      if (!Number.isInteger(within)) throw new InventoryError('VALIDATION', 'within_days must be a whole number', { within_days: query.within_days });
    }
    const inStock = qBool(query.in_stock);
    const out = await listLots({
      by: query.by || 'lot',
      skus: qList(query.skus),
      q: query.q || null,
      status: qList(query.status),
      within_days: within,
      location: query.location || null,
      in_stock: inStock == null ? true : inStock,
      limit: qLimit(query.limit),
      cursor: fmt ? null : query.cursor,
      all: !!fmt,
    });
    if (fmt) {
      const byLoc = (query.by || 'lot') === 'location' || !!query.location;
      return sendExport(res, fmt, {
        name: 'batcher',
        title: { nb: 'Batcher og utløpsdato', en: 'Lots and expiry dates' },
        meta: [[{ nb: 'Status', en: 'Status' }, query.status], [{ nb: 'Utløper innen (dager)', en: 'Expires within (days)' }, query.within_days],
          [{ nb: 'Lokasjon', en: 'Location' }, query.location]],
        columns: cols(['sku', 'name', 'lot', 'expires_on', 'days_left', { key: 'status', std: 'lot_status' },
          ...(byLoc ? ['location'] : ['qty_received']), 'qty', 'value',
          { key: 'first_received_at', type: 'date', nb: 'Først mottatt', en: 'First received' }]),
        rows: out.data,
      }, ctx);
    }
    return out;
  },
});
