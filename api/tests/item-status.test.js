import { describe, it, expect, beforeAll } from 'vitest';
import { call, item } from './helpers';
import itemRoute from '../pages/api/inventory/items/[sku]';
import itemsRoute from '../pages/api/inventory/items/index';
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
});
