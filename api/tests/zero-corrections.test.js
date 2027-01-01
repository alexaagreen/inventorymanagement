import { describe, it, expect, beforeAll, afterEach, vi } from 'vitest';
import { call, item, db } from './helpers';
import sales from '../pages/api/inventory/sales/index';
import stockOne from '../pages/api/inventory/stock/[sku]';
import list from '../pages/api/inventory/zero-corrections/index';
import resolve from '../pages/api/inventory/zero-corrections/[id]/resolve';
import guide from '../pages/api/inventory/guide';
import { alertConfig, notifyZeroCorrections, zeroCorrectionText } from '../lib/inventory/alerts';

const sell = (sku, qty, ref) => call(sales, { method: 'POST', body: { ref_id: ref, lines: [{ sku, qty }] } });
const onHand = async (sku) => Number((await call(stockOne, { query: { sku } })).body.on_hand);

describe('correction to 0 (v0.15.0)', () => {
  beforeAll(async () => { await item('ZC-1'); await item('ZC-2'); await item('ZC-3'); });
  afterEach(() => {
    vi.unstubAllGlobals();
    delete process.env.INVENTORY_SLACK_BOT_TOKEN; delete process.env.INVENTORY_SLACK_CHANNEL; delete process.env.INVENTORY_UI_BASE_URL;
  });

  it('a sale beyond stock is corrected to 0 and listed as open', async () => {
    const s = await sell('ZC-1', 3, 'ZC-S1');
    expect(s.status).toBe(201);
    expect(await onHand('ZC-1')).toBe(0);
    const l = await call(list, { query: { sku: 'ZC-1' } });
    expect(l.status).toBe(200);
    expect(l.body.data).toHaveLength(1);
    const z = l.body.data[0];
    expect(z).toMatchObject({ sku: 'ZC-1', status: 'open', location: 'MAIN' });
    expect(Number(z.qty)).toBe(3);
    expect(Number(z.on_hand_now)).toBe(0);
    expect(z.trigger).toMatchObject({ type: 'sale', reference: 'ZC-S1' });
  });

  // Other test files sell beyond stock in the same database at the same time, so these tests only
  // look at their own SKUs (ZC-*) and never at totals.
  const announced = async (sku) => (await db(
    `select z.notified_at from inv.zero_correction z join inv.item i on i.id = z.item_id where i.sku = $1`, [sku]))[0].notified_at;
  const textsFor = (f, sku) => f.mock.calls.map((c) => JSON.parse(c[1].body)).filter((m) => m.text.includes(`*${sku}*`));

  it('without Slack configuration nothing is claimed', async () => {
    expect(alertConfig().enabled).toBe(false);
    expect(await notifyZeroCorrections()).toMatchObject({ sent: 0, skipped: 'not_configured' });
    expect(await announced('ZC-1')).toBeNull();
  });

  it('a failed Slack call puts the alert back; a successful one sends it once', async () => {
    process.env.INVENTORY_SLACK_BOT_TOKEN = 'xoxb-test';
    process.env.INVENTORY_SLACK_CHANNEL = '#lager';
    process.env.INVENTORY_UI_BASE_URL = 'https://internal.example.com/';
    vi.stubGlobal('fetch', vi.fn(async () => ({ ok: true, json: async () => ({ ok: false, error: 'channel_not_found' }) })));
    const bad = await notifyZeroCorrections({ limit: 500 });
    expect(bad.sent).toBe(0);
    expect(bad.failed).toBeGreaterThanOrEqual(1);
    expect(await announced('ZC-1')).toBeNull();             // put back
    const f = vi.fn(async () => ({ ok: true, json: async () => ({ ok: true }) }));
    vi.stubGlobal('fetch', f);
    expect((await notifyZeroCorrections({ limit: 500 })).failed).toBe(0);
    await notifyZeroCorrections({ limit: 500 });
    expect(await announced('ZC-1')).not.toBeNull();
    expect(textsFor(f, 'ZC-1')).toHaveLength(1);            // once, also after a second sweep
    expect(f.mock.calls[0][0]).toBe('https://slack.com/api/chat.postMessage');
    expect(f.mock.calls[0][1].headers.Authorization).toBe('Bearer xoxb-test');
    const msg = textsFor(f, 'ZC-1')[0];
    expect(msg.channel).toBe('#lager');
    expect(msg.text).toContain('korrigert til 0');
    expect(msg.text).toContain('https://internal.example.com/inventory/zero-corrections?open=');
  });

  it('a write announces the correction before it answers', async () => {
    process.env.INVENTORY_SLACK_BOT_TOKEN = 'xoxb-test';
    process.env.INVENTORY_SLACK_CHANNEL = '#lager';
    const f = vi.fn(async () => ({ ok: true, json: async () => ({ ok: true }) }));
    vi.stubGlobal('fetch', f);
    const s = await sell('ZC-2', 2, 'ZC-S2');
    expect(s.status).toBe(201);
    expect(textsFor(f, 'ZC-2')).toHaveLength(1);
  });

  it('a Slack outage never fails the sale', async () => {
    process.env.INVENTORY_SLACK_BOT_TOKEN = 'xoxb-test';
    process.env.INVENTORY_SLACK_CHANNEL = '#lager';
    vi.stubGlobal('fetch', vi.fn(async () => { throw new Error('network down'); }));
    const s = await sell('ZC-3', 1, 'ZC-S3');
    expect(s.status).toBe(201);
    expect(await onHand('ZC-3')).toBe(0);
  });

  it('confirm closes it; count sets stock; both validate', async () => {
    const id1 = (await call(list, { query: { sku: 'ZC-1' } })).body.data[0].id;
    expect((await call(resolve, { method: 'POST', query: { id: id1 }, body: {} })).status).toBe(400);
    expect((await call(resolve, { method: 'POST', query: { id: id1 }, body: { action: 'nope' } })).status).toBe(400);
    const c = await call(resolve, { method: 'POST', query: { id: id1 }, body: { action: 'confirm', note: 'tom hylle' } });
    expect(c.status).toBe(200);
    expect(c.body).toMatchObject({ status: 'confirmed', resolved_by: expect.any(String), resolved_note: 'tom hylle' });
    expect((await call(resolve, { method: 'POST', query: { id: id1 }, body: { action: 'confirm' } })).status).toBe(400);
    expect((await call(list, { query: { sku: 'ZC-1' } })).body.data).toHaveLength(0);
    expect((await call(list, { query: { sku: 'ZC-1', status: 'all' } })).body.data).toHaveLength(1);

    const id2 = (await call(list, { query: { sku: 'ZC-2' } })).body.data[0].id;
    expect((await call(resolve, { method: 'POST', query: { id: id2 }, body: { action: 'count' } })).status).toBe(400);
    const k = await call(resolve, { method: 'POST', query: { id: id2 }, body: { action: 'count', counted_qty: 5 } });
    expect(k.status).toBe(200);
    expect(k.body.status).toBe('counted');
    expect(k.body.adjustment_number).toMatch(/^ADJ-/);
    expect(await onHand('ZC-2')).toBe(5);

    expect((await call(resolve, { method: 'POST', query: { id: '00000000-0000-4000-8000-000000000000' }, body: { action: 'confirm' } })).status).toBe(404);
    expect((await call(list, { query: { status: 'weird' } })).status).toBe(400);
    expect((await call(list, { auth: false })).status).toBe(401);
  });

  it('alert text and guide', async () => {
    const t = zeroCorrectionText({ id: 'x', sku: 'A-1', item_name: 'Kniv', location: 'MAIN', qty: 40, on_hand_before: 0,
      trigger: { type: 'sale', qty: -40, reference: '#1234' } });
    expect(t).toContain('Salg #1234 på 40 stk');
    expect(t).toContain('Mangler *40* stk');
    const g = (await call(guide)).body;
    expect(g.version).toBe('0.15.0');
    expect(JSON.stringify(g)).toContain('/api/inventory/zero-corrections/:id/resolve');
  });
});
