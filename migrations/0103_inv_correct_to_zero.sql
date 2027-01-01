-- 0103 — v0.15.0: stock never stays below zero (spec §3.5b)
--
-- Before: a sale beyond stock left on_hand negative until the next receipt "covered" it. The
-- receipt then silently disappeared into old sales, and what was received did not match what
-- ended up on the shelf.
--
-- Now (setting negative_correct_to_zero = true, the default): the moment any outbound movement
-- takes on_hand below 0, the ledger posts a counter movement — adjustment_in with
-- ref_type 'zero_correction', "Correction to 0" — for exactly the missing quantity, at the cost
-- the sale was estimated at. on_hand is 0, nothing is left open for a later receipt to cover,
-- and a row in inv.zero_correction waits for a human: is the shelf really empty, or is the
-- ledger wrong? (confirm / count → resolve_zero_correction). The HTTP layer alerts Slack.
--
-- If the sale that triggered it is taken back without goods coming back (order cancelled or line
-- reduced in WooCommerce, movement reversed), the units never existed: the correction is undone
-- by the same quantity (adjustment_out, ref_type 'zero_correction'), so a cancel does not invent
-- stock. Refunds with restock and manual returns are real goods and are NOT undone. Once a
-- correction is resolved by a count, the count is the truth and nothing is undone.
--
-- negative_correct_to_zero = false gives the old behaviour (§3.5: negative + cover on receipt).

insert into inv.settings (key, value) values ('negative_correct_to_zero', 'true')
on conflict (key) do nothing;

create table if not exists inv.zero_correction (
  id                     uuid primary key default gen_random_uuid(),
  item_id                uuid not null references inv.item(id),
  location_id            uuid not null references inv.location(id),
  trigger_movement_id    bigint not null references inv.movement(id),
  correction_movement_id bigint not null references inv.movement(id),
  on_hand_before         numeric(14,3) not null,           -- before the movement that went below 0
  qty                    numeric(14,3) not null check (qty > 0),   -- corrected up to 0
  qty_undone             numeric(14,3) not null default 0,  -- taken out again (sale cancelled / reversed)
  unit_cost              numeric(14,4) not null,
  status                 text not null default 'open'
                         check (status in ('open', 'confirmed', 'counted', 'cancelled')),
  counted_qty            numeric(14,3),                     -- status counted: what was on the shelf
  adjustment_id          uuid references inv.adjustment(id),
  resolved_by            text,
  resolved_at            timestamptz,
  resolved_note          text,
  notified_at            timestamptz,                       -- Slack alert sent
  created_at             timestamptz not null default now()
);
create index if not exists idx_zero_correction_open on inv.zero_correction (item_id, location_id) where status = 'open';
create index if not exists idx_zero_correction_trigger on inv.zero_correction (trigger_movement_id);
create index if not exists idx_zero_correction_unnotified on inv.zero_correction (created_at) where notified_at is null;

create or replace function inv._zero_correction_json(p_id uuid) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'id', z.id, 'sku', i.sku, 'item_name', i.name, 'location', l.code, 'status', z.status,
    'qty', z.qty, 'qty_undone', z.qty_undone, 'on_hand_before', z.on_hand_before, 'unit_cost', z.unit_cost,
    'on_hand_now', coalesce((select b.on_hand from inv.stock_balance b
                              where b.item_id = z.item_id and b.location_id = z.location_id), 0),
    'trigger', jsonb_build_object('movement_id', t.id, 'type', t.type, 'qty', t.qty, 'reference', t.reference,
                                  'ref_type', t.ref_type, 'ref_id', t.ref_id, 'occurred_at', t.occurred_at,
                                  'created_by', t.created_by),
    'correction_movement_id', z.correction_movement_id,
    'counted_qty', z.counted_qty, 'adjustment_id', z.adjustment_id,
    'adjustment_number', (select a.number from inv.adjustment a where a.id = z.adjustment_id),
    'resolved_by', z.resolved_by, 'resolved_at', z.resolved_at, 'resolved_note', z.resolved_note,
    'notified_at', z.notified_at, 'created_at', z.created_at)
  from inv.zero_correction z
  join inv.item i on i.id = z.item_id
  join inv.location l on l.id = z.location_id
  join inv.movement t on t.id = z.trigger_movement_id
  where z.id = p_id
$$;

