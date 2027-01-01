/**
 * YouTube DNN-style (Covington et al. RecSys 2016) Phase-1 heuristic for Hubs For you.
 *
 * Two-stage funnel:
 *   1. Candidate generation — union of tagged sources → hundreds
 *   2. Ranking — expected watch time (+ example-age freshness), not CTR
 *
 * No full DNN training; mirrors the paper architecture with warehouse stats.
 */
import { pool } from '../db.js';
import {
  seedAuthorSqlFilter,
  seedHubCatalogSqlFilter,
} from '../catalog/seed-catalog.js';
import { adultContentSqlFilter } from '../moderation/nsfw.js';
import { annCandidates, mindEmbeddingsEnabled } from './mind-embeddings.js';

export type HubsCandidateSource =
  | 'slug_round_robin'
  | 'follow_graph'
  | 'similar_to_recent'
  | 'fresh_explore';

/** Thin LongForm row shape — structurally compatible with shelf RawPostRow. */
export type HubsDnnRow = {
  id: string;
  title: string | null;
  body: string | null;
  media_type: string;
  media_url: string | null;
  media_path?: string | null;
  thumb_url: string | null;
  like_count: number;
  comment_count: number;
  created_at: Date | string;
  updated_at?: Date | string | null;
  feed_at?: Date | string | null;
  stream_uid?: string | null;
  country_code: string | null;
  country_name: string | null;
  author_id: string;
  hub_slug: string | null;
  shared_post_id?: string | null;
  moderation_status?: string | null;
  author_name: string | null;
  author_username: string | null;
  author_avatar: string | null;
};

export type HubsTaggedRow = {
  row: HubsDnnRow;
  source: HubsCandidateSource;
};

/** Columns used for expected-watch-time proxy (real recsys_item_stats schema). */
export type HubsItemStats = {
  impressions: number;
  dwells: number;
  likes: number;
  hides: number;
  not_interested: number;
  watch_complete: number;
  quality_score: number;
};

/** ~12% of candidate slots from fresh_explore (paper-style explore). */
export const HUBS_FRESH_EXPLORE_FRACTION = 0.12;

/** Content-age half-life prior for Hubs (hours). Paper: example age; here content age. */
export const HUBS_EXAMPLE_AGE_TAU_HOURS = 240;

/** Synthetic LongForm duration prior (hours) when posts lack duration. */
export const HUBS_DURATION_HOURS_CAPPED = 1.0;

const FOLLOW_IDS_CAP = 200;
const FOLLOW_LOOKBACK = '5 days';
const FRESH_WINDOW = '48 hours';
const FRESH_IMP_CAP = 25;

const HUBS_SELECT = (slugSelect: string) => `
  p.id, p.title, p.body, p.media_type, p.media_url, p.media_path, p.thumb_url,
  p.stream_uid,
  p.like_count, p.comment_count, p.created_at, p.updated_at,
  p.created_at as feed_at,
  p.country_code, p.country_name,
  p.author_id, p.shared_post_id, ${slugSelect},
  coalesce(p.moderation_status, 'active') as moderation_status,
  pr.display_name as author_name, pr.username as author_username, pr.avatar_url as author_avatar
`;

/** LongForm / hub stamps only — never Sparks ShortForm. */
const LONGFORM_SQL = `
  and p.media_type = 'video'
  and p.media_url is not null
  and length(trim(p.media_url)) > 8
  and coalesce(p.body, '') not ilike '%__story__%'
  and coalesce(p.body, '') not ilike '%__spark__%'
  and (
    coalesce(p.media_path, '') like '%/LongForm/%'
    or lower(coalesce(p.body, '')) like '%__hub_origin__%'
    or lower(coalesce(p.body, '')) like '%__hub_channel__%'
    or lower(coalesce(p.media_url, '')) like '%/longform/%'
  )
`;

/**
 * Expected watch time proxy from recsys_item_stats.
 * Prefer watch completion over likes/CTR (YouTube DNN objective).
 *
 *   completion = watch_complete / max(impressions, 1)
 *   ewt ≈ completion * duration_hours_capped
 *        + soft dwell rate + tiny quality prior
 *   likes/CTR are weak secondary signals only
 */
