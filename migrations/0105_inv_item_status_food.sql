-- 0105 — v0.17.0: item status, ingredients, allergens and storage advice (spec §6.15)
-- inventory-ledger v0.17.0
-- =============================================================================
-- status is the shop's own decision about the item and is set by people, never by the sync:
--   active           buy and sell as normal
--   do_not_purchase  sell what is left, do not buy more
--   deprecated       discontinued
-- do_not_purchase and deprecated cannot be added to a purchase order (ITEM_NOT_PURCHASABLE) and do not
-- show up as below reorder point. Orders already placed can still be edited and received, and sales are
-- not affected. `active` is something else: whether the product exists in the store (written by the sync).
--
-- ingredients, allergens and storage_advice are owned by the ledger too — the sync never writes them.
-- =============================================================================

alter table inv.item
  add column if not exists status         text   not null default 'active',
  add column if not exists ingredients    text,
  add column if not exists allergens      text[] not null default '{}',
  add column if not exists storage_advice text;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'item_status_check' and conrelid = 'inv.item'::regclass) then
    alter table inv.item add constraint item_status_check check (status in ('active', 'do_not_purchase', 'deprecated'));
  end if;
end $$;

comment on column inv.item.status         is 'active | do_not_purchase | deprecated. Set by people, never by the sync. Not the same as active (exists in the store).';
comment on column inv.item.ingredients    is 'Ingredient list as on the label. Owned by the ledger.';
comment on column inv.item.allergens      is 'Names of allergens. Empty = not filled in, NOT «free from allergens».';
comment on column inv.item.storage_advice is 'How to store the item. Owned by the ledger.';

-- upsert_item: identical to 0104 except for status, ingredients, allergens and storage_advice.
create or replace function inv.upsert_item(p jsonb) returns jsonb
language plpgsql as $$
declare
  v_sku   text := inv._jtext(p, 'sku');
  v_wp    bigint := (inv._jtext(p, 'woo_product_id'))::bigint;
  v_wv    bigint := (inv._jtext(p, 'woo_variation_id'))::bigint;
  v_id    uuid;
  r       inv.item;
  v_status text := lower(inv._jtext(p, 'status'));
  v_allergens text[];
begin
  if v_sku is null then perform inv._raise('VALIDATION', 'sku is required'); end if;
  if p ? 'status' and (v_status is null or v_status not in ('active', 'do_not_purchase', 'deprecated')) then
    perform inv._raise('VALIDATION', 'status must be active, do_not_purchase or deprecated', '{"field":"status"}');
  end if;
  if p ? 'allergens' then
    if jsonb_typeof(p->'allergens') not in ('array', 'null') then
      perform inv._raise('VALIDATION', 'allergens must be an array of names', '{"field":"allergens"}');
    end if;
    -- trimmed, blanks and duplicates dropped, order kept
    select coalesce(array_agg(a order by n), '{}') into v_allergens from (
      select distinct on (lower(btrim(x))) btrim(x) as a, n
        from jsonb_array_elements_text(case when jsonb_typeof(p->'allergens') = 'array' then p->'allergens' else '[]' end)
             with ordinality as e(x, n)
       where btrim(x) <> ''
       order by lower(btrim(x)), n) d;
  end if;

  if v_wp is not null then
    select id into v_id from inv.item
     where woo_product_id = v_wp and woo_variation_id is not distinct from v_wv;
  end if;
  if v_id is null then
    select id into v_id from inv.item where upper(btrim(sku)) = inv._norm_sku(v_sku);
  end if;

  if v_id is null then
    insert into inv.item (sku, woo_product_id, woo_variation_id, name, track_stock, active,
                          reorder_point, reorder_qty, attributes, attributes_ops, lot_tracked,
                          status, ingredients, allergens, storage_advice, synced_at)
    values (btrim(v_sku), v_wp, v_wv, inv._jtext(p, 'name'),
            coalesce((p->>'track_stock')::boolean, true), coalesce((p->>'active')::boolean, true),
            inv._jnum(p, 'reorder_point'), inv._jnum(p, 'reorder_qty'),
            coalesce(p->'attributes', '{}'), coalesce(p->'attributes_ops', '{}'),
            coalesce((p->>'lot_tracked')::boolean, false),
            coalesce(v_status, 'active'), inv._jtext(p, 'ingredients'), coalesce(v_allergens, '{}'),
            inv._jtext(p, 'storage_advice'), now())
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
      status           = coalesce(v_status, status),
      ingredients      = case when p ? 'ingredients' then inv._jtext(p, 'ingredients') else ingredients end,
      allergens        = coalesce(v_allergens, allergens),
      storage_advice   = case when p ? 'storage_advice' then inv._jtext(p, 'storage_advice') else storage_advice end,
      synced_at        = now()
    where id = v_id
    returning * into r;
  end if;
  return to_jsonb(r);
