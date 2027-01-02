# inventory-ledger — Project Memory

Plug-and-play FIFO-varelager for alle nettbutikkene (Skarpekniver, Bark, …).
Erstatter Cin7/DEAR som lagermaster. Full spesifikasjon: **`docs/spec.md`** — les
den før du endrer noe. Denne fila er inngangen og reglene.

## Dette repoet er MASTER (ikke-forhandlingsbart)

1. **All endring i modulen gjøres her, via pull request mot `main`.** Ingen direkte
   push til `main`. CI (`.github/workflows/ci.yml`) kjører migrasjonene fra scratch
   og hele testsuiten før merge.
2. **Butikk-repoene puller herfra — de skriver aldri tilbake.** Etter merge tagges en
   versjon (`vX.Y.Z`), og hver butikk installerer med `scripts/install.mjs` (fase 5).
3. **Kopierte filer redigeres aldri i et butikk-repo.** Feil oppdaget i en butikk →
   fiks her → PR → merge → tag → install. Hver kopiert fil har header
   `inventory-ledger vX.Y.Z — DO NOT EDIT in the shop repo`.
4. **Butikk-spesifikt bor i butikken** (katalog-adapter, `lib/inventory/config.js`,
   env, cron-registrering, UI).
5. Agenter som jobber i et butikk-repo og trenger en endring her: stopp og si fra,
   eller åpne PR her. Ikke patch kopien.

## Hvor ting bor i en butikk (besluttet 2026-10-07)

- **Hvor `inv`-schemaet bor velges per butikk** (endret 2027-01-01; før: alltid nettbutikkens Supabase).
  - **I nettbutikkens Supabase** (Bark): migrasjonene installeres i nettbutikk-repoets `supabase/migrations`.
    Da virker katalog-adapteren (`upsert_items_from_catalog()` leser `public.products`) og `mirror_stock_update`
    (lagertallet skrives rett inn i nettbutikkens speil etter push).
  - **I butikkens interne Supabase** (Skarpekniver, `skarpekniver_internal`): migrasjonene installeres i
    internal-webs `supabase/migrations`. Da finnes ikke nettbutikk-speilet i samme database: varesynk kjøres med
    `POST /items/sync?source=woo` (leser Woo direkte), og setting `mirror_stock_update` skal være `false` —
    nettbutikken får lagertallet fra Woo som før (webhook/synk).
  Uansett peker `INVENTORY_DATABASE_URL` i internal-web på databasen der `inv` bor, og migrasjonene ligger i
  repoet som eier den databasen.
- **API + UI bor i butikkens internal-web**, som kobler til nettbutikkens database med `INVENTORY_DATABASE_URL`.
- Installasjon: `node scripts/install.mjs --api <internal-web> --migrations <nettbutikk>/supabase/migrations`.
  `--check` i butikkens CI feiler hvis kopierte filer er endret lokalt. Leverte migrasjoner er
  uforanderlige — endringer = ny migrasjon her.
- `0006_inv_grants.sql` sørger for at nettbutikkens offentlige anon-nøkkel aldri når `inv`.

## Arkitektur i én setning

All forretningslogikk bor i Postgres (schema `inv`): tabeller, FIFO-funksjoner,
views og triggere. API-laget (`api/`) er et tynt HTTP↔jsonb-lag. UI bygges per butikk
og snakker bare HTTP mot `/api/inventory/*`.

## Layout