-- Called by _post_out when on_hand ended below 0. Posts the counter movement and records it.
create or replace function inv._correct_to_zero(
  p_item uuid, p_loc uuid, p_trigger bigint, p_on_hand_before numeric, p_qty numeric,
  p_avg_before numeric, p_at timestamptz, p_reference text, p_by text
) returns uuid
language plpgsql as $$
declare
  v_id   uuid := gen_random_uuid();
  v_est  record;
  v_mid  bigint;
begin
  select * into v_est from inv._estimate_cost(p_item, p_avg_before);
  -- The new layer is consumed at once by the open consumption it covers (_cover_open_consumption),
  -- so the sale ends up costed at this unit cost and nothing is left "estimated".
  v_mid := inv._post_in(p_item, p_loc, 'adjustment_in',
    jsonb_build_array(jsonb_build_object('qty', p_qty, 'unit_cost', v_est.unit_cost, 'received_at', p_at)),
    v_est.cost_source, 'zero_correction', v_id::text, null,
    'Correction to 0' || coalesce(' · ' || p_reference, ''),
    format('Stock went to %s — corrected to 0, awaiting confirmation', -p_qty), p_by, p_at,
    jsonb_build_object('zero_correction_id', v_id, 'trigger_movement_id', p_trigger));
  insert into inv.zero_correction (id, item_id, location_id, trigger_movement_id, correction_movement_id,
                                   on_hand_before, qty, unit_cost)
  values (v_id, p_item, p_loc, p_trigger, v_mid, p_on_hand_before, p_qty, v_est.unit_cost);
  return v_id;
end $$;

-- Called by _post_in when units come back from a sale (reversal, or a WooCommerce order that was
-- cancelled / reduced). If that sale was corrected to 0 and nobody has counted since, the
-- returned units never existed: take out min(returned, still corrected) again.
create or replace function inv._zero_correction_undo(
  p_in_movement bigint, p_item uuid, p_loc uuid, p_qty numeric,
  p_reversal_of bigint, p_ref_type text, p_ref_id text, p_by text
) returns void
language plpgsql as $$
declare
  z       inv.zero_correction;
  v_rest  numeric := p_qty;
  v_take  numeric;
begin
  for z in
    select zc.* from inv.zero_correction zc
      join inv.movement t on t.id = zc.trigger_movement_id
     where zc.item_id = p_item and zc.location_id = p_loc
       and zc.status in ('open', 'confirmed') and zc.qty > zc.qty_undone
       and ((p_reversal_of is not null and zc.trigger_movement_id = p_reversal_of)
            or (p_reversal_of is null and t.ref_type = p_ref_type and t.ref_id = p_ref_id))
     order by zc.created_at desc
     for update of zc
  loop
    exit when v_rest <= 0;
    v_take := least(v_rest, z.qty - z.qty_undone);
    perform inv._post_out(p_item, p_loc, 'adjustment_out', v_take, false,
      'zero_correction', z.id::text, 'undo:' || p_in_movement, 'Correction to 0 undone',
      'The sale behind the correction was taken back — these units never existed', p_by, now(),
      jsonb_build_object('zero_correction_id', z.id, 'undo_of_movement_id', z.correction_movement_id,
                         'return_movement_id', p_in_movement));
    update inv.zero_correction
       set qty_undone = qty_undone + v_take,
           status = case when status = 'open' and qty_undone + v_take >= qty then 'cancelled' else status end,
           resolved_at = case when status = 'open' and qty_undone + v_take >= qty then now() else resolved_at end,
           resolved_note = case when status = 'open' and qty_undone + v_take >= qty
                                then 'Sale taken back — correction undone' else resolved_note end
     where id = z.id;
    v_rest := v_rest - v_take;
  end loop;
end $$;

-- Human answer to "is it really 0?". p: { id, action: 'confirm' | 'count', counted_qty?, by?, note? }
--   confirm  the correction was right: the ledger had too little, the goods were there and are sold
--   count    counted_qty is what is on the shelf NOW → stock is set to it (adjustment) if it differs
-- One answer closes every open correction for the same item and location.
create or replace function inv.resolve_zero_correction(p jsonb) returns jsonb
language plpgsql as $$
declare
  z        inv.zero_correction;
  v_action text := inv._jtext(p, 'action');
  v_by     text := inv._jtext(p, 'by');
  v_note   text := inv._jtext(p, 'note');
  v_count  numeric := inv._jnum(p, 'counted_qty');
  b        inv.stock_balance;
  v_adj    uuid;
