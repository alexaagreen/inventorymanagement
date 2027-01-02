// inventory-ledger v0.16.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
//
// Files on purchasing documents (spec §6.12): upload, list, download, delete.
//   export const config = { api: { bodyParser: false } };          // the route file must export this
//   export default attachmentsRoute('purchase_order');             // GET list, POST upload
// An upload is accepted in three shapes, so curl, agents and browsers all have an easy one:
//   raw body      Content-Type: application/pdf, file name in ?filename= (or Content-Disposition / x-filename)
//   multipart     one file part (any field name) + optional text fields kind, note, filename
//   JSON          { filename, content_type?, content_base64, kind?, note? }  or a link { url, filename?, kind?, note? }
// Validation of target, type and size lives in inv.add_attachment; this layer only reads the request.
import { route, requireParam, requireUuid, withStatus } from './handler';
import { rpc, sql } from './rpc';
import { InventoryError } from './errors';
import { requireDocId } from './queries';

const DEFAULT_MAX_BYTES = 4 * 1024 * 1024;

const TYPE_BY_EXT = {
  pdf: 'application/pdf',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  png: 'image/png',
  webp: 'image/webp',
  heic: 'image/heic',
  xml: 'application/xml',
  csv: 'text/csv',
  txt: 'text/plain',
  xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
};
// Shown in the browser; everything else is always a download (XML can carry script).
const INLINE_TYPES = new Set(['application/pdf', 'image/jpeg', 'image/png', 'image/webp']);

const first = (v) => (Array.isArray(v) ? v[0] : v);
const text = (v) => { const s = first(v); return s == null ? null : String(s).trim() || null; };

export async function attachmentMaxBytes() {
  const rows = await sql("select inv._setting('attachment_max_bytes') as v");
  const n = Number(rows[0]?.v);
  return Number.isFinite(n) && n > 0 ? n : DEFAULT_MAX_BYTES;
}

function tooLarge(size, max) {
  return new InventoryError('ATTACHMENT_TOO_LARGE', `the file is larger than the limit of ${max} bytes`, { size_bytes: size, max_bytes: max });
}

/** The raw request body, whether the shop's body parser left a Buffer/string or the stream is untouched. */
async function readBody(req, limit) {
  if (Buffer.isBuffer(req.body)) return req.body;
  if (typeof req.body === 'string') return Buffer.from(req.body);
  if (typeof req[Symbol.asyncIterator] !== 'function') return Buffer.alloc(0);
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    const c = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    size += c.length;
    if (size > limit) throw tooLarge(size, limit);
    chunks.push(c);
  }
  return Buffer.concat(chunks);
}

function dispositionFilename(header) {
  const h = String(header || '');
  const star = /filename\*\s*=\s*(?:UTF-8|utf-8)''([^;\r\n]+)/.exec(h);
  if (star) { try { return decodeURIComponent(star[1].trim()); } catch { /* fall through */ } }
  const plain = /filename\s*=\s*(?:"([^"]*)"|([^;\r\n]+))/i.exec(h);
  return plain ? (plain[1] ?? plain[2]).trim() : null;
}

/** Minimal multipart/form-data reader: text fields + the first file part. */
export function parseMultipart(buf, contentType) {
  const m = /boundary=(?:"([^"]+)"|([^;\s]+))/i.exec(String(contentType || ''));
  if (!m) throw new InventoryError('VALIDATION', 'multipart body without a boundary', { field: 'file' });
  const delim = Buffer.from(`--${m[1] || m[2]}`);
  const fields = {};
  let file = null;
  let pos = buf.indexOf(delim);
  while (pos !== -1) {
    const start = pos + delim.length;
    if (buf.subarray(start, start + 2).toString('latin1') === '--') break;
    const next = buf.indexOf(delim, start);
    if (next === -1) break;
    const headEnd = buf.indexOf('\r\n\r\n', start);
    if (headEnd !== -1 && headEnd < next) {
      const head = buf.subarray(start, headEnd).toString('utf8');
      const body = buf.subarray(headEnd + 4, Math.max(headEnd + 4, next - 2));
      const disposition = /content-disposition:[^\r\n]*/i.exec(head)?.[0] || '';
      const name = /[;\s]name\s*=\s*"([^"]*)"/i.exec(disposition)?.[1];
      const filename = dispositionFilename(disposition);
      if (filename != null) {
        if (!file) file = { content: body, filename, contentType: /content-type:\s*([^\r\n;]+)/i.exec(head)?.[1]?.trim() || null };
      } else if (name) {
        fields[name] = body.toString('utf8');
      }
    }
    pos = next;
  }
  return { fields, file };
}

function decodeBase64(value) {
  const s = String(value).replace(/^data:[^,]*,/, '').replace(/\s+/g, '');
  if (!s || !/^[A-Za-z0-9+/_-]*={0,2}$/.test(s)) {
    throw new InventoryError('VALIDATION', 'content_base64 must be base64', { field: 'content_base64' });
  }
  return Buffer.from(s, 'base64');
}

/**
 * Read an upload from the request → { content (Buffer | null), url, filename, content_type, kind, note, by }.
 * Query parameters (filename, kind, note) win over what the body says, so a raw upload can carry them.
 */
