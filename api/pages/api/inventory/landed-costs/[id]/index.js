// inventory-ledger v0.17.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { route } from '../../../../../lib/inventory/handler';
import { getDoc, requireDocId } from '../../../../../lib/inventory/queries';
import { InventoryError } from '../../../../../lib/inventory/errors';

// GET /api/inventory/landed-costs/:id
export default route({
  GET: async (req, res, { query }) => {
    const d = await getDoc('landed_cost', await requireDocId('landed_cost', query.id));
    if (!d) throw new InventoryError('NOT_FOUND', 'landed cost not found', { id: query.id });
    return d;
  },
});