| Sti | Innhold |
|---|---|
| `migrations/0001_inv_schema.sql` | typer, tabeller, indekser, triggere (immutabel ledger), seed |
| `migrations/0002_inv_functions.sql` | FIFO-kjernen (`_post_in`/`_post_out`), dokumenter, reversering, vedlikehold |
| `migrations/0003_inv_views.sql` | `v_item_status`, `v_stock_by_location`, `v_movement`, `v_open_consumption` |
| `migrations/0004_inv_woo.sql` | Woo-tilstandsmaskin (`apply_woo_order`/`apply_woo_refund`), push-kø, webhook-logg, `upsert_items` |
| `tests/sql/` | akseptansetester (spec §10), én fil per scenario, `_helpers.sql` |
| `scripts/db-reset.sh` | dropper `inv` og kjører alle migrasjoner (nekter mot remote Supabase) |
| `scripts/test-sql.sh` | kjører alle SQL-tester, fersk DB per fil |
| `migrations/0005_inv_api.sql` | `idempotency_key`, `list_locations` |
| `migrations/0006_inv_grants.sql` | revoke alt for PUBLIC/anon/authenticated (inv er server-only) |
| `migrations/0007_inv_opening_balance.sql` | `import_opening_balance` (dry run, alt-eller-ingenting, idempotent per SKU×lokasjon) |
| `migrations/0091_inv_catalog_track_rules.sql` | v0.6.0: `track_stock_mode` (`woo_manage_stock`/`all`), `track_exclude_category_slugs`, bundles følges aldri — erstatter 0090-funksjonen |
| `migrations/0092_inv_orders_skip_untracked.sql` | v0.6.0: `orders_skip_untracked` — ordrelinjer for varer med `track_stock=false` hoppes over (opt-in) |
| `migrations/0093_inv_suppliers.sql` | v0.7.0: leverandørregister `inv.supplier`, `inv.item_supplier` (mange-til-mange, én preferred per vare), `purchase_order.supplier_uuid` (trigger), siste kjøp avledet fra mottak (`v_purchase_history`, `v_item_supplier`, `v_item_purchase_info`), bulk-import |
| `migrations/0094_inv_mirror_stock.sql` | v0.8.0: `apply_mirror_stock` — push-workeren skriver Woos svar (stock_quantity/stock_status/manage_stock) rett inn i nettbutikkens speil (`public.products`/`product_variations`), så butikken ikke venter på sync. Setting `mirror_stock_update` (default `true`) |
| `migrations/0095_inv_supplier_uuid_fix.sql` | v0.8.0: re-definerer `_to_uuid`/`_find_supplier`/`_po_resolve_supplier` uten uuid-cast på fritekst — retter databaser som kjørte original 0093 |
| `migrations/0096_inv_order_reconcile.sql` | v0.9.0: ordre-avstemming — `order_reconcile_run` (logg, endringer, tellere per kjøring) og `order_reconcile_issue` (avvik med auto-/manuell lukking, ignore). `start/log/finish_order_reconcile`, `check_woo_order`. Spec §7.6 |
| `migrations/0097_inv_supplier_rules_packs.sql` | v0.10.0: leverandørregler (`supplier.rules` — huskeliste vist på PO/mottak, lest av agenter), `supplier.order_unit` (`unit`/`pack`), pakninger på koblingen (`item_supplier.pack_qty/pack_name/pack_gtin`), PO-linjer i pakker (`packs`, `pack_price`, `supplier_sku`/`gtin` i stedet for `sku`), `match_supplier_lines` (faktura-forhåndsvisning). Spec §6.3.1 |
| `migrations/0090_inv_catalog_adapter_storefront.sql` | `upsert_items_from_catalog()` fra nettbutikkens speil (felles for alle butikker) |
| `migrations/0099_inv_push_worker.sql` | v0.11.0 push-worker som ikke kan henge: `release_stock_push`, `defer_stock_push`, `deferred_since` (spec §7.4) |
| `migrations/0098_inv_month_close.sql` | v0.11.0 månedsslutt: `_stock_as_of(at)`, `month_close`/`month_close_line`, `close_month`, `close_due_months` (spec §6.8) |
| `migrations/0100_inv_margin_landed_cost.sql` | v0.12.0: margin per salg — `v_sale_line_cost` (kost per ordrelinje), `v_sale_cost_source` (sporing til mottak/PO/leverandør), `v_consumption_source`, `v_sale_movement`, `_root_layer` (spec §6.9). Landed cost i ettertid — `landed_cost`/`landed_cost_line`, `create/preview/reverse_landed_cost`, `_apply_landed_delta`; `cogs_correction.reason/landed_cost_id`; `reverse_goods_receipt` nekter mottak med bokført landed cost; `record_sale_return` lagrer hvilket salg som returneres (spec §6.10) |
| `migrations/0101_inv_lots_expiry.sql` | v0.13.0: batch og utløpsdato — `inv.lot`, `item.lot_tracked`, `cost_layer.lot_id` (avledede lag arver via `source_layer_id`), uttak tidligste utløp først (salg tar utgått sist), navngitt batch på justering/overføring/salg, `v_lot`/`v_lot_stock`/`v_lot_movement`, utgått vare ikke i `available`, `expire_lots()` (kalt av `list_stock_push_due`), `get_lot`/`update_lot`. Erstatter `_post_in`/`_post_out` (ny siste parameter `p_lot_id`), `receive_purchase_order`, `create_adjustment`, `create_transfer`, `post_movement`, `record_sale`, `record_sale_return`, `import_opening_balance`, `upsert_item`, `v_item_status`, `get_item_status` (spec §6.11) |
| `migrations/0102_inv_attachments.sql` | v0.14.0: vedlegg — `inv.attachment` (fil som bytea eller lenke) på innkjøpsordre, varemottak og landed cost; `add_attachment(p, bytes)` (type-, størrelses- og signatursjekk, idempotent på sha256), `delete_attachment` (innholdet fjernes, raden står), `_find_document` (uuid eller nummer), settings `attachment_max_bytes`/`attachment_content_types`. `_po_json`/`_receipt_json`/`_landed_cost_json` har `attachments[]` (spec §6.12) |
| `migrations/0103_inv_correct_to_zero.sql` | v0.15.0: lageret blir aldri stående i minus (spec §3.5b) — `_post_out` kaller `_correct_to_zero` (motbevegelse `adjustment_in`, ref_type `zero_correction`), `_post_in` kaller `_zero_correction_undo` når salget tas tilbake; tabell `inv.zero_correction`, `resolve_zero_correction`, varselkø (`claim_`/`release_zero_correction_alerts`). Setting `negative_correct_to_zero`. Tester av gammel negativ-oppførsel starter med `select t.legacy_negative();` |
| `migrations/0104_inv_product_data.sql` | v0.16.0: produktdata på `inv.item` (faste kolonner + `attributes_store` fra synken, `attributes_ops` som intern lekeplass ingen systemlogikk skal avhenge av; `attributes` er systemverdier og uendret), `sync_product_data`, viewet `v_product` (spec §6.14) |
| `migrations/0105_inv_item_status_food.sql` | v0.17.0: `item.status` (`active`/`do_not_purchase`/`deprecated`, sperrer nye PO-linjer i `_po_replace_lines`), `ingredients`, `allergens`, `storage_advice` (spec §6.15) |
| `scripts/install.mjs` | installerer i butikk: `--api`, `--migrations`, `--check`, `--dry-run`, `--force` |
| `api/lib/inventory/config.example.js` | mal for butikkens `config.js` (NextAuth `getToken` / `getServerSession`) |
| `api/lib/inventory/` | HTTP-laget: `db` (egen pool), `rpc` (inv.* → jsonb, feilmapping), `handler` (route-wrapper: auth, 405, Idempotency-Key, feil), `queries` (lister/keyset), `auth`, `errors` (kode→status + norsk brukertekst), `export` (**standarden for nedlasting**: csv/xlsx/pdf, standardkolonner) + `xlsx`/`pdf`/`csv` (skrivere), `client` (fetch-helper + `exportUrl` for UI), `config` (**butikk-spesifikk, overskrives ikke**) |
| `api/lib/inventory/attachments.js` | v0.14.0: opplasting/nedlasting av vedlegg — `readUpload` (rå body, multipart, JSON/base64, lenke), `attachmentsRoute(refType)`, `attachmentRoute()`, `attachmentContentRoute()`. Rutefilene må selv eksportere `config = { api: { bodyParser: false } }` |
| `api/lib/inventory/alerts.js` | v0.15.0: Slack-varsel for korreksjon til 0 — `notifyZeroCorrections()` kalles av `route()` etter skrivekall og av ordre-webhooken; kaster aldri |
| `api/lib/inventory/fx.js` | Norges Bank-kurs som referanse (`GET /fx/norges-bank`) — vises i UI, brukes aldri automatisk |
| `api/lib/inventory/order-reconcile.js` | v0.9.0: `reconcileOrders()` — worker for ordre-avstemmingen (rutene `order-reconcile/**`, butikkens daglige cron) |
| `api/lib/inventory/agent-guide.js` | v0.10.0: guide for AI-agenter — `GET /api/inventory/guide` (JSON, `?format=md`). Hold den i takt med rutene |
| `api/lib/inventory/woo*.js` | `woo` (REST-klient, env-styrt, retry), `woo-push` (push-worker, `kickPush`, reconcile, item-sync), `woo-order` (HMAC-webhook, ordre+refusjon, backfill) |
| `api/pages/api/inventory/**` | rutene i spec §6.1–6.6 (inkl. `webhooks/*`, `sync/*`, `items/sync`) |
| `scripts/backfill-woo-orders.mjs` | backfill via API, følger `next_page` |
| `api/tests/` | vitest mot ekte Postgres — kaller handlerne direkte med mock req/res |
| `docs/spec.md` | spesifikasjonen |

