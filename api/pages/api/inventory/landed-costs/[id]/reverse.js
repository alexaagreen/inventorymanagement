// inventory-ledger v0.17.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { route, withStatus } from '../../../../../lib/inventory/handler';
import { requireDocId } from '../../../../../lib/inventory/queries';
import { rpc } from '../../../../../lib/inventory/rpc';

// POST /api/inventory/landed-costs/:id/reverse  { note? }
export default route({
  POST: async (req, res, { query, body, by }) =>
    withStatus(200, await rpc('reverse_landed_cost', [await requireDocId('landed_cost', query.id), by, body.note || null])),
}, { noPush: true });