begin
  select * into z from inv.zero_correction where id = inv._to_uuid(inv._jtext(p, 'id')) for update;
  if z.id is null then perform inv._raise('NOT_FOUND', 'correction not found'); end if;
  if z.status <> 'open' then
    perform inv._raise('VALIDATION', format('correction is already %s', z.status), jsonb_build_object('status', z.status));
  end if;
  if v_action is null or v_action not in ('confirm', 'count') then
    perform inv._raise('VALIDATION', 'action must be confirm or count', jsonb_build_object('field', 'action'));
  end if;

  if v_action = 'count' then
    if v_count is null or v_count < 0 then
      perform inv._raise('VALIDATION', 'counted_qty must be 0 or more', jsonb_build_object('field', 'counted_qty'));
    end if;
    b := inv._lock_balance(z.item_id, z.location_id);
    if v_count <> b.on_hand then
      v_adj := (inv.create_adjustment(jsonb_build_object(
        'location', inv._loc_code(z.location_id), 'reason', 'Count after correction to 0',
        'note', v_note, 'by', v_by,
        'lines', jsonb_build_array(jsonb_build_object('sku', inv._sku(z.item_id), 'new_qty', v_count))))->>'id')::uuid;
    end if;
  end if;

  update inv.zero_correction
     set status = case when v_action = 'count' then 'counted' else 'confirmed' end,
         counted_qty = case when v_action = 'count' then v_count end,
         adjustment_id = case when id = z.id then v_adj end,
         resolved_by = v_by, resolved_at = now(), resolved_note = v_note
   where item_id = z.item_id and location_id = z.location_id and status = 'open';
  return inv._zero_correction_json(z.id);
end $$;

-- Corrections not yet announced (Slack). Marks them announced; the caller sends the message.
create or replace function inv.claim_zero_correction_alerts(p_limit int default 20) returns jsonb
language plpgsql as $$
declare v jsonb;
begin
  with c as (
    select id from inv.zero_correction
     where notified_at is null and status = 'open' and created_at > now() - interval '7 days'
     order by created_at limit greatest(coalesce(p_limit, 20), 1)
     for update skip locked
  ), u as (
    update inv.zero_correction z set notified_at = now() from c where z.id = c.id returning z.id, z.created_at
  )
  select coalesce(jsonb_agg(inv._zero_correction_json(u.id) order by u.created_at), '[]'::jsonb) into v from u;
  return v;
end $$;

-- Alert could not be sent → put it back in the queue.
create or replace function inv.release_zero_correction_alerts(p_ids uuid[]) returns void
language sql as $$
  update inv.zero_correction set notified_at = null where id = any(p_ids) and status = 'open'
$$;

-- ---------------------------------------------------------------------------
-- _post_in / _post_out: identical to 0101 except for the marked v0.15.0 hooks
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
  -- v0.15.0: units coming back from a sale that was corrected to 0 never existed — take them out again.
  if p_reversal_of is not null or (p_type = 'sale_return' and p_ref_type = 'woo_order') then
    perform inv._zero_correction_undo(v_id, p_item, p_loc, v_qty, p_reversal_of, p_ref_type, p_ref_id, p_by);
  end if;
  return v_id;
end $$;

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
  -- v0.15.0: stock never stays below 0 — post the counter movement and ask a human (spec §3.5b).
  if v_on_hand < 0 and p_type <> 'reversal' and coalesce(inv._setting_bool('negative_correct_to_zero'), false) then
    perform inv._correct_to_zero(p_item, p_loc, v_id, b.on_hand, -v_on_hand, v_avg_before,
                                 coalesce(p_occurred_at, now()), p_reference, p_by);
  end if;
  return v_id;
end $$;
-- ---------------------------------------------------------------------------
-- Grants (same rule as 0006: inv is server-only)
-- ---------------------------------------------------------------------------
revoke all on inv.zero_correction from public;
revoke execute on function inv._zero_correction_json(uuid),
  inv._correct_to_zero(uuid, uuid, bigint, numeric, numeric, numeric, timestamptz, text, text),
  inv._zero_correction_undo(bigint, uuid, uuid, numeric, bigint, text, text, text),
  inv.resolve_zero_correction(jsonb), inv.claim_zero_correction_alerts(int),
  inv.release_zero_correction_alerts(uuid[]) from public;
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

update inv.settings set value = '0.15.0', updated_at = now() where key = 'schema_version';
