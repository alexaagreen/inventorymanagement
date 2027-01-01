-- inventory-ledger v0.13.0
-- =============================================================================
-- 0101_inv_lots_expiry.sql — lots (batch) and expiry dates, FEFO (spec §6.11)
-- =============================================================================
-- A lot is a property of a cost layer: every unit in stock sits in exactly one layer, and a
-- layer may belong to one lot (lot number + optional expiry date). Nothing else in the
-- ledger changes shape — movements, balances, month close and landed cost work as before.
--
--   • inv.lot                      one row per (item, lot number); expires_on is optional
--   • inv.item.lot_tracked         true = every inbound unit must name a lot (LOT_REQUIRED)
--   • cost_layer.lot_id            set on receipt / opening balance / adjustment in; derived
--                                  layers (transfer, reversal) inherit it from source_layer_id
--   • consumption order            earliest expiry first, then FIFO (received_at, id). Items
--                                  without lots are unchanged: pure FIFO. A *sale* leaves
--                                  expired lots for last — the picker does not ship them.
--   • explicit lot on the way out  adjustment / write-off / transfer / sale may name a lot and
--                                  then only that lot is consumed (never negative on a lot)
--   • available                    expired stock at sellable locations is NOT available and is
--                                  not pushed to Woo (setting lot_expired_sellable, default false)
--   • inv.expire_lots()            once per day (called by the push worker): queues a stock push
--                                  for items whose lots passed their date — time, not a movement,
--                                  is what makes them unavailable
--
-- Cost follows the lot that is actually consumed, so for lot items the cost flow is
-- "first expired, first out" instead of strictly "first in, first out".
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------------
insert into inv.settings (key, value) values
  ('lot_expired_sellable',   'false'),  -- true = expired stock still counts as available
  ('lot_expiring_days',      '30'),     -- a lot is "expiring" when it has this many days or fewer left
  ('lot_expiry_checked_on',  '')        -- last local date expire_lots() ran (internal)
on conflict (key) do nothing;

-- ---------------------------------------------------------------------------
-- Schema
-- ---------------------------------------------------------------------------
alter table inv.item add column if not exists lot_tracked boolean not null default false;

create table if not exists inv.lot (
  id          bigserial primary key,
  item_id     uuid not null references inv.item(id),
  lot_number  text not null check (btrim(lot_number) <> ''),
  expires_on  date,               -- last day the goods may be sold; expired when today > expires_on
  note        text,
  created_by  text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  unique (id, item_id)            -- target of the composite FK below: a layer's lot is always for its own item
);
create unique index if not exists uq_lot_item_number on inv.lot (item_id, upper(btrim(lot_number)));
create index if not exists idx_lot_expires on inv.lot (expires_on) where expires_on is not null;
drop trigger if exists trg_lot_updated on inv.lot;
create trigger trg_lot_updated before update on inv.lot
  for each row execute function inv.set_updated_at();

alter table inv.cost_layer add column if not exists lot_id bigint;
do $$ begin
  alter table inv.cost_layer add constraint fk_layer_lot
    foreign key (lot_id, item_id) references inv.lot (id, item_id);
exception when duplicate_object then null; end $$;
create index if not exists idx_layer_lot on inv.cost_layer (lot_id) where lot_id is not null;

-- Which lot a document line was about (null = not lot specific).
alter table inv.goods_receipt_line add column if not exists lot_id bigint references inv.lot(id);
alter table inv.adjustment_line    add column if not exists lot_id bigint references inv.lot(id);
alter table inv.transfer_line      add column if not exists lot_id bigint references inv.lot(id);

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
-- Today in the shop's timezone (setting `timezone`, see 0098).
create or replace function inv._today() returns date
language sql stable as $$
  select (now() at time zone inv._tz())::date
$$;

create or replace function inv._jdate(p jsonb, k text) returns date
language plpgsql immutable as $$
declare v text := nullif(btrim(p->>k), '');
begin
  if v is null then return null; end if;
  if v !~ '^\d{4}-\d{2}-\d{2}' then
    perform inv._raise('VALIDATION', format('%s must be a date (YYYY-MM-DD)', k), jsonb_build_object('field', k, 'value', v));
  end if;
  begin
    return left(v, 10)::date;
  exception when others then
    perform inv._raise('VALIDATION', format('%s is not a valid date', k), jsonb_build_object('field', k, 'value', v));
  end;
end $$;

-- True when the json names a lot (lot number, lot id or an expiry date).
create or replace function inv._has_lot(p jsonb) returns boolean
language sql immutable as $$
  select nullif(btrim(p->>'lot'), '') is not null
      or nullif(btrim(p->>'lot_id'), '') is not null
      or nullif(btrim(p->>'expires_on'), '') is not null
$$;

-- Resolve the lot named in p { lot?, lot_id?, expires_on? } for an item.
--   p_mode 'create' — find it, or create it           (goods coming in)
--          'must'   — find it, or LOT_NOT_FOUND       (goods going out of a named lot)
--          'find'   — find it, or null                (look-up only)
-- A lot without a number is named after its expiry date ('2027-03-31') — many goods carry only
-- a best-before date. An expiry date that disagrees with the stored one is LOT_CONFLICT;
-- a stored lot without a date gets the date.
create or replace function inv._lot_from(p_item uuid, p jsonb, p_mode text, p_by text default null) returns bigint
language plpgsql as $$
declare
  v_num text := nullif(btrim(p->>'lot'), '');
  v_exp date := inv._jdate(p, 'expires_on');
  v_id  bigint := nullif(btrim(p->>'lot_id'), '')::bigint;
  lt    inv.lot;
begin
  if v_id is not null then
    select * into lt from inv.lot where id = v_id and item_id = p_item;
    if lt.id is null then
      perform inv._raise('LOT_NOT_FOUND', format('lot %s not found for %s', v_id, inv._sku(p_item)),
        jsonb_build_object('lot_id', v_id, 'sku', inv._sku(p_item)));
    end if;
  else
    if v_num is null and v_exp is null then return null; end if;
    v_num := coalesce(v_num, to_char(v_exp, 'YYYY-MM-DD'));
    select * into lt from inv.lot where item_id = p_item and upper(btrim(lot_number)) = upper(v_num);
  end if;

  if lt.id is null then
    if p_mode = 'find' then return null; end if;
    if p_mode = 'must' then
      perform inv._raise('LOT_NOT_FOUND', format('lot %s not found for %s', v_num, inv._sku(p_item)),
        jsonb_build_object('lot', v_num, 'sku', inv._sku(p_item)));
    end if;
    begin
      insert into inv.lot (item_id, lot_number, expires_on, note, created_by)
      values (p_item, v_num, v_exp, nullif(btrim(p->>'lot_note'), ''), p_by)
      returning * into lt;
    exception when unique_violation then   -- created by a concurrent receipt
      select * into lt from inv.lot where item_id = p_item and upper(btrim(lot_number)) = upper(v_num);
    end;
    return lt.id;
  end if;

  if v_exp is not null and lt.expires_on is distinct from v_exp then
    if lt.expires_on is null and p_mode = 'create' then
      update inv.lot set expires_on = v_exp where id = lt.id;
    else
      perform inv._raise('LOT_CONFLICT',
        format('lot %s of %s expires %s, not %s', lt.lot_number, inv._sku(p_item),
               coalesce(lt.expires_on::text, '(no date)'), v_exp),
        jsonb_build_object('lot', lt.lot_number, 'lot_id', lt.id, 'sku', inv._sku(p_item),
                           'expires_on', lt.expires_on, 'given', v_exp));
    end if;
  end if;
  return lt.id;
end $$;

-- Goods coming in on a lot-tracked item must name their lot.
create or replace function inv._require_lot(p_item uuid, p_lot bigint) returns void
language plpgsql stable as $$
begin
  if p_lot is null and (select lot_tracked from inv.item where id = p_item) then
    perform inv._raise('LOT_REQUIRED', format('%s is lot tracked — lot or expires_on is required', inv._sku(p_item)),
      jsonb_build_object('sku', inv._sku(p_item)));
  end if;
end $$;

-- Units of a lot on a location.
create or replace function inv._lot_qty(p_lot bigint, p_loc uuid) returns numeric
language sql stable as $$
  select coalesce(sum(qty_remaining), 0) from inv.cost_layer
   where lot_id = p_lot and location_id = p_loc and qty_remaining > 0
