# Inventory Ledger — spesifikasjon v1

> Plug-and-play varelagermodul (FIFO) for alle nettbutikkene. Installeres som Postgres-schema `inv` i hver butikks Supabase + et tynt HTTP-API i hver butikks internal-web. All forretningslogikk ligger i Postgres-funksjoner, slik at API-laget er trivielt å kopiere og UI kan bygges fritt per butikk.
>
> Erstatter rollen Cin7/DEAR har i dag for Skarpekniver (lagermaster, PO, varemottak, stock adjustment, movements). Produktmaster er WooCommerce.

Status: **v0.17.0 implementert**. Nye deler er merket med versjonen de kom i (siste: status og matinformasjon på varen, §6.15). Opprinnelig dato: 2026-10-07. Eier: Alexander.

---

## 0. Beslutninger som ligger til grunn

| Spørsmål | Beslutning |
|---|---|
| Pakking | Schema `inv` + Postgres-funksjoner som SQL-migrasjoner i **samme Supabase som butikkens nettbutikk** (besluttet 2026-10-07; migrasjonene ligger i nettbutikk-repoet, API/UI i internal-web) — eller i butikkens interne Supabase (Skarpekniver fra 2027-01-01; da varesynk med `source=woo` og `mirror_stock_update=false`, se CLAUDE.md). HTTP-ruter som kopierbar pakke (Pages Router, samme mønster som `internal-web` og `bark-internal-web`). Ingen multi-tenant; `tenant_id` finnes ikke. |
| Kildekode | **Eget repo `inventory-ledger` er master.** All endring går via PR dit først; butikk-repoene puller versjonerte kopier inn (install-script + lock-fil) og redigerer aldri de kopierte filene lokalt. Se §11.2. |
| Lokasjoner | Flere lokasjoner støttes fra dag én (lager, butikk, …), men installasjonen seeder én default-lokasjon (`MAIN`) og alle API-kall kan utelate `location` — da brukes default. En butikk med én lokasjon skal aldri trenge å forholde seg til begrepet. |
| Lagermaster | **Ledgeren er master for beholdning.** Etter hver bevegelse pushes tilgjengelig antall til Woo `stock_quantity` (som Cin7 gjør i dag). |
| Produktmaster | **WooCommerce.** Varer (SKU, Woo product/variation-id, navn, manage_stock) synces inn i `inv.item`. Ledgeren oppretter aldri produkter i Woo. |
| Salgstidspunkt | Woo-ordre trekker lageret **ved ordre opprettet** (status `processing`/`on-hold`/`completed`). Ingen allokering/reservasjon i v1. Kansellering/refusjon legger varen tilbake. |
| Kostmetode | **FIFO** per (vare × lokasjon). Kostlag (cost layers) opprettes ved hver inngående bevegelse; utgående bevegelser konsumerer lag eldst-først og får eksakt COGS. |
| Basisvaluta | Én basisvaluta per installasjon (`inv.settings.base_currency`, NOK). PO kan være i JPY/EUR/USD; kost konverteres til basisvaluta ved varemottak og logges på mottakslinjen og bevegelsen. |
| Negativ beholdning | Tillatt for **salg** (Woo kan selge mer enn vi har — se `NEGATIV_LAGER_HANDOFF.md`). Ikke tillatt for justering ned, overføring, write-off. Negativ beholdning kostes estimert og korrigeres automatisk ved neste varemottak (§3.5). |

---

## 1. Kontekst — hva vi erstatter

Dagens Skarpekniver-rigg (`internal-web`):

| Funksjon i dag | Kode | Hva ledgeren overtar |
|---|---|---|
| Beholdning per SKU (`products.current_stock`, `average_cost`) synces daglig fra Cin7 `/product` + `/ref/productavailability` | `pages/api/cron/sync-products.js` | `inv.v_item_status` erstatter `current_stock`/`average_cost`. `products`-tabellen kan fortsatt eksistere, men lagerfeltene leses fra ledgeren. |
| Stock adjustment: hent OnHand fra Cin7, skriv ABSOLUTT ny verdi per lokasjon via `POST /stockadjustment`, samtidig `PUT stock_quantity` i Woo | `lib/stock-adjust.js` (`adjustStockForSend`, `applyStockDelta`, `zeroStock`) | `POST /api/inventory/adjustments` (delta eller `new_qty`). Woo-push skjer automatisk via outbox. |
| PO opprettes i Cin7 (`DearApi/Purchase`, Approach STOCK), varemottak via `/purchase/stock` | `lib/cin7.js > createPurchaseOrder`, `pages/api/cin7/stock-receive.js`, `lib/pending-po.js`, `lib/varemottak.js` | `inv.purchase_order` + `/receive`. `pending_po` (leverandørbekreftelse via token) og `goods_receipt_confirmations` beholdes som UI-flyt, men finaliserer mot ledgeren i stedet for Cin7. |
| Movements per SKU hentes med `GET /product?SKU=&IncludeMovements=true` (ikke paginerbart, 9 s for 3 400 rader, 5 min cache) | `lib/cin7-movements.js`, `pages/api/lager/movements.js` | `GET /api/inventory/movements` med filter og cursor-paginering, direkte fra DB. |
| Stock adjustment-liste (`/stockadjustmentlist` + detalj per TaskID, rate-limit 1 req/1,2 s) | `lib/cin7-stock-adjustments.js`, `pages/stock-adjustments` | `GET /api/inventory/adjustments`. |

Lærdommer fra Cin7 som er tatt inn i designet: beholdning er alltid avledet av transaksjoner (ingen «sett lager»-felt); Available = On Hand − Allocated (vi har Allocated = 0 i v1, men kolonnen finnes); On Order (autoriserte PO ikke mottatt) er en egen kolonne og inngår ikke i Available; FIFO-rekkefølge styres av mottaksdato, ikke autorisasjonsdato; ved justering OPP på vare med beholdning brukes eksisterende kost (vi bruker snittkost av det som ligger inne — Alexanders regel), ved justering NED konsumeres eksisterende lag; «Sale COGS Change»/«Purchase Cost Change» er regnskapsposteringer uten antall, som vi modellerer som `inv.cogs_correction` i stedet for å forurense bevegelsesloggen.

Produktspeilet i Supabase finnes allerede for Skarpekniver (`skarpekniverv3/supabase/migrations/20260422120000_initial_catalog.sql`: `public.products` med Woo-ID som PK, `public.product_variations`, webhook `app/api/webhooks/woo/route.ts`, reconciliation-cron). Bark har tilsvarende Woo→Supabase-rigg. Ledgeren **leser** fra dette speilet for å fylle `inv.item`, men er ikke avhengig av at speilet har en bestemt form (se §7.1).

---

## 2. Datamodell (schema `inv`)

Alle tabeller i schema `inv`. Alle `id` er `uuid default gen_random_uuid()` med mindre annet er sagt. Alle tabeller har `created_at timestamptz not null default now()`; tabeller som kan oppdateres har `updated_at` med `set_updated_at`-trigger. Antall er `numeric(14,3)` (heltall i praksis, men klar for kg/meter), enhetskost `numeric(14,4)`, beløp `numeric(14,2)`.

### 2.1 `inv.settings`
Key/value, én rad per nøkkel. Seedes ved installasjon.

| key | default | betydning |
|---|---|---|
| `base_currency` | `NOK` | Valuta for all kost i ledgeren. |
| `allow_negative_sale` | `true` | Om salg kan trekke beholdning under 0. |
| `negative_correct_to_zero` | `true` | v0.15.0: en bevegelse som ender under 0 får straks en motbevegelse til 0 og en åpen sak (§3.5b). `false` = gammel oppførsel (§3.5). |
| `woo_push_enabled` | `true` | Om outbox-worker skal pushe til Woo. |
| `woo_push_floor_zero` | `true` | Push `max(available, 0)` til Woo (Woo-negativt lager bare hvis `false`). |
| `po_number_prefix` | `PO-` | Prefix for PO-nummer. Sekvensen `inv.po_number_seq` settes per butikk (Skarpekniver fortsetter etter siste Cin7-nummer). |
| `deduct_statuses` | `processing,on-hold,completed` | Woo-statuser som trekker lager. |
| `restore_statuses` | `cancelled,refunded,trash` | Woo-statuser som legger tilbake. |

### 2.2 `inv.location`

| kolonne | type | merknad |
|---|---|---|
| id | uuid pk | |
| code | text unique not null | f.eks. `MAIN`, `BUTIKK` (upper, ingen mellomrom) |
| name | text not null | |
| is_default | bool | nøyaktig én rad (partial unique index `where is_default`) |
| sellable_online | bool default true | inngår i `available` som pushes til Woo |
| active | bool default true | |

Seed: `('MAIN','Hovedlager', is_default=true)`.

### 2.3 `inv.item` — varer (speil av Woo-produktmaster)

| kolonne | type | merknad |
|---|---|---|
| id | uuid pk | intern id; alle bevegelser peker hit |
| sku | text not null | unique index på `upper(btrim(sku))` |
| woo_product_id | bigint | Woo product id (parent ved variasjon) |
| woo_variation_id | bigint | null for simple |
| name | text | |
| track_stock | bool default true | = Woo `manage_stock`. `false` → aldri push, bevegelser tillatt men flagges |
| active | bool default true | Woo status `publish`/`private`; `false` ved sletting |
| reorder_point | numeric | valgfritt (tilsvarer Cin7 `MinimumBeforeReorder`) |
| reorder_qty | numeric | |
| attributes | jsonb default '{}' | fri (brand, kategori, …) for UI-filtre |
| attributes_ops | jsonb default '{}' | v0.16.0: intern lekeplass for drift, §6.14. Synken rører den aldri |
| status | text default `active` | v0.17.0: `active`, `do_not_purchase`, `deprecated`, §6.15 |
| ingredients, allergens, storage_advice | text, text[], text | v0.17.0: matinformasjon, §6.15 |
| attributes_store | jsonb default '{}' | v0.16.0: butikkspesifikke data fra Woo. Skrives bare av synken |
| brand, image_url, images, permalink, categories, tags, short_description, description, regular_price, sale_price, sale_from, sale_to, tax_class, weight, store_type, store_status | | v0.16.0: produktdata fra Woo, §6.14 |
| lot_tracked | bool default false | v0.13.0: `true` = alt som kommer inn må oppgi batch/utløpsdato (§6.11). Eies av ledgeren |
| synced_at | timestamptz | |

Unique `(woo_product_id, woo_variation_id) nulls not distinct`. Et variabelt Woo-produkt er **ikke** en item — hver variasjon er en item. Bundles/`bundle_components` i v3 er utenfor v1 (komponentene er egne items; selve bundle-SKU-en registreres med `track_stock=false`).

### 2.4 `inv.movement` — selve ledgeren (append-only)

| kolonne | type | merknad |
|---|---|---|
| id | bigserial pk | kronologisk, brukes som cursor |
| item_id | uuid fk | |
| location_id | uuid fk | |
| type | `inv.movement_type` | se §4 |
| qty | numeric(14,3) not null, `<> 0` | **signert**. Inn > 0, ut < 0. Check-constraint på fortegn per type. |
| unit_cost | numeric(14,4) | inn: kost per enhet i basisvaluta. ut: vektet COGS per enhet (avledet av konsumerte lag) |
| total_cost | numeric(14,2) | `abs(qty) × unit_cost` (for ut: Σ konsum) |
| cost_estimated | bool default false | `true` når deler av uttaket gikk under 0 og kostes estimert (§3.5) |
| cost_source | text | `manual` / `po_line` / `on_hand_avg` / `on_hand_avg_all` / `last_purchase` / `last_known` / `fifo` / `transfer` / `reversal` / `unknown` |
| on_hand_after | numeric | beholdning på lokasjonen rett etter bevegelsen (snapshot, gjør movements-lista lesbar uten utregning) |
| ref_type | text | `woo_order`, `woo_refund`, `purchase_order`, `goods_receipt`, `adjustment`, `transfer`, `manual_sale`, `opening_balance`, `reversal` |
| ref_id | text | f.eks. Woo order id, `inv.goods_receipt.id` |
| ref_line | text | linje-id innenfor ref (Woo line_item id, receipt_line id) |
| reference | text | menneskelesbar (PO-nummer, ordrenummer) |
| note | text | |
| created_by | text | brukernavn/e-post eller `system:woo-webhook` |
| occurred_at | timestamptz not null default now() | forretningstidspunkt (mottaksdato o.l.) |
| reversal_of | bigint fk inv.movement | satt på reverserings-bevegelsen |
| reversed_by | bigint fk inv.movement | satt på originalen når den er reversert |
| metadata | jsonb default '{}' | fri |

Indekser: `(item_id, occurred_at desc, id desc)`, `(location_id, id desc)`, `(type, id desc)`, `(ref_type, ref_id)`, og **unique `(ref_type, ref_id, ref_line) where ref_type is not null`** — dette er idempotensnøkkelen for webhooks og retry.

Rader i `inv.movement` **oppdateres aldri** med unntak av kostfeltene (`unit_cost`, `total_cost`, `cost_estimated`, `cost_source`) når estimert kost blir dekket (§3.5), og `reversed_by`. Ingen DELETE. Håndheves med trigger som avviser andre UPDATE/DELETE.

### 2.5 `inv.cost_layer` — FIFO-lag

| kolonne | type | merknad |
|---|---|---|
| id | bigserial pk | |
| item_id, location_id | fk | |
| movement_id | bigint fk | inngående bevegelsen som skapte laget |
| qty_in | numeric | opprinnelig antall |
| qty_remaining | numeric check `>= 0` | |
| unit_cost | numeric(14,4) not null | basisvaluta |
| received_at | timestamptz not null | **FIFO-nøkkel**. Ved overføring beholdes opprinnelig `received_at` (laget beholder plassen i køen). |

Index `(item_id, location_id, received_at, id) where qty_remaining > 0`.

### 2.6 `inv.layer_consumption` — hvilke lag et uttak brukte

| kolonne | type | merknad |
|---|---|---|
| id | bigserial pk | |
| movement_id | bigint fk not null | det utgående uttaket |
| layer_id | bigint fk null | `null` = udekket (beholdning gikk under 0) |
| qty | numeric not null | positiv |
| unit_cost | numeric(14,4) not null | lagets kost, eller estimat når `layer_id is null` |
| estimated | bool default false | |
| covered_by_movement_id | bigint fk null | inngående bevegelse som senere dekket et udekket konsum |

Dette gir eksakt COGS per salgslinje og er grunnlaget for COGS-rapport.

### 2.7 `inv.cogs_correction`
Når et estimert konsum dekkes av et faktisk lag, logges differansen her (tilsvarer Cin7 «Sale COGS Change»): `movement_id` (salget), `covered_by_movement_id` (mottaket), `qty`, `estimated_unit_cost`, `actual_unit_cost`, `delta_cost`, `created_at`.

Fra v0.12.0 logges også kostendring fra landed cost fordelt etter salget (§6.10): `reason` (`cover` — standard, som over | `landed_cost` | `landed_cost_reversal`) og `landed_cost_id`. `covered_by_movement_id` er da mottaksbevegelsen kosten kom fra, `estimated_unit_cost`/`actual_unit_cost` er kost før/etter.

### 2.8 `inv.stock_balance` — cache + låserad

`(item_id, location_id) pk`, `on_hand numeric default 0`, `value numeric default 0` (= Σ `qty_remaining × unit_cost` over lag), `updated_at`. Oppdateres i samme transaksjon som bevegelsen. Raden låses `FOR UPDATE` i alle skrivefunksjoner — dette serialiserer skriving per (vare × lokasjon) og gjør `new_qty`-justeringer trygge under samtidighet. Kan alltid gjenoppbygges fra `inv.movement`/`inv.cost_layer` (`inv.rebuild_balances()`).

### 2.9 Innkjøp

`inv.purchase_order`

| kolonne | type | merknad |
|---|---|---|
| id | uuid pk | |
| number | text unique | `PO-01401` fra `inv.po_number_seq` + prefix |
| status | `inv.po_status` | `draft` → `sent` → `partially_received` → `received` → `closed`; `cancelled` fra draft/sent |
| supplier_name | text not null | |
| supplier_id | text | fri referanse (Cin7-guid, Tripletex-id, …) |
| supplier_ref | text | leverandørens ordrenr |
| currency | text default base | `JPY`, `EUR`, … |
| fx_rate | numeric(14,6) default 1 | 1 enhet `currency` = `fx_rate` basisvaluta. Låses ved `sent`; kan overstyres per mottak. |
| location_id | uuid fk | default-lokasjon for mottak |
| order_date, expected_at | date | |
| note | text | |
| created_by | text | |
| sent_at, received_at, cancelled_at, closed_at | timestamptz | |
| metadata | jsonb | f.eks. `pending_po_id`, Slack-ts |

`inv.purchase_order_line`

| kolonne | type | merknad |
|---|---|---|
| id | uuid pk | |
| po_id | fk | |
| position | int | |
| item_id | uuid fk | |
| sku | text | denormalisert for lesbarhet |
| qty_ordered | numeric not null `> 0` | |
| qty_received | numeric default 0 | vedlikeholdes av `receive_purchase_order` |
| unit_cost | numeric(14,4) not null | i PO-valuta |
| landed_cost_per_unit | numeric(14,4) default 0 | basisvaluta (frakt/toll fordelt), valgfritt |
| note | text | |

