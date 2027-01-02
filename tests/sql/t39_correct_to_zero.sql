-- T39 (§3.5b): stock never stays below 0. Sale beyond stock → counter movement "Correction to 0",
-- a row awaiting confirmation; receipts add in full; a cancelled sale does not invent stock.
select t.item('Z-1');
select t.receive('Z-1', 1, 120, '2026-09-01');

-- 1) on_hand 1, sale 3 → −2 → corrected to 0 at the estimated cost (last layer average 120)
do $$
declare r jsonb; m jsonb; z inv.zero_correction; c inv.movement;
begin
  r := inv.record_sale('{"ref_id":"S1","lines":[{"sku":"Z-1","qty":3}]}');
  m := r->'movements'->0;
  perform t.eq(t.on_hand('Z-1'), 0.000, 'corrected to 0');
  select * into z from inv.zero_correction;
  perform t.eq(z.status, 'open', 'awaiting confirmation');
  perform t.eq(z.qty, 2.000, 'missing quantity');
  perform t.eq(z.on_hand_before, 1.000, 'on hand before the sale');
  perform t.eq(z.trigger_movement_id, (m->>'id')::bigint, 'trigger is the sale');
  select * into c from inv.movement where id = z.correction_movement_id;
  perform t.eq(c.type::text, 'adjustment_in', 'counter movement type');
  perform t.eq(c.ref_type, 'zero_correction', 'counter movement ref');
  perform t.eq(c.qty, 2.000, 'counter movement qty');
  perform t.eq(c.unit_cost, 120.0000, 'counter movement cost = estimate');
  perform t.eq(c.on_hand_after, 0.000, 'after the correction');
  perform t.eq((select on_hand_after from inv.movement where id = (m->>'id')::bigint), -2.000, 'the sale itself shows the dip');
  -- nothing left open or estimated: the sale is costed 3 × 120
  perform t.eq((select cost_estimated from inv.movement where id = (m->>'id')::bigint), false, 'sale not estimated');
  perform t.eq((select total_cost from inv.movement where id = (m->>'id')::bigint), 360.00, 'sale cost');
  perform t.eq((select count(*) from inv.v_open_consumption)::int, 0, 'no open consumption');
  perform t.eq(t.value('Z-1'), 0.00, 'no value');
  perform t.integrity();

  -- 2) the receipt adds in full — nothing disappears into old sales
  perform t.receive('Z-1', 10, 130, '2026-09-10');
  perform t.eq(t.on_hand('Z-1'), 10.000, 'receipt adds 10');
  perform t.eq(t.value('Z-1'), 1300.00, 'value 10 × 130');
  perform t.eq((select total_cost from inv.movement where id = (m->>'id')::bigint), 360.00, 'sale cost unchanged by the receipt');
  perform t.integrity();

  -- 3) confirm: the correction was right
  r := inv.resolve_zero_correction(jsonb_build_object('id', z.id, 'action', 'confirm', 'by', 'ola'));
  perform t.eq(r->>'status', 'confirmed', 'confirmed');
  perform t.eq(r->>'resolved_by', 'ola', 'who');
  perform t.eq(t.on_hand('Z-1'), 10.000, 'confirm does not move stock');
  perform t.expect_error(format('select inv.resolve_zero_correction(%L)', jsonb_build_object('id', z.id, 'action', 'confirm')), 'VALIDATION');
end $$;

-- 4) count: the shelf says 4 → adjustment to 4, every open correction for the item closes
select t.item('Z-2');
do $$
declare r jsonb; z uuid;
begin
  perform inv.record_sale('{"ref_id":"C1","lines":[{"sku":"Z-2","qty":2}]}');
  perform inv.record_sale('{"ref_id":"C2","lines":[{"sku":"Z-2","qty":1}]}');
  perform t.eq(t.on_hand('Z-2'), 0.000, 'two sales, still 0');
  perform t.eq((select count(*) from inv.zero_correction where status = 'open')::int, 2, 'two open');
  select id into z from inv.zero_correction where status = 'open' order by created_at limit 1;
  perform t.expect_error(format('select inv.resolve_zero_correction(%L)', jsonb_build_object('id', z, 'action', 'count')), 'VALIDATION');
  r := inv.resolve_zero_correction(jsonb_build_object('id', z, 'action', 'count', 'counted_qty', 4, 'by', 'kari'));
  perform t.eq(r->>'status', 'counted', 'counted');
  perform t.eq((r->>'counted_qty')::numeric, 4.000, 'counted qty');
  perform t.ok(r->>'adjustment_number' like 'ADJ-%', 'adjustment made');
  perform t.eq(t.on_hand('Z-2'), 4.000, 'stock set to the count');
  perform t.eq((select count(*) from inv.zero_correction where status = 'open')::int, 0, 'both closed');
  perform t.integrity();
end $$;

-- 5) WooCommerce order sold beyond stock, then cancelled → back to 0, not +3
select t.item('Z-3', 7003);
do $$
declare o jsonb := '{"id": 9001, "number": "9001", "status": "processing", "date_created_gmt": "2026-09-05T10:00:00",
                     "line_items": [{"id": 1, "product_id": 7003, "variation_id": 0, "sku": "Z-3", "quantity": 3}]}';