$$;

-- ---------------------------------------------------------------------------
-- Core: inbound. Layer elements may carry lot_id; a derived layer (source_layer_id) inherits
-- the lot of its source, so transfers and reversals keep the lot without knowing about it.
-- ---------------------------------------------------------------------------
create or replace function inv._post_in(
  p_item uuid, p_loc uuid, p_type inv.movement_type,
  p_layers jsonb, p_cost_source text,
  p_ref_type text, p_ref_id text, p_ref_line text, p_reference text,
  p_note text, p_by text, p_occurred_at timestamptz, p_metadata jsonb,
  p_reversal_of bigint default null,
  p_unlayered_qty numeric default 0,
  p_unlayered_cost numeric default 0
) returns bigint
language plpgsql as $$
declare
  v_id     bigint;
  v_qty    numeric := coalesce(p_unlayered_qty, 0);
  v_total  numeric := coalesce(p_unlayered_qty, 0) * coalesce(p_unlayered_cost, 0);
  v_layer  bigint;
  v_layers bigint[] := '{}';
  v_on_hand numeric;
  e        jsonb;
  v_at     timestamptz := coalesce(p_occurred_at, now());
begin
  p_layers := coalesce(p_layers, '[]'::jsonb);
  if jsonb_typeof(p_layers) <> 'array' or (jsonb_array_length(p_layers) = 0 and v_qty <= 0) then
    perform inv._raise('VALIDATION', 'inbound movement needs at least one layer');
  end if;
  for e in select * from jsonb_array_elements(p_layers) loop
    if (e->>'qty')::numeric <= 0 then perform inv._raise('VALIDATION', 'qty must be > 0'); end if;
    if (e->>'unit_cost') is null or (e->>'unit_cost')::numeric < 0 then
      perform inv._raise('VALIDATION', 'unit_cost must be >= 0');
    end if;
    v_qty   := v_qty + (e->>'qty')::numeric;
    v_total := v_total + (e->>'qty')::numeric * (e->>'unit_cost')::numeric;
  end loop;

  perform inv._lock_balance(p_item, p_loc);

  insert into inv.movement (item_id, location_id, type, qty, unit_cost, total_cost, cost_source,
                            ref_type, ref_id, ref_line, reference, note, created_by, occurred_at,
                            reversal_of, metadata)
  values (p_item, p_loc, p_type, v_qty, round(v_total / v_qty, 4), round(v_total, 2), p_cost_source,
          p_ref_type, p_ref_id, p_ref_line, p_reference, p_note, p_by, v_at,
          p_reversal_of, coalesce(p_metadata, '{}'))
  returning id into v_id;

  for e in select * from jsonb_array_elements(p_layers) loop
    insert into inv.cost_layer (item_id, location_id, movement_id, qty_in, qty_remaining, unit_cost, received_at,
                                source_layer_id, lot_id)
    values (p_item, p_loc, v_id, (e->>'qty')::numeric, (e->>'qty')::numeric, (e->>'unit_cost')::numeric,
            coalesce((e->>'received_at')::timestamptz, v_at), (e->>'source_layer_id')::bigint,
            coalesce((e->>'lot_id')::bigint,
                     (select s.lot_id from inv.cost_layer s where s.id = (e->>'source_layer_id')::bigint)))
    returning id into v_layer;
    v_layers := v_layers || v_layer;
  end loop;

  -- Cover open consumption (negative stock) with the new layers, oldest first.
  foreach v_layer in array v_layers loop
    perform inv._cover_open_consumption(v_layer, v_id);
  end loop;

  v_on_hand := inv._refresh_balance(p_item, p_loc, v_qty);
  perform inv._set_on_hand_after(v_id, v_on_hand);
  return v_id;
end $$;

-- ---------------------------------------------------------------------------
-- Core: outbound. New last argument p_lot_id: consume only that lot.
-- Order: earliest expiry first (no date last), then FIFO. A sale takes expired lots last.
-- ---------------------------------------------------------------------------
drop function if exists inv._post_out(uuid, uuid, inv.movement_type, numeric, boolean,
  text, text, text, text, text, text, timestamptz, jsonb, bigint, bigint);

create or replace function inv._post_out(
  p_item uuid, p_loc uuid, p_type inv.movement_type, p_qty numeric,
  p_allow_negative boolean,
  p_ref_type text, p_ref_id text, p_ref_line text, p_reference text,
  p_note text, p_by text, p_occurred_at timestamptz, p_metadata jsonb,
  p_reversal_of bigint default null,
  p_only_movement_layers bigint default null,
  p_lot_id bigint default null
) returns bigint
language plpgsql as $$
declare
  b           inv.stock_balance;
  v_id        bigint;
  v_rest      numeric := p_qty;
  v_take      numeric;
  v_total     numeric := 0;
  v_avg_before numeric;
  v_est       record;
  v_estimated boolean := false;
  v_source    text := 'fifo';
  v_on_hand   numeric;
  v_lot_qty   numeric;
  v_today     date := inv._today();
  -- A sale leaves expired lots for last, unless the shop sells expired stock.
  v_expired_last boolean := p_type = 'sale' and not coalesce(inv._setting_bool('lot_expired_sellable'), false);
  l           record;
begin
  if p_qty is null or p_qty <= 0 then perform inv._raise('VALIDATION', 'qty must be > 0'); end if;

  b := inv._lock_balance(p_item, p_loc);

  if p_lot_id is not null then
    -- A named lot can never go negative: what is not there cannot be taken from it.
    v_lot_qty := inv._lot_qty(p_lot_id, p_loc);
    if p_qty > v_lot_qty then
      perform inv._raise('INSUFFICIENT_STOCK',
        format('only %s of %s in lot %s on %s, cannot take %s', v_lot_qty, inv._sku(p_item),
               (select lot_number from inv.lot where id = p_lot_id), inv._loc_code(p_loc), p_qty),
        jsonb_build_object('sku', inv._sku(p_item), 'location', inv._loc_code(p_loc),
                           'lot_id', p_lot_id, 'lot', (select lot_number from inv.lot where id = p_lot_id),
                           'on_hand', v_lot_qty, 'requested', p_qty));
    end if;
  elsif p_only_movement_layers is null and not p_allow_negative and p_qty > b.on_hand then
    perform inv._raise('INSUFFICIENT_STOCK',
      format('only %s of %s on %s, cannot take %s', b.on_hand, inv._sku(p_item), inv._loc_code(p_loc), p_qty),
      jsonb_build_object('sku', inv._sku(p_item), 'location', inv._loc_code(p_loc),
                         'on_hand', b.on_hand, 'requested', p_qty));
  end if;

  v_avg_before := inv._avg_layer_cost(p_item, p_loc);

  insert into inv.movement (item_id, location_id, type, qty, cost_source,
                            ref_type, ref_id, ref_line, reference, note, created_by, occurred_at,
                            reversal_of, metadata)
  values (p_item, p_loc, p_type, -p_qty, 'fifo',
          p_ref_type, p_ref_id, p_ref_line, p_reference, p_note, p_by, coalesce(p_occurred_at, now()),
          p_reversal_of, coalesce(p_metadata, '{}'))
  returning id into v_id;

  for l in
    select cl.id, cl.qty_remaining, cl.unit_cost
      from inv.cost_layer cl
      left join inv.lot lt on lt.id = cl.lot_id
     where cl.item_id = p_item and cl.location_id = p_loc and cl.qty_remaining > 0
       and (p_only_movement_layers is null or cl.movement_id = p_only_movement_layers)
       and (p_lot_id is null or cl.lot_id = p_lot_id)
     order by (v_expired_last and lt.expires_on is not null and lt.expires_on < v_today),
              lt.expires_on nulls last, cl.received_at, cl.id
     for update of cl
  loop
    exit when v_rest <= 0;
    v_take := least(v_rest, l.qty_remaining);
    update inv.cost_layer set qty_remaining = qty_remaining - v_take where id = l.id;
    insert into inv.layer_consumption (movement_id, layer_id, qty, unit_cost)
    values (v_id, l.id, v_take, l.unit_cost);
    v_total := v_total + v_take * l.unit_cost;
    v_rest := v_rest - v_take;
  end loop;

  if v_rest > 0 then
    if p_only_movement_layers is not null then
      perform inv._raise('LAYER_CONSUMED', 'stock from this movement has already been consumed',
        jsonb_build_object('movement_id', p_only_movement_layers, 'missing', v_rest));
    end if;
    if not p_allow_negative or p_lot_id is not null then
      -- Should not happen (checked above), but be defensive.
      perform inv._raise('INSUFFICIENT_STOCK', 'not enough layers', jsonb_build_object('missing', v_rest));
    end if;
    select * into v_est from inv._estimate_cost(p_item, v_avg_before);
    insert into inv.layer_consumption (movement_id, layer_id, qty, unit_cost, estimated)
    values (v_id, null, v_rest, v_est.unit_cost, true);
    v_total := v_total + v_rest * v_est.unit_cost;
    v_estimated := true;
    v_source := v_est.cost_source;
  end if;

  update inv.movement
     set total_cost = round(v_total, 2),
         unit_cost = round(v_total / p_qty, 4),
         cost_estimated = v_estimated,
         cost_source = v_source
   where id = v_id;

  v_on_hand := inv._refresh_balance(p_item, p_loc, -p_qty);
  perform inv._set_on_hand_after(v_id, v_on_hand);
  return v_id;