Unique `(po_id, item_id)`. Linjer kan endres fritt i `draft`; i `sent` kan `qty_ordered`/`unit_cost` endres til første mottak (logges i `metadata.history`).

`inv.goods_receipt`: `id`, `number` (`GR-000123`), `po_id`, `location_id`, `received_at`, `received_by`, `fx_rate` (brukt), `note`, `status` (`completed`/`reversed`).

`inv.goods_receipt_line`: `id`, `receipt_id`, `po_line_id`, `item_id`, `qty`, `unit_cost` (PO-valuta, kan avvike fra PO-linjen — **dette er «pris logges på den linjen»**), `landed_cost_per_unit`, `unit_cost_base` (= `round(unit_cost × fx_rate + landed_cost_per_unit, 4)`), `movement_id`.

### 2.10 Justering, overføring

`inv.adjustment`: `id`, `number` (`ADJ-000123`), `location_id`, `reason` (fri tekst; UI tilbyr standardvalg: `telling`, `knust`, `svinn`, `ettersending`, `bytte`, `funnet`, `revaluering`, `annet`), `note`, `created_by`, `status` (`completed`/`reversed`).

`inv.adjustment_line`: `id`, `adjustment_id`, `item_id`, `qty_before`, `qty_delta` (signert), `qty_after`, `unit_cost` (brukt), `cost_source`, `movement_id`, `note`.

`inv.transfer`: `id`, `number` (`TR-000123`), `from_location_id`, `to_location_id`, `note`, `created_by`, `status` (`completed`/`reversed`).
`inv.transfer_line`: `id`, `transfer_id`, `item_id`, `qty`, `out_movement_id`, `in_movement_id`.

### 2.11 Woo-integrasjon

`inv.woo_order_sync`

| kolonne | merknad |
|---|---|
| woo_order_id bigint pk | |
| woo_status text | sist sett |
| stock_state text | `none` / `deducted` / `restored` |
| lines jsonb | snapshot `[{line_id, sku, item_id, qty}]` av hva som er trukket |
| refunds jsonb | `[refund_id, …]` behandlet |
| last_payload jsonb | siste webhook-payload (feilsøking) |
| processed_at, updated_at | |

`inv.stock_push_queue` (outbox): `item_id pk`, `requested_at`, `last_pushed_qty`, `last_pushed_at`, `attempts int default 0`, `last_error text`, `next_attempt_at`. Trigger `after insert on inv.movement` upserter `requested_at = now()`.

`inv.woo_webhook_log`: `id`, `topic`, `resource_id`, `received_at`, `result` (`applied`/`ignored`/`error`), `message`. 30 dagers retensjon.

### 2.12 Views (lesemodell)

`inv.v_stock_by_location` — én rad per (item × location) med `sku`, `location_code`, `on_hand`, `value`, `avg_cost` (= value/on_hand, null ved ≤ 0), `last_movement_at`.

`inv.v_item_status` — én rad per item:

| kolonne | definisjon |
|---|---|
| on_hand | Σ on_hand alle lokasjoner |
| on_hand_sellable | Σ on_hand der `location.sellable_online` |
| allocated | `0` i v1 (kolonne finnes) |
| available | `on_hand_sellable − allocated` |
| on_order | Σ (`qty_ordered − qty_received`) for PO i status `sent`/`partially_received` |
| next_delivery | min `expected_at` for samme PO-er |
| stock_value | Σ value |
| avg_cost | stock_value / on_hand (null ved ≤ 0) |
| last_purchase_cost, last_purchase_at | fra siste `purchase_receipt`-bevegelse (unit_cost i basisvaluta) |
| last_movement_at | |
| negative | `on_hand < 0` |
| below_reorder | `on_hand ≤ reorder_point` |
| locations | jsonb `[{code, on_hand, value}]` |

`inv.v_movement` — `inv.movement` joinet med sku, item-navn, location_code, reversert-flagg; dette er det `GET /movements` leser.

`inv.v_open_consumption` — udekkede konsum (negativ beholdning) per item/location, for varsling.

`inv.v_sale_line_cost`, `inv.v_sale_cost_source`, `inv.v_sale_movement`, `inv.v_consumption_source` (v0.12.0) — kost per solgt ordrelinje og sporing tilbake til innkjøpet, se §6.9.

---

## 3. Kostlogikk

### 3.1 Inngående bevegelse → nytt lag
`purchase_receipt`, `adjustment_in`, `sale_return`, `transfer_in`, `opening_balance`, `reversal` (av uttak) oppretter alltid ett `cost_layer` med `qty_in = qty`, `unit_cost` i basisvaluta og `received_at` = bevegelsens `occurred_at` (unntak: `transfer_in` og `reversal` arver opprinnelig `received_at`, se 3.6/3.7). Deretter kjøres dekking av udekkede konsum (3.5). `stock_balance.on_hand += qty`, `value += qty × unit_cost`.

### 3.2 Utgående bevegelse → FIFO-konsum
`sale`, `adjustment_out`, `transfer_out`, `write_off`, `reversal` (av inngang):

1. Lås `stock_balance`-raden.
2. Hent lag med `qty_remaining > 0` for (item, location) `ORDER BY received_at, id` `FOR UPDATE`.
3. Konsumér eldst-først; skriv én `layer_consumption`-rad per lag berørt; `qty_remaining -= tatt`.
4. Hvis rest > 0 etter at alle lag er tomme: hvis negativt lager ikke er tillatt for typen → `INSUFFICIENT_STOCK` (hele transaksjonen rulles tilbake). Ellers: estimert konsum (3.5).
5. `movement.total_cost = Σ consumption.qty × unit_cost`, `unit_cost = total_cost / |qty|`, `cost_source = 'fifo'` (eller `cost_estimated = true`).
6. `balance.on_hand -= |qty|`, `balance.value -= Σ (dekket konsum)`.

### 3.3 Stock adjustment — kostregel (Alexanders regel)
For hver linje: `delta` oppgis direkte, eller `new_qty` → `delta = new_qty − on_hand` beregnet **etter** at raden er låst. `delta = 0` → linjen lagres med `movement_id = null` (ingen bevegelse). `new_qty < 0` → `VALIDATION`.

`delta > 0` (adjustment_in), enhetskost velges i denne rekkefølgen og `cost_source` settes deretter:

1. `unit_cost` oppgitt på linja → `manual`
2. Vare har beholdning > 0 på **denne lokasjonen** → vektet snitt av lagene: `Σ(qty_remaining × unit_cost) / Σ qty_remaining` → `on_hand_avg`
3. Vare har beholdning > 0 på **noen** lokasjon → samme snitt over alle lokasjoner → `on_hand_avg_all`
4. Siste `purchase_receipt`-bevegelse for varen (uansett lokasjon) → `last_purchase`
5. Siste inngående bevegelse med kost (uansett type) → `last_known`
6. Ellers → feil `COST_REQUIRED` (UI må be om pris).

`delta < 0` (adjustment_out): FIFO-konsum, negativt lager ikke tillatt → `INSUFFICIENT_STOCK` hvis `|delta| > on_hand`.

**Revaluering** (endre kost på det som ligger inne) gjøres som i Cin7: justering ned til 0 + justering opp med `unit_cost`. UI kan tilby det som ett valg («Revaluer»), funksjonen `create_adjustment` støtter `revalue_to_unit_cost` på linja som sukker for nettopp dette (to bevegelser, samme adjustment).

### 3.4 Varemottak — kost
`unit_cost_base = round(unit_cost × fx_rate + landed_cost_per_unit, 4)` der `unit_cost` er mottakslinjens pris i PO-valuta (default = PO-linjens pris, kan overstyres), `fx_rate` = mottakets kurs (default PO-ens), `landed_cost_per_unit` default 0. Laget får `received_at = goods_receipt.received_at` (mottaksdato, ikke tidspunktet noen trykket på knappen — kan settes tilbake i tid).

Landed cost som fordeles **etter** mottak (fraktfaktura kommer uker senere) bokføres som eget dokument fra v0.12.0 — se §6.10: `unit_cost` oppdateres på gjenværende lag, og det som allerede er solgt får `cogs_correction`.

### 3.5 Negativ beholdning og estimert kost
Når et salg tar beholdningen under 0 (eller den allerede er under 0):

- Resten kostes estimert i denne rekkefølgen: vektet snitt av lag som fantes rett før uttaket → `last_purchase` → `last_known` → 0 med `cost_source='unknown'`. `layer_consumption` får `layer_id = null, estimated = true`; `movement.cost_estimated = true`.
- Ved neste **inngående** bevegelse på samme (item, location) dekkes udekkede konsum eldst-først (`layer_consumption where layer_id is null and covered_by_movement_id is null order by id`): raden får `layer_id` = det nye laget, `unit_cost` = lagets kost, `estimated=false`, `covered_by_movement_id` = mottaksbevegelsen; laget får `qty_remaining -= dekket`. Delvis dekking splitter konsum-raden i dekket + udekket. Deretter rekalkuleres `unit_cost`/`total_cost` på det opprinnelige salget, `cost_estimated = false` når alt er dekket, og differansen logges i `inv.cogs_correction`.
- `stock_balance.value` teller bare faktiske lag (udekket konsum bidrar ikke med negativ verdi). `on_hand` kan være negativ.
- `inv.v_open_consumption` lister alt udekket; Slack-varsel i `#lager` er UI-/cron-ansvar, ikke ledgerens.

### 3.5b Korreksjon til 0 — lageret blir aldri stående i minus (v0.15.0, migrasjon 0103)
Med `negative_correct_to_zero = true` (standard) gjelder dette i stedet for «negativ til neste mottak» i 3.5:

1. **Motbevegelse.** Når en utgående bevegelse (i praksis salg) ender med `on_hand < 0`, bokfører `_post_out` straks en `adjustment_in` på nøyaktig det som mangler, med `ref_type = 'zero_correction'`, `reference = 'Correction to 0 · <salgets referanse>'` og estimert kost etter 3.5-rekkefølgen. Laget dekker det udekkede konsumet med en gang, så salget er ferdig kostet (`cost_estimated = false`), `v_open_consumption` er tom og `on_hand = 0`. Salgets egen `on_hand_after` viser minustallet; motbevegelsen viser 0.
2. **Sak til et menneske.** `inv.zero_correction` får en rad med `status = 'open'`: vare, lokasjon, utløsende bevegelse, `on_hand_before`, `qty` (det som manglet). HTTP-laget varsler Slack (`api/lib/inventory/alerts.js`) én gang per sak og spør: er hylla tom, eller ligger det varer der?
3. **Svar** (`resolve_zero_correction`, `POST /zero-corrections/:id/resolve`): `confirm` = korreksjonen stemmer, ingenting bokføres; `count` + `counted_qty` = det som ligger på hylla nå → lageret settes til det med en vanlig justering (`new_qty`). Ett svar lukker alle åpne saker for samme vare og lokasjon.
4. **Mottak** legger seg i sin helhet på lager — ingenting forsvinner inn i gamle salg.
5. **Salget tas tilbake uten at varer kommer inn** (Woo-ordren kanselleres eller linja reduseres, eller bevegelsen reverseres): enhetene fantes aldri, så `_post_in` tar dem ut igjen (`adjustment_out`, `ref_type = 'zero_correction'`, `ref_line = 'undo:<bevegelse>'`) — maks det som ble korrigert. En kansellert ordre lager dermed ikke lager. Er alt tatt tilbake mens saken er åpen, settes den til `cancelled`. **Ikke** ved refusjon med tilbakeføring (`woo_refund`) eller manuell retur: det er ekte varer. **Ikke** etter `count`: da er tellingen sannheten.

Gjelder ikke lot-uttak (et navngitt lot kan aldri gå i minus) og ikke reverseringer. Forhåndssalg av varer som ikke er mottatt er bevisst ikke støttet her — det får i så fall en egen rutine.

### 3.6 Overføring mellom lokasjoner
`transfer_out` konsumerer FIFO på fra-lokasjonen (negativt ikke tillatt). For **hvert konsumerte lag** opprettes et nytt lag på til-lokasjonen med samme `unit_cost` og **samme `received_at`** (varen beholder sin plass i FIFO-køen, jf. Cin7-innstillingen «Update Stock Received Date with Transfer Completion Date» = av). `transfer_in`-bevegelsen får `unit_cost` = vektet snitt, `metadata.layers = [{from_layer_id, qty, unit_cost, received_at}]`. Begge bevegelser i én transaksjon.

### 3.7 Reversering
`inv.reverse_movement(movement_id, by, note)`:

- Original er **utgående** (salg, justering ned, …): ny bevegelse type `reversal`, `qty = +|qty|`, lag gjenopprettes per `layer_consumption`-rad med samme `unit_cost` og opprinnelig lags `received_at` (udekket konsum gjenopprettes ikke — det bare fjernes). `cost_source='reversal'`.
- Original er **inngående**: `reversal` med `qty = −qty`, konsumerer **spesifikt dette laget**. Hvis `qty_remaining < qty_in` (noe er solgt) → `409 LAYER_CONSUMED`; UI må i stedet lage en justering.
- Original får `reversed_by`; reverseringen `reversal_of`. En reversering kan ikke reverseres (reverser i stedet ikke, lag ny bevegelse).
- Dokumentnivå: `reverse_adjustment(id)`, `reverse_goods_receipt(id)` (reverserer alle linjer, dekrementerer `po_line.qty_received`, re-evaluerer PO-status), `reverse_transfer(id)`. Alle feiler atomisk hvis én linje ikke kan reverseres.

### 3.8 Retur fra kunde (`sale_return`)
Inngående lag med kost = vektet COGS fra den opprinnelige salgsbevegelsen når den finnes (oppslag på `ref_type='woo_order', ref_id, ref_line`), ellers kostregel 2–6 fra 3.3. `received_at = now()`. Varer som ikke skal tilbake på lager (ødelagt) registreres som retur + `write_off`, eller ikke i det hele tatt — det er UI-ets valg.

---

## 4. Bevegelsestyper (`inv.movement_type`)

| type | fortegn | lag | ref_type | opprettes av |
|---|---|---|---|---|
| `opening_balance` | + | nytt | `opening_balance` | installasjon/import |
| `purchase_receipt` | + | nytt | `goods_receipt` | `receive_purchase_order` |
| `sale` | − | FIFO (negativt ok) | `woo_order` / `manual_sale` | `apply_woo_order`, `record_sale` |
| `sale_return` | + | nytt | `woo_refund` / `woo_order` / `manual_sale` | `apply_woo_order`, `record_sale_return` |
| `adjustment_in` | + | nytt | `adjustment` | `create_adjustment` |
| `adjustment_out` | − | FIFO | `adjustment` | `create_adjustment` |
| `write_off` | − | FIFO | `adjustment` | `create_adjustment` med `write_off: true` (samme dokument, egen type for rapportering) |
| `transfer_out` | − | FIFO | `transfer` | `create_transfer` |
| `transfer_in` | + | nytt (arver received_at) | `transfer` | `create_transfer` |
| `reversal` | ± | se 3.7 | `reversal` | `reverse_*` |

Check-constraint: `(type in ('sale','adjustment_out','write_off','transfer_out') and qty < 0) or (type in ('opening_balance','purchase_receipt','sale_return','adjustment_in','transfer_in') and qty > 0) or type = 'reversal'`.

Grovkategori for UI (som `movementKind()` i `lib/cin7-movements.js`): `innkjop` (purchase_receipt, opening_balance), `salg` (sale, sale_return), `justering` (adjustment_*, write_off), `flytting` (transfer_*), `reversering`.

---

## 5. Postgres-funksjoner (RPC-laget)

All skriving går gjennom disse. De er `security definer`, kjører i én transaksjon, låser `stock_balance` og kaster `raise exception using errcode = 'P0001', message = '<CODE>: <tekst>', detail = '<json>'`. HTTP-laget mapper `CODE` til status (§6.0). Input/output er `jsonb` slik at kontrakten er identisk uansett om kallet kommer fra `pg` i Next.js, fra `supabase.rpc()` (PostgREST) eller fra `psql`.

Felles: `sku` matches case-insensitivt og trimmet; `location` er `code` (utelatt → default); `by` er fri tekst; `occurred_at` default `now()`.

### 5.1 Varer
```
inv.upsert_item(p jsonb) → inv.item (jsonb)
  p: { sku, woo_product_id?, woo_variation_id?, name?, track_stock?, active?, reorder_point?, reorder_qty?, attributes?, attributes_ops? }
  Matcher på (woo_product_id, woo_variation_id) først, deretter sku. SKU-bytte på samme Woo-id oppdaterer sku (historikk følger item_id).
inv.upsert_items_from_catalog() → { upserted int, deactivated int }
  Leser public.products (+ public.product_variations hvis finnes) — adapter per butikk, se §7.1.
```

### 5.2 Kjernen
```
inv.post_movement(p jsonb) → movement (jsonb)
  p: { sku, location?, type, qty (signert), unit_cost? (kun inngående), cost_source?,
       ref_type?, ref_id?, ref_line?, reference?, note?, by?, occurred_at?, metadata?,
       allow_negative? (default fra type/settings), on_conflict? ('return_existing' | 'error', default 'return_existing') }
  Idempotent på (ref_type, ref_id, ref_line). Returnerer { ...movement, consumptions:[...], layer_id?, existing: bool }.
  Dette er «rå» API-et; dokumentfunksjonene under bruker det.
```

