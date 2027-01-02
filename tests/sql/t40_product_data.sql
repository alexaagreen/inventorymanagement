-- v0.16.0: product data on the item, attributes_store / attributes_ops and inv.v_product (spec §6.14)
do $$
declare r jsonb; p record; v_before timestamptz;
begin
  perform t.item('PD-1', 501);
  perform t.item('PD-V', 502, 5021);

  -- attributes and attributes_ops are two separate fields
  perform inv.upsert_item('{"sku":"PD-1","attributes":{"barcode":"4900000000011","main_category":"KNIVER"},"attributes_ops":{"note":"A"}}');
  perform inv.upsert_item('{"sku":"PD-1","attributes_ops":{"note":"B"}}');
  perform t.eq((select attributes from inv.item where sku = 'PD-1'), '{"barcode":"4900000000011","main_category":"KNIVER"}'::jsonb, 'writing attributes_ops leaves attributes alone');
  perform inv.upsert_item('{"sku":"PD-V","attributes":{"barcode":"4900000000028"}}');
  perform t.eq((select attributes_ops from inv.item where sku = 'PD-V'), '{}'::jsonb, 'writing attributes leaves attributes_ops alone');

  r := inv.sync_product_data('{"items":[
    {"woo_product_id":501,"store_type":"simple","store_status":"publish","brand":"Masahiro","image_url":"https://x/a.jpg",
     "images":[{"id":1,"src":"https://x/a.jpg","alt":""}],"tags":["Gyuto","VG10"],"categories":[{"id":2,"name":"Kniver","slug":"kniver"}],
     "regular_price":1000,"sale_price":800,"sale_from":"2020-01-01T00:00:00Z","sale_to":null,"weight":0.25,
     "attributes_store":{"HRC":["60-61"]}},
    {"woo_product_id":502,"woo_variation_id":5021,"store_type":"variation","store_status":"publish","regular_price":500,
     "sale_price":400,"sale_to":"2020-01-01T00:00:00Z"},
    {"woo_product_id":999999,"brand":"Ukjent"}]}');
  perform t.eq((r->>'updated')::int, 2, 'two updated');
  perform t.eq((r->>'not_found')::int, 1, 'unknown product reported, not created');

  select * into p from inv.v_product where sku = 'PD-1';
  perform t.eq(p.brand, 'Masahiro', 'brand');
  perform t.eq(p.tags, array['Gyuto', 'VG10'], 'tags');
  perform t.eq(p.current_price, 800::numeric, 'sale price active');
  perform t.eq(p.attributes_store->'HRC'->>0, '60-61', 'store attribute');
  perform t.eq(p.barcode, '4900000000011', 'the sync leaves attributes alone');
  perform t.eq(p.attributes_ops->>'note', 'B', 'the sync leaves attributes_ops alone');
  perform t.eq(p.main_category, 'KNIVER', 'main category');
  perform t.ok(p.published, 'published');
  perform t.eq((select current_price from inv.v_product where sku = 'PD-V'), 500::numeric, 'sale over → regular price');

  -- same data again → nothing written
  select product_synced_at into v_before from inv.item where sku = 'PD-V';
  r := inv.sync_product_data('{"items":[{"woo_product_id":502,"woo_variation_id":5021,"store_type":"variation","store_status":"publish",
     "regular_price":"500","sale_price":400,"sale_to":"2020-01-01T00:00:00Z"}]}');
  perform t.eq((r->>'unchanged')::int, 1, 'unchanged');

  -- a value removed in Woo is removed here
  perform inv.sync_product_data('{"items":[{"woo_product_id":501,"store_type":"simple","store_status":"draft","regular_price":1000}]}');
  select * into p from inv.v_product where sku = 'PD-1';
  perform t.ok(p.brand is null and p.sale_price is null and p.tags = '{}' and p.attributes_store = '{}', 'removed values are cleared');
  perform t.ok(not p.published, 'draft is not published');
  perform t.eq(p.barcode, '4900000000011', 'attributes kept');
  perform t.eq(p.attributes_ops->>'note', 'B', 'attributes_ops kept');

  -- the item sync (upsert_items) touches neither
  perform inv.upsert_items('{"items":[{"sku":"PD-1","woo_product_id":501,"name":"Ny"}]}');
  perform t.eq((select attributes->>'barcode' || (attributes_ops->>'note') from inv.item where sku = 'PD-1'), '4900000000011B', 'item sync keeps both');
  perform t.expect_error($q$select inv.sync_product_data('{}')$q$, 'VALIDATION');
end $$;

-- stock and purchasing in the same row, one row per item
select t.receive('PD-1', 4, 250);
do $$
declare p record;
begin
  select * into p from inv.v_product where sku = 'PD-1';
  perform t.eq(p.on_hand, 4::numeric, 'on hand');
  perform t.eq(p.stock_value, 1000::numeric, 'value');
  perform t.eq(p.last_supplier, 'Test', 'last supplier');
  perform t.eq((select count(*) from inv.v_product), (select count(*) from inv.item), 'one row per item');
end $$;
