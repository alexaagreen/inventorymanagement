-- T38 (v0.14.0, spec §6.12): files on purchase orders, goods receipts and landed costs.
select t.item('KNIV-1');
do $$
declare
  po jsonb; gr jsonb; a jsonb; b jsonb; d jsonb;
  pdf bytea := convert_to('%PDF-1.4 order confirmation', 'UTF8');
  v_before numeric;
begin
  po := inv.create_purchase_order('{"supplier_name":"Tojiro","lines":[{"sku":"KNIV-1","qty":10,"unit_cost":100}]}');

  -- a draft PO takes a file; addressed by number, stored with hash and size
  a := inv.add_attachment(jsonb_build_object('ref_type','purchase_order','ref', po->>'number', 'kind','order_confirmation',
         'filename','C:\docs\OC 123.pdf','content_type','application/pdf; charset=binary','by','grokbot'), pdf);
  perform t.eq(a->>'filename', 'OC 123.pdf', 'path stripped from the file name');
  perform t.eq(a->>'content_type', 'application/pdf', 'parameters stripped from the content type');
  perform t.eq((a->>'size_bytes')::int, octet_length(pdf), 'size stored');
  perform t.eq(a->>'sha256', encode(sha256(pdf), 'hex'), 'sha256 stored');
  perform t.eq((a->>'duplicate')::boolean, false, 'first upload is not a duplicate');
  perform t.eq(a->>'content_path', '/api/inventory/attachments/' || (a->>'id') || '/content', 'content path');
  perform t.eq(a->>'created_by', 'grokbot', 'attributed');

  -- the same bytes on the same document: same row back (safe retry)
  b := inv.add_attachment(jsonb_build_object('ref_type','purchase_order','ref', po->>'id', 'filename','again.pdf','content_type','application/pdf'), pdf);
  perform t.eq(b->>'id', a->>'id', 'same file returns the same attachment');
  perform t.eq((b->>'duplicate')::boolean, true, 'flagged as duplicate');
  perform t.eq((select count(*) from inv.attachment)::int, 1, 'one row');

  -- the PO document lists it, without the bytes
  d := inv._po_json((po->>'id')::uuid);
  perform t.eq(jsonb_array_length(d->'attachments'), 1, 'PO carries attachments[]');
  perform t.ok(not (d->'attachments'->0 ? 'content'), 'no bytes in the document');

  -- validation
  perform t.expect_error(format('select inv.add_attachment(%L, %L::bytea)',
    jsonb_build_object('ref_type','purchase_order','ref','PO-99999','filename','x.pdf','content_type','application/pdf'), pdf::text), 'PO_NOT_FOUND');
  perform t.expect_error(format('select inv.add_attachment(%L, %L::bytea)',
    jsonb_build_object('ref_type','goods_receipt','ref','GR-999999','filename','x.pdf','content_type','application/pdf'), pdf::text), 'NOT_FOUND');
  perform t.expect_error(format('select inv.add_attachment(%L, %L::bytea)',
    jsonb_build_object('ref_type','purchase_order','ref', po->>'id','filename','x.exe','content_type','application/x-msdownload'), pdf::text), 'UNSUPPORTED_MEDIA_TYPE');
  perform t.expect_error(format('select inv.add_attachment(%L, %L::bytea)',
    jsonb_build_object('ref_type','purchase_order','ref', po->>'id','filename','x.html','content_type','text/html'), pdf::text), 'UNSUPPORTED_MEDIA_TYPE');
  perform t.expect_error(format('select inv.add_attachment(%L, %L::bytea)',
    jsonb_build_object('ref_type','purchase_order','ref', po->>'id','filename','x.pdf','content_type','application/pdf'),
    convert_to('<html>not a pdf</html>', 'UTF8')::text), 'VALIDATION');
  perform t.expect_error(format('select inv.add_attachment(%L, %L::bytea)',
    jsonb_build_object('ref_type','purchase_order','ref', po->>'id','filename','x.pdf','content_type','application/pdf','kind','faktura'), pdf::text), 'VALIDATION');
  perform t.expect_error(format('select inv.add_attachment(%L)',
    jsonb_build_object('ref_type','purchase_order','ref', po->>'id','filename','x.pdf')), 'VALIDATION');
  perform t.expect_error(format('select inv.add_attachment(%L)',
    jsonb_build_object('ref_type','purchase_order','ref', po->>'id','url','http://example.com/a.pdf')), 'VALIDATION');

  -- size limit comes from settings
  update inv.settings set value = '10' where key = 'attachment_max_bytes';
  perform t.expect_error(format('select inv.add_attachment(%L, %L::bytea)',
    jsonb_build_object('ref_type','purchase_order','ref', po->>'id','filename','big.pdf','content_type','application/pdf'),
    convert_to('%PDF-1.7 another file', 'UTF8')::text), 'ATTACHMENT_TOO_LARGE');
  update inv.settings set value = '4194304' where key = 'attachment_max_bytes';

  -- a link instead of a file (for files above the limit)
  b := inv.add_attachment(jsonb_build_object('ref_type','purchase_order','ref', po->>'number','kind','invoice',
         'url','https://files.example.com/inv/F-1001.pdf?sig=abc'));
  perform t.eq(b->>'filename', 'F-1001.pdf', 'file name taken from the link');
  perform t.ok(b->>'content_path' is null and b->>'size_bytes' is null, 'a link has no content');

  -- receipt and landed cost take files too; stock and cost are untouched
  perform inv.set_purchase_order_status((po->>'id')::uuid, 'sent', 'test');
  gr := inv.receive_purchase_order((po->>'id')::uuid, '{"lines":[{"sku":"KNIV-1","qty":10}]}');
  v_before := t.value('KNIV-1');
  b := inv.add_attachment(jsonb_build_object('ref_type','goods_receipt','ref', gr->>'number','kind','packing_slip',
         'filename','pakkseddel.png','content_type','image/png'), '\x89504e470d0a1a0a00'::bytea);
  perform t.eq(jsonb_array_length(inv._receipt_json((gr->>'id')::uuid)->'attachments'), 1, 'receipt carries attachments[]');
  d := inv.create_landed_cost(jsonb_build_object('amount', 100, 'receipts', jsonb_build_array(gr->>'number')));
  perform inv.add_attachment(jsonb_build_object('ref_type','landed_cost','ref', d->>'number','kind','freight',
         'filename','frakt.pdf','content_type','application/pdf'), pdf);
  perform t.eq(jsonb_array_length(inv._landed_cost_json((d->>'id')::uuid)->'attachments'), 1, 'landed cost carries attachments[]');
  perform t.eq(t.on_hand('KNIV-1'), 10::numeric, 'stock untouched by attachments');
  perform t.eq(t.value('KNIV-1'), v_before + 100, 'only the landed cost moved the value');

  -- delete: the bytes go, the trail stays, and the file can be attached again
  d := inv.delete_attachment((a->>'id')::uuid, 'alex');
  perform t.eq(d->>'deleted_by', 'alex', 'deleted_by');
  perform t.ok(d->>'content_path' is null, 'no content path after delete');
  perform t.ok((select content is null and sha256 is not null from inv.attachment where id = (a->>'id')::uuid), 'bytes removed, hash kept');
  perform t.eq(jsonb_array_length(inv._po_json((po->>'id')::uuid)->'attachments'), 1, 'only the link is left on the PO');
  perform t.expect_error(format('select inv.delete_attachment(%L, %L)', a->>'id', 'alex'), 'NOT_FOUND');
  b := inv.add_attachment(jsonb_build_object('ref_type','purchase_order','ref', po->>'id','filename','OC 123.pdf','content_type','application/pdf'), pdf);
  perform t.ok(b->>'id' <> a->>'id' and not (b->>'duplicate')::boolean, 'a deleted file can be attached again');

  perform t.eq(has_table_privilege('public', 'inv.attachment', 'select'), false, 'attachment is server-only');
  perform t.integrity();
end $$;