end $$;

-- ---------------------------------------------------------------------------
-- Movement json: layers and consumptions say which lot they belong to
-- ---------------------------------------------------------------------------
create or replace function inv._movement_json(p_id bigint) returns jsonb
language sql stable as $$
  select to_jsonb(m) - 'item_id' - 'location_id'
         || jsonb_build_object(
              'sku', i.sku, 'item_name', i.name, 'location', l.code,
              'kind', case
                when m.type in ('purchase_receipt','opening_balance') then 'innkjop'
                when m.type in ('sale','sale_return') then 'salg'
                when m.type in ('adjustment_in','adjustment_out','write_off') then 'justering'
                when m.type in ('transfer_in','transfer_out') then 'flytting'
                else 'reversering' end,
              'consumptions', coalesce((
                 select jsonb_agg(jsonb_build_object(
                          'id', c.id, 'layer_id', c.layer_id, 'qty', c.qty, 'unit_cost', c.unit_cost,
                          'estimated', c.estimated, 'covered_by_movement_id', c.covered_by_movement_id,
                          'layer_received_at', cl.received_at,
                          'lot_id', cl.lot_id, 'lot', lt.lot_number, 'expires_on', lt.expires_on) order by c.id)
                 from inv.layer_consumption c
                 left join inv.cost_layer cl on cl.id = c.layer_id
                 left join inv.lot lt on lt.id = cl.lot_id
                 where c.movement_id = m.id), '[]'::jsonb),
              'layers', coalesce((
                 select jsonb_agg(jsonb_build_object(
                          'id', cl.id, 'qty_in', cl.qty_in, 'qty_remaining', cl.qty_remaining,
                          'unit_cost', cl.unit_cost, 'received_at', cl.received_at,
                          'lot_id', cl.lot_id, 'lot', lt.lot_number, 'expires_on', lt.expires_on) order by cl.id)
                 from inv.cost_layer cl left join inv.lot lt on lt.id = cl.lot_id
                 where cl.movement_id = m.id), '[]'::jsonb))
  from inv.movement m
  join inv.item i on i.id = m.item_id
  join inv.location l on l.id = m.location_id
  where m.id = p_id
$$;

-- ---------------------------------------------------------------------------
-- Items: lot_tracked is owned by the ledger (like reorder_point) — Woo sync never sends it
-- ---------------------------------------------------------------------------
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
                          reorder_point, reorder_qty, attributes, lot_tracked, synced_at)
    values (btrim(v_sku), v_wp, v_wv, inv._jtext(p, 'name'),
            coalesce((p->>'track_stock')::boolean, true), coalesce((p->>'active')::boolean, true),
            inv._jnum(p, 'reorder_point'), inv._jnum(p, 'reorder_qty'),
            coalesce(p->'attributes', '{}'), coalesce((p->>'lot_tracked')::boolean, false), now())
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

-- ---------------------------------------------------------------------------
-- Raw movement: { …, lot?, expires_on? }
-- ---------------------------------------------------------------------------
create or replace function inv.post_movement(p jsonb) returns jsonb
language plpgsql as $$
declare
  v_item   uuid := inv._resolve_item(inv._jtext(p, 'sku'));
  v_loc    uuid := inv._resolve_location(inv._jtext(p, 'location'));
  v_type   inv.movement_type;
  v_qty    numeric := inv._jnum(p, 'qty');
  v_ref_type text := inv._jtext(p, 'ref_type');
  v_ref_id   text := inv._jtext(p, 'ref_id');
  v_ref_line text := inv._jtext(p, 'ref_line');
  v_existing bigint;
  v_cost   record;
  v_id     bigint;
  v_allow  boolean;
  v_lot    bigint;
begin
  begin
    v_type := (p->>'type')::inv.movement_type;
  exception when others then
    perform inv._raise('VALIDATION', format('invalid type %s', p->>'type'));
  end;
  if v_type = 'reversal' then
    perform inv._raise('VALIDATION', 'use reverse_movement() to reverse');
  end if;
  if v_qty is null or v_qty = 0 then perform inv._raise('VALIDATION', 'qty must be non-zero'); end if;

  v_existing := inv._existing_ref(v_ref_type, v_ref_id, v_ref_line);
  if v_existing is not null then
    if coalesce(p->>'on_conflict', 'return_existing') = 'error' then
      perform inv._raise('DUPLICATE_REF', 'movement with this ref already exists',
        jsonb_build_object('movement_id', v_existing));
    end if;
    return inv._movement_json(v_existing) || jsonb_build_object('existing', true);
  end if;

  if v_type in ('opening_balance','purchase_receipt','sale_return','adjustment_in','transfer_in') then
    if v_qty < 0 then perform inv._raise('VALIDATION', format('%s requires qty > 0', v_type)); end if;
    v_lot := inv._lot_from(v_item, p, 'create', inv._jtext(p, 'by'));
    if v_type <> 'sale_return' then perform inv._require_lot(v_item, v_lot); end if;
    select * into v_cost from inv._resolve_in_cost(v_item, v_loc, inv._jnum(p, 'unit_cost'));
    v_id := inv._post_in(v_item, v_loc, v_type,
      jsonb_build_array(jsonb_build_object('qty', v_qty, 'unit_cost', v_cost.unit_cost,
                                           'received_at', inv._jts(p, 'occurred_at'), 'lot_id', v_lot)),
      coalesce(inv._jtext(p, 'cost_source'), v_cost.cost_source),
      v_ref_type, v_ref_id, v_ref_line, inv._jtext(p, 'reference'), inv._jtext(p, 'note'),
      inv._jtext(p, 'by'), inv._jts(p, 'occurred_at'), p->'metadata');
  else
    if v_qty > 0 then perform inv._raise('VALIDATION', format('%s requires qty < 0', v_type)); end if;
    v_lot := inv._lot_from(v_item, p, 'must');
    v_allow := coalesce((p->>'allow_negative')::boolean,
                        v_type = 'sale' and inv._setting_bool('allow_negative_sale'));
    v_id := inv._post_out(v_item, v_loc, v_type, abs(v_qty), v_allow,
      v_ref_type, v_ref_id, v_ref_line, inv._jtext(p, 'reference'), inv._jtext(p, 'note'),
      inv._jtext(p, 'by'), inv._jts(p, 'occurred_at'), p->'metadata', null, null, v_lot);
  end if;
  return inv._movement_json(v_id) || jsonb_build_object('existing', false);
end $$;

-- ---------------------------------------------------------------------------
-- Adjustment: lines may name a lot { lot?, expires_on? }
--   delta > 0          goes into that lot (created if new); lot-tracked items require it
--   delta < 0          is taken from that lot only; without a lot: earliest expiry first
--   new_qty + lot      sets the quantity OF THAT LOT on the location (stock count per lot)
--   revalue            keeps every unit in its lot
-- ---------------------------------------------------------------------------
create or replace function inv.create_adjustment(p jsonb) returns jsonb
language plpgsql as $$
declare
  v_loc     uuid := inv._resolve_location(inv._jtext(p, 'location'));
  v_reason  text := inv._jtext(p, 'reason');
  v_by      text := inv._jtext(p, 'by');
  v_at      timestamptz := coalesce(inv._jts(p, 'occurred_at'), now());
  v_wo      boolean := coalesce((p->>'write_off')::boolean, false);
  v_adj     uuid;
  v_number  text;
  e         jsonb;
  v_pos     int := 0;
  v_item    uuid;
  b         inv.stock_balance;
  v_delta   numeric;
  v_newq    numeric;
  v_reval   numeric;
  v_cost    record;
  v_mid     bigint;
  v_out_mid bigint;
  v_line    uuid;
  v_lot     bigint;
  v_has_lot boolean;
  v_layers  jsonb;