begin
  perform inv.apply_woo_order(o);
  perform t.eq(t.on_hand('Z-3'), 0.000, 'woo sale corrected to 0');
  perform t.eq((select z.status from inv.zero_correction z join inv.item i on i.id = z.item_id where i.sku = 'Z-3'), 'open', 'open');
  -- line reduced 3 → 2: one unit back, one unit undone
  perform inv.apply_woo_order(jsonb_set(o, '{line_items,0,quantity}', '2'));
  perform t.eq(t.on_hand('Z-3'), 0.000, 'line reduced: still 0');
  perform t.eq((select qty_undone from inv.zero_correction z join inv.item i on i.id = z.item_id where i.sku = 'Z-3'), 1.000, 'one undone');
  -- cancelled: the rest comes back and is undone; nothing left to confirm
  perform inv.apply_woo_order(jsonb_set(jsonb_set(o, '{line_items,0,quantity}', '2'), '{status}', '"cancelled"'));
  perform t.eq(t.on_hand('Z-3'), 0.000, 'cancelled: 0, no invented stock');
  perform t.eq((select z.status from inv.zero_correction z join inv.item i on i.id = z.item_id where i.sku = 'Z-3'), 'cancelled', 'correction cancelled');
  perform t.eq(t.value('Z-3'), 0.00, 'no value');
  perform t.integrity();
end $$;

-- 6) partly real stock: on hand 2, woo sale 5 (3 corrected), cancelled → the 2 real units return
select t.item('Z-4', 7004);
select t.receive('Z-4', 2, 100, '2026-09-01');
do $$
declare o jsonb := '{"id": 9002, "number": "9002", "status": "processing", "date_created_gmt": "2026-09-05T10:00:00",
                     "line_items": [{"id": 1, "product_id": 7004, "variation_id": 0, "sku": "Z-4", "quantity": 5}]}';
begin
  perform inv.apply_woo_order(o);
  perform t.eq(t.on_hand('Z-4'), 0.000, 'corrected');
  perform inv.apply_woo_order(jsonb_set(o, '{status}', '"cancelled"'));
  perform t.eq(t.on_hand('Z-4'), 2.000, 'only the real units come back');
  perform t.integrity();
end $$;

-- 7) reversing the sale movement undoes the correction too
select t.item('Z-5');
do $$
declare v_sale bigint;
begin
  v_sale := (inv.record_sale('{"ref_id":"R1","lines":[{"sku":"Z-5","qty":4}]}')->'movements'->0->>'id')::bigint;
  perform t.eq(t.on_hand('Z-5'), 0.000, 'corrected');
  perform inv.reverse_movement(v_sale, 'test');
  perform t.eq(t.on_hand('Z-5'), 0.000, 'reversed: 0');
  perform t.eq((select z.status from inv.zero_correction z join inv.item i on i.id = z.item_id where i.sku = 'Z-5'), 'cancelled', 'cancelled');
  perform t.integrity();
end $$;

-- 8) counted, then the order is cancelled: the count is the truth, the return adds normally
select t.item('Z-6', 7006);
do $$
declare o jsonb := '{"id": 9003, "number": "9003", "status": "processing", "date_created_gmt": "2026-09-05T10:00:00",
                     "line_items": [{"id": 1, "product_id": 7006, "variation_id": 0, "sku": "Z-6", "quantity": 2}]}';
begin
  perform inv.apply_woo_order(o);
  perform inv.resolve_zero_correction(jsonb_build_object('action', 'count', 'counted_qty', 0,
            'id', (select z.id from inv.zero_correction z join inv.item i on i.id = z.item_id where i.sku = 'Z-6')));
  perform inv.apply_woo_order(jsonb_set(o, '{status}', '"cancelled"'));
  perform t.eq(t.on_hand('Z-6'), 2.000, 'after a count the return is real stock');
end $$;

-- 9) alerts: claimed once, released if the message could not be sent
do $$
declare a jsonb;
begin
  perform inv.record_sale('{"ref_id":"A1","lines":[{"sku":"Z-5","qty":1}]}');
  a := inv.claim_zero_correction_alerts(50);
  perform t.eq(jsonb_array_length(a), 1, 'only open, unannounced corrections');
  perform t.eq(a->0->>'sku', 'Z-5', 'which item');
  perform t.eq(a->0->'trigger'->>'reference', 'A1', 'what caused it');
  perform t.eq(jsonb_array_length(inv.claim_zero_correction_alerts(50)), 0, 'not announced twice');
  perform inv.release_zero_correction_alerts(array[(a->0->>'id')::uuid]);
  perform t.eq(jsonb_array_length(inv.claim_zero_correction_alerts(50)), 1, 'released → claimed again');
end $$;

-- 10) rule off → old behaviour
select t.legacy_negative();
select t.item('Z-7');
do $$
begin
  perform inv.record_sale('{"ref_id":"L1","lines":[{"sku":"Z-7","qty":2}]}');
  perform t.eq(t.on_hand('Z-7'), -2.000, 'rule off: negative stays');
end $$;