exception when unique_violation then
  perform inv._raise('DUPLICATE_REF', format('sku %s already belongs to another Woo product', v_sku),
    jsonb_build_object('sku', v_sku));
end $$;

-- _po_replace_lines: identical to 0097 except for the marked v0.17.0 parts.
create or replace function inv._po_replace_lines(p_po uuid, p_lines jsonb) returns void
language plpgsql as $$
declare
  e jsonb; v_pos int := 0; v_item uuid; v_qty numeric; v_cost numeric;
  v_sup uuid; v_link inv.item_supplier; v_packs numeric; v_pack_qty numeric; v_pack_price numeric;
  v_ref text; v_gtin text; v_label text; v_status text; v_had uuid[];
begin
  if jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    perform inv._raise('VALIDATION', 'lines must be a non-empty array');
  end if;
  select supplier_uuid into v_sup from inv.purchase_order where id = p_po;
  -- v0.17.0: items already on the order may stay when it is edited.
  select coalesce(array_agg(item_id), '{}') into v_had from inv.purchase_order_line where po_id = p_po;
  delete from inv.purchase_order_line where po_id = p_po;
  for e in select * from jsonb_array_elements(p_lines) loop
    v_pos := v_pos + 1;
    v_ref  := inv._jtext(e, 'supplier_sku');
    v_gtin := coalesce(inv._jtext(e, 'gtin'), inv._jtext(e, 'pack_gtin'));
    v_label := coalesce(inv._jtext(e, 'sku'), v_ref, v_gtin, inv._jtext(e, 'description'), format('line %s', v_pos));
    v_link := null;

    if inv._jtext(e, 'sku') is not null then
      v_item := inv._resolve_item(inv._jtext(e, 'sku'));
      select * into v_link from inv.item_supplier where item_id = v_item and supplier_id = v_sup;
    elsif v_ref is not null or v_gtin is not null then
      v_link := inv._find_supplier_item(v_sup, v_ref, v_gtin);
      if v_link.item_id is null then
        perform inv._raise('ITEM_NOT_FOUND',
          format('line %s: supplier item %s is not linked to one of our SKUs — give sku (it is linked when saved)', v_pos, v_label),
          jsonb_build_object('line', v_pos, 'supplier_sku', v_ref, 'gtin', v_gtin, 'description', inv._jtext(e, 'description')));
      end if;
      v_item := v_link.item_id;
    else
      perform inv._raise('VALIDATION', format('line %s: sku (or supplier_sku / gtin) is required', v_pos), jsonb_build_object('line', v_pos));
    end if;

    -- v0.17.0: do_not_purchase / deprecated items cannot be added to an order.
    select status into v_status from inv.item where id = v_item;
    if v_status <> 'active' and not (v_item = any (v_had)) then
      perform inv._raise('ITEM_NOT_PURCHASABLE', format('line %s: %s has status %s', v_pos, inv._sku(v_item), v_status),
        jsonb_build_object('line', v_pos, 'sku', inv._sku(v_item), 'status', v_status));
    end if;

    v_packs := inv._jnum(e, 'packs');
    v_pack_qty := null;
    v_qty  := inv._jnum(e, 'qty');
    v_cost := inv._jnum(e, 'unit_cost');
    v_pack_price := inv._jnum(e, 'pack_price');
    if v_packs is not null then
      if v_packs <= 0 then perform inv._raise('VALIDATION', format('line %s: packs must be > 0', v_pos), jsonb_build_object('line', v_pos)); end if;
      v_pack_qty := coalesce(inv._jnum(e, 'pack_qty'), v_link.pack_qty, inv._pack_qty_from_text(inv._jtext(e, 'description')), 1);
      if v_pack_qty <= 0 then perform inv._raise('VALIDATION', format('line %s: pack_qty must be > 0', v_pos), jsonb_build_object('line', v_pos)); end if;
      if v_qty is not null and v_qty <> v_packs * v_pack_qty then
        perform inv._raise('VALIDATION', format('line %s: qty %s does not match %s packs × %s', v_pos, v_qty, v_packs, v_pack_qty),
          jsonb_build_object('line', v_pos, 'qty', v_qty, 'packs', v_packs, 'pack_qty', v_pack_qty));
      end if;
      v_qty := v_packs * v_pack_qty;
      if v_pack_price is not null then
        if v_cost is not null and abs(v_cost - round(v_pack_price / v_pack_qty, 4)) > 0.0001 then
          perform inv._raise('VALIDATION', format('line %s: give unit_cost or pack_price, not two different prices', v_pos), jsonb_build_object('line', v_pos));
        end if;
        v_cost := round(v_pack_price / v_pack_qty, 4);
      end if;
    elsif v_pack_price is not null and v_cost is null then
      perform inv._raise('VALIDATION', format('line %s: pack_price needs packs', v_pos), jsonb_build_object('line', v_pos));
    end if;

    if v_qty is null or v_qty <= 0 then
      perform inv._raise('VALIDATION', format('line %s: qty (or packs) must be > 0', v_pos), jsonb_build_object('line', v_pos));
    end if;
    if v_cost is null or v_cost < 0 then
      perform inv._raise('VALIDATION', format('line %s: unit_cost (or pack_price) is required and must be >= 0', v_pos), jsonb_build_object('line', v_pos));
    end if;
    begin
      insert into inv.purchase_order_line (po_id, position, item_id, sku, qty_ordered, unit_cost, landed_cost_per_unit, note,
                                           packs, pack_qty, supplier_sku)
      values (p_po, v_pos, v_item, inv._sku(v_item), v_qty, v_cost,
              coalesce(inv._jnum(e, 'landed_cost_per_unit'), 0), inv._jtext(e, 'note'),
              v_packs, v_pack_qty, coalesce(v_ref, v_link.supplier_sku));
    exception when unique_violation then
      perform inv._raise('VALIDATION', format('sku %s appears more than once', inv._sku(v_item)),
        jsonb_build_object('line', v_pos));
    end;

    -- Learn: the link (created by trg_pol_link_supplier) keeps what this line told us.
    if v_sup is not null then
      update inv.item_supplier set
        pack_qty     = coalesce(pack_qty, case when v_packs is not null and (e ? 'pack_qty' or inv._pack_qty_from_text(inv._jtext(e, 'description')) is not null)
                                               then v_pack_qty end),
        supplier_sku = coalesce(supplier_sku, v_ref),
        pack_gtin    = coalesce(pack_gtin, v_gtin)
      where item_id = v_item and supplier_id = v_sup
        and ((pack_qty is null and v_packs is not null) or (supplier_sku is null and v_ref is not null) or (pack_gtin is null and v_gtin is not null));
    end if;
  end loop;
