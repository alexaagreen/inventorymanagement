-- 0104 — v0.16.0: product data on the item (spec §6.14)
-- inventory-ledger v0.16.0
-- =============================================================================
-- One place for everything about a product. WooCommerce already sends the whole product on every
-- item sync; until now only sku, name, status and ids were kept.
--
--   standard columns    brand, images, prices, tags, categories, texts, weight — the same in every shop
--   attributes_store    shop-specific data from the store (Woo attributes + chosen meta fields).
--                       Written by the sync only.
--   attributes_ops      internal playground: operations can add whatever they like. Written via
--                       PATCH /items/:sku only — the sync never touches it, and no system logic may depend on it.
--
-- The existing column `attributes` holds system values (barcode, main_category, hs_code …) and is not
-- changed in any way: same name, same data, same behaviour.
--
-- inv.v_product joins product data with stock, cost and purchasing: one row per item.
-- =============================================================================

alter table inv.item
  add column if not exists attributes_store  jsonb not null default '{}',
  add column if not exists attributes_ops    jsonb not null default '{}',
  add column if not exists store_type        text,
  add column if not exists store_status      text,
  add column if not exists brand             text,
  add column if not exists permalink         text,
  add column if not exists image_url         text,
  add column if not exists images            jsonb  not null default '[]',
  add column if not exists categories        jsonb  not null default '[]',
  add column if not exists tags              text[] not null default '{}',
  add column if not exists short_description text,
  add column if not exists description       text,
  add column if not exists regular_price     numeric(14,4),
  add column if not exists sale_price        numeric(14,4),
  add column if not exists sale_from         timestamptz,
  add column if not exists sale_to           timestamptz,
  add column if not exists tax_class         text,
  add column if not exists weight            numeric(14,4),
  add column if not exists product_synced_at timestamptz;

create index if not exists idx_item_tags             on inv.item using gin (tags);
create index if not exists idx_item_attributes_store on inv.item using gin (attributes_store);

comment on column inv.item.attributes_ops    is 'Internal playground for operations. Never written by the sync; no system logic may depend on it. System values belong in attributes.';
comment on column inv.item.attributes_store  is 'Shop-specific data from the store: {"HRC": ["60-61"], …} plus chosen meta fields. Written by the sync only.';
comment on column inv.item.store_type        is 'Woo type: simple, variation, bundle …';
comment on column inv.item.store_status      is 'Woo status: publish, draft, private …';
comment on column inv.item.images            is '[{id, src, alt}] — image_url is the first one.';
comment on column inv.item.categories        is '[{id, name, slug}]';
comment on column inv.item.regular_price     is 'As entered in Woo. Incl. or excl. VAT follows the shop''s Woo setting (prices_include_tax).';
comment on column inv.item.sale_price        is 'As entered in Woo, null when not on sale. Valid between sale_from and sale_to (null = open).';
comment on column inv.item.tax_class         is 'Woo tax class, null = standard rate.';
comment on column inv.item.weight            is 'In the weight unit set in Woo.';
comment on column inv.item.product_synced_at is 'When the product data last changed here.';

-- upsert_item: identical to 0101 except that it also accepts attributes_ops.
create or replace function inv.upsert_item(p jsonb) returns jsonb
language plpgsql as $$
declare
  v_sku   text := inv._jtext(p, 'sku');
  v_wp    bigint := (inv._jtext(p, 'woo_product_id'))::bigint;
  v_wv    bigint := (inv._jtext(p, 'woo_variation_id'))::bigint;
  v_id    uuid;
  r       inv.item;
begin
  if v_sku is null then perform inv._raise('VALIDATION', 'sku is required'); end if;

  if v_wp is not null then
    select id into v_id from inv.item
     where woo_product_id = v_wp and woo_variation_id is not distinct from v_wv;
  end if;
  if v_id is null then
    select id into v_id from inv.item where upper(btrim(sku)) = inv._norm_sku(v_sku);
  end if;

  if v_id is null then
    insert into inv.item (sku, woo_product_id, woo_variation_id, name, track_stock, active,
                          reorder_point, reorder_qty, attributes, attributes_ops, lot_tracked, synced_at)
    values (btrim(v_sku), v_wp, v_wv, inv._jtext(p, 'name'),
            coalesce((p->>'track_stock')::boolean, true), coalesce((p->>'active')::boolean, true),
            inv._jnum(p, 'reorder_point'), inv._jnum(p, 'reorder_qty'),
            coalesce(p->'attributes', '{}'), coalesce(p->'attributes_ops', '{}'),
            coalesce((p->>'lot_tracked')::boolean, false), now())
    returning * into r;
  else
    update inv.item set
      sku              = btrim(v_sku),
      woo_product_id   = coalesce(v_wp, woo_product_id),
      woo_variation_id = case when v_wp is not null then v_wv else woo_variation_id end,
      name             = coalesce(inv._jtext(p, 'name'), name),
      track_stock      = coalesce((p->>'track_stock')::boolean, track_stock),
      active           = coalesce((p->>'active')::boolean, active),
      reorder_point    = case when p ? 'reorder_point' then inv._jnum(p, 'reorder_point') else reorder_point end,
      reorder_qty      = case when p ? 'reorder_qty' then inv._jnum(p, 'reorder_qty') else reorder_qty end,
      attributes       = case when p ? 'attributes' then coalesce(p->'attributes', '{}') else attributes end,
      attributes_ops   = case when p ? 'attributes_ops' then coalesce(p->'attributes_ops', '{}') else attributes_ops end,
      lot_tracked      = coalesce((p->>'lot_tracked')::boolean, lot_tracked),
      synced_at        = now()
    where id = v_id
    returning * into r;
  end if;
  return to_jsonb(r);