### 5.3 Innkjøp
```
inv.create_purchase_order(p jsonb) → po (jsonb, med lines)
  p: { supplier_name, supplier_id?, supplier_ref?, currency?, fx_rate?, location?, order_date?, expected_at?, note?, by?, metadata?,
       lines: [{ sku, qty, unit_cost, landed_cost_per_unit?, note? }] }
inv.update_purchase_order(po_id uuid, p jsonb) → po
  Header-felter + full erstatning av lines (kun draft/sent uten mottak; ellers PO_LOCKED).
inv.set_purchase_order_status(po_id, status text, by text) → po
  Lovlige overganger: draft→sent, draft→cancelled, sent→cancelled (kun uten mottak), partially_received→closed (rest avbestilles; on_order faller), received→closed. Alt annet → PO_STATUS_INVALID.
inv.receive_purchase_order(po_id uuid, p jsonb) → goods_receipt (jsonb, med lines + movements)
  p: { location?, received_at?, by, fx_rate?, note?, allow_over_receipt? (default false),
       lines: [{ po_line_id | sku, qty, unit_cost?, landed_cost_per_unit?, note? }] }
  Krav: status in (sent, partially_received). qty > rest og !allow_over_receipt → OVER_RECEIPT.
  Per linje: goods_receipt_line + post_movement(purchase_receipt, ref_type='goods_receipt', ref_id=receipt.id, ref_line=line.id, reference=po.number).
  Oppdaterer qty_received og PO-status (received når alle linjer qty_received ≥ qty_ordered, ellers partially_received).
inv.reverse_goods_receipt(receipt_id, by, note) → goods_receipt
```

### 5.4 Justering, overføring, salg
```
inv.create_adjustment(p jsonb) → adjustment (jsonb, med lines + movements)
  p: { location?, reason, note?, by, occurred_at?, write_off? (default false),
       lines: [{ sku, delta? | new_qty?, unit_cost?, revalue_to_unit_cost?, note? }] }
  Nøyaktig én av delta/new_qty per linje. Kostregel §3.3. Hele dokumentet er én transaksjon.
inv.reverse_adjustment(adjustment_id, by, note) → adjustment

inv.create_transfer(p jsonb) → transfer
  p: { from_location, to_location, note?, by, occurred_at?, lines: [{ sku, qty }] }
inv.reverse_transfer(transfer_id, by, note) → transfer

inv.record_sale(p jsonb) → { movements: [...] }
  p: { ref_type (default 'manual_sale'), ref_id, reference?, location?, by, occurred_at?, note?,
       lines: [{ sku, qty, ref_line? }] }
  For B2B (Laks & Vilt), kassesalg uten Woo, o.l. Idempotent per (ref_type, ref_id, ref_line).
inv.record_sale_return(p jsonb) → { movements }
  Samme form; kost per §3.8. original_ref_type/original_ref_id kan oppgis for kostoppslag.

inv.reverse_movement(movement_id bigint, by text, note text) → movement
```

### 5.5 Woo
```
inv.apply_woo_order(order jsonb, source text) → { order_id, action: 'deducted'|'restored'|'adjusted'|'ignored', movements:[...], unmatched_skus:[...] }
  Tar hele Woo-ordre-payloaden (REST v3-form). Logikk i §7.2. Ren Postgres — ingen nettverk.
inv.apply_woo_refund(order_id bigint, refund jsonb) → { action, movements }
inv.list_stock_push_due(limit int) → [{ item_id, sku, woo_product_id, woo_variation_id, qty_to_push }]
  qty_to_push = available (floor til int; max(0, …) hvis woo_push_floor_zero). Bare items med track_stock og aktiv Woo-id.
inv.mark_stock_pushed(item_id, qty, ok bool, error text)
```

### 5.6 Vedlikehold
```
inv.rebuild_balances() → { rows int }          -- fra cost_layer/layer_consumption; kun ved mistanke om drift
inv.verify_integrity() → jsonb                 -- Σ movement.qty = balance.on_hand per item/loc; Σ layer.qty_remaining = max(on_hand,0); udekket konsum = max(−on_hand,0)
```

---

## 6. HTTP-API (Next.js Pages Router, `pages/api/inventory/*`)

Tynt lag: valider input (zod), kall RPC via `pg`, returnér JSON. Ingen forretningslogikk her, med to unntak: **Woo-push-worker** (trenger Woo-credentials) og **Woo-webhook** (HMAC-verifisering + ev. henting av refund-detaljer fra Woo REST).

### 6.0 Konvensjoner

- **Auth:** alle ruter krever enten `Authorization: Bearer $INVENTORY_API_KEY` (agenter, andre systemer, v3-proxyer) eller gyldig NextAuth-session (UI) — samme mønster som `lib/api-auth.js > requireSecretOrSession` i internal-web. Webhooks verifiseres med `X-WC-Webhook-Signature` (HMAC-SHA256 over rå body med `WC_WEBHOOK_SECRET`, fail-closed) og er allowlistet i `middleware.js`.
- **Base path:** `/api/inventory`. Alle svar `application/json`. Tidspunkt ISO-8601 med sone. Antall/kost som tall.
- **Feil:** `{ "error": { "code": "INSUFFICIENT_STOCK", "message": "…", "details": {…} } }`.

| code | HTTP |
|---|---|
| `VALIDATION` | 400 |
| `UNAUTHORIZED` | 401 |
| `ITEM_NOT_FOUND`, `LOCATION_NOT_FOUND`, `PO_NOT_FOUND`, `NOT_FOUND`, `LOT_NOT_FOUND` (v0.13.0) | 404 |
| `ATTACHMENT_TOO_LARGE` (v0.14.0) | 413 |
| `UNSUPPORTED_MEDIA_TYPE` (v0.14.0) | 415 |
| `DUPLICATE_REF` (kun når `on_conflict=error`) | 409 |
| `LAYER_CONSUMED`, `PO_LOCKED`, `ALREADY_REVERSED`, `LANDED_COST_POSTED` (v0.12.0), `LOT_CONFLICT` (v0.13.0) | 409 |
| `INSUFFICIENT_STOCK`, `COST_REQUIRED`, `OVER_RECEIPT`, `PO_STATUS_INVALID`, `LOT_REQUIRED` (v0.13.0), `ITEM_NOT_PURCHASABLE` (v0.17.0) | 422 |
| annet | 500 |

- **Idempotens:** skrivende kall støtter `Idempotency-Key`-header; nøkkelen lagres i `inv.idempotency_key (key pk, response jsonb, created_at)` i 24 t og samme svar returneres ved retry. Webhooks/salg er i tillegg idempotente på `(ref_type, ref_id, ref_line)`.
- **Paginering:** `limit` (default 100, maks 500) + `cursor` (opak, = siste `id`). Svar: `{ data: [...], next_cursor: "…" | null, total?: n }` (`total` bare når `count=1`).
- **Eksport:** liste- og rapport-endepunkter støtter `format=csv|xlsx|pdf` — én felles standard, se §6.0.1.
- **Skriv-etter-skriv:** etter vellykket skrivende kall trigges push-worker asynkront (`fetch` til egen `/sync/push-stock` uten å vente), slik at Woo oppdateres innen sekunder uten å vente på cron.

### 6.0.1 Nedlasting — én standard for CSV, Excel og PDF (v0.11.0)
Modulen eier hvordan data lastes ned. Butikkene og nye endepunkter bygger **aldri** egen CSV/Excel/PDF-kode.

| format | for | innhold |
|---|---|---|
| `csv` | maskiner, agenter, import | header = feltnøkler (`sku;name;qty;…`), rå verdier, `;`, desimalkomma, UTF-8 BOM. Uendret siden v0.3 — scripts som leser CSV brekker ikke. |
| `xlsx` | folk, regnskap | tittel + filterlinjer + «Generert … av …» øverst, overskrift med autofilter og frosne ruter, ekte tall og datoer med tallformat, summeringsrad, A4 tilpasset bredden ved utskrift. |
| `pdf` | folk, arkiv, revisor | A4 (liggende når tabellen er bred), tittel + filterlinjer, kolonneoverskrift på hver side, sebrarader, summeringsrad, «Side n av N» og generert-tidspunkt i bunntekst. |

Regler:
1. Ruten gjør bare `const fmt = exportFormat(query)` → hent **hele** utvalget (`all: Boolean(fmt)`) → `sendExport(res, fmt, report, ctx)`
   (`api/lib/inventory/export.js`). `format=excel` er alias for `xlsx`; ukjent format = 400 `VALIDATION`.
2. Kolonner hentes fra standardkolonnene med `cols(['sku','name','qty','value', …])`. Samme nøkkel har samme etikett, type
   (`text|code|int|qty|nok|cost|date|datetime|bool|json`), justering og summering overalt. Trengs en ny kolonne som kan gå
   igjen → legg den i `STD` i `export.js`; engangskolonner kan overstyres inline (`{ key, nb, en, type, total }`).
3. `report` = `{ name (filnavn), title {nb,en}, meta [[etikett, verdi]] (aktive filtre; tomme hoppes over), columns,
   rows, csvColumns? (behold eksisterende CSV-rekkefølge), totals?: false, sheet? }`.
4. Språk på etiketter: `?lang=nb|en`, ellers `inventoryConfig.exportLanguage` (butikkens `config.js`), ellers `nb`.
   Tall i PDF: `1 234,56`; tidspunkt i `Europe/Oslo`. Beløp er NOK og står i kolonneetiketten («Verdi (NOK)»).
5. Ingen nye avhengigheter: XLSX (`xlsx.js`) og PDF (`pdf.js`, standardfontene Helvetica med WinAnsi — dekker æøå)
   skrives av modulen selv. Butikkene trenger fortsatt bare `pg`.
6. UI: nedlastingsknapper bygges med `exportUrl(path, params, format)` og `EXPORT_FORMATS` fra `lib/inventory/client.js`
   (Excel, PDF, CSV i den rekkefølgen), med de samme filtrene som skjermen viser.
7. Testen `api/tests/export.test.js` sjekker at hvert nedlastbare endepunkt leverer alle tre formatene, og feiler hvis en
   rute skriver CSV/PDF selv.

Nedlastbare i v0.11.0: `/stock`, `/valuation`, `/movements`, `/items/:sku/movements`, `/suppliers/:s/items`,
`/suppliers/:s/movements`, `/reports/cogs`, `/reports/stock-as-of`, `/month-close/:period`.

### 6.1 Varer og status
```
GET  /items?q=&active=&track_stock=&limit=&cursor=
GET  /items/:sku                              → item + status (= én rad fra v_item_status) + locations[]
POST /items/sync                              → upsert_items_from_catalog()   (manuell/cron)
PATCH /items/:sku   { reorder_point?, reorder_qty?, attributes?, attributes_ops?, lot_tracked?, status?, ingredients?, allergens?, storage_advice? }   (Woo-felt kan ikke endres her)

GET  /stock?sku=&skus=A,B,C&location=&negative=1&below_reorder=1&q=&limit=&cursor=&format=csv|xlsx|pdf
     → rader fra v_item_status (eller v_stock_by_location når location= er satt)
GET  /stock/:sku                              → { sku, on_hand, available, on_order, next_delivery, avg_cost, stock_value,
                                                  last_purchase_cost, last_purchase_at, locations:[{code,on_hand,value,avg_cost}],
                                                  open_consumption_qty, layers:[{id, received_at, qty_remaining, unit_cost, ref}] }
GET  /valuation?location=&format=csv|xlsx|pdf          → { total_value, rows:[{sku, on_hand, avg_cost, value}] }   (nåtid; historisk: §6.8)
```

### 6.2 Bevegelser
```
GET /movements?sku=&skus=&type=sale,purchase_receipt&kind=salg|innkjop|justering|flytting&location=
               &ref_type=&ref_id=&from=&to=&by=&q=&include_reversed=0&limit=&cursor=&format=csv|xlsx|pdf
    → data:[{ id, occurred_at, sku, item_name, location, type, kind, qty, unit_cost, total_cost, cost_estimated,
              on_hand_after, ref_type, ref_id, ref_line, reference, note, created_by, reversal_of, reversed_by, metadata }]
GET  /movements/:id                            → movement + consumptions[] (+ layer-detaljer) + cogs_corrections[]
POST /movements/:id/reverse  { by, note }      → reversal-movement
POST /movements              { … post_movement-input … }   -- rå; UI bør bruke dokument-endepunktene under
GET  /reports/cogs?from=&to=&group_by=sku|day|ref&location=      → Σ total_cost for sale − sale_return + cogs_correction i perioden
```

### 6.3 Innkjøp
```
GET    /purchase-orders?status=sent,partially_received&supplier=&q=&from=&to=&limit=&cursor=
POST   /purchase-orders                        { create_purchase_order-input }      → 201 po
GET    /purchase-orders/:id                    → po + lines (med qty_received, rest) + receipts[]
PATCH  /purchase-orders/:id                    { header-felter?, lines? }
POST   /purchase-orders/:id/status             { status: 'sent'|'cancelled'|'closed', by }
POST   /purchase-orders/:id/receive            { receive_purchase_order-input }     → 201 goods_receipt (+ movements)
GET    /receipts?po_id=&from=&to=              ; GET /receipts/:id ; POST /receipts/:id/reverse { by, note }
GET    /purchase-orders/on-order?sku=          → [{ sku, po_number, qty_open, expected_at }]
POST   /purchase-orders/:id/attachments        fil (PDF m.m.) på PO, mottak og landed cost — se §6.12 (v0.14.0)
GET    /fx/norges-bank?currency=JPY&date=      → { currency, rate, quoted, per_units, date, requested_date, source }
```
`:id` er uuid eller dokumentnummer (`PO-01401`, `GR-000123`) fra v0.14.0.

**Hvilke varer som følges (v0.6.0, migrasjon 0091).** `inv.settings.track_stock_mode` = `woo_manage_stock`
(standard: følger Woo `manage_stock`) eller `all` (alt følges). `track_exclude_category_slugs` = kommaseparerte
rot-slugs som aldri følges (f.eks. `utleie`); en vare ekskluderes bare når ALLE dens kategorier ligger under
ekskluderte røtter. Bundles (`products.bundle_components is not null`) følges aldri — ordren eksploderes til
komponentene. Push sender `manage_stock: true` sammen med `stock_quantity`, så Woo begynner å styre lageret ved
første push.

`orders_skip_untracked` (v0.6.0, migrasjon 0092, standard `false`): når `true` hoppes ordrelinjer for varer med
`track_stock=false` over i `apply_woo_order` og listes som `ignored_untracked` i svaret (ikke som `unmatched`). Brukes når
samme Woo selger varer ledgeren ikke skal telle (utleie, tjenester). Standard `false` beholder T22-oppførselen.

**Speilet oppdateres ved push (v0.8.0, migrasjon 0094).** Når push til Woo lykkes, skriver push-workeren det Woo
svarte (`stock_quantity`, `stock_status`, `manage_stock`) rett inn i nettbutikkens speil (`public.products` /
`public.product_variations`, også de samme nøklene i `source_payload`) via `inv.apply_mirror_stock`. Bare lagerfeltene
røres; resten eies fortsatt av nettbutikkens sync, som senere skriver de samme verdiene. Woo-status mappes
(`instock`→`in_stock` osv.). Feil her stopper aldri pushen. `inv.settings.mirror_stock_update='false'` slår det av.
Merk: nettbutikkens egen side-cache (ISR) fornyes fortsatt av Woo-webhooken til sync-eieren.

**Leverandører (v0.7.0, migrasjon 0093).** `inv.supplier` er leverandørregisteret. `inv.item_supplier` kobler varer og
leverandører mange-til-mange (samme vare kan kjøpes flere steder) med `supplier_sku`, listepris/valuta, leveringstid,
MOQ og **én `preferred` per vare** («hvem kjøper vi den fra»). En PO kobles til registeret via `supplier_uuid` — satt av
trigger fra `supplier_id` (register-uuid) eller `supplier_name` (case-insensitivt treff, opprettes hvis den mangler).
Å bestille en vare fra en leverandør kobler dem automatisk; første kobling blir preferred. «Sist kjøpt fra» og «siste
pris» lagres ikke, men avledes fra fullførte varemottak (`v_purchase_history`), så en reversering retter dem automatisk:
`v_item_supplier` (per vare × leverandør) og `v_item_purchase_info` (per vare: preferred + siste kjøp). `get_item_status`
returnerer `suppliers[]` og `purchase{}`; `/stock` har kolonnene og filtrene `no_supplier=1` / `supplier_id=`.
```
GET    /suppliers?q=&active=              POST /suppliers { name, code?, currency?, contact…, default_lead_time_days? }
GET    /suppliers/:id                     → leverandør + items[] (siste pris herfra) + purchase_orders[]
PATCH  /suppliers/:id
POST   /suppliers/import                  { rows:[{ sku, supplier, supplier_sku?, preferred?, list_price?, … }], dry_run?, create_suppliers? }
GET    /items/:sku/suppliers              POST { supplier, preferred?, supplier_sku?, list_price?, … }   DELETE ?supplier=
POST   /purchase-orders                   { supplier_id? | supplier_name, … }
```

**Valuta (v0.5.1).** Ledgeren er alltid i NOK (`base_currency`); PO-er kan være i hvilken som helst valuta,
og mottaket regner `unit_cost_base = unit_cost × fx_rate + landed_cost_per_unit`. `GET /fx/norges-bank`
gir Norges Banks kurs (NOK per 1 enhet, siste virkedag på eller før `date`; per-100-noteringer som JPY,
SEK, DKK er regnet om) **kun som referanse** — UI-et viser den ved kursfeltet på PO og mottak, men
fyller aldri inn eller bruker den automatisk. Kursen som brukes er alltid den en person skriver inn.
`502 UPSTREAM` hvis Norges Bank ikke svarer.