## Kjøre lokalt

```bash
# Hvilken som helst Postgres ≥ 15 (Supabase kjører 15). Eksempel med lokal Supabase:
supabase start            # DB på postgres://postgres:postgres@localhost:54322/postgres
export DATABASE_URL=postgres://postgres:postgres@localhost:54322/postgres
npm run test:sql          # = scripts/test-sql.sh
cd api && npm ci && npm test && npm run build
```

## API-konvensjoner

- Hver rute er `export default route({ GET, POST, … })` fra `lib/inventory/handler.js`. Handler
  returnerer body (GET → 200, POST → 201) eller `withStatus(code, body)`. Ingen forretningslogikk i
  rutene — skrivinger går til `rpc('<inv-funksjon>', …)`, lesinger til `queries.js`.
- `ctx.by` settes fra session (e-post) eller API-nøkkel (`x-inventory-by`/`body.by`, ellers `api-key`).
- Lister: `{ data, next_cursor }`, `limit` ≤ 500.
- **Nedlasting (spec §6.0.1) — én standard, ikke-forhandlingsbart:** `format=csv|xlsx|pdf` på alle liste-/rapport-endepunkter,
  alltid via `exportFormat` + `sendExport` + `cols([...])` i `lib/inventory/export.js`. Ingen rute eller butikk skriver egen
  CSV/Excel/PDF eller egne kolonneetiketter; nye gjenbrukbare kolonner legges i `STD`. CSV = feltnøkler og rå verdier (maskiner),
  xlsx/pdf = etiketter, tallformat, filterlinjer og summering (folk). UI bruker `exportUrl` + `EXPORT_FORMATS` fra `client.js`.
  Nytt nedlastbart endepunkt → legg det i casene i `api/tests/export.test.js`.
