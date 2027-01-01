-- T37 (v0.13.0, spec §6.11): expired stock is on hand but not available, is not pushed to Woo,
-- and the day a lot expires its item is queued for a push without any movement.
insert into inv.location (code, name, sellable_online) values ('LAGER2', 'Fjernlager', false);
select inv.upsert_item('{"sku":"SOYA","name":"Soya","woo_product_id":501,"lot_tracked":true}');
do $$
declare r jsonb; d date := inv._today(); v_item uuid := inv._resolve_item('SOYA'); v_lot bigint;
begin
  perform inv.post_movement(jsonb_build_object('type','adjustment_in','sku','SOYA','qty',10,'unit_cost',10,'lot','GOOD','expires_on', d + 40));
  perform inv.post_movement(jsonb_build_object('type','adjustment_in','sku','SOYA','qty',4,'unit_cost',10,'lot','TODAY','expires_on', d));
  perform inv.post_movement(jsonb_build_object('type','adjustment_in','sku','SOYA','qty',3,'unit_cost',10,'lot','BAD','expires_on', d - 5));
  perform inv.post_movement(jsonb_build_object('type','adjustment_in','sku','SOYA','location','LAGER2','qty',2,'unit_cost',10,'lot','BAD','expires_on', d - 5));

  -- The expiry date itself is the last good day
  perform t.eq((select on_hand from inv.v_item_status where sku='SOYA'), 19.000, 'on hand counts everything');
  perform t.eq((select on_hand_sellable from inv.v_item_status where sku='SOYA'), 17.000, 'sellable locations');
  perform t.eq((select available from inv.v_item_status where sku='SOYA'), 14.000, 'expired on a sellable location is not available');
  perform t.eq((select on_hand_expired from inv.v_item_status where sku='SOYA'), 5.000, 'expired, all locations');
  perform t.eq((select next_expiry from inv.v_item_status where sku='SOYA'), d, 'next expiry');
  perform t.eq((select status from inv.v_lot where lot_number='BAD'), 'expired', 'status expired');
  perform t.eq((select status from inv.v_lot where lot_number='TODAY'), 'expiring', 'expires today = still good');
  perform t.eq((select status from inv.v_lot where lot_number='GOOD'), 'ok', 'status ok');

  -- What Woo gets
  r := inv.list_stock_push_due(10);
  perform t.eq((r->0->>'qty_to_push')::numeric, 14::numeric, 'Woo gets available, not on hand');
  perform inv.mark_stock_pushed(v_item, 14, true);

  -- A shop that sells expired stock
  update inv.settings set value = 'true' where key = 'lot_expired_sellable';
  perform t.eq((select available from inv.v_item_status where sku='SOYA'), 17.000, 'expired sellable when the shop says so');
  update inv.settings set value = 'false' where key = 'lot_expired_sellable';

  -- Next morning: lot TODAY has passed its date. No movement happened — expire_lots() queues the push.
  select id into v_lot from inv.lot where lot_number = 'TODAY';
  update inv.lot set expires_on = d - 1 where id = v_lot;
  update inv.settings set value = (d - 1)::text where key = 'lot_expiry_checked_on';
  perform t.eq((select count(*) from inv.stock_push_queue q where q.requested_at > q.last_pushed_at)::int, 0, 'nothing waiting');
  r := inv.expire_lots();
  perform t.eq((r->>'checked')::boolean, true, 'ran for the new day');
  perform t.eq((r->>'enqueued')::int, 1, 'item queued');
  r := inv.expire_lots();
  perform t.eq((r->>'checked')::boolean, false, 'once per day');
  r := inv.list_stock_push_due(10);
  perform t.eq((r->0->>'qty_to_push')::numeric, 10::numeric, 'pushed without the newly expired lot');
  perform inv.mark_stock_pushed(v_item, 10, true);

  -- Correcting the date puts it back and queues a push
  perform inv.update_lot(v_lot, jsonb_build_object('expires_on', d + 3));
  r := inv.list_stock_push_due(10);
  perform t.eq((r->0->>'qty_to_push')::numeric, 14::numeric, 'date corrected → available again');

  -- Writing the expired lot off leaves available unchanged
  perform inv.create_adjustment('{"reason":"utgått","write_off":true,"lines":[{"sku":"SOYA","new_qty":0,"lot":"BAD"}]}');
  perform t.eq((select available from inv.v_item_status where sku='SOYA'), 14.000, 'available unchanged by the write-off');
  perform t.eq((select on_hand from inv.v_item_status where sku='SOYA'), 16.000, 'on hand reduced');
  perform t.eq((select on_hand_expired from inv.v_item_status where sku='SOYA'), 2.000, 'only the other location left');
  perform t.integrity();
end $$;
