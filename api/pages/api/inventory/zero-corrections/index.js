// inventory-ledger v0.17.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { route, qLimit, qList } from '../../../../lib/inventory/handler';
import { listZeroCorrections } from '../../../../lib/inventory/queries';
import { InventoryError } from '../../../../lib/inventory/errors';

const STATUSES = ['open', 'confirmed', 'counted', 'cancelled', 'all'];

// GET /api/inventory/zero-corrections?status=open|confirmed|counted|cancelled|all&sku=&location=&limit=&cursor=
// Stock that went below 0 and was corrected to 0 (spec §3.5b). open = waiting for a human.
export default route({
  GET: async (req, res, { query }) => {
    const status = query.status ? String(query.status) : 'open';
    if (!STATUSES.includes(status)) {
      throw new InventoryError('VALIDATION', `status must be one of ${STATUSES.join(', ')}`, { field: 'status' });
    }
    return listZeroCorrections({
      status,
      skus: qList(query.skus || query.sku),
      location: query.location || null,
      limit: qLimit(query.limit),
      cursor: query.cursor,
    });
  },
});
