# inventory-ledger

FIFO-varelager (inventory ledger) for WooCommerce-butikker, bygget som et Postgres-schema
(`inv`) + et tynt HTTP-API som installeres i hver butikks internal-web.

- **Spesifikasjon:** [`docs/spec.md`](docs/spec.md)
- **Regler for agenter og utviklere:** [`CLAUDE.md`](CLAUDE.md) — dette repoet er master;
  all endring via PR hit, butikkene puller versjonerte kopier.

## Status

| Fase | Innhold | Status |
|---|---|---|
| 1 | Kjerne: schema, FIFO, justering, overføring, PO/mottak, reversering, views | ✅ |
| 2 | Woo-kjerne i SQL: ordre/refund, push-kø | ✅ |
| 3 | API-lag (`api/`) | ✅ |
| 4 | Woo-integrasjon: webhook, push-worker, reconcile | ✅ |
| 5 | v0.5: install-script, katalog-adapter (nettbutikk-speil), grants, åpningsbalanse | ✅ |
| 6 | Bark: installasjon + UI i bark-internal-web | 🚧 |
| 7 | Skarpekniver | ⏳ |

Siste versjon: **v0.17.0** — status på varen (`active`, `do_not_purchase`, `deprecated`; de to siste kan ikke legges på nye innkjøpsordrer) og matinformasjon: `ingredients`, `allergens`, `storage_advice` (spec §6.15).

Forrige: **v0.16.0** — produktdata på varen (spec §6.14): merke, bilder, priser, tagger, kategorier, tekst og vekt lagres fra Woo i samme varesynk som før, butikkspesifikke data i `attributes_store`, en intern lekeplass i `attributes_ops` (`attributes` er fortsatt systemverdiene), og alt samlet i viewet `inv.v_product`.

Før det: **v0.15.0** — korreksjon til 0 (spec §3.5b): lageret blir aldri stående i minus. Et salg som tar beholdningen under 0 får straks en motbevegelse «Correction to 0», en åpen sak under `/zero-corrections` og et Slack-varsel som ber noen bekrefte at hylla er tom eller legge inn talt antall. Mottak legger seg deretter i sin helhet på lager. Kan slås av med `inv.settings.negative_correct_to_zero = false`.

Før det: **v0.14.0** — vedlegg på innkjøpsdokumenter (spec §6.12): PDF, bilde, EHF/XML, CSV og Excel kan lastes opp over API-et på innkjøpsordre, varemottak og landed cost (rå body, multipart eller base64), og innkjøpsordre/mottak kan adresseres med nummer (`PO-01401`) i stedet for uuid. Agent-guiden dekker hele innkjøpet fra bestilling til mottak. Forrige: v0.13.0 — batch og utløpsdato (§6.11).

## Kom i gang

```bash
export DATABASE_URL=postgres://postgres:postgres@localhost:54322/postgres
npm run db:reset     # kjør alle migrasjoner fra scratch
npm run test:sql     # akseptansetester (spec §10)
```

Krever Postgres ≥ 15 og `psql` på PATH.