### 6.3.1 Leverandørregler og innkjøp i pakker (v0.10.0, migrasjon 0097)
Mange leverandører fakturerer i pakker/kartonger, ikke i enhetene vi lagerfører. Nestlé: «LK DogDry Du/Sal&Ven (4x2,5kg)»
antall 1 = én kartong med fire 2,5 kg-sekker → fire sekker på lager.

- `supplier.rules` — huskeliste (array av tekster) per leverandør. Vises på innkjøpsordre og mottak, returneres av
  `GET /suppliers/:id` og `match-lines` så agenter (grokbot) leser dem før de fører inn. `PATCH` tar array eller tekst (én regel per linje).
- `supplier.order_unit` — `unit` | `pack`: hva leverandørens fakturaer teller i.
- `item_supplier.pack_qty` (våre enheter per leverandørpakning, null = ukjent), `pack_name`, `pack_gtin` (pakningens GTIN, som på EHF).
- PO-linje i pakker: `{ sku | supplier_sku | gtin, packs, pack_qty?, pack_price? | unit_cost, description? }` →
  `qty = packs × pack_qty`, `unit_cost = pack_price / pack_qty`. `pack_qty`: linjens, ellers koblingens, ellers tolket fra
  beskrivelsen («(4x2,5kg)» → 4, «(6x400g)» → 6, «(7kg)» → 1), ellers 1. Linjen lagrer `packs`, `pack_qty`, `supplier_sku`.
  Artikkelnummer sammenlignes uten ledende nuller. Det en linje lærer (pack_qty, artikkelnr., GTIN) lagres på koblingen når
  den ikke vet det fra før — neste faktura matcher av seg selv.
- `POST /suppliers/:id/match-lines { lines:[{supplier_sku?, gtin?, description?, qty, net_amount? | unit_price?}] }` —
  forhåndsviser en faktura uten å skrive: SKU, enheter, kost per enhet, og hva som mangler kobling. Matchede linjers
  `po_line` kan postes uendret til `POST /purchase-orders`.

### 6.4 Justering og overføring
```
GET  /adjustments?from=&to=&location=&reason=&by=&q=&limit=&cursor=      → liste med sum qty/verdi per dokument
POST /adjustments                { create_adjustment-input }   → 201 adjustment (+ lines med unit_cost/cost_source + movements)
GET  /adjustments/:id
POST /adjustments/:id/reverse    { by, note }
POST /adjustments/preview        { samme input }  → beregner delta/kost uten å skrive (UI viser «dette kommer til å skje»)

POST /transfers                  { create_transfer-input } → 201 ; GET /transfers ; GET /transfers/:id ; POST /transfers/:id/reverse
```

### 6.5 Salg utenom Woo
```
POST /sales           { record_sale-input }         → 201 { movements }
POST /sales/returns   { record_sale_return-input }  → 201 { movements }
```

### 6.6 Woo
```
POST /webhooks/woo-order     Woo topics order.created + order.updated (+ order.deleted → ignored)
                             → 200 { action, movements: n, unmatched_skus }  (alltid 200 etter gyldig signatur; feil logges i woo_webhook_log og
                                svares 500 bare ved DB-feil så Woo retryer)
POST /webhooks/woo-product   product.created/updated/deleted → upsert_item (kan også hentes via /items/sync)
POST /sync/push-stock        Drener outbox (maks 100 per kjøring). Cron hvert minutt + trigges etter skriv. Svar { pushed, failed, skipped }.
POST /sync/reconcile         Sammenligner Woo stock_quantity med available for alle track_stock-items; rapporterer avvik og (med ?fix=1) pusher. Daglig cron.
POST /sync/import-orders?from=&to=   Backfill: henter ordrer fra Woo REST og kjører apply_woo_order per ordre (idempotent). Brukes ved oppstart og etter nedetid.
GET  /sync/status            { queue_size, oldest_requested_at, last_push_at, failed_items:[…], last_reconcile,
                               order_reconcile: { last_run, last_completed_at, open_issues } }
GET  /order-reconcile                 Kjøringer (nyeste først): status, vindu, tellere — uten logg  (v0.9.0, §7.6)
POST /order-reconcile { days?, from?, to? }   Kjør nå (manuelt). 200 = ferdig kjøring m/ logg; 409 RECONCILE_RUNNING
GET  /order-reconcile/:id             Én kjøring med log[], changes[] og issues[]
GET  /order-reconcile/issues?status=open|resolved|ignored|all&kind=&order=
PATCH /order-reconcile/issues/:id { action: resolve|ignore|reopen, note? }
```

### 6.7 For AI-agenter (v0.10.0, kun lesing)
Agenter (grokbot o.l.) bruker samme API med `Authorization: Bearer <INVENTORY_API_KEY>` og `x-inventory-by: <navn>`.
- `GET /guide` (`?format=md`) — maskinlesbar oversikt: auth, konvensjoner, endepunkter, oppskrifter. Lim Markdown-versjonen inn i agentens instruks.
- Leverandør kan adresseres med uuid, kode eller navn (case-insensitivt, URL-kodet) overalt der `:supplier` står.
- `GET /suppliers/:supplier/items?from=&to=` — alle produkter fra leverandøren: lager, kobling (artikkelnr., pakning,
  siste pris) og `period_summary` for perioden (standard siste 90 dager): `sold_net`, `received`, `adjusted`,
  `net_change`, `cogs`, `movements`, `last_movement_at`.
- `GET /suppliers/:supplier/movements` — bevegelser for alle leverandørens produkter.
- `GET /items/:sku/movements?from=&to=` — ett produkt: lager, leverandører, `summary` for perioden og bevegelsene (nyeste først, paginert).
Alle tre støtter `format=csv|xlsx|pdf` (§6.0.1).

### 6.8 Månedsslutt og lager per dato (v0.11.0, migrasjon 0098)
**Lager per tidspunkt** bygges fra ledgeren selv (`inv._stock_as_of(at)`, `at` eksklusiv):
antall = Σ `movement.qty` med `occurred_at < at`; verdi = Σ over FIFO-lag hvis opprettende bevegelse skjedde før `at`
av (`qty_in` − konsum fra bevegelser før `at`) × lagets `unit_cost`. Samme regel som `stock_balance.value` (udekket konsum
har ingen verdi), så lager per `now()` = `stock_balance` eksakt (t32). Reverseringer bokføres «nå» og endrer ikke fortiden.

**Månedsslutt** fryser bildet ved slutten av en måned i lokal tid (setting `timezone`, standard `Europe/Oslo`; oktober =
`occurred_at < 1. nov 00:00 Oslo`):
- `inv.month_close` — én rad per måned (`period` = 1. i måneden, unik): `cutoff_at`, `total_qty`, `total_value`, `sku_count`,
  `line_count`, `negative_lines`, `source` (`scheduled|manual|backfill`), `closed_by/at`, `recalculated_by/at`, `recalc_count`,
  `history` (tidligere totaler ved rekalkulering), `movement_watermark` (maks movement-id da linjene ble beregnet).
- `inv.month_close_line` — én rad per (item × lokasjon) med `qty`, `value`, og kopi av `sku`, `item_name`, `location_code`
  slik de var da måneden ble lukket.

En lukket måned endres aldri av seg selv. Bevegelser bokført senere med `occurred_at` inne i en lukket måned (tilbakedatert
justering, sen ordreimport) telles som `backdated_movements` (id > watermark og `occurred_at < cutoff_at`); måneden kan da
rekalkuleres bevisst — gamle totaler bevares i `history`.

```
inv.close_month({ period:'YYYY-MM', by?, recalculate?, note?, source? }) → close + action (closed|existing|recalculated)
     -- idempotent; VALIDATION hvis måneden ikke er over
inv.close_due_months({ by?, source?, from?, through?, ignore_grace? }) → { closed:['YYYY-MM'…], existing, from, through }
     -- lukker alle fullførte måneder uten close fra første bevegelse (backtracking); en måned lukkes automatisk
        først når slutten er minst month_close_grace_hours (2) siden

GET  /month-close                         → { data:[close + prev_total_value, delta_value] nyeste først, first_period, last_completed, missing:[] }
POST /month-close { period, recalculate?, note? }   → 201 closed | 200 existing/recalculated
POST /month-close { all_missing: true }   → lukker alle manglende måneder (backfill)
GET  /month-close/:period?by=sku|location&location=&q=&compare=0&format=csv|xlsx|pdf
     → { close (inkl. backdated_movements, history), older, newer, previous_period,
         totals:{rows, qty, value, prev_qty, prev_value, delta_value},
         rows:[{sku, name, qty, value, unit_cost, locations:{CODE:{qty,value}}, prev_qty, prev_value, delta_qty, delta_value}] }
     -- 404 NOT_FOUND hvis måneden ikke er lukket; sammenligning når forrige måned er lukket
GET  /reports/stock-as-of?at=YYYY-MM-DD|ISO&by=&location=&q=&format=csv|xlsx|pdf   → samme radform, levende (ikke fryst);
     ren dato = slutten av dagen i butikkens tidssone
POST /sync/month-close                    → cron: close_due_months (source=scheduled). Forslag: "15 2 1 * *" (UTC)
```
UI (per butikk): `/inventory/month-close` (liste over måneder, «Close missing months», lager per dato) og
`/inventory/month-close/:period` (per SKU, ← → gjennom månedene, sammenligning med forrige måned, CSV, rekalkulering).

### 6.9 Margin per salg — sporing salg ↔ innkjøp (v0.12.0, migrasjon 0100)

**Mål.** For hver solgte ordrelinje skal vi kunne svare på: hva kostet akkurat disse enhetene, hvilket innkjøp
(mottak, PO, leverandør, kurs) kom de fra, og hva ble marginen — og følge det over tid per SKU, leverandør og kampanje.

**Ansvarsdeling.** Ledgeren eier *kost og sporing*. Butikken eier *inntekt* (ordrelinjens salgspris, rabatt, MVA) — den
finnes ikke i `inv` og skal ikke inn dit. Margin = butikkens inntektslinje joinet mot ledgerens kostlinje. Slik holder
modulen seg lik i alle butikker selv om inntektstabellene er forskjellige.

**Kjeden**

```
Woo-ordrelinje ─► movement (sale)            ref_type='woo_order', ref_id=order.id, ref_line=line.id[:n]   (§7.2)
               ─► layer_consumption          én rad per konsumert FIFO-lag: qty, unit_cost, estimated      (§2.6)
               ─► cost_layer                 laget; ved overføring peker source_layer_id på opphavslaget   (§3.6)
               ─► movement (purchase_receipt) laget sin opprettende bevegelse
               ─► goods_receipt_line         unit_cost (PO-valuta), landed_cost_per_unit, unit_cost_base   (§3.4)
               ─► goods_receipt ─► purchase_order ─► supplier                              fx_rate, PO-nummer
```

Regler:
- **Ordrelinje-id** = `split_part(ref_line, ':', 1)`. Suffiks `:n` er økt antall / gjenåpnet ordre, `:rN` er redusert linje
  eller kansellert ordre (`sale_return`). Alle hører til samme Woo-linje.
- **Refusjoner** har `ref_type='woo_refund'`, `ref_id=refund.id`; opprinnelig ordre og linje ligger i
  `metadata.woo_order_id` / `metadata.woo_line_id`.
- **Salg utenom Woo** (`POST /sales`) har `ref_type='manual_sale'` (eller det kalleren satte) og `ref_line` som linje-id.
  `record_sale_return` lagrer fra v0.12.0 hvilket salg som returneres (`metadata.original_ref_type/_id/_line`; uten
  `original_ref_line` brukes varens linje på salget), så returen havner på riktig ordrelinje. Eldre manuelle returer uten
  dette vises som egne rader med `source='manual_return'`.
- `movement.total_cost` på salget er **alltid gjeldende kost**: estimert kost som dekkes (§3.5) og landed cost fordelt i
  ettertid (§6.10) skrives tilbake til bevegelsen. `cogs_correction` er loggen over endringen og skal *ikke* legges på en gang til.
- Reverserte bevegelser (`reversed_by is not null`) og reverseringene selv er ikke med.

**Views**

`inv.v_sale_line_cost` — én rad per (kilde × ordre × ordrelinje × vare):

| kolonne | innhold |
|---|---|
| `source` | `woo_order` / `manual_sale` / … (refusjoner ligger under `woo_order`) |
| `order_id`, `line_id`, `order_ref` | Woo order id, Woo line_item id, salgets `reference` (`#1234`) |
| `item_id`, `sku`, `item_name`, `location` | `location` = kodene salget gikk fra, kommaseparert (normalt én) |
| `sold_at` | `occurred_at` på første salg på linjen |
| `qty_sold`, `qty_returned`, `qty_net` | salg, returer (ordreendring + refusjon), netto |
| `cogs` | Σ `total_cost` salg − Σ `total_cost` retur, basisvaluta |
| `unit_cogs` | `cogs / qty_net` (null når `qty_net ≤ 0`) |
| `cost_estimated` | `true` så lenge noe av linjen er udekket (§3.5) — marginen er foreløpig |
| `last_cost_change_at` | siste `cogs_correction` på linjen — kosten ble endret etter salget (dekket estimat, landed cost) |

`inv.v_sale_cost_source` — én rad per (salgsbevegelse × konsumert lag), sporet tilbake til opphavet:

| kolonne | innhold |
|---|---|
| `movement_id`, `source`, `order_id`, `line_id`, `order_ref`, `sku`, `location`, `sold_at` | salget |
| `qty`, `unit_cost`, `cost`, `estimated` | konsumert fra dette laget |
| `origin` | `purchase` / `opening_balance` / `adjustment` / `sale_return` / `estimated` (udekket) / `other` |
| `layer_id`, `root_layer_id`, `received_at` | `root_layer_id` følger `source_layer_id` gjennom overføringer og reverseringer (`inv._root_layer`) |
| `receipt_id`, `receipt_number`, `receipt_line_id`, `po_id`, `po_number`, `supplier_id`, `supplier_name` | satt når `origin='purchase'` |
| `po_currency`, `po_unit_cost`, `fx_rate`, `landed_cost_per_unit` | hvorfor kosten ble som den ble |
| `days_in_stock` | `sold_at − received_at` i dager (negativ når salget kom før mottaket som dekket det) |

Hjelpeviews: `inv.v_sale_movement` (salg/retur mappet til kilde, ordre og linje) og `inv.v_consumption_source` (samme
sporing for *alle* utgående bevegelser — også svinn, justering og flytting; det `GET /movements/:id` viser).

Lag fra `sale_return` har ikke noe innkjøp bak seg (de arver bare salgets kost, §3.8) og rapporteres med egen `origin`.

**Endepunkter** (følger nedlastingsstandarden i §6.0.1)

```
GET /reports/sale-costs?from=&to=&source=&order_id=&order_ids=1,2&sku=&skus=&location=&estimated=1&changed_since=
                        &limit=&cursor=&format=csv|xlsx|pdf
    → { from, to, totals:{ lines, qty_net, cogs, estimated_lines }, data:[ rad fra v_sale_line_cost ], next_cursor }
       -- periode på sold_at; changed_since = linjer der kosten er endret etter dette tidspunktet (re-synk av margin)
GET /reports/sale-sources?from=&to=&source=&order_id=&sku=&skus=&supplier_id=&po_id=&receipt_id=&origin=&location=
                          &limit=&cursor=&format=…
    → { data:[ rad fra v_sale_cost_source ], next_cursor }
GET /reports/sale-sources?group_by=supplier|po|receipt|origin|sku&…samme filtre
    → { group_by, total_cost, rows:[{ key, qty, cost, unit_cost, avg_days_in_stock, orders, has_estimates, … }] }
GET /movements/:id   → + cost_sources[] (origin, receipt_number, po_number, supplier_name, fx_rate, …)
```

**Butikkens del — margin-view** (bor i butikk-repoet, ikke i modulen). Eksempel for en butikk med
`fin_rep_woocommerce_order_lines` (Bark):

```sql
create or replace view public.v_order_line_margin as
select l.wc_order_id, l.line_item_id, l.sku, l.name, o.date_created,
       l.total                              as revenue_ex_vat,      -- Woo line total er eks. MVA, etter rabatt
       c.qty_net, c.cogs, c.cost_estimated, c.last_cost_change_at,
       l.total - c.cogs                     as margin,
       case when l.total > 0 then round((l.total - c.cogs) / l.total * 100, 1) end as margin_pct
  from fin_rep_woocommerce_order_lines l
  join fin_rep_woocommerce_orders o on o.wc_order_id = l.wc_order_id
  left join inv.v_sale_line_cost c
         on c.source = 'woo_order' and c.order_id = l.wc_order_id::text and c.line_id = l.line_item_id::text;
```
Viewet forutsetter at inntektstabellene ligger i **samme database** som `inv`. Ligger de et annet sted (Bark: `fin_rep_*` i
intern-databasen, `inv` i nettbutikkens Supabase), gjøres joinen i applikasjonen: hent kostlinjene for ordrene fra
`inv.v_sale_line_cost` (eller `GET /reports/sale-costs?order_ids=…`) og slå dem sammen med inntektslinjene på
`(source, order_id, line_id)`.