begin
  if v_reason is null then perform inv._raise('VALIDATION', 'reason is required'); end if;
  if jsonb_typeof(p->'lines') <> 'array' or jsonb_array_length(p->'lines') = 0 then
    perform inv._raise('VALIDATION', 'lines must be a non-empty array');
  end if;

  v_number := 'ADJ-' || lpad(nextval('inv.adj_number_seq')::text, 6, '0');
  insert into inv.adjustment (number, location_id, reason, note, write_off, created_by, occurred_at)
  values (v_number, v_loc, v_reason, inv._jtext(p, 'note'), v_wo, v_by, v_at)
  returning id into v_adj;

  for e in select * from jsonb_array_elements(p->'lines') loop
    v_pos  := v_pos + 1;
    v_item := inv._resolve_item(inv._jtext(e, 'sku'));
    v_delta := inv._jnum(e, 'delta');
    v_newq  := inv._jnum(e, 'new_qty');
    v_reval := inv._jnum(e, 'revalue_to_unit_cost');
    v_has_lot := inv._has_lot(e);
    v_mid := null; v_out_mid := null; v_lot := null;

    if v_reval is not null then
      if v_delta is not null or v_newq is not null then
        perform inv._raise('VALIDATION', 'revalue_to_unit_cost cannot be combined with delta/new_qty',
          jsonb_build_object('line', v_pos));
      end if;
      if v_has_lot then
        perform inv._raise('VALIDATION', 'revalue_to_unit_cost applies to the whole item, not one lot',
          jsonb_build_object('line', v_pos));
      end if;
    elsif (v_delta is null) = (v_newq is null) then
      perform inv._raise('VALIDATION', 'each line needs exactly one of delta or new_qty',
        jsonb_build_object('line', v_pos));
    end if;
    if v_newq is not null and v_newq < 0 then
      perform inv._raise('VALIDATION', 'new_qty cannot be negative', jsonb_build_object('line', v_pos));
    end if;

    b := inv._lock_balance(v_item, v_loc);   -- locked BEFORE the delta is computed (T18)

    insert into inv.adjustment_line (adjustment_id, position, item_id, qty_before, qty_delta, qty_after, note)
    values (v_adj, v_pos, v_item, b.on_hand, 0, b.on_hand, inv._jtext(e, 'note'))
    returning id into v_line;

    if v_reval is not null then
      -- Revalue: everything out at FIFO cost, back in at the new cost — each unit stays in its lot
      if b.on_hand <= 0 then
        perform inv._raise('VALIDATION', 'cannot revalue an item with no stock on this location',
          jsonb_build_object('line', v_pos, 'sku', inv._sku(v_item)));
      end if;
      if v_reval < 0 then perform inv._raise('VALIDATION', 'revalue_to_unit_cost cannot be negative'); end if;
      v_out_mid := inv._post_out(v_item, v_loc, 'adjustment_out', b.on_hand, false,
        'adjustment', v_adj::text, v_line::text || ':revalue_out', v_number, 'Revaluering', v_by, v_at, null);
      select jsonb_agg(jsonb_build_object('qty', x.qty, 'unit_cost', v_reval, 'received_at', v_at, 'lot_id', x.lot_id)
                       order by x.lot_id nulls last)
        into v_layers
        from (select cl.lot_id, sum(c.qty) as qty
                from inv.layer_consumption c join inv.cost_layer cl on cl.id = c.layer_id
               where c.movement_id = v_out_mid
               group by cl.lot_id) x;
      v_mid := inv._post_in(v_item, v_loc, 'adjustment_in', v_layers,
        'manual', 'adjustment', v_adj::text, v_line::text || ':revalue_in', v_number, 'Revaluering', v_by, v_at, null);
      update inv.adjustment_line
         set unit_cost = v_reval, cost_source = 'manual', movement_id = v_mid, revalue_out_movement_id = v_out_mid
       where id = v_line;
      continue;
    end if;

    if v_has_lot then v_lot := inv._lot_from(v_item, e, 'find'); end if;
    if v_newq is not null then
      -- With a lot: the count is for that lot. Without: for the item on the location.
      v_delta := v_newq - case when v_has_lot then inv._lot_qty(v_lot, v_loc) else b.on_hand end;
    end if;

    if v_delta > 0 then
      if v_wo then
        perform inv._raise('VALIDATION', 'write_off adjustments can only reduce stock', jsonb_build_object('line', v_pos));
      end if;
      if v_has_lot then v_lot := inv._lot_from(v_item, e, 'create', v_by); end if;
      perform inv._require_lot(v_item, v_lot);
      select * into v_cost from inv._resolve_in_cost(v_item, v_loc, inv._jnum(e, 'unit_cost'));
      v_mid := inv._post_in(v_item, v_loc, 'adjustment_in',
        jsonb_build_array(jsonb_build_object('qty', v_delta, 'unit_cost', v_cost.unit_cost, 'received_at', v_at,
                                             'lot_id', v_lot)),
        v_cost.cost_source, 'adjustment', v_adj::text, v_line::text, v_number,
        coalesce(inv._jtext(e, 'note'), v_reason), v_by, v_at, null);
      update inv.adjustment_line
         set qty_delta = v_delta, qty_after = b.on_hand + v_delta, lot_id = v_lot,
             unit_cost = v_cost.unit_cost, cost_source = v_cost.cost_source, movement_id = v_mid
       where id = v_line;
    elsif v_delta < 0 then
      if v_has_lot and v_lot is null then v_lot := inv._lot_from(v_item, e, 'must'); end if;
      v_mid := inv._post_out(v_item, v_loc, case when v_wo then 'write_off' else 'adjustment_out' end::inv.movement_type,
        -v_delta, false, 'adjustment', v_adj::text, v_line::text, v_number,
        coalesce(inv._jtext(e, 'note'), v_reason), v_by, v_at, null, null, null, v_lot);
      update inv.adjustment_line l
         set qty_delta = v_delta, qty_after = b.on_hand + v_delta, lot_id = v_lot,
             unit_cost = m.unit_cost, cost_source = 'fifo', movement_id = v_mid
        from inv.movement m where m.id = v_mid and l.id = v_line;
    else
      update inv.adjustment_line set lot_id = v_lot where id = v_line and v_lot is not null;
    end if;
    -- delta = 0: the line has no movement
  end loop;

  return inv._adjustment_json(v_adj);
end $$;

-- ---------------------------------------------------------------------------
-- Transfer: a line may name a lot; the receiving layers keep the lot (source_layer_id)
-- ---------------------------------------------------------------------------
create or replace function inv.create_transfer(p jsonb) returns jsonb
language plpgsql as $$
declare
  v_from  uuid := inv._resolve_location(inv._jtext(p, 'from_location'));
  v_to    uuid := inv._resolve_location(inv._jtext(p, 'to_location'));
  v_by    text := inv._jtext(p, 'by');
  v_at    timestamptz := coalesce(inv._jts(p, 'occurred_at'), now());
  v_tr    uuid;
  v_number text;
  e       jsonb;
  v_pos   int := 0;
  v_item  uuid;
  v_qty   numeric;
  v_line  uuid;
  v_out   bigint;
  v_in    bigint;
  v_layers jsonb;
  v_lot   bigint;