- Etter vellykket skriv kaller `route()` `kickPush()` (fire-and-forget). Cron `sync/push-stock` hvert minutt er
  garantien. `INVENTORY_KICK_PUSH=off` slår av kick (tester).
- **`:id` for innkjøpsordre, varemottak og landed cost er uuid eller nummer** (v0.14.0): bruk `await requireDocId('<ref_type>', query.id)`
  fra `queries.js`, ikke `requireUuid`.
- **Binær body** (vedlegg): rutefila eksporterer `config = { api: { bodyParser: false } }` og bruker `attachmentsRoute()`; `route()`
  fungerer som før (auth, Idempotency-Key, feil). Ingen multipart-avhengighet — parseren ligger i `attachments.js`.
- Webhook-rutene bruker ikke `route()` (rå body for HMAC, `bodyParser: false`) og må allowlistes i
  butikkens `middleware.js`. Fail-closed uten `WC_WEBHOOK_SECRET`.
- Env: `INVENTORY_DATABASE_URL`, `INVENTORY_API_KEY` (kommaseparert liste tillatt), `WC_WEBHOOK_SECRET`,
  `WOOCOMMERCE_STORE_URL`, `WOOCOMMERCE_CONSUMER_KEY`, `WOOCOMMERCE_CONSUMER_SECRET` (aliaser fra v0.6.0:
  `WC_API_URL`, `WC_CONSUMER_KEY`, `WC_CONSUMER_SECRET`).
- **Språk i `api/` og `scripts/`: engelsk** (fra v0.6.0) — kommentarer, logg- og feiltekster. Unntak: `no`-ordboka i
  `errors.js` (norsk brukertekst) og API-verdier som `kind=salg`. Noen butikker (backend-handel) har English-only-regel.
- Avhengigheter i butikken: kun `pg` (allerede i begge internal-webs). Ingen zod.

## Konvensjoner i SQL

- Offentlige funksjoner tar/returnerer `jsonb`. Interne har `_`-prefiks og typede args.
- Feil: `inv._raise('<CODE>', 'tekst', '{detaljer}')` → `P0001`, message `CODE: tekst`,
  detail = json. Kodene og HTTP-mapping står i spec §6.0. Nye koder:
  `ALREADY_REVERSED` (409), `LANDED_COST_POSTED` (409, v0.12.0), `LOT_REQUIRED` (422), `ITEM_NOT_PURCHASABLE` (422, v0.17.0), `LOT_NOT_FOUND` (404),
  `LOT_CONFLICT` (409) (v0.13.0), `ATTACHMENT_TOO_LARGE` (413), `UNSUPPORTED_MEDIA_TYPE` (415) (v0.14.0).
