import { describe, it, expect, beforeAll } from 'vitest';
import { call, db } from './helpers';
import { rpc } from '../lib/inventory/rpc';
import { userMessage } from '../lib/inventory/errors';
import lots from '../pages/api/inventory/lots/index';
import lot from '../pages/api/inventory/lots/[id]';
import itemRoute from '../pages/api/inventory/items/[sku]';
import receive from '../pages/api/inventory/purchase-orders/[id]/receive';
import adjustments from '../pages/api/inventory/adjustments/index';
import stock from '../pages/api/inventory/stock/index';
import guide from '../pages/api/inventory/guide';

const day = (n) => new Date(Date.now() + n * 86400000).toISOString().slice(0, 10);

// v0.13.0: lots (batch) and expiry dates over HTTP (spec §6.11).
describe('v0.13.0 lots and expiry', () => {
  let po; let lotA;
  beforeAll(async () => {
    process.env.INVENTORY_KICK_PUSH = 'off';
    await rpc('upsert_item', { sku: 'LOT-MISO', name: 'Miso 500 g', woo_product_id: 9901 });
    po = await rpc('create_purchase_order', { supplier_name: 'Lot Foods', currency: 'NOK', fx_rate: 1,
      lines: [{ sku: 'LOT-MISO', qty: 30, unit_cost: 40 }] });
    await rpc('set_purchase_order_status', [po.id, 'sent', 'test']);
  });

  it('PATCH /items/:sku { lot_tracked } makes the lot mandatory on receipt', async () => {
    const p = await call(itemRoute, { method: 'PATCH', query: { sku: 'LOT-MISO' }, body: { lot_tracked: true } });
    expect(p.status).toBe(200);
    expect(p.body.lot_tracked).toBe(true);
    const r = await call(receive, { method: 'POST', query: { id: po.id }, body: { lines: [{ sku: 'LOT-MISO', qty: 5 }] } });
    expect(r.status).toBe(422);
    expect(r.body.error.code).toBe('LOT_REQUIRED');
    expect(userMessage(r.body.error)).toContain('batchstyrt');
  });

  it('POST /purchase-orders/:id/receive: one PO line received as two lots', async () => {
    const r = await call(receive, { method: 'POST', query: { id: po.id }, body: { lines: [
      { sku: 'LOT-MISO', qty: 10, lot: 'B-77', expires_on: day(20) },
      { sku: 'LOT-MISO', qty: 8, expires_on: day(200) },            // no number: named after the date
    ] } });
    expect(r.status).toBe(201);
    expect(r.body.lines).toHaveLength(2);
    expect(r.body.movements[0].layers[0].lot).toBe('B-77');
    expect(r.body.movements[1].layers[0].lot).toBe(day(200));
    expect(r.body.purchase_order.status).toBe('partially_received');
  });

  it('GET /lots: earliest expiry first, status, filters and totals', async () => {
    const r = await call(lots, { query: { skus: 'LOT-MISO' } });
    expect(r.status).toBe(200);
    expect(r.body.data.map((x) => x.lot)).toEqual(['B-77', day(200)]);
    lotA = r.body.data[0];
    expect(lotA).toMatchObject({ sku: 'LOT-MISO', expires_on: day(20), status: 'expiring', days_left: 20 });
    expect(Number(lotA.qty)).toBe(10);
    expect(Number(lotA.value)).toBe(400);
    expect(r.body.totals).toEqual({ qty: 18, value: 720 });

    expect((await call(lots, { query: { skus: 'LOT-MISO', status: 'ok' } })).body.data.map((x) => x.lot)).toEqual([day(200)]);
    expect((await call(lots, { query: { skus: 'LOT-MISO', within_days: '30' } })).body.data.map((x) => x.lot)).toEqual(['B-77']);
    const byLoc = await call(lots, { query: { skus: 'LOT-MISO', by: 'location' } });
    expect(byLoc.body.data[0]).toMatchObject({ lot: 'B-77', location: 'MAIN' });
    expect((await call(lots, { query: { status: 'rotten' } })).status).toBe(400);
    // keyset pagination
    const p1 = await call(lots, { query: { skus: 'LOT-MISO', limit: '1' } });
    expect(p1.body.data).toHaveLength(1);
    const p2 = await call(lots, { query: { skus: 'LOT-MISO', limit: '1', cursor: p1.body.next_cursor } });
    expect(p2.body.data[0].lot).toBe(day(200));
    expect(p2.body.next_cursor).toBe(null);
  });

  it('a Woo order takes the earliest lot; GET /lots/:id traces it to the order', async () => {
    await rpc('apply_woo_order', [{ id: 990001, number: '7001', status: 'processing',
      line_items: [{ id: 21, product_id: 9901, quantity: 3 }] }, 'webhook']);
    const r = await call(lot, { query: { id: String(lotA.lot_id) } });
    expect(r.status).toBe(200);
    expect(Number(r.body.qty)).toBe(7);
    const out = r.body.movements.filter((m) => m.direction === 'out');
    expect(out).toHaveLength(1);
    expect(out[0]).toMatchObject({ type: 'sale', ref_type: 'woo_order', ref_id: '990001' });
    expect(r.body.movements.find((m) => m.direction === 'in').type).toBe('purchase_receipt');
    expect((await call(lot, { query: { id: '99999999' } })).status).toBe(404);
  });

  it('expired stock is not available; writing the lot off by name; PATCH /lots/:id corrects the date', async () => {
    // Make B-77 expired
    const p = await call(lot, { method: 'PATCH', query: { id: String(lotA.lot_id) }, body: { expires_on: day(-2) } });
    expect(p.status).toBe(200);
    expect(p.body.status).toBe('expired');
    const s = await call(stock, { query: { skus: 'LOT-MISO' } });
    expect(Number(s.body.data[0].on_hand)).toBe(15);
    expect(Number(s.body.data[0].available)).toBe(8);
    expect(Number(s.body.data[0].on_hand_expired)).toBe(7);
    expect(s.body.data[0].next_expiry).toBe(day(200));
    expect(s.body.data[0].lot_tracked).toBe(true);
    // The item is queued for a push with the lower number
    const [q] = await db(`select q.requested_at > coalesce(q.last_pushed_at, '-infinity') as due
                            from inv.stock_push_queue q join inv.item i on i.id = q.item_id where i.sku = 'LOT-MISO'`);
    expect(q.due).toBe(true);

    const bad = await call(adjustments, { method: 'POST', body: { reason: 'utgått', write_off: true, lines: [{ sku: 'LOT-MISO', delta: -8, lot: 'B-77' }] } });
    expect(bad.status).toBe(422);
    expect(userMessage(bad.body.error)).toContain('i batch B-77');
    const ok = await call(adjustments, { method: 'POST', body: { reason: 'utgått', write_off: true, lines: [{ sku: 'LOT-MISO', new_qty: 0, lot: 'B-77' }] } });
    expect(ok.status).toBe(201);
    expect(ok.body.movements[0].type).toBe('write_off');
    expect(Number(ok.body.movements[0].total_cost)).toBe(-280 * -1);   // 7 × 40
    expect((await call(lots, { query: { skus: 'LOT-MISO' } })).body.data.map((x) => x.lot)).toEqual([day(200)]);
    expect((await call(lots, { query: { skus: 'LOT-MISO', in_stock: 'false' } })).body.data).toHaveLength(2);

    expect((await call(lot, { method: 'PATCH', query: { id: String(lotA.lot_id) }, body: { qty: 5 } })).status).toBe(400);
    const dup = await call(lot, { method: 'PATCH', query: { id: String(lotA.lot_id) }, body: { lot: day(200) } });
    expect(dup.status).toBe(409);
    expect(dup.body.error.code).toBe('LOT_CONFLICT');
  });

  it('download and agent guide', async () => {
    const csv = await call(lots, { query: { skus: 'LOT-MISO', format: 'csv', in_stock: 'false' } });
    expect(csv.headers['content-type']).toMatch(/text\/csv/);
    expect(csv.body).toContain('sku;name;lot;expires_on;days_left;status;qty_received;qty;value;first_received_at');
    expect(csv.body).toContain('B-77');
    const g = await call(guide, {});
    expect(JSON.stringify(g.body)).toContain('/api/inventory/lots');
  });
});
