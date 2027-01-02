import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { call, db } from './helpers';
import { startWooMock } from './woo-mock';
import { mapWooProductData, syncItems, upsertWooProduct } from '../lib/inventory/woo-push';
import itemRoute from '../pages/api/inventory/items/[sku]';

const simple = {
  id: 9501, type: 'simple', sku: 'PDA-1', name: 'Kniv', status: 'publish', manage_stock: true, stock_quantity: 0,
  permalink: 'https://shop/kniv', brands: [{ id: 1, name: 'Masahiro', slug: 'masahiro' }],
  categories: [{ id: 2, name: 'Kniver', slug: 'kniver' }], tags: [{ id: 3, name: 'Gyuto', slug: 'gyuto' }],
  images: [{ id: 7, src: 'https://shop/a.jpg', alt: 'Kniv' }, { id: 8, src: 'https://shop/b.jpg' }],
  attributes: [{ id: 1, name: 'HRC', options: ['60-61'] }, { id: 2, name: 'Stål', options: ['VG10'] }],
  regular_price: '1000', sale_price: '', weight: '0.25', tax_class: '', short_description: '<p>Kort</p>', description: '',
  meta_data: [{ key: 'skn_bullets', value: ['Skarp'] }, { key: '_secret_plugin', value: 'x' }],
};
const variable = {
  id: 9502, type: 'variable', sku: 'PDA-P', name: 'Stein', status: 'publish', weight: '1', regular_price: '',
  brands: [{ name: 'Naniwa' }], tags: [], categories: [], images: [{ id: 9, src: 'https://shop/p.jpg' }],
  attributes: [{ name: 'Korn', options: ['#1000', '#6000'] }],
};
const variation = { id: 9512, sku: 'PDA-V', status: 'publish', manage_stock: true, regular_price: '500', sale_price: '400',
  date_on_sale_from_gmt: '2026-01-01T00:00:00', attributes: [{ name: 'Korn', option: '#1000' }], image: { id: 10, src: 'https://shop/v.jpg' } };

describe('v0.16.0 product data', () => {
  let mock;
  beforeAll(async () => {
    mock = await startWooMock();
    process.env.WOOCOMMERCE_STORE_URL = mock.url;
    process.env.WOOCOMMERCE_CONSUMER_KEY = 'ck_test';
    process.env.WOOCOMMERCE_CONSUMER_SECRET = 'cs_test';
    process.env.INVENTORY_KICK_PUSH = 'off';
    mock.state.products.push(structuredClone(simple), structuredClone(variable));
    mock.state.variations['9502'] = [structuredClone(variation)];
  });
  afterAll(async () => { await mock?.close(); });

  it('maps a simple product; meta only when the shop has chosen it', () => {
    const [d] = mapWooProductData(simple, [], ['skn_bullets', 'not_there']);
    expect(d).toMatchObject({ brand: 'Masahiro', image_url: 'https://shop/a.jpg', regular_price: 1000, sale_price: null, weight: 0.25, tax_class: null, description: null, tags: ['Gyuto'] });
    expect(d.attributes_store).toEqual({ HRC: ['60-61'], 'Stål': ['VG10'], skn_bullets: ['Skarp'] });
    expect(mapWooProductData(simple, [], [])[0].attributes_store).toEqual({ HRC: ['60-61'], 'Stål': ['VG10'] });
  });

  it('a variation inherits from its parent and keeps its own values', () => {
    const [d] = mapWooProductData(variable, [variation], []);
    expect(d).toMatchObject({ woo_product_id: 9502, woo_variation_id: 9512, store_type: 'variation', brand: 'Naniwa', weight: 1,
      image_url: 'https://shop/v.jpg', regular_price: 500, sale_price: 400, sale_from: '2026-01-01T00:00:00Z', attributes_store: { Korn: ['#1000'] } });
    expect(d.images.map((i) => i.src)).toEqual(['https://shop/v.jpg', 'https://shop/p.jpg']);
    expect(mapWooProductData({ ...variable, status: 'draft' }, [variation], [])[0].store_status).toBe('draft');
  });

  it('syncItems stores product data and never touches attributes or attributes_ops', async () => {
    const r = await syncItems({ source: 'woo' });
    expect(r.product_data.errors).toEqual([]);
    expect(r.product_data.updated).toBe(2);
    const patched = await call(itemRoute, { method: 'PATCH', query: { sku: 'PDA-1' }, body: { attributes: { barcode: '4900000000035' }, attributes_ops: { note: 'A' } } });
    expect(patched.status).toBe(200);
    expect(patched.body.attributes_ops).toEqual({ note: 'A' });
    expect(patched.body.attributes).toEqual({ barcode: '4900000000035' });

    const again = await syncItems({ source: 'woo' });
    expect(again.product_data).toMatchObject({ updated: 0, unchanged: 2 });
    await upsertWooProduct({ ...simple, regular_price: '1200' });
    const [p] = await db(`select * from inv.v_product where sku = 'PDA-1'`);
    expect(Number(p.regular_price)).toBe(1200);
    expect(p.brand).toBe('Masahiro');
    expect(p.barcode).toBe('4900000000035');
    expect(p.attributes_ops).toEqual({ note: 'A' });
  });

  it('PATCH changes only the field it is given and refuses attributes_store', async () => {
    const old = await call(itemRoute, { method: 'PATCH', query: { sku: 'PDA-1' }, body: { attributes: { barcode: '1' } } });
    expect(old.body.attributes).toEqual({ barcode: '1' });
    expect(old.body.attributes_ops).toEqual({ note: 'A' });
    const no = await call(itemRoute, { method: 'PATCH', query: { sku: 'PDA-1' }, body: { attributes_store: {} } });
    expect(no.status).toBe(400);
  });
});