- Alle skrivinger låser `inv.stock_balance` (item × location) `FOR UPDATE` før de leser
  beholdning — det er det som gjør `new_qty` trygt under samtidighet (T18).
- `inv.movement` er append-only (trigger). Kun kostfelter, `reversed_by`, `metadata`
  og én-gangs-setting av `on_hand_after` er tillatt.
- **Snapshot-fallgruve:** `STABLE`-funksjoner (f.eks. `_movement_json`) ser ikke rader
  skrevet i samme setning. Skriv først (`v_id := ...`), returner JSON i neste setning.
- **Aldri `x::uuid` på fritekst** (navn, koder, refs) — heller ikke bak `_is_uuid(x) and …`: SQL kortslutter ikke, og med
  Supabases `random_page_cost = 1.1` blir castet en BitmapOr-indeksbetingelse som evalueres først. Bruk `inv._to_uuid(x)`
  (null hvis ikke uuid). Test oppslag med `set enable_seqscan = off`.
- Migrasjoner er idempotente der det er praktisk og har header `-- inventory-ledger vX.Y.Z`.

## Woo-ordre i ledgeren (kort)

`inv.woo_order_sync.lines` holder per ordrelinje `ordered` (sist sett antall), `net` (netto trukket),
`refunded` og `seq`. Mål ved trekk-status: `net = ordered − refunded`. Første salg har
`ref_line = <line_id>`, påfølgende `<line_id>:<seq>`, returer `<line_id>:r<seq>`, refusjoner
`ref_type='woo_refund', ref_id=<refund_id>`. Restore-status returnerer `net`. Push-køen fylles av
trigger på `inv.movement`; workeren claimer rader i 2 min (`list_stock_push_due`).

## Kost endres etter salget (v0.12.0)

`movement.unit_cost/total_cost` på et salg er alltid gjeldende kost: dekket estimat (§3.5) og landed cost fordelt i
ettertid (§6.10) skrives tilbake, og hver endring logges i `inv.cogs_correction` (`reason`). Kode som endrer lagkost må
gjøre som `_apply_landed_delta`: lås alle saldoer for varen, oppdater lag **og** konsumrader, regn bevegelsene om med
samme avrunding som `_post_in`/`_post_out` (urundet sum → `total_cost` 2 des., `unit_cost` 4 des.), og oppdater
`stock_balance.value`. Margin leses fra `inv.v_sale_line_cost` — ikke legg `cogs_correction` oppå.

## Batch og utløpsdato (v0.13.0)

En batch er en egenskap ved FIFO-laget (`cost_layer.lot_id`), ikke en egen beholdning — det finnes ingen saldo per batch
å holde i takt; antall per batch er alltid `Σ qty_remaining` over lagene. Kode som lager nye lag fra gamle (overføring,
reversering, revaluering) må sende `source_layer_id` eller `lot_id` i lag-elementet til `_post_in`, ellers mister
enhetene batchen. Rekkefølgen i `_post_out` er ÉN `order by` (utgått-sist for salg, utløpsdato, `received_at`, `id`) —
endre den der, ikke i kallerne. `available` (det som pushes til Woo) trekker fra utgått; når noe annet enn en bevegelse
endrer tilgjengelighet (dato rettet, dagen som går), må varen legges i `stock_push_queue` (`update_lot`, `expire_lots`).
Datoer fra `inv` leses som tekst i `queries.js` (`::text`) — node-pg gjør ellers `date` om til lokal midnatt.

## Avvik fra spec (bevisste)

- `adjustment_line.revalue_out_movement_id` — ekstra kolonne for revaluering (to bevegelser per linje).
- `cost_layer.source_layer_id` — sporbarhet ved overføring/reversering.
- `inv.preview_adjustment(p)` — kjører `create_adjustment` i en subtransaksjon som rulles tilbake.
- `restore_statuses` inkluderer `failed`.
- `stock_push_queue.claimed_until` i stedet for `SKIP LOCKED` over HTTP-kall (claim holder på tvers av transaksjoner).
- Ukjent `inv_location` i ordre-meta faller tilbake til default-lokasjon i stedet for å feile.
- PO-nummer har 5 siffer (`PO-00001`); sett `inv.po_number_seq` ved installasjon.
