// inventory-ledger v0.17.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { route } from '../../../../../lib/inventory/handler';
import { getDoc, requireDocId } from '../../../../../lib/inventory/queries';
import { rpc } from '../../../../../lib/inventory/rpc';
import { InventoryError } from '../../../../../lib/inventory/errors';

// GET   /api/inventory/purchase-orders/:id
// PATCH /api/inventory/purchase-orders/:id  { header fields?, lines? }
// :id is the uuid or the PO number (v0.14.0).
export default route({
  GET: async (req, res, { query }) => {
    const po = await getDoc('po', await requireDocId('purchase_order', query.id));
    if (!po) throw new InventoryError('PO_NOT_FOUND', 'purchase order not found', { id: query.id });
    return po;
  },
  PATCH: async (req, res, { query, body, by }) => rpc('update_purchase_order', [await requireDocId('purchase_order', query.id), { ...body, by }]),
});