begin
  if inv._jtext(p, 'from_location') is null or inv._jtext(p, 'to_location') is null then
    perform inv._raise('VALIDATION', 'from_location and to_location are required');
  end if;
  if v_from = v_to then perform inv._raise('VALIDATION', 'from_location and to_location must differ'); end if;
  if jsonb_typeof(p->'lines') <> 'array' or jsonb_array_length(p->'lines') = 0 then
    perform inv._raise('VALIDATION', 'lines must be a non-empty array');
  end if;

  v_number := 'TR-' || lpad(nextval('inv.tr_number_seq')::text, 6, '0');
  insert into inv.transfer (number, from_location_id, to_location_id, note, created_by, occurred_at)
  values (v_number, v_from, v_to, inv._jtext(p, 'note'), v_by, v_at)
  returning id into v_tr;

  for e in select * from jsonb_array_elements(p->'lines') loop
    v_pos  := v_pos + 1;
    v_item := inv._resolve_item(inv._jtext(e, 'sku'));
    v_qty  := inv._jnum(e, 'qty');
    if v_qty is null or v_qty <= 0 then
      perform inv._raise('VALIDATION', 'qty must be > 0', jsonb_build_object('line', v_pos));
    end if;
    v_lot := inv._lot_from(v_item, e, 'must');

    -- Lock both balances in a fixed order to avoid deadlock
    if v_from < v_to then
      perform inv._lock_balance(v_item, v_from); perform inv._lock_balance(v_item, v_to);
    else
      perform inv._lock_balance(v_item, v_to); perform inv._lock_balance(v_item, v_from);
    end if;

    insert into inv.transfer_line (transfer_id, position, item_id, qty, lot_id)
    values (v_tr, v_pos, v_item, v_qty, v_lot) returning id into v_line;

    v_out := inv._post_out(v_item, v_from, 'transfer_out', v_qty, false,
      'transfer', v_tr::text, v_line::text || ':out', v_number, inv._jtext(p, 'note'), v_by, v_at, null,
      null, null, v_lot);

    -- Every consumed layer is recreated on the receiving side with the same cost, received_at and lot
    select jsonb_agg(jsonb_build_object('qty', c.qty, 'unit_cost', c.unit_cost,
                                        'received_at', cl.received_at, 'source_layer_id', cl.id) order by c.id)
      into v_layers
      from inv.layer_consumption c join inv.cost_layer cl on cl.id = c.layer_id
     where c.movement_id = v_out;

    v_in := inv._post_in(v_item, v_to, 'transfer_in', v_layers, 'transfer',
      'transfer', v_tr::text, v_line::text || ':in', v_number, inv._jtext(p, 'note'), v_by, v_at,
      jsonb_build_object('layers', v_layers));

    update inv.transfer_line set out_movement_id = v_out, in_movement_id = v_in where id = v_line;
  end loop;

  return inv._transfer_json(v_tr);
end $$;

-- ---------------------------------------------------------------------------
-- Goods receipt: lines may carry { lot?, expires_on? }. One PO line can be received as
-- several receipt lines, one per lot.
-- ---------------------------------------------------------------------------
create or replace function inv.receive_purchase_order(p_po_id uuid, p jsonb) returns jsonb
language plpgsql as $$
declare
  po      inv.purchase_order := inv._lock_po(p_po_id);
  v_loc   uuid;
  v_at    timestamptz := coalesce(inv._jts(p, 'received_at'), now());
  v_fx    numeric;
  v_by    text := inv._jtext(p, 'by');
  v_over  boolean := coalesce((p->>'allow_over_receipt')::boolean, false);
  v_gr    uuid;
  v_grnum text;
  e       jsonb;
  pl      inv.purchase_order_line;
  v_qty   numeric;
  v_uc    numeric;
  v_land  numeric;
  v_base_cost numeric;
  v_grl   uuid;
  v_mid   bigint;
  v_pos   int := 0;
  v_lot   bigint;
begin
  if po.status not in ('sent','partially_received') then
    perform inv._raise('PO_STATUS_INVALID', format('cannot receive a %s purchase order', po.status),
      jsonb_build_object('status', po.status));
  end if;
  if jsonb_typeof(p->'lines') <> 'array' or jsonb_array_length(p->'lines') = 0 then
    perform inv._raise('VALIDATION', 'lines must be a non-empty array');
  end if;
  v_fx := coalesce(inv._jnum(p, 'fx_rate'), po.fx_rate);
  if v_fx is null then
    perform inv._raise('VALIDATION', format('fx_rate is required for %s', po.currency));
  end if;
  if v_fx <= 0 then perform inv._raise('VALIDATION', 'fx_rate must be > 0'); end if;
  v_loc := case when inv._jtext(p, 'location') is not null then inv._resolve_location(inv._jtext(p, 'location'))
                else coalesce(po.location_id, inv._resolve_location(null)) end;

  v_grnum := 'GR-' || lpad(nextval('inv.gr_number_seq')::text, 6, '0');
  insert into inv.goods_receipt (number, po_id, location_id, received_at, received_by, fx_rate, note)
  values (v_grnum, po.id, v_loc, v_at, v_by, v_fx, inv._jtext(p, 'note'))
  returning id into v_gr;

  for e in select * from jsonb_array_elements(p->'lines') loop
    v_pos := v_pos + 1;
    pl := null;
    if inv._jtext(e, 'po_line_id') is not null then
      select * into pl from inv.purchase_order_line where id = (e->>'po_line_id')::uuid and po_id = po.id for update;
    elsif inv._jtext(e, 'sku') is not null then
      select * into pl from inv.purchase_order_line
       where po_id = po.id and item_id = inv._resolve_item(inv._jtext(e, 'sku')) for update;
    end if;
    if pl.id is null then
      perform inv._raise('VALIDATION', 'line is not on this purchase order',
        jsonb_build_object('line', v_pos, 'sku', e->>'sku', 'po_line_id', e->>'po_line_id'));
    end if;

    v_qty := inv._jnum(e, 'qty');
    if v_qty is null or v_qty <= 0 then
      perform inv._raise('VALIDATION', 'qty must be > 0', jsonb_build_object('line', v_pos));
    end if;
    if not v_over and pl.qty_received + v_qty > pl.qty_ordered then
      perform inv._raise('OVER_RECEIPT',
        format('%s: ordered %s, already received %s, cannot receive %s', pl.sku, pl.qty_ordered, pl.qty_received, v_qty),
        jsonb_build_object('sku', pl.sku, 'qty_ordered', pl.qty_ordered, 'qty_received', pl.qty_received, 'qty', v_qty));
    end if;

    v_uc   := coalesce(inv._jnum(e, 'unit_cost'), pl.unit_cost);
    v_land := coalesce(inv._jnum(e, 'landed_cost_per_unit'), pl.landed_cost_per_unit, 0);
    if v_uc < 0 or v_land < 0 then perform inv._raise('VALIDATION', 'costs must be >= 0'); end if;
    v_base_cost := round(v_uc * v_fx + v_land, 4);

    v_lot := inv._lot_from(pl.item_id, e, 'create', v_by);
    perform inv._require_lot(pl.item_id, v_lot);

    insert into inv.goods_receipt_line (receipt_id, po_line_id, item_id, qty, unit_cost, landed_cost_per_unit,
                                        unit_cost_base, note, lot_id)
    values (v_gr, pl.id, pl.item_id, v_qty, v_uc, v_land, v_base_cost, inv._jtext(e, 'note'), v_lot)
    returning id into v_grl;

    v_mid := inv._post_in(pl.item_id, v_loc, 'purchase_receipt',
      jsonb_build_array(jsonb_build_object('qty', v_qty, 'unit_cost', v_base_cost, 'received_at', v_at, 'lot_id', v_lot)),
      'po_line', 'goods_receipt', v_gr::text, v_grl::text, po.number,
      inv._jtext(e, 'note'), v_by, v_at,
      jsonb_build_object('po_id', po.id, 'po_line_id', pl.id, 'currency', po.currency,
                         'unit_cost_po_currency', v_uc, 'fx_rate', v_fx, 'landed_cost_per_unit', v_land));

    update inv.goods_receipt_line set movement_id = v_mid where id = v_grl;
    update inv.purchase_order_line set qty_received = qty_received + v_qty where id = pl.id;
  end loop;

  perform inv._po_recompute_status(po.id);
  return inv._receipt_json(v_gr) || jsonb_build_object('purchase_order', inv._po_json(po.id));
end $$;