end $$;

-- v_item_status: identical to 0104, below_reorder only for status active, new columns appended.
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
  (i.status = 'active' and i.reorder_point is not null and coalesce(bal.on_hand, 0) <= i.reorder_point) as below_reorder,
  coalesce(opn.open_consumption_qty, 0) as open_consumption_qty,
  coalesce(bal.locations, '[]'::jsonb) as locations,
  i.lot_tracked,
  coalesce(lots.expired, 0) as on_hand_expired,
  lots.next_expiry,
  i.attributes_ops,
  i.attributes_store,
  i.status,
  i.ingredients,
  i.allergens,
  i.storage_advice
from inv.item i
left join bal on bal.item_id = i.id
left join ord on ord.item_id = i.id
left join lastp on lastp.item_id = i.id
left join opn on opn.item_id = i.id
left join lots on lots.item_id = i.id;

-- v_product: identical to 0104, new columns appended.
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
  i.product_synced_at, i.synced_at, i.created_at, i.updated_at,
  i.status, i.ingredients, i.allergens, i.storage_advice
from inv.v_item_status s
join inv.item i on i.id = s.item_id
left join inv.v_item_purchase_info pi on pi.item_id = s.item_id;

update inv.settings set value = '0.17.0', updated_at = now() where key = 'schema_version';
