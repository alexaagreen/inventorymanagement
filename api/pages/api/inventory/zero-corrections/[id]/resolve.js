// inventory-ledger v0.17.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { route, requireUuid, requireParam, withStatus } from '../../../../../lib/inventory/handler';
import { rpc } from '../../../../../lib/inventory/rpc';

// POST /api/inventory/zero-corrections/:id/resolve
//   { action: 'confirm', note? }               the shelf is empty — the correction was right
//   { action: 'count', counted_qty, note? }    what is on the shelf now → stock is set to it
// Closes every open correction for the same item and location.
export default route({
  POST: async (req, res, { query, body, by }) => {
    requireParam(body.action, 'action');
    return withStatus(200, await rpc('resolve_zero_correction', {
      id: requireUuid(query.id), action: body.action, counted_qty: body.counted_qty, note: body.note || null, by,
    }));
  },
});