-- ---------------------------------------------------------------------------
-- Sale outside Woo: a line may name the lot that was shipped
-- ---------------------------------------------------------------------------
create or replace function inv.record_sale(p jsonb) returns jsonb
language plpgsql as $$
declare
  v_ref_type text := coalesce(inv._jtext(p, 'ref_type'), 'manual_sale');
  v_ref_id   text := inv._jtext(p, 'ref_id');
  v_loc      uuid := inv._resolve_location(inv._jtext(p, 'location'));
  v_allow    boolean := inv._setting_bool('allow_negative_sale');
  e jsonb; v_pos int := 0; v_item uuid; v_qty numeric; v_line text; v_mid bigint;
  v_out jsonb := '[]';
begin
  if v_ref_id is null then perform inv._raise('VALIDATION', 'ref_id is required'); end if;
  if jsonb_typeof(p->'lines') <> 'array' or jsonb_array_length(p->'lines') = 0 then
    perform inv._raise('VALIDATION', 'lines must be a non-empty array');
  end if;
  for e in select * from jsonb_array_elements(p->'lines') loop
    v_pos := v_pos + 1;
    v_item := inv._resolve_item(inv._jtext(e, 'sku'));
    v_qty := inv._jnum(e, 'qty');
    if v_qty is null or v_qty <= 0 then perform inv._raise('VALIDATION', 'qty must be > 0', jsonb_build_object('line', v_pos)); end if;
    v_line := coalesce(inv._jtext(e, 'ref_line'), v_pos::text);
    v_mid := inv._existing_ref(v_ref_type, v_ref_id, v_line);
    if v_mid is null then
      v_mid := inv._post_out(v_item, v_loc, 'sale', v_qty, v_allow, v_ref_type, v_ref_id, v_line,
        coalesce(inv._jtext(p, 'reference'), v_ref_id), inv._jtext(p, 'note'), inv._jtext(p, 'by'),
        inv._jts(p, 'occurred_at'), p->'metadata', null, null, inv._lot_from(v_item, e, 'must'));
      v_out := v_out || (inv._movement_json(v_mid) || jsonb_build_object('existing', false));
    else
      v_out := v_out || (inv._movement_json(v_mid) || jsonb_build_object('existing', true));
    end if;
  end loop;
  return jsonb_build_object('movements', v_out);
end $$;

-- ---------------------------------------------------------------------------
-- Sale return: goes back into the lot it came from. The line may name the lot; otherwise the
-- lot of the original sale is used when that sale took the item from exactly one lot.
-- A return never fails on LOT_REQUIRED — returned goods must be bookable.
-- ---------------------------------------------------------------------------
create or replace function inv.record_sale_return(p jsonb) returns jsonb
language plpgsql as $$
declare
  v_ref_type text := coalesce(inv._jtext(p, 'ref_type'), 'manual_return');
  v_ref_id   text := inv._jtext(p, 'ref_id');
  v_orig_type text := coalesce(inv._jtext(p, 'original_ref_type'), 'manual_sale');
  v_orig_id   text := inv._jtext(p, 'original_ref_id');
  v_loc      uuid := inv._resolve_location(inv._jtext(p, 'location'));
  e jsonb; v_pos int := 0; v_item uuid; v_qty numeric; v_line text; v_mid bigint;
  v_uc numeric; v_src text; v_cost record;
  v_orig_line text; v_meta jsonb; v_lot bigint;
  v_out jsonb := '[]';
begin
  if v_ref_id is null then perform inv._raise('VALIDATION', 'ref_id is required'); end if;
  if jsonb_typeof(p->'lines') <> 'array' or jsonb_array_length(p->'lines') = 0 then
    perform inv._raise('VALIDATION', 'lines must be a non-empty array');
  end if;
  for e in select * from jsonb_array_elements(p->'lines') loop
    v_pos := v_pos + 1;
    v_item := inv._resolve_item(inv._jtext(e, 'sku'));
    v_qty := inv._jnum(e, 'qty');
    if v_qty is null or v_qty <= 0 then perform inv._raise('VALIDATION', 'qty must be > 0', jsonb_build_object('line', v_pos)); end if;
    v_line := coalesce(inv._jtext(e, 'ref_line'), v_pos::text);
    v_mid := inv._existing_ref(v_ref_type, v_ref_id, v_line);
    if v_mid is null then
      v_uc := inv._jnum(e, 'unit_cost'); v_src := 'manual';
      if v_uc is null and v_orig_id is not null then
        v_uc := inv._sale_unit_cost(v_item, v_orig_type, v_orig_id, inv._jtext(e, 'original_ref_line'));
        v_src := 'sale_cogs';
      end if;
      if v_uc is null then
        select * into v_cost from inv._resolve_in_cost(v_item, v_loc, null);
        v_uc := v_cost.unit_cost; v_src := v_cost.cost_source;
      end if;
      v_meta := coalesce(p->'metadata', '{}'::jsonb);
      v_lot := inv._lot_from(v_item, e, 'create', inv._jtext(p, 'by'));
      if v_orig_id is not null then
        -- The returned order line: as given, else the (first) line of this item on the sale
        v_orig_line := coalesce(inv._jtext(e, 'original_ref_line'),
          (select min(split_part(s.ref_line, ':', 1)) from inv.movement s
            where s.type = 'sale' and s.ref_type = v_orig_type and s.ref_id = v_orig_id and s.item_id = v_item));
        v_meta := v_meta || jsonb_build_object('original_ref_type', v_orig_type, 'original_ref_id', v_orig_id,
                                               'original_ref_line', v_orig_line);
        if v_lot is null then
          select case when count(distinct cl.lot_id) = 1 and bool_and(cl.lot_id is not null) then min(cl.lot_id) end
            into v_lot
            from inv.movement s
            join inv.layer_consumption c on c.movement_id = s.id
            join inv.cost_layer cl on cl.id = c.layer_id
           where s.type = 'sale' and s.ref_type = v_orig_type and s.ref_id = v_orig_id and s.item_id = v_item
             and (v_orig_line is null or s.ref_line = v_orig_line or s.ref_line like v_orig_line || ':%');
        end if;
      end if;
      v_mid := inv._post_in(v_item, v_loc, 'sale_return',
        jsonb_build_array(jsonb_build_object('qty', v_qty, 'unit_cost', v_uc, 'lot_id', v_lot)), v_src,
        v_ref_type, v_ref_id, v_line, coalesce(inv._jtext(p, 'reference'), v_ref_id),
        inv._jtext(p, 'note'), inv._jtext(p, 'by'), inv._jts(p, 'occurred_at'), v_meta);
      v_out := v_out || (inv._movement_json(v_mid) || jsonb_build_object('existing', false));
    else
      v_out := v_out || (inv._movement_json(v_mid) || jsonb_build_object('existing', true));
    end if;
  end loop;
  return jsonb_build_object('movements', v_out);
end $$;

-- ---------------------------------------------------------------------------
-- Opening balance: rows may carry { lot?, expires_on? } — one row per lot.
-- Idempotent per (sku × location × lot): ref_id '<SKU>:<LOC>' or '<SKU>:<LOC>:<LOT>'.
-- ---------------------------------------------------------------------------
create or replace function inv.import_opening_balance(p jsonb) returns jsonb
language plpgsql as $$
declare
  e        jsonb;
  v_i      int := 0;
  v_item   uuid;
  v_loc    uuid;
  v_qty    numeric;
  v_cost   numeric;
  v_ref    text;
  v_lotno  text;
  v_exp    date;
  v_errors jsonb := '[]';
  v_rows   jsonb := '[]';
  v_dry    boolean := coalesce((p->>'dry_run')::boolean, false);
  v_at     timestamptz := coalesce(inv._jts(p, 'occurred_at'), now());
  v_imported int := 0;
  v_existing int := 0;
  v_value  numeric := 0;
  v_lot    bigint;
  r        jsonb;