exception when unique_violation then
  perform inv._raise('DUPLICATE_REF', format('sku %s already belongs to another Woo product', v_sku),
    jsonb_build_object('sku', v_sku));
end $$;

-- Product data from the store for items that already exist (run after upsert_items).
-- p: { items: [{ woo_product_id, woo_variation_id?, brand?, … }] }. Every item carries the full set;
-- a missing key is stored as empty. Rows without a change are left alone.
-- → { updated, unchanged, not_found }
create or replace function inv.sync_product_data(p jsonb) returns jsonb
language plpgsql as $$
declare
  v_total int; v_found int; v_updated int;
begin
  if coalesce(jsonb_typeof(p->'items'), '') <> 'array' then
    perform inv._raise('VALIDATION', 'items must be an array');
  end if;

  with src as (
    select distinct on (woo_product_id, woo_variation_id)
           woo_product_id, woo_variation_id, store_type, store_status, brand, permalink, image_url,
           coalesce(images, '[]') as images, coalesce(categories, '[]') as categories,
           coalesce(tags, '{}') as tags, short_description, description,
           regular_price, sale_price, sale_from, sale_to, tax_class, weight,
           coalesce(attributes_store, '{}') as attributes_store
      from jsonb_to_recordset(p->'items') as x(
        woo_product_id bigint, woo_variation_id bigint, store_type text, store_status text, brand text,
        permalink text, image_url text, images jsonb, categories jsonb, tags text[],
        short_description text, description text, regular_price numeric(14,4), sale_price numeric(14,4),
        sale_from timestamptz, sale_to timestamptz, tax_class text, weight numeric(14,4), attributes_store jsonb)
     where woo_product_id is not null
     order by woo_product_id, woo_variation_id
  ),
  hit as (
    select i.id, s.* from src s
      join inv.item i on i.woo_product_id = s.woo_product_id
                     and i.woo_variation_id is not distinct from s.woo_variation_id
  ),
  upd as (
    update inv.item i set
      store_type = h.store_type, store_status = h.store_status, brand = h.brand, permalink = h.permalink,
      image_url = h.image_url, images = h.images, categories = h.categories, tags = h.tags,
      short_description = h.short_description, description = h.description,
      regular_price = h.regular_price, sale_price = h.sale_price, sale_from = h.sale_from, sale_to = h.sale_to,
      tax_class = h.tax_class, weight = h.weight, attributes_store = h.attributes_store,
      product_synced_at = now()
      from hit h
     where i.id = h.id
       and (i.store_type, i.store_status, i.brand, i.permalink, i.image_url, i.images, i.categories, i.tags,
            i.short_description, i.description, i.regular_price, i.sale_price, i.sale_from, i.sale_to,
            i.tax_class, i.weight, i.attributes_store)
           is distinct from
           (h.store_type, h.store_status, h.brand, h.permalink, h.image_url, h.images, h.categories, h.tags,
            h.short_description, h.description, h.regular_price, h.sale_price, h.sale_from, h.sale_to,
            h.tax_class, h.weight, h.attributes_store)
    returning i.id
  )
  select (select count(*) from src), (select count(*) from hit), (select count(*) from upd)
    into v_total, v_found, v_updated;

  return jsonb_build_object('updated', v_updated, 'unchanged', v_found - v_updated, 'not_found', v_total - v_found);
end $$;

revoke execute on function inv.sync_product_data(jsonb) from public;

