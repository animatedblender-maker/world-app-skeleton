/**
 * Home Feed soft follow_graph lane (Instagram relationship signal).
 *
 * Soft: never blocks the three-lane weave; 2.5s timeout → empty follow inject.
 * Followees &lt;6h get light interleave toward the head without wiping variety.
 */
import { pool } from '../db.js';
import {
  adultContentSqlFilter,
} from '../moderation/nsfw.js';
import {
  seedAuthorSqlFilter,
  seedHubCatalogSqlFilter,
} from '../catalog/seed-catalog.js';
import { loadHubsFollowingIds } from './hubs-youtube-dnn.js';

export const HOME_FOLLOW_IDS_CAP = 200;
export const HOME_FOLLOW_LOOKBACK = '5 days';
export const HOME_FOLLOW_PIN_MS = 6 * 3600_000;
export const HOME_FOLLOW_FETCH_TIMEOUT_MS = 2500;

export type FollowGraphRow = {
  id: string;
  created_at: Date | string;
  author_id?: string | null;
  media_url?: string | null;
  media_path?: string | null;
  shared_post_id?: string | null;
  [key: string]: unknown;
};

export async function loadHomeFollowingIds(viewerId: string): Promise<string[]> {
  const ids = await loadHubsFollowingIds(viewerId);
  return ids.slice(0, HOME_FOLLOW_IDS_CAP);
}

function postAgeMs(row: { created_at: Date | string }, now = Date.now()): number {
  const t = new Date(row.created_at).getTime();
  return Number.isFinite(t) ? Math.max(0, now - t) : Number.POSITIVE_INFINITY;
}

export function isHomeFollowPinRow(
  row: { created_at: Date | string },
  now = Date.now(),
): boolean {
  return postAgeMs(row, now) < HOME_FOLLOW_PIN_MS;
}

/** Recent public posts from followees — index-friendly author_id = ANY. */
export async function fetchHomeFollowGraphRows<T extends FollowGraphRow>(opts: {
  followingIds: string[];
  limit: number;
  selectSql: string;
  under18: boolean;
  viewerEmail?: string | null;
}): Promise<T[]> {
  const ids = [
    ...new Set(opts.followingIds.map((id) => String(id).trim()).filter(Boolean)),
  ].slice(0, HOME_FOLLOW_IDS_CAP);
  if (!ids.length) return [];
  const want = Math.min(Math.max(opts.limit, 1), 48);
  const adult = adultContentSqlFilter(opts.under18, 'p');
  const email = opts.viewerEmail ?? null;
  const { rows } = await pool.query<T>(
    `
    select ${opts.selectSql}
    from public.posts p
    left join public.profiles pr on pr.user_id = p.author_id
    where p.author_id = any($1::uuid[])
      and p.visibility = 'public'
      and coalesce(p.moderation_status, 'active') not in ('hidden', 'deleted')
      and coalesce(p.body, '') not ilike '%__story__%'
      and p.created_at > now() - $3::interval
      and p.media_url is not null
      and length(trim(p.media_url)) > 4
      ${adult}
      ${seedAuthorSqlFilter('pr', email)}
      ${seedHubCatalogSqlFilter('p', email)}
    order by p.created_at desc, p.id desc
    limit $2
    `,
    [ids, want, HOME_FOLLOW_LOOKBACK],
  );
  return rows;
}

/**
 * Soft race: follow fetch or timeout → []. Never blocks Home first paint.
 */
export async function softFetchHomeFollowGraph<T extends FollowGraphRow>(opts: {
  viewerId: string;
  limit: number;
  selectSql: string;
  under18: boolean;
  viewerEmail?: string | null;
  mediaAliasKeys: (row: T) => string[];
}): Promise<{ followingIds: string[]; followRows: T[] }> {
  const empty = { followingIds: [] as string[], followRows: [] as T[] };
  if (!opts.viewerId) return empty;

  const work = async (): Promise<{ followingIds: string[]; followRows: T[] }> => {
    try {
      const followingIds = await loadHomeFollowingIds(opts.viewerId);
      if (!followingIds.length) return { followingIds, followRows: [] };
      const followRows = await fetchHomeFollowGraphRows<T>({
        followingIds,
        limit: opts.limit,
        selectSql: opts.selectSql,
        under18: opts.under18,
        viewerEmail: opts.viewerEmail,
      });
      return { followingIds, followRows };
    } catch (err: any) {
      console.warn('[feed] follow_graph failed', err?.message ?? err);
      return empty;
    }
  };

  return Promise.race([
    work(),
    new Promise<{ followingIds: string[]; followRows: T[] }>((resolve) =>
      setTimeout(() => resolve(empty), HOME_FOLLOW_FETCH_TIMEOUT_MS),
    ),
  ]);
}

/**
 * Merge follow_graph into woven pool (dedupe by id + media aliases).
 * Prefer followee posts &lt;6h toward the head via light interleave.
 */
export function mergeFollowGraphIntoHomePool<T extends FollowGraphRow>(opts: {
  woven: T[];
  followRows: T[];
  want: number;
  mediaAliasKeys: (row: T) => string[];
}): { pool: T[]; followPinIds: Set<string> } {
  const { woven, followRows, want, mediaAliasKeys } = opts;
  const followPinIds = new Set<string>();
  if (!followRows.length) return { pool: woven.slice(0, want), followPinIds };

  const seenIds = new Set(woven.map((r) => r.id));
  const seenMedia = new Set(woven.flatMap((r) => mediaAliasKeys(r)));
  const fresh: T[] = [];
  const rest: T[] = [];
  for (const row of followRows) {
    if (seenIds.has(row.id)) continue;
    if (mediaAliasKeys(row).some((k) => seenMedia.has(k))) continue;
    seenIds.add(row.id);
    for (const k of mediaAliasKeys(row)) seenMedia.add(k);
    if (isHomeFollowPinRow(row)) {
      followPinIds.add(row.id);
      fresh.push(row);
    } else {
      rest.push(row);
    }
  }

  const out: T[] = [];
  const used = new Set<string>();
  let wi = 0;
  let fi = 0;
  while (out.length < want && (wi < woven.length || fi < fresh.length)) {
    const preferFollow = out.length % 3 === 1 && fi < fresh.length;
    if (preferFollow) {
      const row = fresh[fi++]!;
      if (!used.has(row.id)) {
        used.add(row.id);
        out.push(row);
      }
      continue;
    }
    if (wi < woven.length) {
      const row = woven[wi++]!;
      if (!used.has(row.id)) {
        used.add(row.id);
        out.push(row);
      }
      continue;
    }
    if (fi < fresh.length) {
      const row = fresh[fi++]!;
      if (!used.has(row.id)) {
        used.add(row.id);
        out.push(row);
      }
    }
  }
  for (const row of [...fresh.slice(fi), ...rest, ...woven.slice(wi)]) {
    if (out.length >= want) break;
    if (used.has(row.id)) continue;
    used.add(row.id);
    out.push(row);
  }
  return { pool: out, followPinIds };
}
