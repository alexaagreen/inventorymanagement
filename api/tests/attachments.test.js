import { describe, it, expect, beforeAll } from 'vitest';
import { Readable } from 'node:stream';
import { call, item, db, API_KEY } from './helpers';
import poIndex from '../pages/api/inventory/purchase-orders/index';
import poOne from '../pages/api/inventory/purchase-orders/[id]/index';
import poStatus from '../pages/api/inventory/purchase-orders/[id]/status';
import poReceive from '../pages/api/inventory/purchase-orders/[id]/receive';
import poFiles from '../pages/api/inventory/purchase-orders/[id]/attachments';
import receiptOne from '../pages/api/inventory/receipts/[id]/index';
import receiptReverse from '../pages/api/inventory/receipts/[id]/reverse';
import receiptFiles from '../pages/api/inventory/receipts/[id]/attachments';
import landedCosts from '../pages/api/inventory/landed-costs/index';
import landedOne from '../pages/api/inventory/landed-costs/[id]/index';
import landedFiles from '../pages/api/inventory/landed-costs/[id]/attachments';
import fileOne from '../pages/api/inventory/attachments/[id]/index';
import fileContent from '../pages/api/inventory/attachments/[id]/content';
import guide from '../pages/api/inventory/guide';
import { parseMultipart } from '../lib/inventory/attachments';
import { userMessage } from '../lib/inventory/errors';

const PDF = Buffer.from('%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n');
const PDF2 = Buffer.from('%PDF-1.7\nsupplier invoice F-1001\n%%EOF\n');
const PNG = Buffer.concat([Buffer.from('89504e470d0a1a0a', 'hex'), Buffer.from('packing slip photo')]);

/** Call a handler the way Next does with bodyParser off: the request is a stream. */
async function stream(handler, { chunks, query = {}, headers = {}, method = 'POST' }) {
  const req = Readable.from(chunks);
  Object.assign(req, { method, query, url: '/api/inventory/test',
    headers: { authorization: `Bearer ${API_KEY}`, ...Object.fromEntries(Object.entries(headers).map(([k, v]) => [k.toLowerCase(), v])) } });
  const res = {
    statusCode: 200, headers: {}, body: undefined, headersSent: false, writableEnded: false,
    status(c) { this.statusCode = c; return this; },
    setHeader(k, v) { this.headers[k.toLowerCase()] = v; return this; },
    json(b) { this.body = b; this.headersSent = true; this.writableEnded = true; return this; },
    send(b) { this.body = b; this.headersSent = true; this.writableEnded = true; return this; },
  };
  await handler(req, res);
  return { status: res.statusCode, body: res.body, headers: res.headers };
}

function multipart(parts, boundary = '----inv-test-boundary') {
  const bufs = [];
  for (const p of parts) {
    bufs.push(Buffer.from(`--${boundary}\r\nContent-Disposition: form-data; name="${p.name}"${p.filename ? `; filename="${p.filename}"` : ''}\r\n`
      + `${p.type ? `Content-Type: ${p.type}\r\n` : ''}\r\n`));
    bufs.push(Buffer.isBuffer(p.value) ? p.value : Buffer.from(String(p.value)));
    bufs.push(Buffer.from('\r\n'));
  }
  bufs.push(Buffer.from(`--${boundary}--\r\n`));
  return { body: Buffer.concat(bufs), type: `multipart/form-data; boundary=${boundary}` };
}