export function hubsExpectedWatchTimeScore(stats: HubsItemStats | null | undefined): number {
  if (!stats) return 0;
  const impressions = Math.max(1, Number(stats.impressions) || 0);
  const watchComplete = Math.max(0, Number(stats.watch_complete) || 0);
  const dwells = Math.max(0, Number(stats.dwells) || 0);
  const likes = Math.max(0, Number(stats.likes) || 0);
  const hides = Math.max(0, Number(stats.hides) || 0);
  const notInterested = Math.max(0, Number(stats.not_interested) || 0);
  const quality = Number(stats.quality_score) || 0;

  const completion = watchComplete / impressions;
  const dwellRate = dwells / impressions;
  const likeRate = likes / impressions;
  const hideRate = (hides + notInterested) / impressions;

  // Primary: expected watch hours proxy (completion × capped LongForm duration).
  let ewt = completion * HUBS_DURATION_HOURS_CAPPED * 4.2;
  // Dwell supports partial watches when complete events are sparse.
  ewt += Math.min(1.2, dwellRate * 1.6);
  // Likes/CTR are weak — paper optimizes watch time, not clicks.
  ewt += Math.min(0.35, likeRate * 0.8);
  // Soft quality prior for cold items with engagement strength but few completes.
  ewt += Math.max(-0.4, Math.min(0.55, quality * 0.08));
  ewt -= Math.min(1.2, hideRate * 2.0);

  return ewt;
}

/** Example-age / freshness prior: exp(-age_hours / 240). */
export function hubsExampleAgeBoost(ageHours: number): number {
  const h = Math.max(0, Number(ageHours) || 0);
  return Math.exp(-h / HUBS_EXAMPLE_AGE_TAU_HOURS);
}

export async function loadHubsFollowingIds(viewerId: string): Promise<string[]> {
  const { rows } = await pool.query<{ following_id: string }>(
    `
    select following_id
    from public.user_follows
    where follower_id = $1::uuid
    order by created_at desc
    limit $2
    `,
    [viewerId, FOLLOW_IDS_CAP]
  );
  return rows.map((r) => String(r.following_id)).filter(Boolean);
}

/**
 * follow_graph — recent LongForm from followees.
 */
export async function fetchHubsFollowGraphCandidates(opts: {
  followingIds: string[];
  limit: number;
  slugSelect: string;
  under18: boolean;
  viewerEmail?: string | null;
}): Promise<HubsTaggedRow[]> {
  const ids = [
    ...new Set(opts.followingIds.map((id) => String(id).trim()).filter(Boolean)),
  ].slice(0, FOLLOW_IDS_CAP);
  if (!ids.length) return [];
  const want = Math.min(Math.max(opts.limit, 1), 48);
  const adult = adultContentSqlFilter(opts.under18, 'p');
  const email = opts.viewerEmail ?? null;
  try {
    const { rows } = await pool.query<HubsDnnRow>(
      `
      select ${HUBS_SELECT(opts.slugSelect)}
      from public.posts p
      left join public.profiles pr on pr.user_id = p.author_id
      where p.author_id = any($1::uuid[])
        and p.visibility = 'public'
        and coalesce(p.moderation_status, 'active') not in ('hidden', 'deleted')
        and p.created_at > now() - $3::interval
        ${LONGFORM_SQL}
        ${adult}
        ${seedAuthorSqlFilter('pr', email)}
        ${seedHubCatalogSqlFilter('p', email)}
      order by p.created_at desc, p.id desc
      limit $2
      `,
      [ids, want, FOLLOW_LOOKBACK]
    );
    return rows.map((row) => ({ row, source: 'follow_graph' as const }));
  } catch (err: any) {
    console.warn('[hubs-dnn] follow_graph failed', err?.message ?? err);
    return [];
  }
}

/**
 * fresh_explore — posts created_at < 48h with low impressions (~12% of slots).
 */
