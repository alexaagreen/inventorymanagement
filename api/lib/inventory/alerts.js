// inventory-ledger v0.16.0 — DO NOT EDIT in the shop repo; change upstream and re-install.
//
// Slack alert when stock was corrected to 0 (spec §3.5b). The ledger records the correction in
// inv.zero_correction; this sends ONE message per correction, asking a human to confirm or count.
//
//   Token    INVENTORY_SLACK_BOT_TOKEN (falls back to SLACK_BOT_TOKEN) — bot must be in the channel
//   Channel  INVENTORY_SLACK_CHANNEL, else inventoryConfig.slackChannel
//   Links    INVENTORY_UI_BASE_URL (falls back to BASE_URL / NEXTAUTH_URL) + /inventory/zero-corrections
//
// Not configured → nothing is claimed; the corrections stay in the queue (7 days) and are announced
// once it is. A message that cannot be sent is put back. Never throws: an alert must not fail a sale.
import { rpc } from './rpc';
import { inventoryConfig } from './config';

const num = (n) => Number(n).toLocaleString('nb-NO', { maximumFractionDigits: 3 });

export function alertConfig() {
  const token = process.env.INVENTORY_SLACK_BOT_TOKEN || process.env.SLACK_BOT_TOKEN || '';
  const channel = process.env.INVENTORY_SLACK_CHANNEL || inventoryConfig?.slackChannel || '';
  const base = String(process.env.INVENTORY_UI_BASE_URL || process.env.BASE_URL || process.env.NEXTAUTH_URL || '').replace(/\/+$/, '');
  return { token, channel, base, enabled: Boolean(token && channel) };
}

/** Text of the alert for one correction (exported for tests). */
export function zeroCorrectionText(z, base = '') {
  const t = z.trigger || {};
  const what = t.type === 'sale' ? 'Salg' : 'Uttak';
  const link = base ? `${base}/inventory/zero-corrections?open=${z.id}` : null;
  return [
    `:warning: *${z.sku}*${z.item_name ? ` — ${z.item_name}` : ''} gikk i minus og er korrigert til 0`,
    `${what} ${t.reference || ''} på ${num(Math.abs(Number(t.qty)))} stk, men lageret viste ${num(z.on_hand_before)} (${z.location}). Mangler *${num(z.qty)}* stk.`,
    'Stemmer det at hylla er tom nå, eller ligger det varer der?',
    link ? `<${link}|Bekreft 0 eller legg inn talt antall>` : 'Bekreft 0 eller legg inn talt antall under Varelager → Corrections to 0.',
  ].join('\n');
}

let running = null;

/** Announce corrections that have not been announced yet. Returns { sent, failed, skipped? }. */
export function notifyZeroCorrections({ limit = 20, timeoutMs = 4000 } = {}) {
  if (running) return running;
  running = run({ limit, timeoutMs }).finally(() => { running = null; });
  return running;
}

async function run({ limit, timeoutMs }) {
  const cfg = alertConfig();
  if (!cfg.enabled) return { sent: 0, failed: 0, skipped: 'not_configured' };
  let rows;
  try {
    rows = await rpc('claim_zero_correction_alerts', [limit]);
  } catch (err) {
    // Migration 0103 not applied yet, or the database is away — never the caller's problem.
    return { sent: 0, failed: 0, skipped: err?.message || 'claim_failed' };
  }
  let sent = 0;
  const failed = [];
  for (const z of rows || []) {
    try {
      const res = await fetch('https://slack.com/api/chat.postMessage', {
        method: 'POST',
        headers: { Authorization: `Bearer ${cfg.token}`, 'Content-Type': 'application/json; charset=utf-8' },
        body: JSON.stringify({ channel: cfg.channel, text: zeroCorrectionText(z, cfg.base), unfurl_links: false }),
        signal: AbortSignal.timeout(timeoutMs),
      });
      const json = await res.json().catch(() => ({}));
      if (!res.ok || !json.ok) throw new Error(json.error || `HTTP ${res.status}`);
      sent += 1;
    } catch (err) {
      console.warn('[inventory/alerts] Slack alert failed:', err?.message || err);
      failed.push(z.id);
    }
  }
  if (failed.length) await rpc('release_zero_correction_alerts', [failed]).catch(() => {});
  return { sent, failed: failed.length };
}
