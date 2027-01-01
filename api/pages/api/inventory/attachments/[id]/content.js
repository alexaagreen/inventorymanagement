// inventory-ledger v0.15.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { attachmentContentRoute } from '../../../../../lib/inventory/attachments';

// GET /api/inventory/attachments/:id/content[?download=1] → the file (PDF and images open in the browser,
// everything else downloads); a link attachment answers 302 to its url.
// Files go up to attachment_max_bytes (4 MiB by default) — above Next's 4 MB response warning.
export const config = { api: { responseLimit: false } };

export default attachmentContentRoute();
