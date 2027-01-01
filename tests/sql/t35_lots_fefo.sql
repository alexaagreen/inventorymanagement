-- T35 (v0.13.0, spec §6.11): lots — LOT_REQUIRED, earliest expiry first, cost follows the lot,
-- a sale leaves expired lots for last, a named lot never goes negative.
select t.legacy_negative();  -- this file tests negative stock (§3.5), not correction to 0 (§3.5b, t39)
create or replace function t.receive_lot(p_sku text, p_qty numeric, p_cost numeric, p_lot text, p_exp date,
  p_loc text default null) returns jsonb
language plpgsql as $$
declare po jsonb;
begin
  po := inv.create_purchase_order(jsonb_build_object('supplier_name', 'Test', 'location', p_loc,
          'lines', jsonb_build_array(jsonb_build_object('sku', p_sku, 'qty', p_qty, 'unit_cost', p_cost))));
  perform inv.set_purchase_order_status((po->>'id')::uuid, 'sent', 'test');
  return inv.receive_purchase_order((po->>'id')::uuid, jsonb_build_object('by', 'test', 'location', p_loc,
          'lines', jsonb_build_array(jsonb_build_object('sku', p_sku, 'qty', p_qty, 'lot', p_lot, 'expires_on', p_exp))));
end $$;
create or replace function t.lot_qty(p_sku text, p_lot text, p_loc text default 'MAIN') returns numeric
language sql as $$
  select coalesce((select qty from inv.v_lot_stock where sku = p_sku and lot_number = p_lot and location_code = p_loc), 0)
$$;

select inv.upsert_item('{"sku":"MISO","name":"Miso","lot_tracked":true}');
do $$
declare r jsonb; m jsonb; d date := inv._today();
begin
  -- Lot-tracked: a receipt without lot is refused
  perform t.expect_error($q$select t.receive('MISO', 1, 10)$q$, 'LOT_REQUIRED');
  perform t.eq((select count(*) from inv.movement)::int, 0, 'nothing written');

  -- Received first, expires last / received last, expires first
  r := t.receive_lot('MISO', 10, 10, 'L-LATE',  d + 60);
  perform t.eq(r->'lines'->0->>'lot_id' is not null, true, 'receipt line has lot');
  perform t.eq(r->'movements'->0->'layers'->0->>'lot', 'L-LATE', 'layer says its lot');
  perform t.receive_lot('MISO', 10, 20, 'L-EARLY', d + 10);

  -- Sale 12: all 10 of L-EARLY (@20) first, then 2 of L-LATE (@10) → 220
  r := inv.record_sale('{"ref_id":"S1","lines":[{"sku":"MISO","qty":12}]}');
  m := r->'movements'->0;
  perform t.eq((m->>'total_cost')::numeric, 220.00, 'cost follows the lot consumed');
  perform t.eq(m->'consumptions'->0->>'lot', 'L-EARLY', 'earliest expiry first');
  perform t.eq((m->'consumptions'->0->>'qty')::numeric, 10.000, 'whole early lot');
  perform t.eq(m->'consumptions'->1->>'lot', 'L-LATE', 'then the next');
  perform t.eq(t.lot_qty('MISO', 'L-EARLY'), 0::numeric, 'early lot empty');
  perform t.eq(t.lot_qty('MISO', 'L-LATE'), 8.000, 'late lot 8');

  -- An expired lot is taken last by a sale…
  perform t.receive_lot('MISO', 5, 5, 'L-OLD', d - 1);
  r := inv.record_sale('{"ref_id":"S2","lines":[{"sku":"MISO","qty":3}]}');
  perform t.eq(r->'movements'->0->'consumptions'->0->>'lot', 'L-LATE', 'sale skips the expired lot');
  perform t.eq(t.lot_qty('MISO', 'L-OLD'), 5.000, 'expired lot untouched');
  -- …but an adjustment without a lot takes the earliest date first, expired included
  r := inv.create_adjustment('{"reason":"svinn","lines":[{"sku":"MISO","delta":-1}]}');
  perform t.eq(r->'movements'->0->'consumptions'->0->>'lot', 'L-OLD', 'adjustment takes oldest date');

  -- A named lot: only that lot, never more than it holds
  perform t.expect_error($q$select inv.create_adjustment('{"reason":"utgått","write_off":true,"lines":[{"sku":"MISO","delta":-5,"lot":"L-OLD"}]}')$q$, 'INSUFFICIENT_STOCK');
  r := inv.create_adjustment('{"reason":"utgått","write_off":true,"lines":[{"sku":"MISO","delta":-4,"lot":"l-old"}]}');
  perform t.eq(r->'movements'->0->>'type', 'write_off', 'write-off');
  perform t.eq((r->'movements'->0->>'total_cost')::numeric, 20.00, 'written off at the lot cost');
  perform t.eq(t.lot_qty('MISO', 'L-OLD'), 0::numeric, 'expired lot gone');
  perform t.eq(t.on_hand('MISO'), 5.000, 'on hand');
  perform t.expect_error($q$select inv.create_adjustment('{"reason":"x","lines":[{"sku":"MISO","delta":-1,"lot":"NOPE"}]}')$q$, 'LOT_NOT_FOUND');

  -- Same lot number with another date is a conflict; same date adds to the lot
  perform t.expect_error(format($q$select t.receive_lot('MISO', 1, 10, 'L-LATE', %L)$q$, d + 61), 'LOT_CONFLICT');
  perform t.receive_lot('MISO', 2, 12, 'L-LATE', d + 60);
  perform t.eq(t.lot_qty('MISO', 'L-LATE'), 7.000, 'added to existing lot');
  perform t.eq((select count(*) from inv.lot where lot_number = 'L-LATE')::int, 1, 'one lot row');

  -- Only a date: the lot is named after it
  perform t.receive_lot('MISO', 1, 10, null, d + 90);
  perform t.eq((select lot_number from inv.lot where expires_on = d + 90), to_char(d + 90, 'YYYY-MM-DD'), 'lot named after date');

  -- A sale beyond stock still goes negative on the item (no lot named)
  r := inv.record_sale('{"ref_id":"S3","lines":[{"sku":"MISO","qty":10}]}');
  perform t.eq(t.on_hand('MISO'), -2.000, 'negative allowed for sales');
  perform t.eq((r->'movements'->0->>'cost_estimated')::boolean, true, 'estimated');
  -- …and the next receipt covers it, in its lot
  perform t.receive_lot('MISO', 5, 30, 'L-NEW', d + 120);
  perform t.eq(t.lot_qty('MISO', 'L-NEW'), 3.000, 'two units covered the open sale');
  perform t.integrity();
end $$;

-- Items without lots are untouched: pure FIFO, lot optional
select t.item('KNIV');
select t.receive('KNIV', 1, 100, '2026-09-01');
select t.receive('KNIV', 1, 200, '2026-09-05');
do $$
declare r jsonb;
begin
  r := inv.record_sale('{"ref_id":"K1","lines":[{"sku":"KNIV","qty":1}]}');
  perform t.eq((r->'movements'->0->>'total_cost')::numeric, 100.00, 'FIFO without lots');
  perform t.eq(r->'movements'->0->'consumptions'->0->>'lot', null, 'no lot');
  perform t.integrity();
end $$;