export async function fetchHubsFreshExploreCandidates(opts: {
  limit: number;
  slugSelect: string;
  under18: boolean;
  viewerEmail?: string | null;
}): Promise<HubsTaggedRow[]> {
  const want = Math.min(Math.max(opts.limit, 1), 36);
  const adult = adultContentSqlFilter(opts.under18, 'p');
  const email = opts.viewerEmail ?? null;
  try {
    const { rows } = await pool.query<HubsDnnRow>(
      `
      select ${HUBS_SELECT(opts.slugSelect)}
      from public.posts p
      left join public.profiles pr on pr.user_id = p.author_id
      left join public.recsys_item_stats s on s.content_id = p.id
      where p.visibility = 'public'
        and coalesce(p.moderation_status, 'active') not in ('hidden', 'deleted')
        and p.created_at > now() - $3::interval
        and coalesce(s.impressions, 0) < $2
        ${LONGFORM_SQL}
        ${adult}
        ${seedAuthorSqlFilter('pr', email)}
        ${seedHubCatalogSqlFilter('p', email)}
      order by p.created_at desc, p.id desc
      limit $1
      `,
      [want, FRESH_IMP_CAP, FRESH_WINDOW]
    );
    return rows.map((row) => ({ row, source: 'fresh_explore' as const }));
  } catch (err: any) {
    // recsys_item_stats may be missing — fall back to age-only fresh LongForm.
    try {
      const { rows } = await pool.query<HubsDnnRow>(
        `
        select ${HUBS_SELECT(opts.slugSelect)}
        from public.posts p
        left join public.profiles pr on pr.user_id = p.author_id
        where p.visibility = 'public'
          and coalesce(p.moderation_status, 'active') not in ('hidden', 'deleted')
          and p.created_at > now() - $2::interval
          ${LONGFORM_SQL}
          ${adult}
          ${seedAuthorSqlFilter('pr', email)}
          ${seedHubCatalogSqlFilter('p', email)}
        order by p.created_at desc, p.id desc
        limit $1
        `,
        [want, FRESH_WINDOW]
      );
      return rows.map((row) => ({ row, source: 'fresh_explore' as const }));
    } catch (err2: any) {
      console.warn('[hubs-dnn] fresh_explore failed', err2?.message ?? err2);
      return [];
    }
  }
}

/**
 * similar_to_recent — ANN around recent hub watches / affinity hubs when embeddings
 * are available; otherwise returns [] (ranker still soft-boosts via bubble/knn).
 */
export async function fetchHubsSimilarToRecentCandidates(opts: {
  viewerId: string;
  limit: number;
  slugSelect: string;
  under18: boolean;
  viewerEmail?: string | null;
  excludeIds?: string[];
}): Promise<HubsTaggedRow[]> {
  if (!mindEmbeddingsEnabled()) return [];
  const want = Math.min(Math.max(opts.limit, 1), 40);
  const exclude = new Set(
    (opts.excludeIds ?? []).map((id) => String(id).trim()).filter(Boolean)
  );

  let queryText = '';
  try {
    const { rows: recent } = await pool.query<{
      title: string | null;
      hub_slug: string | null;
      body: string | null;
    }>(
      `
      select left(coalesce(p.title, ''), 120) as title,
             p.hub_slug,
             left(coalesce(p.body, ''), 80) as body
      from public.entity_engagement_events e
      join public.posts p on p.id = e.content_id
      where e.entity_id = $1::uuid
        and e.content_id is not null
        and e.event_type in (
          'EngagementHubVideoOpened',
          'EngagementWatchComplete',
          'EngagementScrollDwell',
          'EngagementLiked'
        )
        and e.occurred_at > now() - interval '21 days'
        and p.media_type = 'video'
        and (
          coalesce(p.media_path, '') like '%/LongForm/%'
          or lower(coalesce(p.body, '')) like '%__hub_origin__%'
          or lower(coalesce(p.body, '')) like '%__hub_channel__%'
          or lower(coalesce(p.media_url, '')) like '%/longform/%'
        )
      order by e.occurred_at desc
      limit 8
      `,
      [opts.viewerId]
    );
    const bits = recent
      .flatMap((r) => [r.hub_slug, r.title, r.body])
      .map((s) => String(s ?? '').trim())
      .filter(Boolean);
    queryText = [...new Set(bits)].slice(0, 12).join(' ').slice(0, 600);
  } catch {
    /* soft */
  }

  if (!queryText) {
    try {
      const { rows: hubs } = await pool.query<{ k: string }>(
        `
        select lower(trim(hub_slug)) as k
        from public.posts p
        join public.entity_engagement_events e on e.content_id = p.id
        where e.entity_id = $1::uuid
          and p.hub_slug is not null
          and length(trim(p.hub_slug)) > 0
          and e.occurred_at > now() - interval '30 days'
        group by 1
        order by count(*) desc
        limit 6
        `,
        [opts.viewerId]
      );
      queryText = hubs.map((r) => r.k).filter(Boolean).join(' ');
    } catch {
      /* soft */
    }
  }
  if (!queryText.trim()) return [];

  let annIds: string[] = [];
  try {
    annIds = await annCandidates({
      queryText,
      limit: Math.min(want + 12, 48),
      excludeIds: [...exclude],
    });
  } catch (err: any) {
    console.warn('[hubs-dnn] similar_to_recent ann failed', err?.message ?? err);
    return [];
  }
  const ids = annIds.filter((id) => id && !exclude.has(id)).slice(0, want * 2);
  if (!ids.length) return [];

  const adult = adultContentSqlFilter(opts.under18, 'p');
  const email = opts.viewerEmail ?? null;
  try {
    const { rows } = await pool.query<HubsDnnRow>(
      `
      select ${HUBS_SELECT(opts.slugSelect)}
      from public.posts p
      left join public.profiles pr on pr.user_id = p.author_id
      where p.id = any($1::uuid[])
        and p.visibility = 'public'
        and coalesce(p.moderation_status, 'active') not in ('hidden', 'deleted')
        ${LONGFORM_SQL}
        ${adult}
        ${seedAuthorSqlFilter('pr', email)}
        ${seedHubCatalogSqlFilter('p', email)}
      `,
      [ids]
    );
    const byId = new Map(rows.map((r) => [r.id, r]));
    const ordered: HubsTaggedRow[] = [];
    for (const id of ids) {
      const row = byId.get(id);
      if (!row) continue;
      ordered.push({ row, source: 'similar_to_recent' });
      if (ordered.length >= want) break;
    }
    return ordered;
  } catch (err: any) {
    console.warn('[hubs-dnn] similar_to_recent hydrate failed', err?.message ?? err);
    return [];
  }
}

