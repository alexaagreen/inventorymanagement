import { describe, it, expect, beforeAll } from 'vitest';
import { call, item } from './helpers';
import itemRoute from '../pages/api/inventory/items/[sku]';
import itemsRoute from '../pages/api/inventory/items/index';
import stockRoute from '../pages/api/inventory/stock/index';
import stockItemRoute from '../pages/api/inventory/stock/[sku]';
import poRoute from '../pages/api/inventory/purchase-orders/index';

describe('v0.17.0 item status and food data', () => {
  beforeAll(async () => { await item('IST-1'); await item('IST-2'); });
  const patch = (body) => call(itemRoute, { method: 'PATCH', query: { sku: 'IST-1' }, body });

  it('PATCH sets status and food data, and the status stops new purchase orders', async () => {
    const r = await patch({ status: 'do_not_purchase', ingredients: 'Soya', allergens: ['Soya'], storage_advice: 'Kjølig' });
    expect(r.status).toBe(200);
    expect(r.body).toMatchObject({ status: 'do_not_purchase', ingredients: 'Soya', allergens: ['Soya'], storage_advice: 'Kjølig' });
    const po = await call(poRoute, { method: 'POST', body: { supplier_name: 'IST', lines: [{ sku: 'IST-1', qty: 1, unit_cost: 1 }] } });
    expect(po.status).toBe(422);
    expect(po.body.error).toMatchObject({ code: 'ITEM_NOT_PURCHASABLE', details: { sku: 'IST-1', status: 'do_not_purchase' } });
  });

  it('refuses unknown values', async () => {
    expect((await patch({ status: 'paused' })).status).toBe(400);
    expect((await patch({ allergens: 'Soya' })).status).toBe(400);
  });

  it('GET /items filters on status', async () => {
    const r = await call(itemsRoute, { query: { q: 'IST-', status: 'do_not_purchase,deprecated' } });
    expect(r.body.data.map((x) => x.sku)).toEqual(['IST-1']);
    expect(r.body.data[0].status).toBe('do_not_purchase');
  });

  it('GET /stock carries and filters on status, also as csv', async () => {
    const r = await call(stockRoute, { query: { q: 'IST-', status: 'do_not_purchase' } });
    expect(r.status).toBe(200);
    expect(r.body.data.map((x) => [x.sku, x.status])).toEqual([['IST-1', 'do_not_purchase']]);
    expect(r.body.data[0]).toHaveProperty('brand');
    expect((await call(stockRoute, { query: { q: 'IST-', format: 'csv' } })).status).toBe(200);
  });

  it('GET /stock/:sku gives store data as product', async () => {
    const r = await call(stockItemRoute, { query: { sku: 'IST-1' } });
    expect(r.status).toBe(200);
    expect(r.body).toMatchObject({ sku: 'IST-1', status: 'do_not_purchase', attributes_ops: {}, attributes_store: {} });
    for (const k of ['brand', 'regular_price', 'current_price', 'images', 'categories', 'tags', 'store_status']) expect(r.body.product).toHaveProperty(k);
  });
});
