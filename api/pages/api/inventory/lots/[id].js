// inventory-ledger v0.17.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { route, requireParam } from '../../../../lib/inventory/handler';
import { rpc } from '../../../../lib/inventory/rpc';
import { InventoryError } from '../../../../lib/inventory/errors';

const EDITABLE = ['lot', 'expires_on', 'note'];

function lotId(v) {
  const id = Number(requireParam(v, 'id'));
  if (!Number.isInteger(id) || id <= 0) throw new InventoryError('VALIDATION', 'id must be a lot id', { id: v });
  return id;
}

// GET   /api/inventory/lots/:id  → the lot + movements[]: everything that came in and where every unit went
//                                  (direction in|out, type, ref_type/ref_id = the order) — recall / tracing
// PATCH /api/inventory/lots/:id  { lot?, expires_on?, note? } — correct a lot. expires_on: null removes the date.
//                                  Availability may change, so the item is pushed to Woo.
export default route({
  GET: async (req, res, { query }) => rpc('get_lot', [lotId(query.id)]),
  PATCH: async (req, res, { query, body }) => {
    const extra = Object.keys(body).filter((k) => !EDITABLE.includes(k) && k !== 'by');
    if (extra.length) throw new InventoryError('VALIDATION', `only ${EDITABLE.join(', ')} can be changed on a lot`, { fields: extra });
    const patch = {};
    for (const k of EDITABLE) if (k in body) patch[k] = body[k];
    return rpc('update_lot', [lotId(query.id), patch]);
  },
});