/**
 * Union candidate sources with first-source-wins tags. Caps pool size.
 * Fresh explore targets ~12% of the final pool when inventory exists.
 */
export function mergeHubsYoutubeDnnPool(opts: {
  slugRows: HubsDnnRow[];
  followRows?: HubsTaggedRow[];
  similarRows?: HubsTaggedRow[];
  freshRows?: HubsTaggedRow[];
  poolWant: number;
}): { pool: HubsTaggedRow[]; sourceCounts: Record<HubsCandidateSource, number> } {
  const poolWant = Math.min(Math.max(opts.poolWant, 1), 220);
  const freshBudget = Math.max(
    1,
    Math.round(poolWant * HUBS_FRESH_EXPLORE_FRACTION)
  );
  const sourceCounts: Record<HubsCandidateSource, number> = {
    slug_round_robin: 0,
    follow_graph: 0,
    similar_to_recent: 0,
    fresh_explore: 0,
  };

  const seen = new Set<string>();
  const out: HubsTaggedRow[] = [];

  const push = (tagged: HubsTaggedRow, budget?: number) => {
    if (out.length >= poolWant) return false;
    if (budget != null && sourceCounts[tagged.source] >= budget) return true;
    const id = String(tagged.row.id ?? '').trim();
    if (!id || seen.has(id)) return true;
    seen.add(id);
    out.push(tagged);
    sourceCounts[tagged.source] += 1;
    return true;
  };

  // Baseline inventory first (YouTube corpus recall).
  for (const row of opts.slugRows) {
    if (!push({ row, source: 'slug_round_robin' })) break;
  }

  // Interleave personalization sources into remaining capacity.
  const follow = opts.followRows ?? [];
  const similar = opts.similarRows ?? [];
  const fresh = opts.freshRows ?? [];
  let fi = 0;
  let si = 0;
  let xi = 0;
  while (out.length < poolWant && (fi < follow.length || si < similar.length || xi < fresh.length)) {
    if (fi < follow.length) push(follow[fi++]!);
    if (out.length >= poolWant) break;
    if (si < similar.length) push(similar[si++]!);
    if (out.length >= poolWant) break;
    if (xi < fresh.length) push(fresh[xi++]!, freshBudget);
  }

  // If fresh under-filled and pool has room, keep trying fresh (still capped).
  while (out.length < poolWant && xi < fresh.length) {
    if (!push(fresh[xi++]!, freshBudget)) break;
  }

  return { pool: out, sourceCounts };
}