export async function readUpload(req, maxBytes = DEFAULT_MAX_BYTES) {
  const rawType = String(first(req.headers?.['content-type']) || '');
  const type = rawType.split(';')[0].trim().toLowerCase();
  const query = req.query || {};
  let fields = {};
  let file = null;

  const parsed = req.body && typeof req.body === 'object' && !Buffer.isBuffer(req.body) && Object.keys(req.body).length
    ? req.body : null;   // a shop with the body parser on, or a test
  if (parsed) {
    fields = parsed;
  } else {
    // base64 in JSON is a third larger than the file, multipart adds its envelope
    const raw = await readBody(req, Math.ceil(maxBytes * 1.4) + 65536);
    if (type === 'multipart/form-data') {
      ({ fields, file } = parseMultipart(raw, rawType));
    } else if (type === 'application/json') {
      try { fields = JSON.parse(raw.toString('utf8') || '{}'); }
      catch { throw new InventoryError('VALIDATION', 'Body must be valid JSON'); }
      if (!fields || typeof fields !== 'object' || Array.isArray(fields)) throw new InventoryError('VALIDATION', 'Body must be a JSON object');
    } else if (raw.length) {
      file = { content: raw, contentType: type || null, filename: null };
    }
  }

  const b64 = fields.content_base64 ?? fields.content ?? fields.data;
  if (!file && b64 != null && b64 !== '') {
    file = { content: decodeBase64(b64), contentType: text(fields.content_type), filename: null };
  }
  const url = file ? null : text(fields.url);
  if (!file && !url) {
    throw new InventoryError('VALIDATION', 'no file in the request — send the file as the body, as multipart, as content_base64, or give a url', { field: 'file' });
  }
  if (file && file.content.length > maxBytes) throw tooLarge(file.content.length, maxBytes);

  const filename = text(query.filename) || text(fields.filename) || file?.filename
    || text(req.headers?.['x-filename']) || dispositionFilename(first(req.headers?.['content-disposition']));
  let contentType = file ? (file.contentType || text(fields.content_type)) : text(fields.content_type);
  contentType = contentType ? contentType.split(';')[0].trim().toLowerCase() : null;
  if (file && (!contentType || contentType === 'application/octet-stream')) {
    const ext = /\.([a-z0-9]+)$/i.exec(filename || '')?.[1]?.toLowerCase();
    contentType = TYPE_BY_EXT[ext] || contentType;
  }
  return {
    content: file ? file.content : null,
    url,
    filename: filename || null,
    content_type: contentType,
    kind: text(query.kind) || text(fields.kind),
    note: text(query.note) || text(fields.note),
    by: text(fields.by),
  };
}

/** GET (list) + POST (upload) for one document type: purchase_order | goods_receipt | landed_cost. */
export function attachmentsRoute(refType) {
  return route({
    GET: async (req, res, { query }) => {
      const id = await requireDocId(refType, query.id);
      const rows = await sql('select inv._attachments_json($1, $2::uuid) as d', [refType, id]);
      return { data: rows[0]?.d || [] };
    },
    POST: async (req, res, ctx) => {
      const ref = requireParam(ctx.query.id, 'id');
      const up = await readUpload(req, await attachmentMaxBytes());
      // An API-key caller may name itself in the body when it did not send x-inventory-by.
      const by = ctx.via === 'api-key' && ctx.by === 'api-key' && up.by ? up.by.slice(0, 200) : ctx.by;
      const out = await rpc('add_attachment', [{
        ref_type: refType, ref, filename: up.filename, content_type: up.content_type, kind: up.kind, note: up.note, url: up.url, by,
      }, up.content]);
      return withStatus(out.duplicate ? 200 : 201, out);
    },
  }, { noPush: true });
}

/** GET metadata + DELETE for /attachments/:id. */
export function attachmentRoute() {
  return route({
    GET: async (req, res, { query }) => {
      const id = requireUuid(query.id);
      const rows = await sql('select inv._attachment_json($1::uuid) as d', [id]);
      if (!rows[0]?.d) throw new InventoryError('NOT_FOUND', 'attachment not found', { id });
      return rows[0].d;
    },
    DELETE: async (req, res, { query, by }) => rpc('delete_attachment', [requireUuid(query.id), by]),
  }, { noPush: true });
}

function contentDisposition(mode, filename) {
  const ascii = String(filename).replace(/[^\x20-\x7e]/g, '_').replace(/["\\]/g, '_');
  const utf8 = encodeURIComponent(filename).replace(/['()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
  return `${mode}; filename="${ascii}"; filename*=UTF-8''${utf8}`;
}

/** GET /attachments/:id/content[?download=1] — the file itself (a link is answered with a redirect). */
export function attachmentContentRoute() {
  return route({
    GET: async (req, res, { query }) => {
      const id = requireUuid(query.id);
      const [a] = await sql(
        'select filename, content_type, content, url from inv.attachment where id = $1::uuid and deleted_at is null', [id]);
      if (!a) throw new InventoryError('NOT_FOUND', 'attachment not found', { id });
      if (a.url) {
        res.setHeader('Location', a.url);
        res.status(302).send('');
        return undefined;
      }
      const download = ['1', 'true', 'yes'].includes(String(first(query.download) || '').toLowerCase());
      const inline = !download && INLINE_TYPES.has(a.content_type);
      res.setHeader('Content-Type', a.content_type);
      res.setHeader('Content-Length', String(a.content.length));
      res.setHeader('Content-Disposition', contentDisposition(inline ? 'inline' : 'attachment', a.filename));
      res.setHeader('X-Content-Type-Options', 'nosniff');
      res.setHeader('Cache-Control', 'private, no-store');
      res.status(200).send(a.content);
      return undefined;
    },
  });
}