describe('attachments on purchasing documents (v0.14.0)', () => {
  let po; let pdfId; let gr;
  beforeAll(async () => {
    await item('ATT-1', 9101);
    const r = await call(poIndex, { method: 'POST', body: { supplier_name: 'Sumikama', currency: 'JPY', fx_rate: 0.07,
      lines: [{ sku: 'ATT-1', qty: 10, unit_cost: 1000 }] } });
    po = r.body;
  });

  it('raw PDF upload (stream, bodyParser off) → 201, addressed by PO number', async () => {
    const r = await stream(poFiles, { chunks: [PDF.subarray(0, 10), PDF.subarray(10)],
      query: { id: po.number, filename: 'Ordrebekreftelse Sumikama æøå.pdf', kind: 'order_confirmation', note: 'fra e-post' },
      headers: { 'Content-Type': 'application/pdf', 'x-inventory-by': 'grokbot' } });
    expect(r.status).toBe(201);
    expect(r.body).toMatchObject({ ref_type: 'purchase_order', ref_id: po.id, kind: 'order_confirmation', content_type: 'application/pdf',
      filename: 'Ordrebekreftelse Sumikama æøå.pdf', size_bytes: PDF.length, note: 'fra e-post', created_by: 'grokbot', duplicate: false });
    expect(r.body.content_path).toBe(`/api/inventory/attachments/${r.body.id}/content`);
    pdfId = r.body.id;
  });

  it('the same file again → 200 duplicate, nothing new stored', async () => {
    const r = await stream(poFiles, { chunks: [PDF], query: { id: po.id, filename: 'copy.pdf' }, headers: { 'Content-Type': 'application/pdf' } });
    expect(r.status).toBe(200);
    expect(r.body.id).toBe(pdfId);
    expect(r.body.duplicate).toBe(true);
  });

  it('multipart upload (curl -F) with fields, type taken from the file name', async () => {
    const m = multipart([
      { name: 'kind', value: 'invoice' },
      { name: 'note', value: 'F-1001' },
      { name: 'file', filename: 'Faktura F-1001.pdf', type: 'application/octet-stream', value: PDF2 },
    ]);
    const r = await stream(poFiles, { chunks: [m.body], query: { id: po.number }, headers: { 'Content-Type': m.type } });
    expect(r.status).toBe(201);
    expect(r.body).toMatchObject({ kind: 'invoice', note: 'F-1001', filename: 'Faktura F-1001.pdf', content_type: 'application/pdf', size_bytes: PDF2.length });
    // binary content with CRLF inside survives the parser untouched
    const bin = Buffer.from([0x25, 0x50, 0x44, 0x46, 0x2d, 13, 10, 0, 255, 13, 10, 45, 45, 1]);
    const parsed = parseMultipart(multipart([{ name: 'f', filename: 'a.pdf', type: 'application/pdf', value: bin }]).body, 'multipart/form-data; boundary="----inv-test-boundary"');
    expect(parsed.file.content.equals(bin)).toBe(true);
  });

  it('JSON upload with base64, and a link', async () => {
    const r = await call(poFiles, { method: 'POST', query: { id: po.id },
      body: { filename: 'pakkseddel.png', content_type: 'image/png', content_base64: PNG.toString('base64'), kind: 'packing_slip', by: 'claude' } });
    expect(r.status).toBe(201);
    expect(r.body).toMatchObject({ content_type: 'image/png', kind: 'packing_slip', size_bytes: PNG.length, created_by: 'claude' });
    const asStream = await stream(poFiles, { chunks: [Buffer.from(JSON.stringify({ url: 'https://files.example.com/po/stor-katalog.pdf', kind: 'other' }))],
      query: { id: po.id }, headers: { 'Content-Type': 'application/json' } });
    expect(asStream.status).toBe(201);
    expect(asStream.body).toMatchObject({ url: 'https://files.example.com/po/stor-katalog.pdf', filename: 'stor-katalog.pdf', content_path: null, size_bytes: null });
  });

  it('list, and the PO document carries attachments[]', async () => {
    const list = await call(poFiles, { query: { id: po.number } });
    expect(list.status).toBe(200);
    expect(list.body.data.map((a) => a.kind)).toEqual(['order_confirmation', 'invoice', 'packing_slip', 'other']);
    expect(list.body.data[0].content).toBeUndefined();
    const one = await call(poOne, { query: { id: po.number } });
    expect(one.body.id).toBe(po.id);
    expect(one.body.attachments).toHaveLength(4);
  });

  it('download: PDF inline with a safe file name, ?download=1 forces a download, a link redirects', async () => {
    const r = await call(fileContent, { query: { id: pdfId } });
    expect(r.status).toBe(200);
    expect(Buffer.isBuffer(r.body) && r.body.equals(PDF)).toBe(true);
    expect(r.headers['content-type']).toBe('application/pdf');
    expect(r.headers['content-length']).toBe(String(PDF.length));
    expect(r.headers['content-disposition']).toBe(
      `inline; filename="Ordrebekreftelse Sumikama ___.pdf"; filename*=UTF-8''${encodeURIComponent('Ordrebekreftelse Sumikama æøå.pdf')}`);
    expect(r.headers['x-content-type-options']).toBe('nosniff');
    const dl = await call(fileContent, { query: { id: pdfId, download: '1' } });
    expect(dl.headers['content-disposition']).toMatch(/^attachment; /);
    const meta = await call(fileOne, { query: { id: pdfId } });
    expect(meta.body).toMatchObject({ id: pdfId, filename: 'Ordrebekreftelse Sumikama æøå.pdf' });
    const link = (await call(poFiles, { query: { id: po.id } })).body.data.find((a) => a.url);
    const red = await call(fileContent, { query: { id: link.id } });
    expect(red.status).toBe(302);
    expect(red.headers.location).toBe('https://files.example.com/po/stor-katalog.pdf');
    expect((await call(fileContent, { query: { id: pdfId }, auth: false })).status).toBe(401);
  });

  it('rejects: unknown PO, wrong type, not a PDF, too large, empty, bad kind', async () => {
    const send = (chunks, query, type = 'application/pdf') => stream(poFiles, { chunks, query, headers: { 'Content-Type': type } });
    const missing = await send([PDF], { id: 'PO-99999', filename: 'x.pdf' });
    expect(missing.status).toBe(404);
    expect(missing.body.error.code).toBe('PO_NOT_FOUND');
    const html = await send([Buffer.from('<html><script>alert(1)</script></html>')], { id: po.id, filename: 'x.html' }, 'text/html');
    expect(html.status).toBe(415);
    expect(html.body.error.code).toBe('UNSUPPORTED_MEDIA_TYPE');
    expect(userMessage(html.body.error)).toContain('text/html');
    const fake = await send([Buffer.from('<html>renamed</html>')], { id: po.id, filename: 'x.pdf' });
    expect(fake.status).toBe(400);
    const empty = await send([], { id: po.id, filename: 'x.pdf' });
    expect(empty.status).toBe(400);
    const kind = await send([Buffer.from('%PDF-1.4 other')], { id: po.id, filename: 'x.pdf', kind: 'faktura' });
    expect(kind.status).toBe(400);
    expect(kind.body.error.details.allowed).toContain('invoice');

    await db("update inv.settings set value = '64' where key = 'attachment_max_bytes'");
    try {
      const big = await send([Buffer.concat([Buffer.from('%PDF-1.4 '), Buffer.alloc(100, 65)])], { id: po.id, filename: 'big.pdf' });
      expect(big.status).toBe(413);
      expect(big.body.error).toMatchObject({ code: 'ATTACHMENT_TOO_LARGE', details: { max_bytes: 64 } });
      // a stream far above the limit is cut off while reading, not buffered
      const huge = await send([Buffer.alloc(40000, 65), Buffer.alloc(40000, 65)], { id: po.id, filename: 'huge.pdf' });
      expect(huge.status).toBe(413);
    } finally {
      await db("update inv.settings set value = '4194304' where key = 'attachment_max_bytes'");
    }
    const n = await db("select count(*)::int as n from inv.attachment where ref_id = $1", [po.id]);
    expect(n[0].n).toBe(4);
  });

  it('the whole purchase flow by number: send → receive → attach to the receipt → landed cost with its invoice', async () => {
    const sent = await call(poStatus, { method: 'POST', query: { id: po.number }, body: { status: 'sent' } });
    expect(sent.body.status).toBe('sent');
    const rec = await call(poReceive, { method: 'POST', query: { id: po.number }, body: { lines: [{ sku: 'ATT-1', qty: 4 }] } });
    expect(rec.status).toBe(201);
    gr = rec.body;
    expect(gr.attachments).toEqual([]);
    const slip = await stream(receiptFiles, { chunks: [PNG], query: { id: gr.number, filename: 'pakkseddel.png', kind: 'packing_slip' }, headers: { 'Content-Type': 'image/png' } });
    expect(slip.status).toBe(201);
    expect(slip.body.ref_id).toBe(gr.id);
    const grDoc = await call(receiptOne, { query: { id: gr.number } });
    expect(grDoc.body.attachments).toHaveLength(1);

    const lc = await call(landedCosts, { method: 'POST', body: { amount: 250, receipts: [gr.number], description: 'Frakt', vendor: 'DSV' } });
    expect(lc.status).toBe(201);
    const inv = await stream(landedFiles, { chunks: [PDF2], query: { id: lc.body.number, filename: 'DSV frakt.pdf', kind: 'freight' }, headers: { 'Content-Type': 'application/pdf' } });
    expect(inv.status).toBe(201);
    const lcDoc = await call(landedOne, { query: { id: lc.body.number } });
    expect(lcDoc.body.attachments.map((a) => a.filename)).toEqual(['DSV frakt.pdf']);
    const missing = await call(receiptFiles, { query: { id: 'GR-999999' } });
    expect(missing.status).toBe(404);
  });

  it('delete removes the file, keeps the trail; reversing a receipt by number still works', async () => {
    const del = await call(fileOne, { method: 'DELETE', query: { id: pdfId }, headers: { 'x-inventory-by': 'alex' } });
    expect(del.status).toBe(200);
    expect(del.body).toMatchObject({ id: pdfId, deleted_by: 'alex', content_path: null });
    expect((await call(fileContent, { query: { id: pdfId } })).status).toBe(404);
    expect((await call(fileOne, { method: 'DELETE', query: { id: pdfId } })).status).toBe(404);
    expect((await call(poFiles, { query: { id: po.id } })).body.data).toHaveLength(3);
    const rows = await db('select content is null as gone, sha256 from inv.attachment where id = $1', [pdfId]);
    expect(rows[0].gone).toBe(true);
    expect(rows[0].sha256).toHaveLength(64);
    const lcs = await db("select number from inv.landed_cost where status = 'posted' and id in (select landed_cost_id from inv.landed_cost_line where receipt_id = $1)", [gr.id]);
    expect(lcs).toHaveLength(1);
    const rev = await call(receiptReverse, { method: 'POST', query: { id: gr.number }, body: {} });
    expect(rev.status).toBe(409); // landed cost posted — the existing rule, reached through the number
    expect(rev.body.error.code).toBe('LANDED_COST_POSTED');
  });

  it('the agent guide covers the whole purchase flow and the attachments', async () => {
    const g = (await call(guide)).body;
    expect(g.version).toBe('0.15.0');
    const paths = g.write.map((e) => `${e.method} ${e.path}`);
    for (const p of ['POST /api/inventory/purchase-orders', 'PATCH /api/inventory/purchase-orders/:id', 'POST /api/inventory/purchase-orders/:id/status',
      'POST /api/inventory/purchase-orders/:id/receive', 'POST /api/inventory/receipts/:id/reverse', 'POST /api/inventory/purchase-orders/:id/attachments',
      'POST /api/inventory/receipts/:id/attachments', 'POST /api/inventory/landed-costs/:id/attachments', 'DELETE /api/inventory/attachments/:id']) {
      expect(paths).toContain(p);
    }
    expect(g.read.map((e) => e.path)).toContain('/api/inventory/attachments/:id/content');
  });
});
