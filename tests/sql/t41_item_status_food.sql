-- v0.17.0: item status, ingredients, allergens, storage advice (spec §6.15)
do $$
declare r jsonb; po jsonb; l jsonb;
begin
  perform t.item('ST-1', 601);
  perform t.item('ST-2', 602);
  perform t.eq((select status from inv.item where sku = 'ST-1'), 'active', 'default active');
  l := '[{"sku":"ST-1","qty":5,"unit_cost":10},{"sku":"ST-2","qty":5,"unit_cost":10}]';
  po := inv.create_purchase_order(jsonb_build_object('supplier_name', 'Test', 'lines', l));

  r := inv.upsert_item('{"sku":"ST-1","status":"do_not_purchase","reorder_point":3}');
  perform t.eq(r->>'status', 'do_not_purchase', 'status set');
  perform inv.upsert_item('{"sku":"ST-2","status":"deprecated"}');
  perform t.expect_error($q$select inv.create_purchase_order('{"supplier_name":"Test","lines":[{"sku":"ST-1","qty":1,"unit_cost":1}]}')$q$, 'ITEM_NOT_PURCHASABLE');
  perform t.expect_error($q$select inv.create_purchase_order('{"supplier_name":"Test","lines":[{"sku":"ST-2","qty":1,"unit_cost":1}]}')$q$, 'ITEM_NOT_PURCHASABLE');

  -- the order placed before can be edited and received
  perform inv.update_purchase_order((po->>'id')::uuid, jsonb_build_object('lines', l));
  perform inv.set_purchase_order_status((po->>'id')::uuid, 'sent', 'test');
  perform inv.receive_purchase_order((po->>'id')::uuid, '{"by":"test","lines":[{"sku":"ST-1","qty":2}]}');
  perform t.eq(t.on_hand('ST-1'), 2::numeric, 'received');
  perform t.eq((select below_reorder from inv.v_product where sku = 'ST-1'), false, 'not below reorder when not purchasable');
  perform inv.post_movement('{"sku":"ST-1","type":"adjustment_out","qty":-1}');
  perform t.eq(t.on_hand('ST-1'), 1::numeric, 'stock out still works');

  -- the sync changes neither status nor food data
  perform inv.upsert_item('{"sku":"ST-1","ingredients":" Soya, hvete ","allergens":["Soya"," Gluten ","soya",""],"storage_advice":"Kjølig"}');
  perform inv.upsert_items('{"items":[{"sku":"ST-1","woo_product_id":601,"name":"Ny","active":true}]}');
  perform inv.sync_product_data('{"items":[{"woo_product_id":601,"store_type":"simple","store_status":"publish"}]}');
  perform t.eq((select status || '|' || ingredients || '|' || array_to_string(allergens, ',') || '|' || storage_advice from inv.v_product where sku = 'ST-1'),
    'do_not_purchase|Soya, hvete|Soya,Gluten|Kjølig', 'kept, trimmed, no duplicates');
  perform inv.upsert_item('{"sku":"ST-1","allergens":null,"ingredients":null}');
  perform t.ok((select allergens = '{}' and ingredients is null and storage_advice = 'Kjølig' from inv.item where sku = 'ST-1'), 'cleared one by one');

  perform inv.upsert_item('{"sku":"ST-1","status":"active"}');
  perform t.eq((select below_reorder from inv.v_product where sku = 'ST-1'), true, 'active again → below reorder');
  perform t.expect_error($q$select inv.upsert_item('{"sku":"ST-1","status":"paused"}')$q$, 'VALIDATION');
  perform t.expect_error($q$select inv.upsert_item('{"sku":"ST-1","status":null}')$q$, 'VALIDATION');
  perform t.expect_error($q$select inv.upsert_item('{"sku":"ST-1","allergens":"Soya"}')$q$, 'VALIDATION');
end $$;