-- v_item_status: identical to 0101, with attributes_ops and attributes_store appended.
create or replace view inv.v_item_status as
with bal as (
  select b.item_id,
         sum(b.on_hand) as on_hand,
         sum(b.on_hand) filter (where l.sellable_online) as on_hand_sellable,
         sum(b.value) as stock_value,
         max(b.last_movement_at) as last_movement_at,
         jsonb_agg(jsonb_build_object('code', l.code, 'on_hand', b.on_hand, 'value', b.value,
                                      'avg_cost', case when b.on_hand > 0 then round(b.value / b.on_hand, 4) end)
                   order by l.code) as locations
  from inv.stock_balance b join inv.location l on l.id = b.location_id
  group by b.item_id
),
ord as (
  select pl.item_id,
         sum(greatest(pl.qty_ordered - pl.qty_received, 0)) as on_order,
         min(po.expected_at) filter (where pl.qty_ordered > pl.qty_received) as next_delivery
  from inv.purchase_order_line pl
  join inv.purchase_order po on po.id = pl.po_id
  where po.status in ('sent','partially_received')
  group by pl.item_id
),
lastp as (
  select distinct on (item_id) item_id, unit_cost as last_purchase_cost, occurred_at as last_purchase_at
  from inv.movement
  where type = 'purchase_receipt' and reversed_by is null
  order by item_id, occurred_at desc, id desc
),
opn as (
  select m.item_id, sum(c.qty) as open_consumption_qty
  from inv.layer_consumption c join inv.movement m on m.id = c.movement_id
  where c.layer_id is null and c.covered_by_movement_id is null
  group by m.item_id
),
lots as (
  select cl.item_id,
         sum(cl.qty_remaining) filter (where lt.expires_on < inv._today()) as expired,
         sum(cl.qty_remaining) filter (where lt.expires_on < inv._today() and l.sellable_online) as expired_sellable,
         min(lt.expires_on) filter (where lt.expires_on >= inv._today()) as next_expiry
  from inv.cost_layer cl
  join inv.lot lt on lt.id = cl.lot_id
  join inv.location l on l.id = cl.location_id
  where cl.qty_remaining > 0
  group by cl.item_id
)
select
  i.id as item_id, i.sku, i.name, i.woo_product_id, i.woo_variation_id,
  i.track_stock, i.active, i.reorder_point, i.reorder_qty, i.attributes,
  coalesce(bal.on_hand, 0) as on_hand,
  coalesce(bal.on_hand_sellable, 0) as on_hand_sellable,
  0::numeric as allocated,
  coalesce(bal.on_hand_sellable, 0) - 0
    - case when coalesce(inv._setting_bool('lot_expired_sellable'), false) then 0
           else coalesce(lots.expired_sellable, 0) end as available,
  coalesce(ord.on_order, 0) as on_order,
  ord.next_delivery,
  coalesce(bal.stock_value, 0) as stock_value,
  case when coalesce(bal.on_hand, 0) > 0 then round(bal.stock_value / bal.on_hand, 4) end as avg_cost,
  lastp.last_purchase_cost, lastp.last_purchase_at,
  bal.last_movement_at,
  coalesce(bal.on_hand, 0) < 0 as negative,
  (i.reorder_point is not null and coalesce(bal.on_hand, 0) <= i.reorder_point) as below_reorder,
  coalesce(opn.open_consumption_qty, 0) as open_consumption_qty,
  coalesce(bal.locations, '[]'::jsonb) as locations,
  i.lot_tracked,
  coalesce(lots.expired, 0) as on_hand_expired,
  lots.next_expiry,
  i.attributes_ops,
  i.attributes_store
from inv.item i
left join bal on bal.item_id = i.id
left join ord on ord.item_id = i.id
left join lastp on lastp.item_id = i.id
left join opn on opn.item_id = i.id
left join lots on lots.item_id = i.id;

-- Everything about a product: one row per item.
create or replace view inv.v_product as
select
  s.item_id, s.sku, s.name, s.active, s.woo_product_id, s.woo_variation_id,
  -- store
  i.store_type, i.store_status, coalesce(i.store_status = 'publish', false) as published,
  i.brand, i.permalink, i.image_url, i.images, i.categories, i.tags,
  i.short_description, i.description, i.weight,
  i.regular_price, i.sale_price, i.sale_from, i.sale_to,
  case when i.sale_price is not null
        and (i.sale_from is null or i.sale_from <= now())
        and (i.sale_to is null or i.sale_to >= now())
       then i.sale_price else i.regular_price end as current_price,
  i.tax_class, i.attributes_store,
  -- operations
  i.attributes, i.attributes_ops,
  nullif(i.attributes->>'main_category', '')     as main_category,
  nullif(i.attributes->>'barcode', '')           as barcode,
  nullif(i.attributes->>'hs_code', '')           as hs_code,
  nullif(i.attributes->>'country_of_origin', '') as country_of_origin,
  -- stock and cost (base currency)
  s.track_stock, s.lot_tracked, s.on_hand, s.available, s.on_order, s.next_delivery,
  s.reorder_point, s.reorder_qty, s.below_reorder, s.next_expiry, s.avg_cost, s.stock_value,
  -- purchasing
  pi.preferred_supplier_id, pi.preferred_supplier, pi.preferred_supplier_sku,
  pi.last_supplier_id, pi.last_supplier, pi.last_purchase_at, pi.last_unit_cost, pi.last_currency,
  pi.last_unit_cost_nok,
  i.product_synced_at, i.synced_at, i.created_at, i.updated_at
from inv.v_item_status s
join inv.item i on i.id = s.item_id
left join inv.v_item_purchase_info pi on pi.item_id = s.item_id;

comment on view inv.v_product is 'One row per item: store data, internal data, stock, cost and purchasing.';

revoke all on inv.v_product from public;
do $$
declare r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    if exists (select 1 from pg_roles where rolname = r) then
      execute format('revoke all on all tables in schema inv from %I', r);
      execute format('revoke all on all functions in schema inv from %I', r);
    end if;
  end loop;
end $$;

update inv.settings set value = '0.16.0', updated_at = now() where key = 'schema_version';
