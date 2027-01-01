-- T36 (v0.13.0, spec §6.11): the lot follows the units through every document —
-- transfer, reversal, return, count per lot, revalue, opening balance — and can be traced.
insert into inv.location (code, name) values ('BUTIKK', 'Butikk');
select inv.upsert_item('{"sku":"DASHI","name":"Dashi","lot_tracked":true}');
do $$
declare r jsonb; d date := inv._today(); v_lot bigint; v_mid bigint; v_tr jsonb;
begin
  -- Opening balance: one row per lot, idempotent per lot
  r := inv.import_opening_balance('{"rows":[{"sku":"DASHI","qty":1,"unit_cost":1}]}');
  perform t.eq((r->>'ok')::boolean, false, 'opening balance needs a lot for a lot item');
  r := inv.import_opening_balance(jsonb_build_object('rows', jsonb_build_array(
        jsonb_build_object('sku','DASHI','qty',10,'unit_cost',10,'lot','A','expires_on', d + 30),
        jsonb_build_object('sku','DASHI','qty',6,'unit_cost',20,'lot','B','expires_on', d + 90))));
  perform t.eq((r->>'imported')::int, 2, 'two lots imported');
  r := inv.import_opening_balance(jsonb_build_object('rows', jsonb_build_array(
        jsonb_build_object('sku','DASHI','qty',10,'unit_cost',10,'lot','a','expires_on', d + 30))));
  perform t.eq((r->>'existing')::int, 1, 'same lot skipped on re-import');
  select id into v_lot from inv.lot where lot_number = 'A';

  -- Transfer of a named lot: the units keep their lot on the other location
  v_tr := inv.create_transfer('{"from_location":"MAIN","to_location":"BUTIKK","lines":[{"sku":"DASHI","qty":4,"lot":"B"}]}');
  perform t.eq((select qty from inv.v_lot_stock where lot_number='B' and location_code='BUTIKK'), 4.000, 'lot B on BUTIKK');
  perform t.eq((select qty from inv.v_lot_stock where lot_number='B' and location_code='MAIN'), 2.000, 'lot B left on MAIN');
  perform t.expect_error($q$select inv.create_transfer('{"from_location":"MAIN","to_location":"BUTIKK","lines":[{"sku":"DASHI","qty":3,"lot":"B"}]}')$q$, 'INSUFFICIENT_STOCK');
  -- …and reversing the transfer brings them back, still lot B
  perform inv.reverse_transfer((v_tr->>'id')::uuid, 'test');
  perform t.eq((select qty from inv.v_lot_stock where lot_number='B' and location_code='MAIN'), 6.000, 'lot B back on MAIN');
  perform t.eq((select count(*) from inv.v_lot_stock where location_code='BUTIKK')::int, 0, 'nothing left on BUTIKK');

  -- Sale takes lot A (earliest); reversing the sale restores lot A
  r := inv.record_sale('{"ref_id":"S1","lines":[{"sku":"DASHI","qty":3}]}');
  v_mid := (r->'movements'->0->>'id')::bigint;
  perform t.eq(inv._lot_qty(v_lot, inv._resolve_location('MAIN')), 7.000, 'lot A 7');
  perform inv.reverse_movement(v_mid, 'test');
  perform t.eq(inv._lot_qty(v_lot, inv._resolve_location('MAIN')), 10.000, 'lot A restored');

  -- Return: back into the lot the sale took it from
  perform inv.record_sale('{"ref_id":"S2","lines":[{"sku":"DASHI","qty":2}]}');
  r := inv.record_sale_return('{"ref_id":"R2","original_ref_id":"S2","lines":[{"sku":"DASHI","qty":1}]}');
  perform t.eq(r->'movements'->0->'layers'->0->>'lot', 'A', 'return lands in the sold lot');
  perform t.eq(inv._lot_qty(v_lot, inv._resolve_location('MAIN')), 9.000, 'lot A 9');
  -- A return with no sale to look at is still bookable on a lot item
  r := inv.record_sale_return('{"ref_id":"R3","lines":[{"sku":"DASHI","qty":1,"unit_cost":10}]}');
  perform t.eq(r->'movements'->0->'layers'->0->>'lot', null, 'return without lot allowed');

  -- Count per lot: new_qty + lot sets that lot only
  r := inv.create_adjustment('{"reason":"telling","lines":[{"sku":"DASHI","new_qty":7,"lot":"A"}]}');
  perform t.eq((r->'lines'->0->>'qty_delta')::numeric, -2.000, 'delta is against the lot');
  perform t.eq(inv._lot_qty(v_lot, inv._resolve_location('MAIN')), 7.000, 'lot A counted to 7');
  perform t.eq((select qty from inv.v_lot_stock where lot_number='B' and location_code='MAIN'), 6.000, 'lot B untouched');
  -- Counting up an item-level total on a lot item needs the lot
  perform t.expect_error($q$select inv.create_adjustment('{"reason":"telling","lines":[{"sku":"DASHI","new_qty":99}]}')$q$, 'LOT_REQUIRED');
  -- Found more of a new lot during the count
  r := inv.create_adjustment(jsonb_build_object('reason','telling','lines', jsonb_build_array(
        jsonb_build_object('sku','DASHI','new_qty',2,'lot','C','expires_on', d + 200,'unit_cost',15))));
  perform t.eq((select qty from inv.v_lot_stock where lot_number='C'), 2.000, 'new lot from count');

  -- Revalue keeps every unit in its lot
  perform inv.create_adjustment('{"reason":"revaluering","lines":[{"sku":"DASHI","revalue_to_unit_cost":50}]}');
  perform t.eq(inv._lot_qty(v_lot, inv._resolve_location('MAIN')), 7.000, 'lot A kept through revalue');
  perform t.eq((select qty from inv.v_lot_stock where lot_number='B' and location_code='MAIN'), 6.000, 'lot B kept through revalue');
  perform t.eq((select value from inv.v_lot_stock where lot_number='A'), 350.00, 'lot A at the new cost');
  perform t.expect_error($q$select inv.create_adjustment('{"reason":"x","lines":[{"sku":"DASHI","revalue_to_unit_cost":5,"lot":"A"}]}')$q$, 'VALIDATION');

  -- Trace: everything in and out of lot A, with the order refs
  r := inv.get_lot(v_lot);
  perform t.eq((r->>'qty')::numeric, 7.000, 'lot qty');
  perform t.eq(r->>'status', 'expiring', 'within 30 days = expiring');
  perform t.ok(exists (select 1 from jsonb_array_elements(r->'movements') x
                        where x->>'direction' = 'out' and x->>'ref_id' = 'S2' and x->>'type' = 'sale'), 'sale S2 traced to the lot');
  perform t.ok(exists (select 1 from jsonb_array_elements(r->'movements') x
                        where x->>'direction' = 'in' and x->>'type' = 'opening_balance'), 'origin traced');
  perform t.expect_error($q$select inv.get_lot(999999)$q$, 'LOT_NOT_FOUND');

  -- Correct a lot: rename, new date; a name that exists is a conflict
  r := inv.update_lot(v_lot, jsonb_build_object('lot', 'A-1', 'expires_on', d + 400, 'note', 'rettet'));
  perform t.eq(r->>'lot_number', 'A-1', 'renamed');
  perform t.eq(r->>'status', 'ok', 'new date, new status');
  perform t.expect_error(format($q$select inv.update_lot(%s, '{"lot":"b"}')$q$, v_lot), 'LOT_CONFLICT');
  r := inv.update_lot(v_lot, '{"expires_on": null}');
  perform t.eq(r->>'status', 'no_expiry', 'date removed');

  -- Item status carries the lots
  r := inv.get_item_status('DASHI');
  perform t.eq((r->>'lot_tracked')::boolean, true, 'lot_tracked on status');
  perform t.ok(jsonb_array_length(r->'lots') >= 3, 'lots listed');
  perform t.integrity();
end $$;