Regler butikken må følge:
- **Inntekt og kost må være netto på samme måte.** `cogs` er netto etter returer; da må også refundert beløp trekkes fra
  inntekten (butikkens refusjonsdata), ellers blir marginen for høy på returnerte ordre.
- **Manglende kost er ukjent, ikke 100 % margin.** `c.cogs is null` (vare uten `track_stock`, umatchet SKU, ordre fra før
  ledgeren startet) vises som «ukjent» og holdes utenfor margin-%.
- **Kost kan endre seg etter salget.** En butikk som kopierer kost inn i egne tabeller må re-synke linjer med
  `last_cost_change_at` nyere enn forrige synk (`GET /reports/sale-costs?changed_since=`). Et view som over trenger det ikke.
- Dette er **dekningsbidrag 1** (varekost). Frakt ut, betalingsgebyr og annonsekost er butikkens egne lag oppå.

**Hva som begrenser kvaliteten på tallene**
- **Landed cost.** Frakt/toll må inn — enten som `landed_cost_per_unit` ved mottak eller fordelt i ettertid (§6.10).
  Uten det er marginen på importvarer for høy.
- **Åpningsbalanse.** Lag med `origin='opening_balance'` har kosten som ble satt ved oppstart; ingen sporing til innkjøp.
- **Estimert kost.** Salg på negativ beholdning er foreløpige til mottaket kommer (`cost_estimated`).
- **Bundles.** Følges aldri i ledgeren (0091). Hvis Woo legger inntekten på bundle-linjen og lagertrekket på
  komponentlinjene, havner inntekt og kost på forskjellige linjer — butikken må summere per ordre eller fordele inntekten.
- **Valuta.** Kost er låst til mottakets kurs (§3.4). Kurseffekt leses ut av `fx_rate` i `v_sale_cost_source`.

**Åpne punkter**
- Skal `sale_return`-lag arve opphavslaget, slik at en returnert og videresolgt vare fortsatt sporer til sitt innkjøp
  (og får med seg landed cost fordelt etter returen)?
- Trengs en materialisert variant (tabell oppdatert av trigger) for butikker med store volum? Viewene bruker indeksene
  `idx_consumption_movement`, `idx_layer_movement`, `idx_grl_movement` og `idx_layer_source`.

### 6.10 Landed cost — frakt, toll og gebyr fordelt i ettertid (v0.12.0, migrasjon 0100)

Fraktfakturaen og tolldeklarasjonen kommer ofte uker etter varemottaket. En **landed cost** fordeler et slikt beløp på
ett eller flere varemottak, og kosten følger enhetene dit de er *nå*:

| hvor er enhetene | hva skjer | beløpet havner i |
|---|---|---|
| på lager (også etter overføring til annen lokasjon) | FIFO-laget får høyere `unit_cost`, `stock_balance.value` oppdateres | `to_stock` |
| solgt | salgets `unit_cost`/`total_cost` oppdateres; én rad i `cogs_correction` per konsumert lag (`reason='landed_cost'`, `landed_cost_id`) | `to_cogs` |
| justert ut / avskrevet | bevegelsens kost oppdateres | `to_other` |

Dermed er `antall mottatt × delta ≈ to_stock + to_cogs + to_other` per mottakslinje (testet). Enheter som en kunde har
returnert beholder kosten de ble returnert til (§3.8) og får ikke med seg fordelingen.

**Fordeling** (`method`):
- `value` (standard) — etter varenes verdi: `qty × pris i PO-valuta × mottakets kurs` (uten tidligere landed cost).
- `qty` — likt per enhet.
- `manual` — beløp per mottakslinje oppgis (`lines`); brukes for toll som bare gjelder noen varer.

Beløpet deles i hele øre (største linje tar resten). Delta per enhet har 4 desimaler, så `applied_base` kan avvike fra
`amount_base` med noen øre; forskjellen står som `rounding_diff`. Beløp er eks. MVA. Annen valuta enn basisvalutaen krever
`fx_rate` (kursen på fakturaen, ikke mottakets).

**Datamodell**
- `inv.landed_cost` — dokumentet: `number` (`LC-000001`), `status` (`posted|reversed`), `description`, `vendor`, `invoice_ref`,
  `currency`, `fx_rate`, `amount`, `amount_base`, `method`, `applied_base`, `to_stock`, `to_cogs`, `to_other`, `occurred_at`
  (fakturadato), `created_by/at`, `reversed_at/by`, `reverse_note`.
- `inv.landed_cost_line` — én rad per mottakslinje: `receipt_id`, `receipt_line_id`, `movement_id`, `qty`, `basis`,
  `amount_base`, `unit_delta`, `unit_cost_before/after`, og hvor enhetene var da den ble bokført: `qty_in_stock`, `qty_sold`,
  `qty_other`, `to_stock`, `to_cogs`, `to_other`.
- `inv.cogs_correction` har fått `reason` (`cover` | `landed_cost` | `landed_cost_reversal`) og `landed_cost_id`.

**Hva som oppdateres per mottakslinje** (`inv._apply_landed_delta`, én transaksjon):
1. Alle saldoer for varen låses (alle lokasjoner, fast rekkefølge) — ingen kan selge eller flytte fra lagene imens.
2. Lagene finnes: laget mottaket skapte + alle lag avledet av det (`source_layer_id`: overføring, reversert salg).
3. `cost_layer.unit_cost` og `layer_consumption.unit_cost` på disse økes med delta.
4. Utgående bevegelser regnes om fra konsumradene sine; inngående (mottaket selv, `transfer_in`, `reversal`) fra lagene sine.
5. `goods_receipt_line.landed_cost_per_unit` og `unit_cost_base` økes; mottaksbevegelsens `metadata.landed_cost_per_unit` likeså.
6. `stock_balance.value` regnes om. Antall endres aldri — ingen bevegelser opprettes og ingenting pushes til Woo.

**Reversering.** `reverse_landed_cost` tar den samme deltaen ut igjen langs den samme kjeden (lag som er opprettet ved
overføring etter bokføringen er med, de har arvet kosten) og logger `cogs_correction` med `reason='landed_cost_reversal'`.
Et varemottak med bokført landed cost kan ikke reverseres (`409 LANDED_COST_POSTED`) — reverser landed cost først.
Landed cost kan ikke bokføres på et reversert mottak.

**Månedsslutt.** Lagkosten endres med tilbakevirkende kraft: «lager per dato» (§6.8) bruker gjeldende lagkost, så en
landed cost bokført i november øker også lagerverdien per 31.10 når den regnes på nytt. En *lukket* måned står urørt til
den rekalkuleres med vilje. COGS-effekten for allerede solgte varer ligger i `cogs_correction.created_at` (bokføringstidspunktet)
og vises som «korreksjoner bokført i perioden» i `GET /reports/cogs`.

```
GET  /landed-costs?status=&receipt_id=&po_id=&from=&to=&q=&limit=&cursor=&format=csv|xlsx|pdf
POST /landed-costs          { amount, currency?, fx_rate?, method?: value|qty|manual, description?, vendor?, invoice_ref?,
                              occurred_at?, note?,
                              receipts?: [id | nummer, …],          -- ett eller flere varemottak
                              po?: id | nummer,                     -- alle fullførte mottak på innkjøpsordren
                              lines?: [{ receipt_line_id | receipt + sku, amount }] }   -- method manual; amount = Σ linjer
     → landed cost med lines[] og receipts[]
POST /landed-costs/preview  -- samme input, skriver ingenting: fordeling per linje + to_stock / to_cogs / to_other
GET  /landed-costs/:id
POST /landed-costs/:id/reverse  { note? }
```
UI (per butikk): «Legg til frakt/toll» på varemottaket og på innkjøpsordren → forhåndsvisning (hvor mye går til lagerverdi,
hvor mye til varekost på allerede solgte varer) → bokfør. Liste under Innkjøp med reverser-knapp.

### 6.11 Batch og utløpsdato (v0.13.0, migrasjon 0101)

For varer med holdbarhet (mat) og varer som må kunne spores per parti. En **batch** (`inv.lot`) er en egenskap ved
FIFO-laget: hver enhet på lager ligger i nøyaktig ett lag, og laget kan tilhøre én batch (batchnummer + valgfri
utløpsdato). Resten av ledgeren er uendret — bevegelser, saldo, månedsslutt og landed cost virker som før.

**Datamodell**

| | |
|---|---|
| `inv.lot` | `id`, `item_id`, `lot_number`, `expires_on` (date, valgfri), `note`. Unik per vare på `upper(btrim(lot_number))`. |
| `inv.item.lot_tracked` | `true` = alt som kommer INN må oppgi batch (`422 LOT_REQUIRED`). Eies av ledgeren (som `reorder_point`) — Woo-synken rører den ikke. |
| `inv.cost_layer.lot_id` | settes ved mottak / åpningsbalanse / justering inn. Avledede lag (overføring, reversering) arver batchen via `source_layer_id`. Sammensatt FK `(lot_id, item_id)` → en batch kan aldri havne på feil vare. |
| `goods_receipt_line.lot_id`, `adjustment_line.lot_id`, `transfer_line.lot_id` | hvilken batch dokumentlinjen gjaldt (null = ikke batch-spesifikk). |

`expires_on` er **siste dag varen kan selges**: en batch er utgått når dagens dato (i butikkens `timezone`) er *etter* `expires_on`.
Mange varer har bare «best før» og ikke noe batchnummer: oppgis bare `expires_on`, får batchen datoen som nummer (`2027-03-31`).

**Regler**

1. **Inn:** linjer på varemottak, åpningsbalanse, justering (økning), retur og rå bevegelse tar `{ lot?, expires_on? }`.
   Batchen opprettes første gang den sees. Samme batchnummer med en *annen* dato → `409 LOT_CONFLICT` (rett batchen med
   `PATCH /lots/:id`, eller bruk et annet nummer). Én PO-linje kan mottas som flere mottakslinjer — én per batch.
2. **Ut uten oppgitt batch:** tidligste utløpsdato først (batcher uten dato sist), deretter FIFO (`received_at`, `id`).
   Varer uten batcher er uendret: ren FIFO. **Et salg tar utgåtte batcher til slutt** — plukkeren sender ikke utgått vare —
   mens justering/avskriving uten batch tar eldste dato først.
3. **Ut med oppgitt batch** (`lot` på linjen i justering, avskriving, overføring, salg utenom Woo): bare den batchen
   konsumeres, og en navngitt batch kan aldri gå i minus (`422 INSUFFICIENT_STOCK` med `lot` i detaljene).
   Woo-ordre oppgir aldri batch — de følger regel 2.
4. **Kost følger batchen som faktisk konsumeres.** For batchvarer er kostflyten dermed «først utløpt, først ut», ikke
   strengt «først inn, først ut».
5. **Telling per batch:** `new_qty` + `lot` setter antallet *i den batchen* på lokasjonen. `new_qty` uten batch gjelder
   varen totalt; øker den beholdningen på en batchstyrt vare, kreves batch (`LOT_REQUIRED`).
6. **Batchen følger enhetene:** overføring og reversering beholder batchen. En retur går tilbake i batchen salget tok fra
   (når salget tok varen fra nøyaktig én batch), ellers i batchen oppgitt på returlinjen, ellers uten batch — en retur
   feiler aldri på `LOT_REQUIRED`. Revaluering beholder hver enhet i sin batch.
7. **Utgått vare er på lager, men ikke disponibel:** `v_item_status.available` = beholdning på salgbare lokasjoner minus
   utgått, og det er `available` som pushes til Woo. Utgått vare har fortsatt lagerverdi til den avskrives.
   Setting `lot_expired_sellable=true` slår dette av (utgått teller som disponibel, og salg tar tidligste dato først).
8. **Utløp er tid som går, ikke en bevegelse.** `inv.expire_lots()` kjører én gang per lokal dag (kalles av
   `list_stock_push_due`, altså av push-workeren — ingen ny cron) og legger varer med batcher som har passert datoen
   siden sist i push-køen. Dermed blir varen utsolgt i Woo dagen etter utløpsdato uten at noen gjør noe.

**Settings:** `lot_expired_sellable` (`false`), `lot_expiring_days` (`30` — batchen er «går snart ut» når den har så
mange dager eller færre igjen), `lot_expiry_checked_on` (intern).

**Views:** `v_lot` (én rad per batch: `qty`, `value`, `qty_received`, `status`, `days_left`, `locations[]`), `v_lot_stock`
(batch × lokasjon, kun rader med beholdning), `v_lot_movement` (alt inn og ut av en batch med ordre-referanse).
`v_item_status` har fått `lot_tracked`, `on_hand_expired` og `next_expiry` (tidligste ikke-utgåtte dato).
Status: `expired` | `expiring` | `ok` | `no_expiry`.

**API**
```
GET   /lots?by=lot|location&skus=&q=&status=expired,expiring,ok,no_expiry&within_days=&location=&in_stock=&limit=&cursor=&format=csv|xlsx|pdf
      → { data: [{ lot_id, sku, name, lot, expires_on, days_left, status, qty, value, qty_received, first_received_at, locations[] }],
          totals: { qty, value }, next_cursor }      tidligste utløp først; default kun batcher med beholdning
GET   /lots/:id        → batchen + movements[] { direction: in|out, type, qty, occurred_at, location, ref_type, ref_id, reference }
                         — sporing: hvor kom den fra, og hvilke ordre fikk den (tilbakekalling)
PATCH /lots/:id        { lot?, expires_on? (null fjerner datoen), note? }  — retter batchen; varen pushes til Woo på nytt
PATCH /items/:sku      { lot_tracked: true|false }

POST  /purchase-orders/:id/receive   lines: [{ sku, qty, lot?, expires_on? }]         én linje per batch
POST  /adjustments                   lines: [{ sku, delta | new_qty, lot?, expires_on?, unit_cost? }]
POST  /transfers                     lines: [{ sku, qty, lot? }]
POST  /sales                         lines: [{ sku, qty, lot? }]
POST  /sales/returns                 lines: [{ sku, qty, lot?, expires_on? }]
POST  /opening-balance               rows:  [{ sku, location?, qty, unit_cost, lot?, expires_on? }]   én rad per batch,
                                            idempotent per (sku × lokasjon × batch)
```
Bevegelser (`consumptions[]`, `layers[]`) og `GET /stock/:sku` (`layers[]`, `lots[]`) sier hvilken batch hvert lag tilhører.

**Avskrive utgått vare:** `POST /adjustments { reason: "utgått", write_off: true, lines: [{ sku, new_qty: 0, lot: "<batch>" }] }`.

**Ved innføring i en butikk:** sett `lot_tracked=true` på matvarene, og les inn åpningsbalansen med én rad per batch.
Varer uten batch trenger ingen endring. UI (per butikk): batch + utløpsdato på mottakslinjen, en utløpsliste
(`GET /lots?within_days=…`) med «avskriv»-knapp, og batcher på varekortet.

**Ikke med:** serienummer, sperring/karantene av batch, automatisk avskriving av utgått vare (gjøres av et menneske),
og buffer før utløp («ta ut av salg N dager før dato») — sistnevnte er en liten utvidelse av regel 7 hvis det trengs.

### 6.12 Vedlegg på innkjøpsdokumenter — og hele innkjøpet over API (v0.14.0, migrasjon 0102)

**Hvorfor:** en ordrebekreftelse, en leverandørfaktura, en pakkseddel eller en fraktfaktura hører sammen med dokumentet den
gjelder. Fra v0.14.0 kan en fil legges ved en innkjøpsordre, et varemottak eller en landed cost over API-et, slik at en agent
som leser en faktura kan føre innkjøpet **og** arkivere fakturaen på samme sted — uten UI.

**Datamodell.** `inv.attachment`: `id`, `ref_type` (`purchase_order` | `goods_receipt` | `landed_cost`), `ref_id`, `kind`,
`filename`, `content_type`, `size_bytes`, `sha256`, `content` (bytea), `url`, `note`, `created_by`, `created_at`,
`deleted_at`, `deleted_by`. Filen ligger i databasen (`content`), så modulen trenger ingen fillagring og filene følger
databasens backup. En fil som bor et annet sted legges ved som lenke (`url`, kun https) — det er også veien for filer over
størrelsesgrensen. Vedlegg er ikke ledger-data: de rører aldri beholdning, kost eller status, og kan legges på et dokument i
hvilken som helst status.

`kind`: `purchase_order` (vår bestilling slik den ble sendt) | `order_confirmation` | `invoice` | `packing_slip` | `freight` |
`customs` | `other` (standard).

**Regler (håndheves i `inv.add_attachment`).**
1. Maks størrelse: `inv.settings.attachment_max_bytes`, standard 4 MiB (Vercel tar maks 4,5 MB per forespørsel). Over → `413 ATTACHMENT_TOO_LARGE`.
   JSON med base64 er en tredjedel større enn filen, så der er den praktiske grensen på Vercel ca. 3,3 MB — bruk rå body eller multipart.
2. Tillatte typer: `inv.settings.attachment_content_types` — PDF, JPEG, PNG, WebP, HEIC, XML (EHF), CSV, tekst og xlsx. Annet
   → `415 UNSUPPORTED_MEDIA_TYPE`. HTML og SVG er bevisst ikke med (de kan kjøre skript på det interne domenet).
3. Innholdet må være det typen sier: en «PDF» uten `%PDF-`, eller en PNG/JPEG uten riktig signatur → `400 VALIDATION`.
4. Idempotent per dokument på filens sha256: samme fil på samme dokument en gang til gir samme rad tilbake med
   `duplicate: true` (HTTP 200 i stedet for 201). Samme lenke likeså. Trygt å prøve på nytt.
