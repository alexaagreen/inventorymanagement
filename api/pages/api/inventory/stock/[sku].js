// inventory-ledger v0.17.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { route, requireParam } from '../../../../lib/inventory/handler';
import { getItem } from '../../../../lib/inventory/queries';

// GET /api/inventory/stock/:sku → on_hand, available, on_order, next_delivery, avg_cost,
//   stock_value, last_purchase_*, locations[], open_consumption_qty, layers[], product{} (store data)
export default route({
  GET: async (req, res, { query }) => getItem(requireParam(query.sku, 'sku')),
});