begin
  if jsonb_typeof(p->'rows') <> 'array' or jsonb_array_length(p->'rows') = 0 then
    perform inv._raise('VALIDATION', 'rows must be a non-empty array');
  end if;

  for e in select * from jsonb_array_elements(p->'rows') loop
    v_i := v_i + 1;
    begin
      v_item := inv._resolve_item(inv._jtext(e, 'sku'));
      v_loc  := inv._resolve_location(inv._jtext(e, 'location'));
      v_qty  := inv._jnum(e, 'qty');
      v_cost := inv._jnum(e, 'unit_cost');
      if v_qty is null or v_qty <= 0 then perform inv._raise('VALIDATION', 'qty must be > 0'); end if;
      if v_cost is null or v_cost < 0 then perform inv._raise('VALIDATION', 'unit_cost must be >= 0'); end if;
      v_exp   := inv._jdate(e, 'expires_on');
      v_lotno := coalesce(nullif(btrim(e->>'lot'), ''), to_char(v_exp, 'YYYY-MM-DD'));
      if v_lotno is null and (select lot_tracked from inv.item where id = v_item) then
        perform inv._raise('LOT_REQUIRED', format('%s is lot tracked — lot or expires_on is required', inv._sku(v_item)));
      end if;
      if v_lotno is not null then
        -- Same check _lot_from makes on write: the date must agree with a lot that already exists
        perform 1 from inv.lot
          where item_id = v_item and upper(btrim(lot_number)) = upper(v_lotno)
            and v_exp is not null and expires_on is not null and expires_on <> v_exp;
        if found then
          perform inv._raise('LOT_CONFLICT', format('lot %s already exists with another expiry date', v_lotno));
        end if;
      end if;
      v_ref := inv._sku(v_item) || ':' || inv._loc_code(v_loc) || coalesce(':' || upper(v_lotno), '');
      if v_rows @> jsonb_build_array(jsonb_build_object('ref', v_ref)) then
        perform inv._raise('VALIDATION', format('duplicate row for %s', v_ref));
      end if;
      v_rows := v_rows || jsonb_build_object(
        'row', v_i, 'ref', v_ref, 'item_id', v_item, 'location_id', v_loc,
        'sku', inv._sku(v_item), 'name', (select name from inv.item where id = v_item),
        'location', inv._loc_code(v_loc), 'qty', v_qty, 'unit_cost', v_cost,
        'lot', v_lotno, 'expires_on', v_exp,
        'value', round(v_qty * v_cost, 2),
        'existing', inv._existing_ref('opening_balance', v_ref, null) is not null);
    exception when sqlstate 'P0001' then
      v_errors := v_errors || jsonb_build_object('row', v_i, 'sku', e->>'sku', 'message', regexp_replace(sqlerrm, '^[A-Z_]+:\s*', ''));
    end;
  end loop;

  if jsonb_array_length(v_errors) > 0 or v_dry then
    return jsonb_build_object(
      'ok', jsonb_array_length(v_errors) = 0, 'dry_run', v_dry, 'errors', v_errors,
      'rows', v_rows, 'total_value', (select coalesce(sum((x->>'value')::numeric), 0) from jsonb_array_elements(v_rows) x));
  end if;

  for r in select * from jsonb_array_elements(v_rows) loop
    if (r->>'existing')::boolean then v_existing := v_existing + 1; continue; end if;
    v_lot := inv._lot_from((r->>'item_id')::uuid,
               jsonb_build_object('lot', r->>'lot', 'expires_on', r->>'expires_on'), 'create', inv._jtext(p, 'by'));
    perform inv._post_in((r->>'item_id')::uuid, (r->>'location_id')::uuid, 'opening_balance',
      jsonb_build_array(jsonb_build_object('qty', (r->>'qty')::numeric, 'unit_cost', (r->>'unit_cost')::numeric,
                                           'received_at', v_at, 'lot_id', v_lot)),
      'manual', 'opening_balance', r->>'ref', null, 'Åpningsbalanse', null, inv._jtext(p, 'by'), v_at, null);
    v_imported := v_imported + 1;
    v_value := v_value + (r->>'value')::numeric;
  end loop;

  return jsonb_build_object('ok', true, 'dry_run', false, 'errors', '[]'::jsonb,
    'imported', v_imported, 'existing', v_existing, 'imported_value', v_value);
end $$;

-- ---------------------------------------------------------------------------
-- Views
-- ---------------------------------------------------------------------------
-- Lot status from its date: no_expiry | expired | expiring | ok
create or replace function inv._lot_status(p_expires date) returns text
language sql stable as $$
  select case
    when p_expires is null then 'no_expiry'
    when p_expires < inv._today() then 'expired'
    when p_expires <= inv._today() + coalesce(nullif(inv._setting('lot_expiring_days'), '')::int, 30) then 'expiring'
    else 'ok' end
$$;

-- Stock per lot × location (only rows with stock).
create or replace view inv.v_lot_stock as
select
  lt.id as lot_id, lt.item_id, i.sku, i.name as item_name,
  lt.lot_number, lt.expires_on,
  lt.expires_on - inv._today() as days_left,
  inv._lot_status(lt.expires_on) as status,
  cl.location_id, l.code as location_code, l.sellable_online,
  sum(cl.qty_remaining) as qty,
  round(sum(cl.qty_remaining * cl.unit_cost), 2) as value,
  min(cl.received_at) as first_received_at
from inv.lot lt
join inv.cost_layer cl on cl.lot_id = lt.id and cl.qty_remaining > 0
join inv.item i on i.id = lt.item_id
join inv.location l on l.id = cl.location_id
group by lt.id, i.sku, i.name, cl.location_id, l.code, l.sellable_online;

-- One row per lot, with or without stock.
create or replace view inv.v_lot as
select
  lt.id as lot_id, lt.item_id, i.sku, i.name as item_name,
  lt.lot_number, lt.expires_on,
  lt.expires_on - inv._today() as days_left,
  inv._lot_status(lt.expires_on) as status,
  coalesce(s.qty, 0) as qty,
  coalesce(s.value, 0) as value,
  coalesce(s.qty_received, 0) as qty_received,
  s.first_received_at,
  coalesce(s.locations, '[]'::jsonb) as locations,
  lt.note, lt.created_by, lt.created_at, lt.updated_at
from inv.lot lt
join inv.item i on i.id = lt.item_id
left join lateral (
  select sum(cl.qty_remaining) as qty,
         round(sum(cl.qty_remaining * cl.unit_cost), 2) as value,
         -- received = layers that brought the lot in (not copies made by transfer/reversal)
         sum(cl.qty_in) filter (where cl.source_layer_id is null) as qty_received,
         min(cl.received_at) as first_received_at,
         (select jsonb_agg(jsonb_build_object('code', x.code, 'qty', x.qty) order by x.code)
            from (select l.code, sum(c2.qty_remaining) as qty
                    from inv.cost_layer c2 join inv.location l on l.id = c2.location_id
                   where c2.lot_id = lt.id and c2.qty_remaining > 0
                   group by l.code) x) as locations
    from inv.cost_layer cl
   where cl.lot_id = lt.id
) s on true;

-- Everything that happened to a lot: what came in and where every unit went (recall / tracing).
create or replace view inv.v_lot_movement as
select cl.lot_id, m.id as movement_id, 'in'::text as direction, cl.qty_in as qty,
       m.type, m.occurred_at, m.location_id, l.code as location,
       m.ref_type, m.ref_id, m.ref_line, m.reference, m.note, m.created_by,
       (m.reversed_by is not null) as is_reversed
  from inv.cost_layer cl
  join inv.movement m on m.id = cl.movement_id
  join inv.location l on l.id = m.location_id
 where cl.lot_id is not null
union all
select cl.lot_id, m.id, 'out', c.qty,
       m.type, m.occurred_at, m.location_id, l.code,
       m.ref_type, m.ref_id, m.ref_line, m.reference, m.note, m.created_by,
       (m.reversed_by is not null)
  from inv.layer_consumption c
  join inv.cost_layer cl on cl.id = c.layer_id
  join inv.movement m on m.id = c.movement_id
  join inv.location l on l.id = m.location_id
 where cl.lot_id is not null;

-- v_item_status: expired stock at sellable locations is not available (unless lot_expired_sellable).
-- New columns are appended (create or replace view cannot reorder).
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
  lots.next_expiry
from inv.item i
left join bal on bal.item_id = i.id
left join ord on ord.item_id = i.id
left join lastp on lastp.item_id = i.id
left join opn on opn.item_id = i.id
left join lots on lots.item_id = i.id;