5. Sletting fjerner innholdet, men raden står igjen som spor (`deleted_at`, `deleted_by`, filnavn, sha256). En slettet fil kan legges ved på nytt.
6. Filnavn renses (ingen sti, ingen kontrolltegn, maks 200 tegn).

**HTTP.**
```
POST   /purchase-orders/:id/attachments[?filename=&kind=&note=]     → 201 vedlegg (200 ved duplikat)
POST   /receipts/:id/attachments        POST /landed-costs/:id/attachments            (samme)
GET    /purchase-orders/:id/attachments  (og /receipts/…, /landed-costs/…)             → { data: [vedlegg] }
GET    /attachments/:id                  → metadata
GET    /attachments/:id/content[?download=1]   → selve filen (PDF/bilde vises i nettleseren, resten lastes ned; lenke → 302)
DELETE /attachments/:id                  → vedlegget med deleted_at/deleted_by
```
Opplasting tas imot i tre former, så curl, agenter og nettlesere alle har en enkel vei:

| Form | Slik |
|---|---|
| Rå body | `Content-Type: application/pdf`, filen som body, filnavn i `?filename=` (eller `Content-Disposition` / `x-filename`) |
| `multipart/form-data` | én fil-del (valgfritt feltnavn) + tekstfeltene `kind`, `note`, `filename` — `curl -F kind=invoice -F file=@faktura.pdf` |
| JSON | `{ filename, content_base64, content_type?, kind?, note? }` — eller lenke: `{ url, filename?, kind?, note? }` |

Mangler typen (eller er den `application/octet-stream`) utledes den av filendelsen. Vedlegget returneres som
`{ id, ref_type, ref_id, kind, filename, content_type, size_bytes, sha256, url, content_path, note, created_by, created_at,
deleted_at, deleted_by }` — aldri med innholdet. `GET /purchase-orders/:id`, `/receipts/:id` og `/landed-costs/:id` har
`attachments[]` med samme form.

Rutene har `bodyParser: false` (Next sin standardgrense er 1 MB) og leser strømmen selv, med avbrudd når grensen passeres.
Nedlasting sender `X-Content-Type-Options: nosniff`; bare PDF og bilder vises inline.

**Nummer i stedet for uuid.** Alle ruter med `:id` under `/purchase-orders`, `/receipts` og `/landed-costs` tar nå enten
uuid eller dokumentnummeret (`PO-01401`, `GR-000123`) — `POST /purchase-orders/PO-01401/receive`. Oppslaget gjøres av
`inv._find_document(ref_type, ref)`.

**Hele innkjøpet over API** (alt fantes fra før unntatt vedlegg og nummer i URL; agent-guiden `GET /guide` lister nå hvert steg):
```
1. POST /purchase-orders                       { supplier_name | supplier_id, currency, fx_rate, expected_at, lines }   → utkast med PO-nummer
2. POST /purchase-orders/<PO>/attachments      ordrebekreftelsen (PDF)
3. PATCH /purchase-orders/<PO>                 rett linjer/pris etter ordrebekreftelsen (til første mottak)
4. POST /purchase-orders/<PO>/status           { status: "sent" }           → teller som «i bestilling»
5. POST /purchase-orders/<PO>/receive          { lines: [{ sku, qty, unit_cost?, lot?, expires_on? }] }   → varemottak (GR), varene på lager
6. POST /receipts/<GR>/attachments             pakkseddel / bilde av leveransen
7. POST /landed-costs                          { amount, po: "<PO>" } + POST /landed-costs/<id>/attachments (fraktfakturaen)
8. POST /purchase-orders/<PO>/status           { status: "closed" } når resten ikke kommer;  POST /receipts/<GR>/reverse ved feilføring
```

**Ved innføring i en butikk:** kjør migrasjon 0102 og installer API-et. Ingen ny env, ingen ny avhengighet. Butikkens
`middleware.js` må slippe `/api/inventory/` gjennom som før. UI (per butikk): en «Vedlegg»-boks på PO og mottak —
`uploadAttachment(doc, id, file, { kind })` og `attachmentUrl(vedlegg)` i `lib/inventory/client.js`.

**Ikke med:** lesing/tolking av PDF-en (det gjør agenten, og fører resultatet med `match-lines` → `POST /purchase-orders`),
virusskanning, versjonering av samme fil, og vedlegg på justeringer/overføringer.

---

### 6.13 Korreksjon til 0 (v0.15.0, migrasjon 0103)

```
GET  /zero-corrections?status=open|confirmed|counted|cancelled|all&sku=&location=&limit=&cursor=
POST /zero-corrections/:id/resolve   { action: 'confirm', note? } | { action: 'count', counted_qty, note? }
```

Radene: `id, sku, item_name, location, status, qty, qty_undone, on_hand_before, on_hand_now, unit_cost, trigger { movement_id, type, qty, reference, ref_type, ref_id, occurred_at, created_by }, correction_movement_id, counted_qty, adjustment_id, adjustment_number, resolved_by/at/note, notified_at, created_at`. Se §3.5b for reglene.

**Slack-varsel.** `notifyZeroCorrections()` kjøres etter hvert vellykket skrivekall (`route()`) og etter ordre-webhooken, før svaret sendes. Den henter uvarslede åpne saker (`claim_zero_correction_alerts`, maks 7 dager gamle), sender én melding per sak og legger saken tilbake hvis Slack feiler. Oppsett: `INVENTORY_SLACK_BOT_TOKEN` (ellers `SLACK_BOT_TOKEN`), kanal fra `INVENTORY_SLACK_CHANNEL` (ellers `inventoryConfig.slackChannel`), lenkebase fra `INVENTORY_UI_BASE_URL` (ellers `BASE_URL`/`NEXTAUTH_URL`) → `/inventory/zero-corrections?open=<id>`. Uten token/kanal sendes ingenting og sakene blir liggende i køen. Et varsel kan aldri få et salg til å feile.

### 6.14 Produktdata (v0.16.0, migrasjon 0104)

`inv.item` er butikkens samlede produktregister. `/items/sync` og produkt-webhooken henter allerede hele produktet fra Woo; fra v0.16.0 lagres det også.

| Hvor | Innhold | Skrives av |
|---|---|---|
| Faste kolonner | `brand, image_url, images, permalink, categories, tags, short_description, description, regular_price, sale_price, sale_from, sale_to, tax_class, weight, store_type, store_status` | synken |
| `attributes_store` | alle Woo-attributter som `{"HRC": ["60-61"]}`, pluss feltene butikken velger i `inventoryConfig.storeFields` (toppfelt eller meta-nøkkel) | synken |
| `attributes` | **systemverdier** (uendret fra før): `barcode`, `main_category`, `hs_code`, `country_of_origin` | `PATCH /items/:sku` (erstatter hele objektet) |
| `attributes_ops` | **intern lekeplass**: drift kan legge inn hva de vil. Ingen systemlogikk skal avhenge av det som står her | `PATCH /items/:sku` (erstatter hele objektet) |

- **Pris, antall og kost legges aldri i jsonb-feltene.** Prisen er slik den står i Woo, og følger butikkens mva-innstilling der. Vekt er i Woos vektenhet.
- **Synken rører aldri `attributes` eller `attributes_ops`.** En verdi som fjernes i Woo, fjernes i de faste kolonnene og i `attributes_store`.
- Varianter arver merke, kategorier, tagger, tekst, bilder og vekt fra hovedproduktet når de ikke har egne.
- `inv.sync_product_data({items})` oppdaterer bare varer som finnes og bare rader med endring. Svaret fra `/items/sync` har `product_data: { updated, unchanged, not_found, errors }`. En feil her stopper ikke varesynken.
- Butikker som synker fra nettbutikkens speil (`source: 'auto'`) får produktdata for publiserte varer via webhooken eller en kjøring med `source: 'woo'`.

**`inv.v_product`** har én rad per vare: produktdata, `current_price` (tilbudspris når tilbudet gjelder nå), strekkode, hovedkategori, HS-kode og opprinnelsesland fra `attributes` som egne kolonner, beholdning, kost, og siste og foretrukket leverandør. Bruk det viewet når noe trenger «alt om produktet».

### 6.15 Status og matinformasjon (v0.17.0, migrasjon 0105)

`inv.item.status` er butikkens egen beslutning om varen. Den settes av folk via `PATCH /items/:sku`, aldri av synken.

| Status | Betyr | Ny PO-linje |
|---|---|---|
| `active` | kjøpes og selges som normalt | ja |
| `do_not_purchase` | selg det som er igjen, ikke kjøp mer | `422 ITEM_NOT_PURCHASABLE` |
| `deprecated` | utgått | `422 ITEM_NOT_PURCHASABLE` |

- Ordrer som allerede har varen kan fortsatt endres og mottas. Salg, retur og justering påvirkes ikke.
- `below_reorder` er bare sann for `active`.
- `active` (boolean) er noe annet: om produktet finnes i nettbutikken. Den skrives av synken.

`ingredients` (tekst), `allergens` (liste med navn) og `storage_advice` (tekst) eies også av ledgeren. **En tom allergenliste betyr «ikke utfylt», aldri «uten allergener».** Alle feltene er med i `v_item_status` og `v_product`. `GET /items?status=` og `GET /stock?status=` filtrerer.

`GET /items/:sku` og `GET /stock/:sku` gir også `product`: nettbutikkdataene fra §6.14 (merke, priser, bilder, kategorier, tagger, tekst, vekt). De er skrivebeskyttet i API-et.

## 7. Woo-integrasjon i detalj

### 7.1 Produktmaster → `inv.item`
Kilde er butikkens eksisterende Woo→Supabase-speil når det finnes (`public.products` / `public.product_variations` i v3-riggen), ellers Woo REST direkte (`/wc/v3/products?per_page=100` + `/products/:id/variations`). Adapteren `upsert_items_from_catalog()` er den **eneste** butikk-spesifikke SQL-biten og leveres som egen migrasjonsfil per butikk (`0090_catalog_adapter_<butikk>.sql`). Mapping: `sku`, `woo_product_id`, `woo_variation_id`, `name`, `track_stock = manage_stock`, `active = status in ('publish','private','draft','pending')` (trash = inaktiv; draft/pending har alltid `track_stock=false`, så lager pushes aldri for dem — de kan likevel legges på innkjøpsordre). Speilet har bare publiserte produkter, så auto-synken henter draft/pending/private fra Woo REST etter adapteren (`deactivate_missing=false`). Produkter uten SKU hoppes over og rapporteres. Sletting i Woo → `active=false` (aldri DELETE; bevegelser må bevares).

Webhook `product.*` → `upsert_item` i sanntid; `/items/sync` som daglig sikkerhetsnett (cron 04:10, samme slot som dagens `sync-products`).

### 7.2 Ordre → salg (`apply_woo_order`)
Input er Woo REST-ordreobjektet (`id`, `status`, `line_items[{id, sku, product_id, variation_id, quantity}]`, `refunds[]`, `meta_data`). Per linje: item slås opp på `(product_id, variation_id)`, deretter `sku`. Ukjent SKU → linjen hoppes over og listes i `unmatched_skus` (UI/Slack varsler); resten av ordren behandles. Linjer med `quantity ≤ 0` ignoreres. Lokasjon: `meta_data.inv_location` hvis satt (f.eks. kassesalg i butikk merket av POS), ellers default.

Tilstandsmaskin per `woo_order_id`:

| stock_state før | ny status i | handling | stock_state etter |
|---|---|---|---|
| `none` | `deduct_statuses` | `sale` per linje, `ref_type='woo_order', ref_id=order.id, ref_line=line.id` | `deducted` |
| `none` | annet (`pending`, `failed`, `cancelled`, …) | ingenting | `none` |
| `deducted` | `deduct_statuses` | **diff mot `lines`-snapshot**: økt antall → `sale` på differansen (`ref_line = line.id + ':' + n`), redusert/fjernet → `sale_return` på differansen | `deducted` |
| `deducted` | `restore_statuses` | `sale_return` for alt i snapshot som ikke allerede er returnert via refund | `restored` |
| `restored` | `deduct_statuses` (gjenåpnet) | `sale` igjen med ny `ref_line`-suffiks | `deducted` |

Kost på `sale_return` = COGS fra den matchende `sale`-bevegelsen (§3.8).

Woo reduserer også sitt eget `stock_quantity` ved betaling — det er uproblematisk fordi push-worker setter absolutt verdi fra ledgeren etterpå. Woo sin `_reduced_stock`-logikk må ikke skrus av.

### 7.3 Refusjoner
`order.updated` med nye id-er i `refunds[]` (som ikke ligger i `woo_order_sync.refunds`) → HTTP-laget henter `GET /orders/:id/refunds/:refund_id` fra Woo og kaller `apply_woo_refund(order_id, refund)`. Refund-linjer med `quantity < 0` (Woo oppgir negativt antall) → `sale_return` med `ref_type='woo_refund', ref_id=refund.id, ref_line=line.id`, begrenset til det som er trukket og ikke allerede returnert. Refusjon uten varelinjer (beløpsrefusjon) → `ignored`. Woo sin «Restock refunded items»-avkrysning påvirker bare Woo-lageret, som uansett overskrives av push.

### 7.4 Push til Woo (outbox-worker)
`/sync/push-stock`: `list_stock_push_due(100)` → grupper i Woo batch-kall `POST /wc/v3/products/batch { update: [{id, stock_quantity}] }` for simple, og `POST /wc/v3/products/:parent/variations/batch` per parent for variasjoner (maks 100 per kall) → `mark_stock_pushed` per item. Push hoppes over når `qty_to_push = last_pushed_qty` og `last_pushed_at` er nyere enn `requested_at`. Feil → `attempts++`, `next_attempt_at = now() + 2^attempts min` (maks 1 t), `last_error`. Items med `track_stock=false` eller uten Woo-id markeres `skipped`. Worker-en tåler å kjøre parallelt (`SELECT … FOR UPDATE SKIP LOCKED` på køen).

Bruk `lib/woo.js` (`wooFetch`/`wooPost`) og env `WOOCOMMERCE_STORE_URL` / `_CONSUMER_KEY` / `_CONSUMER_SECRET` som allerede er konvensjon i begge internal-webs (aldri hardkodede nøkler — se CLAUDE.md).

**Arbeidsmåte fra v0.11.0 (migrasjon 0099, etter Bark-hendelsen 26.10.2026)** — en treg Woo (plugin som eksporterer
produktet ved hver lagring) fikk én batch til å vare lenger enn funksjonsgrensen; samme batch ble skrevet på nytt hvert
2.–3. minutt, varianter ble aldri nådd og POS-salg i Woo ble overskrevet. Workeren skal derfor:
- jobbe innenfor et **tidsbudsjett** (`INVENTORY_PUSH_BUDGET_MS`, 40 s) og **gi fra seg** claims den ikke rakk (`release_stock_push`);
- skrive i **små, adaptive biter** (start `INVENTORY_PUSH_CHUNK` 10, maks 50, mål ~8 s per skriv) og markere hver bit straks den er ferdig;
- ta enkle produkter og varianter **flettet etter alder** (eldste forespørsel først), så varianter ikke sultes ut;
- **aldri prøve en skriv på nytt etter timeout** (`INVENTORY_PUSH_WRITE_TIMEOUT_MS`, 20 s) — Woo kan fullføre den; varene får backoff;
- **lese Woo først** (`GET …?include=…&_fields=id,stock_quantity,manage_stock`) og markere varer Woo allerede har som ferdige
  uten å lagre (ingen plugin-hooks, ingen overskriving);
- når Woo er **lavere enn vår siste push og lavere enn ledgeren** (salg i Woo/POS som ikke har nådd ledgeren ennå):
  vente `push_foreign_change_grace_minutes` (10) før ledgerverdien skrives likevel (`defer_stock_push`, `deferred_items` i `/sync/status`).
Svar: `{ pushed, unchanged, deferred, failed, released, timeouts, chunks, chunk_size, budget_exhausted, ms }`.

### 7.5 Reconcile
Daglig: hent alle Woo-produkter/variasjoner med `manage_stock`, sammenlign `stock_quantity` mot `available`. Avvik rapporteres (Slack `#lager`) og rettes med `?fix=1` ved å legge item i push-køen — **aldri** ved å skrive Woo-verdien inn i ledgeren. Ledgeren er master.

### 7.6 Ordre-avstemming (v0.9.0, migrasjon 0096)
Webhook + backfill hvert 30. min (90 min vindu) er primærveien. Ordre-avstemmingen er sikkerhetsnettet: daglig cron
(og «Run now» i UI) henter **alle** Woo-ordrer endret i vinduet (`status=any`, `modified_after`/`modified_before`), kjører
hver gjennom `apply_woo_order` på nytt (idempotent — bare reelle forskjeller bokføres) og sammenligner Woo med ledgeren
(`check_woo_order`). Ledger-ordrer som trakk lager, ble sist sett endret i vinduet og *ikke* kom med i listen, slås opp
enkeltvis: 404 = slettet i Woo, `trash` = følger `restore_statuses` (lager tilbake).

**Vindu:** siste `order_reconcile_days` (7), utvidet bakover til slutten av siste fullførte kjøring (fanger lange
nedetider), maks `order_reconcile_max_days` (35). En kjøring som går tom for tid ender som `partial`; neste kjøring dekker resten.

