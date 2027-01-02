// inventory-ledger v0.17.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { route, requireParam } from '../../../../lib/inventory/handler';
import { rpc, sql } from '../../../../lib/inventory/rpc';
import { getItem } from '../../../../lib/inventory/queries';
import { InventoryError } from '../../../../lib/inventory/errors';

// Fields owned by the ledger. sku/name/Woo id/track_stock are owned by WooCommerce (synced in).
const EDITABLE = ['reorder_point', 'reorder_qty', 'attributes', 'attributes_ops', 'lot_tracked',
  'status', 'ingredients', 'allergens', 'storage_advice'];

// GET   /api/inventory/items/:sku  → item + status + locations + layers + product{} (store data, read-only)
// PATCH /api/inventory/items/:sku  { reorder_point?, reorder_qty?, attributes?, attributes_ops?, lot_tracked? }
//   attributes_ops (v0.16.0): internal data, replaces the whole object. attributes_store is written by the sync only.
//   status (v0.17.0): active | do_not_purchase | deprecated. The last two cannot be added to a purchase order.
//   ingredients, storage_advice: text; allergens: [names], replaces the list (v0.17.0)
//   lot_tracked (v0.13.0): true = every unit coming in must name a lot / expiry date (spec §6.11)
export default route({
  GET: async (req, res, { query }) => getItem(requireParam(query.sku, 'sku')),
  PATCH: async (req, res, { query, body }) => {
    const sku = requireParam(query.sku, 'sku');
    const extra = Object.keys(body).filter((k) => !EDITABLE.includes(k) && k !== 'by');
    if (extra.length) {
      throw new InventoryError('VALIDATION', `fields managed by WooCommerce cannot be changed here: ${extra.join(', ')}`, { fields: extra });
    }
    const [item] = await sql('select sku from inv.item where id = inv._resolve_item($1)', [sku]);
    const patch = { sku: item.sku };
    for (const k of EDITABLE) if (k in body) patch[k] = body[k];
    await rpc('upsert_item', patch);
    return getItem(item.sku);
  },
});
