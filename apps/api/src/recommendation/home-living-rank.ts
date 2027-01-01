/**
 * Living Home Feed post-pass (Instagram-class MVP).
 *
 * Applied after weave/diversify, before final official must-see pin:
 *  1. Author + media-family consecutive caps
 *  2. Freshness floor (~20% of page &lt;48h when inventory exists)
 *  3. Explore ε≈0.12 arterial inject from leftovers
 *
 * Follow-graph soft pins stay out of this module (WIP elsewhere).
 */
export const HOME_EXPLORE_EPSILON = 0.12;
export const HOME_FRESH_MS = 48 * 3600_000;

export type LivingRankRow = {
  id: string;
  author_id?: string | null;
  created_at: Date | string;
  like_count?: number | null;
  comment_count?: number | null;
  /** Opaque family key from caller (shortform / hub / tiktok / image / other). */
  family: string;
};

function postAgeMs(row: LivingRankRow, now = Date.now()): number {
  const t = new Date(row.created_at).getTime();
  return Number.isFinite(t) ? Math.max(0, now - t) : Number.POSITIVE_INFINITY;
}

function isFresh(row: LivingRankRow, now = Date.now()): boolean {
  return postAgeMs(row, now) < HOME_FRESH_MS;
}

/** No more than 2 consecutive same author; no more than 3 consecutive same family. */
export function hardRerankHomeCaps<T extends LivingRankRow>(
  rows: T[],
  want: number,
): T[] {
  if (rows.length <= 2) return rows.slice(0, want);
  const remaining = [...rows];
  const out: T[] = [];

  const authorBreaks = (row: T): boolean => {
    if (out.length < 2) return false;
    const a = String(row.author_id ?? '');
    if (!a) return false;
    return (
      String(out[out.length - 1]?.author_id ?? '') === a &&
      String(out[out.length - 2]?.author_id ?? '') === a
    );
  };
  const familyBreaks = (row: T): boolean => {
    if (out.length < 3) return false;
    const fam = row.family;
    return (
      out[out.length - 1]!.family === fam &&
      out[out.length - 2]!.family === fam &&
      out[out.length - 3]!.family === fam
    );
  };

  while (out.length < want && remaining.length) {
    let idx = remaining.findIndex((row) => !authorBreaks(row) && !familyBreaks(row));
    if (idx < 0) idx = 0;
    out.push(remaining.splice(idx, 1)[0]!);
  }
  return out;
}

/** If page is &lt;20% fresh and pool has fresh rows, swap stale tail slots. */
export function applyHomeFreshnessFloor<T extends LivingRankRow>(
  served: T[],
  pool: T[],
): T[] {
  if (served.length < 5) return served;
  const now = Date.now();
  const freshCount = served.filter((r) => isFresh(r, now)).length;
  if (freshCount / served.length >= 0.2) return served;

  const servedIds = new Set(served.map((r) => r.id));
  const freshPool = pool.filter((r) => !servedIds.has(r.id) && isFresh(r, now));
  if (!freshPool.length) return served;

  const need = Math.ceil(served.length * 0.2) - freshCount;
  if (need <= 0) return served;

  const out = [...served];
  let fi = 0;
  for (let i = out.length - 1; i >= 0 && fi < need && fi < freshPool.length; i--) {
    const cur = out[i]!;
    if (isFresh(cur, now)) continue;
    out[i] = freshPool[fi++]!;
  }
  return out;
}

/**
 * ε≈0.12 explore inject — replace ~1 in 8 slots (or ~12% page chance)
 * with young / low-impression / opportunity leftovers.
 */
export function injectHomeExploreSlots<T extends LivingRankRow>(
  served: T[],
  leftovers: T[],
  opportunity?: Map<string, number>,
): T[] {
  if (served.length < 4 || !leftovers.length) return served;
  const pageHit = Math.random() < HOME_EXPLORE_EPSILON;
  const slotN = Math.floor(served.length / 8);
  const injectN = Math.max(pageHit ? 1 : 0, slotN);
  if (injectN <= 0) return served;

  const used = new Set(served.map((r) => r.id));
  const scored = leftovers
    .filter((r) => !used.has(r.id))
    .map((r) => {
      const ageH = postAgeMs(r) / 3_600_000;
      const young = ageH < 72 ? 1 : 0;
      const opp = opportunity?.get(String(r.author_id ?? '')) ?? 0;
      const impressions =
        Number(r.like_count ?? 0) + Number(r.comment_count ?? 0);
      const lowImp = impressions < 20 ? 1 : 0;
      return { r, score: opp * 2 + young + lowImp * 0.5 - ageH / 500 };
    })
    .sort((a, b) => b.score - a.score);
  if (!scored.length) return served;

  const out = [...served];
  let inj = 0;
  const headProtect = Math.max(2, Math.floor(out.length * 0.35));
  for (let i = out.length - 1; i >= headProtect && inj < injectN; i--) {
    const next = scored.find((s) => !used.has(s.r.id));
    if (!next) break;
    out[i] = next.r;
    used.add(next.r.id);
    inj += 1;
  }
  if (inj > 0) console.log('[feed] explore inject', inj);
  return out;
}

/** Caps → freshness → explore. Protect `protectIds` (e.g. official must-see) at the head. */
export function applyLivingHomePostPass<T extends LivingRankRow>(opts: {
  body: T[];
  candidatePool: T[];
  want: number;
  protectIds?: Set<string>;
  opportunity?: Map<string, number>;
}): T[] {
  const protect = opts.protectIds ?? new Set<string>();
  const head = opts.body.filter((r) => protect.has(r.id));
  let body = opts.body.filter((r) => !protect.has(r.id));
  const pool = opts.candidatePool;

  body = hardRerankHomeCaps(body, Math.max(0, opts.want - head.length));
  body = applyHomeFreshnessFloor(body, pool);
  try {
    body = injectHomeExploreSlots(body, pool, opts.opportunity);
  } catch {
    /* soft — explore still uses young/low-impression when opportunity missing */
  }
  body = hardRerankHomeCaps(body, Math.max(0, opts.want - head.length));

  const out = [...head, ...body];
  const seen = new Set<string>();
  const deduped: T[] = [];
  for (const row of out) {
    if (seen.has(row.id)) continue;
    seen.add(row.id);
    deduped.push(row);
    if (deduped.length >= opts.want) break;
  }
  return deduped;
}