**Alt lagres i databasen** så UI kan vise det:
- `inv.order_reconcile_run` — én rad per kjøring: `trigger` (cron/manual), `run_by`, `status`
  (`running|ok|issues|partial|failed`), vindu, tellere, `log` (`[{at, level, message}]`, skrives fortløpende per side),
  `changes` (ordrer der noe ble bokført), `issue_ids`, `error`. En kjøring som aldri ble ferdig lukkes som `failed`
  av neste start (etter 30 min). Bare én kjøring om gangen (`RECONCILE_RUNNING` 409).
- `inv.order_reconcile_issue` — avvik som krever et menneske. Én åpen rad per (kind, ordre, linje/refusjon); sett igjen →
  `seen_count++`. Rettes ikke automatisk:

| kind | betyr |
|---|---|
| `unmatched_sku` | ordrelinje uten vare i ledgeren — lager ble aldri trukket |
| `line_mismatch` | ledgerens netto for en linje ≠ det Woo-ordren tilsier (skal ikke skje; tilstandsmaskinen har ikke konvergert) |
| `refund_missing_in_woo` | ledgeren har bokført en refusjon som ikke lenger finnes i Woo (slettet) |
| `order_missing_in_woo` | ledgeren har trukket for en ordre Woo ikke lenger har (slettet permanent) |
| `apply_failed` | `apply_woo_order` feilet (melding i `details`) |

Livsløp: en åpen sak for en ordre som avstemmes uten at saken rapporteres igjen → `resolution='auto'`. Manuelt
`resolve` lukker (rapporteres som ny hvis problemet består); `ignore` lukker for godt (samme kind/ordre/ref rapporteres aldri
igjen); `reopen` åpner igjen.

---

## 8. Installasjon per butikk

> **v0.5:** `inv` bor alltid i nettbutikkens Supabase. `node scripts/install.mjs --api <internal-web> --migrations <nettbutikk>/supabase/migrations`.
> Migrasjonene går inn via nettbutikk-repoet (`supabase db push`), internal-web kobler til med `INVENTORY_DATABASE_URL`.
> Katalog-adapteren (`0090`) leser nettbutikkens speil (`public.products`/`product_variations`) og er felles for alle butikker
> med samme speil. `0006` fjerner all tilgang for `anon`/`authenticated`. Åpningsbalanse: `POST /opening-balance` (CSV-rader).

1. Kjør migrasjonene i butikkens Supabase (`supabase db push` eller `psql`): `0001_inv_schema.sql` (typer, tabeller, indekser, triggere, seed `MAIN` + settings), `0002_inv_functions.sql`, `0003_inv_views.sql`, `0004_inv_woo.sql`, `0090_catalog_adapter_<butikk>.sql`.
2. Sett `inv.settings` (valuta, PO-prefix) og `select setval('inv.po_number_seq', <siste Cin7-nummer>)` for Skarpekniver, så PO-nummereringen fortsetter.
3. Opprett ekstra lokasjoner ved behov (`insert into inv.location …`). For Skarpekniver: `MAIN` (Hovedlager) + `BUTIKK` (Vulkan, `sellable_online=false` hvis butikkens varer ikke skal selges på nett — avklares).
4. Kopiér API-pakken inn i butikkens internal-web: `lib/inventory/*` + `pages/api/inventory/**`. Legg `/api/inventory/webhooks/*` i `PUBLIC_PREFIXES` i `middleware.js`. Env: `INVENTORY_DATABASE_URL` (Supabase transaction pooler, port 6543 — Skarpekniver-internal-web bruker RetoolDB som `DATABASE_URL`, så dette blir en **egen pool** `lib/inventory/db.js`), `INVENTORY_API_KEY`, `WC_WEBHOOK_SECRET`, Woo-credentials.
5. Registrer cron i `vercel.json` + `lib/cron-logger.js` (`withCronLogging`-mønsteret): `push-stock` (`* * * * *`), `reconcile` (`15 4 * * *`), `items-sync` (`10 4 * * *`).
6. Registrer Woo-webhooks i wp-admin: `order.created`, `order.updated`, `product.created`, `product.updated`, `product.deleted` → `https://<internal-host>/api/inventory/webhooks/…`.
7. `POST /items/sync`, deretter **åpningsbalanse**: for Skarpekniver importeres `OnHand` per lokasjon fra Cin7 `/ref/productavailability` med `average_cost` som kost (ett `opening_balance`-lag per item×lokasjon, `received_at` = cutover-tidspunkt). Skript: `scripts/import-opening-balance-cin7.mjs` (leser Cin7, skriver via `post_movement`, idempotent på `ref_type='opening_balance', ref_id=sku+location`). For nye butikker: tom start eller CSV (`sku;location;qty;unit_cost`).
8. Cutover Skarpekniver: (a) importer åpningsbalanse i et stille vindu, (b) skru på webhooks + push, (c) deaktiver Cin7→Woo-integrasjonen (Cin7 slutter å skrive `stock_quantity`), (d) kjør `/sync/reconcile`, (e) la `sync-products`-cronen fortsette å fylle `products` fra Cin7 i en periode, men pek UI-ene (`/lager`, `/stock-adjustments`, `/varemottak`, caser) over på `/api/inventory/*`. `products.current_stock`/`average_cost` byttes til oppslag mot `inv.v_item_status` (eller en view `public.v_products_with_stock`).

Pakken vedlikeholdes ett sted (eget repo `inventory-ledger/`), butikkene kopierer inn versjonerte filer. Migrasjonsfilene har versjon i header; `inv.settings.schema_version` settes av siste migrasjon.

```
inventory-ledger/
  README.md                 (= denne specen + changelog)
  migrations/
    0001_inv_schema.sql
    0002_inv_functions.sql
    0003_inv_views.sql
    0004_inv_woo.sql
    0090_catalog_adapter_skarpekniver.sql
    0090_catalog_adapter_bark.sql
  api/                      (kopieres inn i hvert internal-web)
    lib/inventory/db.js         egen pg-pool mot INVENTORY_DATABASE_URL
    lib/inventory/rpc.js        call(fn, args) → jsonb, mapper RAISE-koder til {code,message,details}
    lib/inventory/auth.js       requireInventoryAuth(req,res)
    lib/inventory/validate.js   zod-skjemaer for alle inputs (samme form som RPC-jsonb)
    lib/inventory/woo-push.js   push-worker + reconcile
    lib/inventory/woo-order.js  webhook-parsing, refund-henting, apply_woo_order-kall
    lib/inventory/csv.js
    pages/api/inventory/**      ruter i §6
  scripts/
    import-opening-balance-cin7.mjs
    import-opening-balance-csv.mjs
    backfill-woo-orders.mjs
  tests/
    sql/        pgTAP eller plain SQL-asserts for §10 (kjøres mot `supabase start`)
    api/        vitest/node mot lokal Supabase
```

---

## 9. Utenfor v1 (bevisst)

- Allokering/reservasjon ved ordre (Available = On Hand − Allocated). Kolonnen `allocated` og typen er forberedt; v2 legger til `allocation`-tabell og trekker ved `completed` i stedet.
- ~~Batch, FEFO, utløpsdato~~ — levert i v0.13.0 (§6.11). Serienummer er fortsatt utenfor.
- ~~Landed cost-fordeling etter mottak (fraktfaktura i ettertid)~~ — levert i v0.12.0 (§6.10).
- Stocktake med låsing av lokasjon (v1: telling = adjustment med `reason='telling'`; UI kan bygge tellelister over `/stock`).
- ~~Historisk verdsetting («lagerverdi per 31.12»)~~ — levert i v0.11.0 som månedsslutt + lager per dato (§6.8).
- Bundles/BOM, produksjon.
- Multi-valuta på salg (COGS er alltid basisvaluta).
- Regnskapsintegrasjon (Tripletex-bilag for lagerendringer) — `cogs_correction` og `movement.total_cost` er laget for å kunne mates dit senere.

---

## 10. Akseptansetester (skal implementeres som automatiske tester)

Alle med én item `KNIV-1`, lokasjon `MAIN` med mindre annet er sagt. Kost i NOK.

| # | Scenario | Forventet |
|---|---|---|
| T1 | Mottak 10 @ 100, mottak 5 @ 120, salg 12 | COGS = 10×100 + 2×120 = **1 240**; `unit_cost` på salget 103,33; on_hand 3; value 360; avg_cost 120; to `layer_consumption`-rader. |
| T2 | Etter T1: justering `delta: +2` uten unit_cost | unit_cost = **120** (`on_hand_avg`), on_hand 5, value 600. |
| T3 | Lag: 3 @ 100 og 1 @ 140. Justering +2 uten unit_cost | unit_cost = (300+140)/4 = **110**, `cost_source='on_hand_avg'`. |
| T4 | Lag 3 @ 100, 1 @ 140. Justering `new_qty: 1` | delta −3: konsumerer 3 @ 100 (FIFO) → total_cost 300; igjen 1 @ 140. |
| T5 | on_hand 0, ingen lag på MAIN, lag finnes på BUTIKK @ 90. Justering +1 uten kost | unit_cost 90, `cost_source='on_hand_avg_all'`. Ingen lag noe sted, siste purchase_receipt @ 95 → 95, `last_purchase`. Ingen historikk → `422 COST_REQUIRED`. |
| T6 | Justering −5 når on_hand 3 | `422 INSUFFICIENT_STOCK`, ingenting skrevet. |
| T7 | on_hand 0, siste kjøp @ 120. Woo-ordre 2 stk (processing) | `sale` −2, on_hand −2, `cost_estimated=true`, total_cost 240, konsum med `layer_id null`. Deretter mottak 10 @ 130: laget får `qty_remaining 8`, konsumet dekkes (`layer_id` satt, unit_cost 130), salget oppdateres til total_cost 260 / `cost_estimated=false`, `cogs_correction.delta_cost = +20`, on_hand 8. |
| T8 | Samme Woo `order.created`-payload leveres to ganger | Én bevegelse per linje; andre kall svarer `action='ignored'`/`existing=true`. |
| T9 | Ordre i T8 får status `cancelled` | `sale_return` +qty med `unit_cost` = salgets COGS, `stock_state='restored'`. Nytt `cancelled`-webhook → ingenting. |
| T10 | Ordre `deducted` med linje qty 2; `order.updated` med samme linje qty 3 | `sale` −1 med `ref_line='<line>:2'`. Så qty 1 → `sale_return` +2. |
| T11 | Refund med line_item quantity −1 på ordre som har trukket 2 | `sale_return` +1 (`woo_refund`). Samme refund igjen → ignored. Refund på 5 når bare 2 er trukket → +2 (begrenses). |
| T12 | Overføring 4 fra MAIN (lag 3 @ 100 mottatt 1.9, 2 @ 140 mottatt 5.9) til BUTIKK | MAIN: 0 @ 100, 1 @ 140. BUTIKK: lag 3 @ 100 `received_at` 1.9 og 1 @ 140 `received_at` 5.9. Salg 1 på BUTIKK → COGS 100. |
| T13 | Overføring 5 når MAIN har 4 | `422 INSUFFICIENT_STOCK`. |
| T14 | Mottak 10 @ 100, salg 3, reverser mottaket | `409 LAYER_CONSUMED`. Uten salg: reversal −10 fra laget, `qty_received` på PO-linjen tilbake til 0, PO-status tilbake til `sent`. |
| T15 | Reverser salget i T1 | `reversal` +12: lag 10 @ 100 og 2 @ 120 gjenopprettes med opprinnelige `received_at`; on_hand 15; salget får `reversed_by`. |
| T16 | PO i JPY: linje 10 @ 1 500, fx 0,071, mottak med landed 5/enhet | `unit_cost_base = 1500×0,071+5 = 111,5`; movement.unit_cost 111,5; PO-status `received`. Mottak 6 først → `partially_received`, on_order 4. |
| T17 | Mottak 12 på linje med 10 bestilt uten `allow_over_receipt` | `422 OVER_RECEIPT`; med flagg → ok, qty_received 12. |
| T18 | To samtidige `new_qty: 5` når on_hand 3 | Første: +2. Andre (venter på lås): delta 0, ingen bevegelse. on_hand 5. |
| T19 | Etter hvert skrivende kall | `stock_push_queue` har item; `/sync/push-stock` setter Woo `stock_quantity = available` (variasjon via parent-endepunkt); ny kjøring uten endring pusher ingenting. |
| T20 | `verify_integrity()` etter T1–T19 | Ingen avvik: Σ qty per item/loc = on_hand; Σ qty_remaining = max(on_hand,0); udekket = max(−on_hand,0). |
| T21 | `GET /movements?type=sale,sale_return&from=&to=&sku=` med 1 200 rader, limit 500 | 3 sider via cursor, stabil rekkefølge `id desc`, ingen duplikater. |
| T22 | Item med `track_stock=false` | Bevegelser tillatt, aldri push, `skipped` i push-status. |
| T33 | Margin per salg (§6.9): salg 3 stk over to lag (2 @ 100, 1 @ 120); linje økt 1 → 3 → 2 og refundert 1; salg på negativ beholdning dekket av senere mottak; mottak på MAIN → overføring → salg fra BUTIKK; reversert salg | `v_sale_line_cost.cogs = 320` og to kilderader med riktig mottak/PO/leverandør; én rad per ordrelinje med riktig netto; `cost_estimated` `true → false` og `origin` `estimated → purchase`; PO spores gjennom overføringen (`root_layer_id`); reversert salg gir ingen rad; Σ `cogs` = ledgerens COGS. |
| T34 | Landed cost (§6.10): mottak A 10 @ 100 + B 5 @ 400, A solgt 3 (Woo), 4 flyttet til BUTIKK og 1 solgt der, 1 avskrevet; frakt 300 etter verdi | A +10/enhet, B +40/enhet; `to_stock` 250, `to_cogs` 40, `to_other` 10; lagerverdi oppdatert på begge lokasjoner; salgene 330 og 110; `cogs_correction` 40; mottaket kan ikke reverseres (`409 LANDED_COST_POSTED`); reversering av landed cost gir alt tilbake og korreksjonene netto 0. I tillegg: `qty` over to delmottak via PO, `manual` i EUR, avrunding 100/3, reversert salg teller som lager, dekket estimat får frakten. |
| T35 | Batch (§6.11): batchstyrt vare, mottak uten batch; lot L-LATE 10 @ 10 (utløper sist) mottatt før L-EARLY 10 @ 20; salg 12; utgått batch L-OLD; avskriving med navngitt batch; samme batchnummer med annen dato; bare dato | `422 LOT_REQUIRED`; salget tar hele L-EARLY først → COGS 220; salg hopper over utgått batch, justering tar den først; navngitt batch går aldri i minus (`INSUFFICIENT_STOCK`), ukjent batch `LOT_NOT_FOUND`; `LOT_CONFLICT`; batchen får datoen som nummer; salg over beholdning går fortsatt i minus og dekkes av neste mottak i dets batch; vare uten batch er ren FIFO. |
| T36 | Batchen følger enhetene: åpningsbalanse per batch, overføring + reversering, salg + reversering, retur, telling per batch, revaluering, sporing, retting | Idempotent per (sku × lokasjon × batch); batchen beholdes gjennom overføring, reversering og revaluering; retur lander i batchen salget tok fra; `new_qty` + `lot` setter bare den batchen; `get_lot` viser salget med ordre-ref; `update_lot` retter nummer/dato (`LOT_CONFLICT` ved duplikat). |
| T37 | Utgått og disponibel: batcher OK / utløper i dag / utgått, også på ikke-salgbar lokasjon; neste dag | `available` = salgbar beholdning − utgått; utløpsdatoen selv er siste gode dag; Woo får `available`; `lot_expired_sellable=true` tar utgått med igjen; `expire_lots()` legger varen i push-køen én gang per dag uten noen bevegelse; rettet dato gir varen tilbake; avskriving av utgått batch endrer ikke `available`. |
| T39 | Korreksjon til 0 (§3.5b): salg 3 på beholdning 1 → motbevegelse +2 @ estimert kost, 0 på lager, salget ferdig kostet; mottak legger seg i sin helhet; `confirm` og `count` (justering til talt antall, lukker alle åpne for varen); Woo-ordre redusert og kansellert → ingen oppfunnet beholdning (delvis ekte lager kommer tilbake); reversert salg; retur etter telling er ekte vare; varselkø (claim/release); regelen av → gammel oppførsel. |

---

## 11. Teknisk gjennomføring — separat modul, API-lag og UI på toppen

### 11.1 Tre lag, tre eierskap

```
┌──────────────────────────────────────────────────────────────────┐
│ UI (per butikk, bygges fritt)                                     │
│   internal-web: /lager, /varemottak, /stock-adjustments, caser … │
│   bark-internal-web: egne sider                                   │
│   kaller KUN /api/inventory/* over HTTP (fetch med session)       │
├──────────────────────────────────────────────────────────────────┤
│ API-lag (kopiert fra modulen, identisk i alle butikker)           │
│   pages/api/inventory/**  +  lib/inventory/*                      │
│   auth, zod-validering, pg → RPC, Woo-push, Woo-webhook           │
├──────────────────────────────────────────────────────────────────┤
│ Ledger-kjernen (modulen — schema `inv` i butikkens Supabase)      │
│   tabeller, FIFO-funksjoner, views, triggere, outbox              │
│   all forretningslogikk; kan også kalles via supabase.rpc()       │
└──────────────────────────────────────────────────────────────────┘
```