-- get_item_status: layers say which lot they are, plus lots[] (stock per lot × location)
create or replace function inv.get_item_status(p_sku text) returns jsonb
language sql stable as $$
  select to_jsonb(s)
         || jsonb_build_object('layers', coalesce((
              select jsonb_agg(jsonb_build_object(
                       'id', cl.id, 'location', l.code, 'received_at', cl.received_at,
                       'qty_in', cl.qty_in, 'qty_remaining', cl.qty_remaining, 'unit_cost', cl.unit_cost,
                       'movement_id', cl.movement_id, 'reference', m.reference,
                       'lot_id', cl.lot_id, 'lot', lt.lot_number, 'expires_on', lt.expires_on)
                     order by lt.expires_on nulls last, cl.received_at, cl.id)
              from inv.cost_layer cl
              join inv.location l on l.id = cl.location_id
              join inv.movement m on m.id = cl.movement_id
              left join inv.lot lt on lt.id = cl.lot_id
              where cl.item_id = s.item_id and cl.qty_remaining > 0), '[]'::jsonb))
         || jsonb_build_object('lots', coalesce((
              select jsonb_agg(jsonb_build_object(
                       'lot_id', ls.lot_id, 'lot', ls.lot_number, 'expires_on', ls.expires_on,
                       'days_left', ls.days_left, 'status', ls.status,
                       'location', ls.location_code, 'qty', ls.qty, 'value', ls.value)
                     order by ls.expires_on nulls last, ls.lot_number, ls.location_code)
              from inv.v_lot_stock ls where ls.item_id = s.item_id), '[]'::jsonb))
         || jsonb_build_object('suppliers', inv.list_item_suppliers(s.sku))
         || jsonb_build_object('purchase', (select to_jsonb(pi) - 'item_id' - 'sku' from inv.v_item_purchase_info pi where pi.item_id = s.item_id))
  from inv.v_item_status s
  where s.item_id = inv._resolve_item(p_sku)
$$;

-- ---------------------------------------------------------------------------
-- Lot API
-- ---------------------------------------------------------------------------
create or replace function inv._lot_json(p_id bigint) returns jsonb
language sql stable as $$
  select to_jsonb(v) - 'item_id' from inv.v_lot v where v.lot_id = p_id
$$;

create or replace function inv.get_lot(p_id bigint) returns jsonb
language plpgsql stable as $$
declare v jsonb := inv._lot_json(p_id);
begin
  if v is null then
    perform inv._raise('LOT_NOT_FOUND', format('lot %s not found', p_id), jsonb_build_object('lot_id', p_id));
  end if;
  return v || jsonb_build_object('movements', coalesce((
    select jsonb_agg(to_jsonb(lm) - 'lot_id' - 'location_id' order by lm.occurred_at, lm.movement_id)
      from inv.v_lot_movement lm where lm.lot_id = p_id), '[]'::jsonb));
end $$;

-- Correct a lot: { lot?, expires_on?, note? }. A key that is present is written (expires_on: null
-- removes the date). Availability may change, so the item is queued for a stock push.
create or replace function inv.update_lot(p_id bigint, p jsonb) returns jsonb
language plpgsql as $$
declare lt inv.lot;
begin
  select * into lt from inv.lot where id = p_id for update;
  if lt.id is null then
    perform inv._raise('LOT_NOT_FOUND', format('lot %s not found', p_id), jsonb_build_object('lot_id', p_id));
  end if;
  if p ? 'lot' and nullif(btrim(p->>'lot'), '') is null then
    perform inv._raise('VALIDATION', 'lot cannot be empty');
  end if;
  begin
    update inv.lot set
      lot_number = case when p ? 'lot' then btrim(p->>'lot') else lot_number end,
      expires_on = case when p ? 'expires_on' then inv._jdate(p, 'expires_on') else expires_on end,
      note       = case when p ? 'note' then nullif(btrim(p->>'note'), '') else note end
    where id = p_id;
  exception when unique_violation then
    perform inv._raise('LOT_CONFLICT', format('%s already has a lot %s', inv._sku(lt.item_id), btrim(p->>'lot')),
      jsonb_build_object('lot', btrim(p->>'lot'), 'sku', inv._sku(lt.item_id)));
  end;
  insert into inv.stock_push_queue (item_id, requested_at) values (lt.item_id, clock_timestamp())
  on conflict (item_id) do update set requested_at = clock_timestamp();
  return inv._lot_json(p_id);
end $$;

-- ---------------------------------------------------------------------------
-- Expiry is time passing, not a movement: once per local day, queue a stock push for every
-- item with stock in a lot that passed its date since the last run. Safe to call any number
-- of times; the push worker calls it on every run.
-- ---------------------------------------------------------------------------
create or replace function inv.expire_lots() returns jsonb
language plpgsql as $$
declare
  v_today date := inv._today();
  v_last  date;
  n       int := 0;
begin
  insert into inv.settings (key, value) values ('lot_expiry_checked_on', '') on conflict (key) do nothing;
  select nullif(value, '')::date into v_last from inv.settings where key = 'lot_expiry_checked_on' for update;
  if v_last is not null and v_last >= v_today then
    return jsonb_build_object('checked', false, 'date', v_today, 'enqueued', 0);
  end if;

  insert into inv.stock_push_queue (item_id, requested_at)
  select x.item_id, clock_timestamp()
    from (select distinct cl.item_id      -- distinct BEFORE the volatile timestamp: one row per item
            from inv.cost_layer cl join inv.lot lt on lt.id = cl.lot_id
           where cl.qty_remaining > 0
             and lt.expires_on < v_today
             and (v_last is null or lt.expires_on >= v_last - 1)) x   -- one day of overlap; a push is idempotent
  on conflict (item_id) do update set requested_at = clock_timestamp();
  get diagnostics n = row_count;

  update inv.settings set value = v_today::text, updated_at = now() where key = 'lot_expiry_checked_on';
  return jsonb_build_object('checked', true, 'date', v_today, 'enqueued', n);
end $$;

-- The push worker's claim function now starts by expiring lots (same body as 0099 otherwise).
create or replace function inv.list_stock_push_due(p_limit int default 100) returns jsonb
language plpgsql as $$
declare
  v_floor boolean := inv._setting_bool('woo_push_floor_zero');
  v jsonb;
begin
  perform inv.expire_lots();

  -- Not pushable: mark skipped
  update inv.stock_push_queue q
     set last_pushed_at = clock_timestamp(), last_result = 'skipped',
         last_error = case when not i.track_stock then 'track_stock=false'
                           when i.woo_product_id is null then 'no woo_product_id'
                           else 'inactive' end,
         claimed_until = null, deferred_since = null
    from inv.item i
   where i.id = q.item_id
     and (q.last_pushed_at is null or q.requested_at > q.last_pushed_at)
     and (not i.track_stock or i.woo_product_id is null or not i.active);

  with due as (
    select q.item_id
      from inv.stock_push_queue q
     where (q.last_pushed_at is null or q.requested_at > q.last_pushed_at)
       and (q.next_attempt_at is null or q.next_attempt_at <= now())
       and (q.claimed_until is null or q.claimed_until < now())
     order by q.requested_at
     limit greatest(p_limit, 1)
     for update skip locked
  ),
  claimed as (
    update inv.stock_push_queue q set claimed_until = now() + interval '2 minutes'
      from due where q.item_id = due.item_id
    returning q.item_id, q.requested_at, q.last_pushed_qty, q.last_pushed_at, q.deferred_since
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'item_id', s.item_id, 'sku', s.sku,
           'woo_product_id', s.woo_product_id, 'woo_variation_id', s.woo_variation_id,
           'available', s.available,
           'qty_to_push', case when v_floor then greatest(floor(s.available), 0) else floor(s.available) end,
           'requested_at', c.requested_at, 'last_pushed_qty', c.last_pushed_qty,
           'last_pushed_at', c.last_pushed_at, 'deferred_since', c.deferred_since)
           order by c.requested_at, s.sku), '[]'::jsonb)
    into v
    from claimed c join inv.v_item_status s on s.item_id = c.item_id;
  return v;
end $$;

-- ---------------------------------------------------------------------------
-- Grants (same rule as 0006: inv is server-only)
-- ---------------------------------------------------------------------------
revoke all on inv.lot from public;
revoke all on inv.v_lot, inv.v_lot_stock, inv.v_lot_movement from public;
do $$
declare r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    if exists (select 1 from pg_roles where rolname = r) then
      execute format('revoke all on all tables in schema inv from %I', r);
      execute format('revoke all on all sequences in schema inv from %I', r);
      execute format('revoke all on all functions in schema inv from %I', r);
    end if;
  end loop;
end $$;

update inv.settings set value = '0.13.0', updated_at = now() where key = 'schema_version';
