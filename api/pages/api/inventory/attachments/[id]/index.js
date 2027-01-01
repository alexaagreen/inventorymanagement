// inventory-ledger v0.15.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
import { attachmentRoute } from '../../../../../lib/inventory/attachments';

// GET    /api/inventory/attachments/:id   → metadata (file name, type, size, sha256, content_path | url)
// DELETE /api/inventory/attachments/:id   → removes the file; the row stays as the trail (deleted_at, deleted_by)
export default attachmentRoute();