Regelen: **ingen forretningslogikk over kjernen.** API-laget mapper HTTP ↔ jsonb og gjør det Postgres ikke kan (nettverk mot Woo). UI-et har bare presentasjon og skjema-state. Hvis en regel må endres (kostvalg, statusflyt), endres den i én SQL-funksjon og rulles ut som migrasjon til alle butikker — API og UI er uendret.

### 11.2 Modulen er et eget repo: `inventory-ledger`

Opprettes som eget GitHub-repo under Skarpekniver-orgen (struktur i §8). Ingen runtime-avhengighet mellom butikkene — hver butikk har sin kopi av migrasjoner + API-filer, stemplet med versjon. Det er samme modell som CLAUDE.md i v3 foreskriver for deling («kopier med kilde-referanse»), bare satt i system:

- `migrations/` er kanonisk. Hver fil har header `-- inventory-ledger vX.Y.Z` og siste migrasjon setter `inv.settings.schema_version`.
- `api/` er kanonisk. Hver fil har header `// inventory-ledger vX.Y.Z — DO NOT EDIT in the shop repo; change upstream and re-install`.
- `scripts/install.mjs <sti-til-butikk-repo>` kopierer `api/lib/inventory/*` → `lib/inventory/`, `api/pages/api/inventory/**` → `pages/api/inventory/`, og `migrations/*.sql` → `supabase/migrations/<timestamp>_inv_*.sql` (kun filer som ikke finnes fra før), og skriver `inventory-ledger.lock.json` (`{ version, installed_at, files: [sha256…] }`) i butikk-repoet. Kjøres på nytt ved oppgradering; diff vises før overskriving.
- Butikk-spesifikt ligger **utenfor** de kopierte filene: `0090_catalog_adapter_<butikk>.sql` (skrives per butikk, bor i butikkens `supabase/migrations/`), env, cron-registrering, og `lib/inventory/config.js` (én fil per butikk: `{ wooPush: true, defaultLocation: 'MAIN', slackChannel: '#lager' }`).
- Versjonering: semver + git-tag. Breaking = endret jsonb-kontrakt på en RPC eller endret HTTP-respons.

**Git-arbeidsflyt — `inventory-ledger` er master, alltid (ikke-forhandlingsbart):**

1. **All endring i modulen gjøres i repoet `inventory-ledger` via pull request mot `main`.** Dette gjelder migrasjoner, SQL-funksjoner, API-ruter, lib-filer, tester og denne specen. Ingen direkte push til `main`; PR-en kjører `supabase db reset` + SQL-testene + API-testene i CI før merge.
2. **Butikk-repoene (`internal-web`, `bark-internal-web`, …) puller fra master — de skriver aldri tilbake.** Etter merge tagges en versjon, og hver butikk oppdaterer med `node scripts/install.mjs <sti>` (eller `npx inventory-ledger install` når det er pakket), som kopierer inn de nye filene og oppdaterer `inventory-ledger.lock.json`. Den kopieringen committes i butikk-repoet som én commit `chore(inventory): bump inventory-ledger to vX.Y.Z` — etter butikkens egen git-konvensjon (rett på `main` i internal-web, PR i Bark).
3. **Filer som er kopiert fra modulen redigeres aldri lokalt i et butikk-repo.** Oppdager man en feil mens man jobber i en butikk: fiks i `inventory-ledger` → PR → merge → tag → install i butikken. Headeren `DO NOT EDIT in the shop repo` i hver fil + lock-filens sha256 gjør avvik synlige; `scripts/install.mjs --check` feiler hvis en lokal kopi er endret, og kan kjøres i butikkens CI.
4. **Butikk-spesifikt bor i butikken** (katalog-adapter, `lib/inventory/config.js`, env, cron-registrering, UI) og går gjennom butikkens vanlige flyt. Grensen er skarp: er det noe som gjelder alle butikker, hører det hjemme i modulen.
5. Agenter som jobber i et butikk-repo og trenger en endring i modulen, skal stoppe og si fra (eller åpne PR i `inventory-ledger`) — ikke patche kopien lokalt.

### 11.3 Utviklingsmiljø

- Lokal Supabase: `supabase init` + `supabase start` i modul-repoet (Docker). `supabase db reset` kjører alle migrasjoner fra scratch — det er «build»-steget for SQL.
- SQL-tester kjøres med `psql` mot lokal instans: `tests/sql/*.sql` er plain SQL med `DO $$ … ASSERT … $$` (eller pgTAP om agenten foretrekker det). Ett scenario per fil, nummerert som §10 (`t01_fifo.sql`, `t07_negative_cover.sql` …). `npm run test:sql` = reset + kjør alle.
- API-tester: en minimal Next.js-app i `api/` (bare `pages/api/inventory/**` + `lib/inventory/*`) med `next dev` mot lokal Supabase (`INVENTORY_DATABASE_URL=postgres://postgres:postgres@localhost:54322/postgres`) og vitest + `fetch` mot `localhost:3000`. Woo mockes med en liten `msw`-handler for `/wc/v3/products/batch` og `/orders/:id/refunds/:rid`.
- Modulen deployes **ikke** selv — den har ingen Vercel-prosjekt. Den kjører bare inne i butikkenes internal-webs.

### 11.4 Rekkefølge (faser med «ferdig når»)

| Fase | Innhold | Ferdig når |
|---|---|---|
| **1. Kjerne** | `0001`–`0003`: typer, tabeller, indekser, triggere (immutabilitet, outbox, updated_at), `post_movement` m/ FIFO + negativ dekking, `create_adjustment`, `create_transfer`, PO + `receive_purchase_order`, `reverse_*`, views, `verify_integrity`. | T1–T7, T12–T18, T20 grønne som SQL-tester. `supabase db reset` feilfri. |
| **2. Woo-kjerne** | `0004`: `apply_woo_order`, `apply_woo_refund`, `woo_order_sync`, `stock_push_queue` + trigger, `list_stock_push_due`/`mark_stock_pushed`. | T8–T11, T19 (DB-delen), T22 grønne. |
| **3. API-lag** | `lib/inventory/{db,rpc,auth,validate,csv}.js` + alle ruter i §6.1–6.5. Feilmapping (§6.0). Idempotency-Key. CSV-eksport. | vitest mot lokal Supabase: hver rute har minst én happy-path + én feiltest. `npm run build` i `api/`. |
| **4. Woo-integrasjon** | `lib/inventory/woo-order.js` (webhook + HMAC + refund-henting), `woo-push.js` (batch-push, backoff, reconcile), `/sync/*`-ruter, `scripts/backfill-woo-orders.mjs`. | T19 ende-til-ende mot msw-mock. Reconcile rapporterer 0 avvik etter push. |
| **5. Installasjon Skarpekniver** | `0090_catalog_adapter_skarpekniver.sql` (leser v3-Supabase sine `products`/`product_variations`), `scripts/install.mjs` kjørt mot internal-web, `lib/inventory/db.js` med egen pool (`INVENTORY_DATABASE_URL` → v3-Supabase pooler), middleware-allowlist, cron-registrering, `scripts/import-opening-balance-cin7.mjs`. | Åpningsbalanse importert i staging, `verify_integrity` OK, `/sync/reconcile` viser forventede avvik (= Cin7 vs ledger på 0). |
| **6. UI Skarpekniver** | Se §11.6. Bytt `/stock-adjustments`, `/varemottak`, `/lager > movements`, `lib/stock-adjust.js`-kallene i caser/avvik, `supplier-reorder`/`pending-po` → `POST /purchase-orders`. | Drift bruker de nye sidene en uke parallelt med Cin7 før Cin7→Woo-integrasjonen skrus av (§8 pkt 8). |
| **7. Installasjon Bark** | Adapter for Barks Supabase-speil, install, åpningsbalanse fra CSV/Shopify-eksport. | Samme som fase 5. |

Fase 1–4 er modul-repoet alene og kan bygges uten tilgang til butikkene. Fase 5–7 skjer i butikk-repoene.

### 11.5 Hvordan hvert internal-web kobler seg på

**Skarpekniver `internal-web`** (RetoolDB som `DATABASE_URL`): ledgeren bor i v3 sin Supabase (der produktspeilet allerede ligger). Derfor en **egen pool** i `lib/inventory/db.js` på `INVENTORY_DATABASE_URL` (Supabase transaction pooler, 6543, `sslmode=require`, `max: 5`). Alt under `/api/inventory/*` bruker den poolen; ingen cross-DB-joins. Der UI-et i dag joiner `products.current_stock` fra RetoolDB, hentes status i stedet fra `GET /api/inventory/stock?skus=…` (batch, maks 500 SKU-er per kall) og merges klientside — eller via en daglig cron som speiler `inv.v_item_status` inn i RetoolDB-`products` (`current_stock`, `average_cost`) så eksisterende views (`v_product_sales`, forecast, prismonitor) fortsetter å virke uten endring. **Anbefalt: gjør begge** — speilet dekker rapporter, live-kallet dekker drift-sidene.

**`bark-internal-web`**: `inv` bor i barkavenue-Supabase (storefronten), ikke i internal-web sin egen database. `INVENTORY_DATABASE_URL` er derfor påkrevd også her — `lib/inventory/db.js` har **ingen** fallback til `DATABASE_URL` (fra v0.5.0), så en manglende variabel feiler høyt i stedet for å skrive lageret til feil database.

**Auth-wiring:** `lib/inventory/auth.js > requireInventoryAuth(req, res)` godtar `Authorization: Bearer $INVENTORY_API_KEY` eller NextAuth-session, og returnerer `{ by }` (e-post fra session, eller `api-key:<label>`) som alle skrivende ruter putter i `by`. I internal-web delegeres til eksisterende `requireSecretOrSession` med `INVENTORY_API_KEY` som ekstra godkjent secret; i Bark til `assertCronAuth`-mønsteret + `getServerSession`. Webhook-rutene bruker HMAC i stedet og allowlistes i `middleware.js`.

**Cron-wiring:** `pages/api/cron/inventory-push-stock.js`, `inventory-reconcile.js`, `inventory-items-sync.js` er tynne wrappere som kaller funksjonene i `lib/inventory/woo-push.js` og registreres i `CRON_JOBS` + `vercel.json` etter repoets sjekkliste. Selve jobbene bor i modulen; wrapperne er 10 linjer.

### 11.6 Hvordan UI-ene bruker API-et

UI-et snakker **bare HTTP mot `/api/inventory/*`** med session-cookie, aldri `pg`/RPC direkte. Det holder UI-koden fri for SQL og gjør at samme side kan kopieres til neste butikk.

Mønstre per flate (Skarpekniver som eksempel):

| Flate | Kall | Flyt |
|---|---|---|
| Varestatus på produktkort (`/lager`, caser, forecast) | `GET /stock/:sku` | Vis `on_hand` per lokasjon, `available`, `on_order` + `next_delivery`, `avg_cost`. Lag-lista (`layers[]`) vises i en «Kost»-fold. |
| Juster lager (`applyStockDelta`-erstatning) | `POST /adjustments/preview` → vis delta/kost per linje → `POST /adjustments` | Brukeren taster `delta` eller `new_qty`; preview viser «3 → 5, kost 120 (snitt på lager)». `COST_REQUIRED` → vis prisfelt og send på nytt. Respons inneholder `movements[]` → vis som bekreftelse. |
| Ettersending/bytte/knust (caser, avvik) | `POST /adjustments { reason:'ettersending', lines:[{sku, delta:-1}] }` | Erstatter `adjustStockForSend`. Resultatet lagres fortsatt som `stock_adjustment` jsonb på case-/avviksraden (uendret UI-badge), men nå med `adjustment_id` + `movement_id` i stedet for Cin7/Woo-status. Woo-push er automatisk — den gamle `adjustWoo` fjernes. |
| Sett lager til 0 (`zeroStock`) | `POST /adjustments { lines:[{sku, new_qty:0}] }` | Samme ≤3-regel håndheves i UI/case-koden som før (ledgeren bryr seg ikke). |
| Innkjøp (`supplier-reorder`, `pending-po`, JBT auto-PO) | `POST /purchase-orders` (draft) → `POST /:id/status {sent}` | `pending_po` beholdes for leverandør-token-flyten; `markSent` kaller nå `POST /purchase-orders` i stedet for `createPurchaseOrder` i Cin7, og lagrer `inventory_po_id`. |
| Varemottak (`/varemottak`) | `GET /purchase-orders?status=sent,partially_received` → `GET /:id` → `POST /:id/receive` | `goods_receipt_confirmations` (drift bekrefter linje for linje) beholdes som arbeidsflate; «Fullfør mottak» sender bekreftede linjer som `lines[]` med `qty` + ev. overstyrt `unit_cost`. Avvik-Slack som før. Delmottak = flere receive-kall. |
| Movements (`/lager > Vareflyt`) | `GET /movements?sku=&type=&from=&to=&cursor=` | Erstatter `cin7-movements.js`. `kind` for fargekoding, `on_hand_after` som saldo-kolonne, «Last mer» på `next_cursor`, «Eksporter» = `exportUrl('/movements', filtre, 'xlsx'|'pdf'|'csv')` (§6.0.1). |
| Stock adjustments-liste (`/stock-adjustments`) | `GET /adjustments` → `GET /adjustments/:id` → `POST /:id/reverse` | Erstatter `cin7-stock-adjustments.js`; ingen lazy-henting lenger (alt er lokalt). |
| Overføring lager → butikk | `POST /transfers` | Ny side/fane; refill-flyten (`refill-butikk-daily`) kan senere poste transfers automatisk når plukket er bekreftet. |
| Lager-helse (dashboard) | `GET /stock?negative=1`, `GET /stock?below_reorder=1`, `GET /sync/status` | Kort på forsiden: negative varer (udekket konsum), under bestillingspunkt, push-kø/feil. |

Klient-helper (kopieres med modulen, `lib/inventory/client.js`, **kun fetch**, ingen `pg`-import så den er trygg i React):

```js
export async function inv(path, { method = 'GET', body, idempotencyKey } = {}) {
  const res = await fetch(`/api/inventory${path}`, {
    method,
    headers: { 'Content-Type': 'application/json', ...(idempotencyKey ? { 'Idempotency-Key': idempotencyKey } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  const json = await res.json().catch(() => ({}));
  if (!res.ok) throw Object.assign(new Error(json?.error?.message || res.statusText), { code: json?.error?.code, details: json?.error?.details, status: res.status });
  return json;
}
// Bruk: const { data, next_cursor } = await inv('/movements?sku=KNIV-1&type=sale');
//       await inv('/adjustments', { method: 'POST', body: {...}, idempotencyKey: crypto.randomUUID() });
```

UI-regler: alle skrivende knapper sender `Idempotency-Key` (dobbeltklikk/retry er trygt); feilkoder fra §6.0 mappes til brukertekst ett sted (`lib/inventory/errors.js`: `INSUFFICIENT_STOCK → «Ikke nok på lager (3 på MAIN)»`); etter et skriv re-hentes status fra `GET /stock/:sku` i stedet for å regne lokalt.

### 11.7 Eksterne konsumenter (ikke UI)

- **skarpekniverv3 / Bark-storefront**: trenger ikke API-et — `available` kan leses direkte fra `inv.v_item_status` i samme Supabase (read-only view, `grant select` til `anon`/`service_role` etter behov), eller fortsette å lese Woo `stock_quantity` som pushes. Anbefalt: fortsett med Woo-feltet (ingen endring i v3), men eksponér viewet for «lagerstatus i sanntid»-features senere.
- **Agenter/Jarvis/Retool**: `Authorization: Bearer $INVENTORY_API_KEY` mot samme ruter. `GET /stock`, `GET /movements` og `GET /reports/cogs` er laget for det.
- **Regnskap (senere)**: `GET /reports/cogs` + `GET /valuation` er de to tallene et bilag trenger.
- **Margin/salgsrapporter (§6.9)**: butikkens inntektslinjer joines mot `inv.v_sale_line_cost`; sporing til innkjøp via `inv.v_sale_cost_source`.

### 11.8 Definition of done per butikk

`verify_integrity()` tom; `/sync/reconcile` 0 avvik to dager på rad; alle UI-flater i §11.6 byttet og gamle Cin7-kall fjernet (grep etter `cin7Request` i lager-/varemottak-/case-kode gir 0 treff utenfor `sync-products`/`sync-suppliers`); `inventory-ledger.lock.json` sjekket inn; CLAUDE.md i butikk-repoet har en kort «Inventory ledger»-seksjon som peker hit.

---

## 12. Åpne punkter (avklares under bygging, ikke blokkerende)

- Butikk Vulkan: egen lokasjon med `sellable_online=false`, eller del av nett-tilgjengelig beholdning? Påvirker hva som pushes til Woo. Default i spec: egen lokasjon, `sellable_online=true` (samme som i dag der alt teller), kan endres per lokasjon når som helst.
- Kassesalg i butikk går i dag gjennom Woo (`Kontant (Cashier)`) — de kommer dermed inn som vanlige Woo-ordre og trekker fra default-lokasjon med mindre POS setter `meta_data.inv_location='BUTIKK'`.
- Laks & Vilt / B2B-ordrer som lages i Woo trekker automatisk; de som faktureres utenom Woo må registreres via `POST /sales`.
- Eksponering via PostgREST (`supabase.rpc('…')`) krever at `inv` legges til i «Exposed schemas» i Supabase, eller tynne `public.inv_*`-wrappere. Ikke nødvendig når alt går via internal-web, men greit å ha for v3/Retool.
