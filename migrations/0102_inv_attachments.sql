-- inventory-ledger v0.14.0
-- =============================================================================
-- 0102_inv_attachments.sql — files on purchasing documents (spec §6.12)
-- =============================================================================
-- An order confirmation, a supplier invoice, a packing slip or a freight invoice belongs with
-- the document it is about. This migration lets a file (PDF, image, EHF/XML, CSV, Excel) be
-- attached to a purchase order, a goods receipt or a landed cost — over the API, so an agent
-- that reads an invoice can file it on the PO it creates.
--
--   • inv.attachment               one row per file. The bytes live in `content` (bytea), so the
--                                  module needs no file store and the files follow the database
--                                  backup. A file that lives somewhere else is attached as a link
--                                  (`url`) instead — use that for files above the size limit.
--   • inv.add_attachment(p, bytes) validates the target, the type and the size, and is idempotent
--                                  per document on the file's sha256 (a retry returns the same row
--                                  with duplicate = true).
--   • inv.delete_attachment        removes the bytes, keeps the row (who, when, name, sha256).
--   • inv._find_document           purchase order / goods receipt / landed cost by uuid OR number
--                                  ("PO-01401", "GR-000123") — the API accepts both in the URL.
--   • _po_json / _receipt_json / _landed_cost_json carry `attachments[]` (metadata, never the bytes).
--
-- Attachments are not ledger data: they never touch stock, cost or status, and can be added to a
-- document in any status.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------------
insert into inv.settings (key, value) values
  -- 4 MiB: Vercel caps a request body at 4.5 MB. Raise it only where the host allows more.
  ('attachment_max_bytes', '4194304'),
  ('attachment_content_types',
   'application/pdf,image/jpeg,image/png,image/webp,image/heic,application/xml,text/xml,text/csv,text/plain,'
   || 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet')
on conflict (key) do nothing;

-- ---------------------------------------------------------------------------
-- Table
-- ---------------------------------------------------------------------------
create table if not exists inv.attachment (
  id            uuid primary key default gen_random_uuid(),
  ref_type      text not null check (ref_type in ('purchase_order','goods_receipt','landed_cost')),
  ref_id        uuid not null,
  kind          text not null default 'other'
                check (kind in ('purchase_order','order_confirmation','invoice','packing_slip','freight','customs','other')),
  filename      text not null,
  content_type  text not null,
  size_bytes    bigint,                 -- null for links
  sha256        text,                   -- hex, null for links
  content       bytea,                  -- the file; null for links and after delete
  url           text,                   -- link to a file stored elsewhere
  note          text,
  created_by    text,
  created_at    timestamptz not null default now(),
  deleted_at    timestamptz,
  deleted_by    text,
  -- a live attachment is either a file or a link, never both, never neither
  constraint attachment_file_or_link check (deleted_at is not null or ((content is not null) <> (url is not null)))
);
create index if not exists attachment_ref_idx on inv.attachment (ref_type, ref_id, created_at) where deleted_at is null;
create unique index if not exists attachment_ref_sha_uq on inv.attachment (ref_type, ref_id, sha256)
  where deleted_at is null and sha256 is not null;
create unique index if not exists attachment_ref_url_uq on inv.attachment (ref_type, ref_id, url)
  where deleted_at is null and url is not null;

-- ---------------------------------------------------------------------------
-- Document lookup: uuid or number
-- ---------------------------------------------------------------------------
-- Returns null when nothing matches. Never casts free text to uuid (see CLAUDE.md).
create or replace function inv._find_document(p_ref_type text, p_ref text) returns uuid
language plpgsql stable as $$
declare
  v_ref text := nullif(btrim(p_ref), '');
  v_id  uuid := inv._to_uuid(v_ref);
  v     uuid;
begin
  if v_ref is null then return null; end if;
  if p_ref_type = 'purchase_order' then
    if v_id is not null then select id into v from inv.purchase_order where id = v_id;
    else select id into v from inv.purchase_order where number in (v_ref, upper(v_ref)) limit 1; end if;
  elsif p_ref_type = 'goods_receipt' then
    if v_id is not null then select id into v from inv.goods_receipt where id = v_id;
    else select id into v from inv.goods_receipt where number in (v_ref, upper(v_ref)) limit 1; end if;
  elsif p_ref_type = 'landed_cost' then
    if v_id is not null then select id into v from inv.landed_cost where id = v_id;
    else select id into v from inv.landed_cost where number in (v_ref, upper(v_ref)) limit 1; end if;
  else
    perform inv._raise('VALIDATION', format('unknown document type %s', p_ref_type), jsonb_build_object('field', 'ref_type', 'value', p_ref_type));
  end if;
  return v;
end $$;

-- ---------------------------------------------------------------------------
-- JSON (metadata only — the bytes are read by the API's content route)
-- ---------------------------------------------------------------------------
create or replace function inv._attachment_json(p_id uuid) returns jsonb
language sql stable as $$
  select jsonb_build_object(
           'id', a.id, 'ref_type', a.ref_type, 'ref_id', a.ref_id, 'kind', a.kind,
           'filename', a.filename, 'content_type', a.content_type, 'size_bytes', a.size_bytes, 'sha256', a.sha256,
           'url', a.url,
           'content_path', case when a.url is null and a.deleted_at is null
                                then '/api/inventory/attachments/' || a.id || '/content' end,
           'note', a.note, 'created_by', a.created_by, 'created_at', a.created_at,
           'deleted_at', a.deleted_at, 'deleted_by', a.deleted_by)
    from inv.attachment a where a.id = p_id
$$;

create or replace function inv._attachments_json(p_ref_type text, p_ref_id uuid) returns jsonb
language sql stable as $$
  select coalesce(jsonb_agg(inv._attachment_json(a.id) order by a.created_at, a.id), '[]'::jsonb)
    from inv.attachment a
   where a.ref_type = p_ref_type and a.ref_id = p_ref_id and a.deleted_at is null
$$;

-- ---------------------------------------------------------------------------
-- add_attachment
-- ---------------------------------------------------------------------------
-- p: { ref_type: purchase_order | goods_receipt | landed_cost, ref: id | number,
--      filename?, content_type?, kind?, note?, by?, url? }
-- p_content: the file. Give either p_content or p.url.
create or replace function inv.add_attachment(p jsonb, p_content bytea default null) returns jsonb
language plpgsql as $$
declare
  v_type   text := lower(coalesce(inv._jtext(p, 'ref_type'), ''));
  v_ref    text := coalesce(inv._jtext(p, 'ref'), inv._jtext(p, 'ref_id'));
  v_ref_id uuid;
  v_kind   text := lower(coalesce(inv._jtext(p, 'kind'), 'other'));
  v_name   text := inv._jtext(p, 'filename');
  v_ct     text := lower(split_part(coalesce(inv._jtext(p, 'content_type'), ''), ';', 1));
  v_url    text := inv._jtext(p, 'url');
  v_max    bigint := coalesce(nullif(inv._setting('attachment_max_bytes'), '')::bigint, 4194304);
  v_types  text[] := string_to_array(replace(lower(coalesce(inv._setting('attachment_content_types'), 'application/pdf')), ' ', ''), ',');
  v_kinds  text[] := array['purchase_order','order_confirmation','invoice','packing_slip','freight','customs','other'];
  v_size   bigint;
  v_sha    text;
  v_id     uuid;
  v_dup    boolean := false;
begin
  if v_type not in ('purchase_order','goods_receipt','landed_cost') then
    perform inv._raise('VALIDATION', 'ref_type must be purchase_order, goods_receipt or landed_cost', jsonb_build_object('field', 'ref_type', 'value', v_type));
  end if;
  v_ref_id := inv._find_document(v_type, v_ref);
  if v_ref_id is null then
    if v_type = 'purchase_order' then
      perform inv._raise('PO_NOT_FOUND', format('purchase order %s not found', v_ref), jsonb_build_object('id', v_ref));
    end if;
    perform inv._raise('NOT_FOUND', format('%s %s not found', replace(v_type, '_', ' '), v_ref), jsonb_build_object('id', v_ref, 'ref_type', v_type));
  end if;
  if not (v_kind = any (v_kinds)) then
    perform inv._raise('VALIDATION', format('kind must be one of %s', array_to_string(v_kinds, ', ')), jsonb_build_object('field', 'kind', 'value', v_kind, 'allowed', to_jsonb(v_kinds)));
  end if;
  if (p_content is not null) = (v_url is not null) then
    perform inv._raise('VALIDATION', 'give either a file or a url', jsonb_build_object('field', 'file'));
  end if;

  if v_url is not null then
    if v_url !~* '^https://[^[:space:]]+$' or length(v_url) > 2000 then
      perform inv._raise('VALIDATION', 'url must be an https link', jsonb_build_object('field', 'url'));
    end if;
    v_ct := coalesce(nullif(v_ct, ''), 'text/uri-list');
    v_name := coalesce(v_name, nullif(regexp_replace(split_part(split_part(v_url, '?', 1), '#', 1), '^.*/', ''), ''), 'link');
    select id into v_id from inv.attachment
     where ref_type = v_type and ref_id = v_ref_id and url = v_url and deleted_at is null;
  else
    v_size := octet_length(p_content);
    if v_size = 0 then
      perform inv._raise('VALIDATION', 'the file is empty', jsonb_build_object('field', 'file'));
    end if;
    if v_size > v_max then
      perform inv._raise('ATTACHMENT_TOO_LARGE', format('the file is %s bytes, the limit is %s', v_size, v_max),
                         jsonb_build_object('size_bytes', v_size, 'max_bytes', v_max));
    end if;
    if v_ct = '' or not (v_ct = any (v_types)) then
      perform inv._raise('UNSUPPORTED_MEDIA_TYPE', format('content type %s is not allowed', coalesce(nullif(v_ct, ''), '(none)')),
                         jsonb_build_object('content_type', nullif(v_ct, ''), 'allowed', to_jsonb(v_types)));
    end if;
    -- The declared type must be what the bytes are (a PDF that is not a PDF is a mistake worth catching here).
    if (v_ct = 'application/pdf' and position('%PDF-'::bytea in substring(p_content from 1 for 1024)) = 0)
       or (v_ct = 'image/png' and substring(p_content from 1 for 8) <> '\x89504e470d0a1a0a'::bytea)
       or (v_ct = 'image/jpeg' and substring(p_content from 1 for 3) <> '\xffd8ff'::bytea) then
      perform inv._raise('VALIDATION', format('the file is not a valid %s', v_ct), jsonb_build_object('field', 'file', 'content_type', v_ct));
    end if;
    v_sha := encode(sha256(p_content), 'hex');
    v_name := coalesce(v_name, 'attachment');
    select id into v_id from inv.attachment
     where ref_type = v_type and ref_id = v_ref_id and sha256 = v_sha and deleted_at is null;
  end if;

  -- file names: no path, no control characters, at most 200 characters
  v_name := left(btrim(regexp_replace(regexp_replace(v_name, '^.*[/\\]', ''), '[[:cntrl:]]', '', 'g')), 200);
  if v_name = '' then v_name := 'attachment'; end if;

  if v_id is not null then
    v_dup := true;
  else
    insert into inv.attachment (ref_type, ref_id, kind, filename, content_type, size_bytes, sha256, content, url, note, created_by)
    values (v_type, v_ref_id, v_kind, v_name, v_ct, v_size, v_sha, p_content, v_url, inv._jtext(p, 'note'), inv._jtext(p, 'by'))
    returning id into v_id;
  end if;
  return inv._attachment_json(v_id) || jsonb_build_object('duplicate', v_dup);
end $$;

-- ---------------------------------------------------------------------------
-- delete_attachment — the bytes go, the row stays as the trail
-- ---------------------------------------------------------------------------
create or replace function inv.delete_attachment(p_id uuid, p_by text) returns jsonb
language plpgsql as $$
declare v_id uuid;
begin
  update inv.attachment
     set deleted_at = now(), deleted_by = nullif(btrim(p_by), ''), content = null
   where id = p_id and deleted_at is null
  returning id into v_id;
  if v_id is null then
    perform inv._raise('NOT_FOUND', format('attachment %s not found', p_id), jsonb_build_object('id', p_id));
  end if;
  return inv._attachment_json(v_id);
end $$;

-- ---------------------------------------------------------------------------
-- Documents carry attachments[] (re-definitions of 0002 / 0100 + one key)
-- ---------------------------------------------------------------------------
create or replace function inv._po_json(p_id uuid) returns jsonb
language sql stable as $$
  select to_jsonb(po) - 'location_id'
         || jsonb_build_object(
              'location', l.code,
              'lines', coalesce((
                select jsonb_agg(to_jsonb(pl) - 'item_id'
                                 || jsonb_build_object('item_name', i.name,
                                                       'qty_open', greatest(pl.qty_ordered - pl.qty_received, 0))
                                 order by pl.position)
                from inv.purchase_order_line pl join inv.item i on i.id = pl.item_id
                where pl.po_id = po.id), '[]'::jsonb),
              'receipts', coalesce((
                select jsonb_agg(jsonb_build_object('id', gr.id, 'number', gr.number, 'status', gr.status,
                                                    'received_at', gr.received_at, 'received_by', gr.received_by)
                                 order by gr.created_at)
                from inv.goods_receipt gr where gr.po_id = po.id), '[]'::jsonb),
              'attachments', inv._attachments_json('purchase_order', po.id),
              'totals', (select jsonb_build_object(
                            'qty_ordered', coalesce(sum(qty_ordered), 0),
                            'qty_received', coalesce(sum(qty_received), 0),
                            'amount', coalesce(round(sum(qty_ordered * unit_cost), 2), 0))
                         from inv.purchase_order_line where po_id = po.id))
  from inv.purchase_order po left join inv.location l on l.id = po.location_id
  where po.id = p_id
$$;

create or replace function inv._receipt_json(p_id uuid) returns jsonb
language sql stable as $$
  select to_jsonb(gr) - 'location_id'
         || jsonb_build_object('location', l.code, 'po_number', po.number,
              'lines', coalesce((
                 select jsonb_agg(to_jsonb(grl) - 'item_id' || jsonb_build_object('sku', i.sku) order by grl.created_at, grl.id)
                 from inv.goods_receipt_line grl join inv.item i on i.id = grl.item_id
                 where grl.receipt_id = gr.id), '[]'::jsonb),
              'movements', coalesce((
                 select jsonb_agg(inv._movement_json(grl.movement_id) order by grl.movement_id)
                 from inv.goods_receipt_line grl where grl.receipt_id = gr.id and grl.movement_id is not null), '[]'::jsonb),
              'attachments', inv._attachments_json('goods_receipt', gr.id))
  from inv.goods_receipt gr
  join inv.location l on l.id = gr.location_id
  join inv.purchase_order po on po.id = gr.po_id
  where gr.id = p_id
$$;

create or replace function inv._landed_cost_json(p_id uuid) returns jsonb
language sql stable as $$
  select to_jsonb(lc)
         || jsonb_build_object(
              'rounding_diff', lc.amount_base - lc.applied_base,
              'receipts', coalesce((
                 select jsonb_agg(jsonb_build_object('id', y.id, 'number', y.number, 'po_id', y.po_id,
                                                    'po_number', y.po_number, 'supplier_name', y.supplier_name) order by y.number)
                 from (select distinct gr.id, gr.number, po.id as po_id, po.number as po_number, po.supplier_name
                         from inv.landed_cost_line l
                         join inv.goods_receipt gr on gr.id = l.receipt_id
                         join inv.purchase_order po on po.id = gr.po_id
                        where l.landed_cost_id = lc.id) y), '[]'::jsonb),
              'lines', coalesce((
                 select jsonb_agg(to_jsonb(l) - 'landed_cost_id' - 'item_id'
                          || jsonb_build_object('sku', i.sku, 'item_name', i.name, 'receipt_number', gr.number) order by l.position)
                 from inv.landed_cost_line l
                 join inv.item i on i.id = l.item_id
                 join inv.goods_receipt gr on gr.id = l.receipt_id
                 where l.landed_cost_id = lc.id), '[]'::jsonb),
              'attachments', inv._attachments_json('landed_cost', lc.id))
  from inv.landed_cost lc where lc.id = p_id
$$;

-- ---------------------------------------------------------------------------
-- Grants (same rule as 0006: inv is server-only)
-- ---------------------------------------------------------------------------
revoke all on inv.attachment from public;
revoke execute on function inv._find_document(text, text), inv._attachment_json(uuid), inv._attachments_json(text, uuid),
  inv.add_attachment(jsonb, bytea), inv.delete_attachment(uuid, text) from public;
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

update inv.settings set value = '0.14.0', updated_at = now() where key = 'schema_version';
