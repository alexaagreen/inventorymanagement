// inventory-ledger v0.14.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { attachmentsRoute } from '../../../../../lib/inventory/attachments';

// GET  /api/inventory/purchase-orders/:id/attachments            → { data: [attachment] }
// POST /api/inventory/purchase-orders/:id/attachments[?filename=&kind=&note=]   (spec §6.12)
//   the file as the raw body (with its own Content-Type), as multipart/form-data, or as JSON
//   { filename, content_base64, content_type?, kind?, note? } — or a link { url, filename?, kind?, note? }
//   kind: purchase_order | order_confirmation | invoice | packing_slip | freight | customs | other
// :id is the uuid or the number.
export const config = { api: { bodyParser: false } };

export default attachmentsRoute('purchase_order');
