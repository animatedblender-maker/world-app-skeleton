/**
 * Matterya official Home Feed must-see-once.
 *
 * Every public post from the @matterya official account is injected into each
 * real user's Home Feed (`home_for_you`) until `feed_video_delivery` records
 * one exposure for that user. Seeds / test harness accounts are skipped.
 *
 * New official posts enroll automatically: create with author_id = official;
 * the next authenticated Home page loads unseen rows by author and reserves
 * them first in the delivery ledger.
 */
import { pool } from '../db.js';
import { ensureMatteryaOfficialUser } from '../matterya-official.js';
import { adultContentSqlFilter } from '../moderation/nsfw.js';
import {
  canonicalVideoAliasKeys,
  canonicalVideoKey,
  loadDeliveredCanonicalKeys,
} from './delivery.service.js';
import { mindLedgerEnabled } from './mind-contracts.js';

/** Max official posts pinned to the front of one Home page. */
export const OFFICIAL_MUST_SEE_PAGE_CAP = 5;

export type OfficialMustSeeRow = {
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
  shared_post_id: string | null;
  author_name: string | null;
  author_username: string | null;
  author_avatar: string | null;
  moderation_status?: string | null;
};

/** Pipeline seeds + local test harness — never get official must-see. */
export function isSeedOrTestViewerEmail(email?: string | null): boolean {
  const e = String(email ?? '')
    .trim()
    .toLowerCase();
  if (!e) return false;
  return (
    e.endsWith('@seed.matterya.internal') ||
    e.endsWith('@matterya.dev') ||
    e.startsWith('ios.test') ||
    e.startsWith('flutter_test') ||
    e.startsWith('android_crash_test') ||
    e.startsWith('iostester@')
  );
}

export function isOfficialMustSeeViewer(opts: {
  viewerUserId?: string | null;
  viewerEmail?: string | null;
}): boolean {
  const id = String(opts.viewerUserId ?? '').trim();
  if (!id) return false;
  if (isSeedOrTestViewerEmail(opts.viewerEmail)) return false;
  return true;
}

/** Stable ledger key for official posts (text or media). */
export function officialMustSeeCanonicalKey(row: {
  id: string;
  media_url?: string | null;
  thumb_url?: string | null;
  shared_post_id?: string | null;
  body?: string | null;
  media_type?: string | null;
}): string {
  return canonicalVideoKey(row);
}

/**
 * Public @matterya posts this real user has not yet been served on Home.
 * Ordered newest-first. Empty for anon, seeds, or the official account itself.
 */
export async function loadUnseenOfficialHomePosts(opts: {
  viewerUserId: string;
  viewerEmail?: string | null;
  limit?: number;
  under18?: boolean;
  /** When false, skip hub_slug column (migration lag). */
  hasHubSlug?: boolean;
}): Promise<OfficialMustSeeRow[]> {
  if (!isOfficialMustSeeViewer(opts)) return [];

  const want = Math.min(
    Math.max(Number(opts.limit) || OFFICIAL_MUST_SEE_PAGE_CAP, 1),
    OFFICIAL_MUST_SEE_PAGE_CAP
  );

  let officialId: string;
  try {
    officialId = await ensureMatteryaOfficialUser();
  } catch (err: any) {
    console.warn(
      '[official-must-see] ensure official user failed',
      err?.message ?? err
    );
    return [];
  }
  if (opts.viewerUserId === officialId) return [];

  const slugSelect = opts.hasHubSlug ? 'p.hub_slug' : 'null::text as hub_slug';
  const adult = adultContentSqlFilter(Boolean(opts.under18), 'p');

  let rows: OfficialMustSeeRow[] = [];
  try {
    const res = await pool.query<OfficialMustSeeRow>(
      `
      select
        p.id::text as id,
        p.title,
        p.body,
        coalesce(nullif(trim(p.media_type), ''), 'none') as media_type,
        p.media_url,
        p.media_path,
        p.thumb_url,
        p.stream_uid,
        coalesce(p.like_count, 0)::int as like_count,
        coalesce(p.comment_count, 0)::int as comment_count,
        p.created_at,
        p.updated_at,
        p.created_at as feed_at,
        p.country_code,
        p.country_name,
        p.author_id::text as author_id,
        p.shared_post_id::text as shared_post_id,
        ${slugSelect},
        coalesce(p.moderation_status, 'active') as moderation_status,
        pr.display_name as author_name,
        pr.username as author_username,
        pr.avatar_url as author_avatar
      from public.posts p
      left join public.profiles pr on pr.user_id = p.author_id
      where p.author_id = $1::uuid
        and p.visibility = 'public'
        and coalesce(p.moderation_status, 'active') not in ('hidden', 'deleted')
        and coalesce(p.body, '') not ilike '%__story__%'
        ${adult}
      order by p.created_at desc, p.id desc
      limit $2
      `,
      [officialId, Math.min(want * 4, 40)]
    );
    rows = res.rows;
  } catch (err: any) {
    console.warn('[official-must-see] load posts failed', err?.message ?? err);
    return [];
  }
  if (!rows.length) return [];

  let delivered = new Set<string>();
  if (mindLedgerEnabled()) {
    try {
      delivered = await loadDeliveredCanonicalKeys(
        opts.viewerUserId,
        'home_for_you'
      );
    } catch (err: any) {
      console.warn(
        '[official-must-see] load delivered failed',
        err?.message ?? err
      );
    }
  }

  const unseen: OfficialMustSeeRow[] = [];
  for (const row of rows) {
    const aliases = canonicalVideoAliasKeys(row);
    if (aliases.some((k) => delivered.has(k))) continue;
    unseen.push(row);
    if (unseen.length >= want) break;
  }
  return unseen;
}

/** Put official must-see rows first; drop duplicates from the rest. */
export function prependOfficialMustSee<T extends { id: string }>(
  base: T[],
  official: T[]
): T[] {
  if (!official.length) return base;
  const ids = new Set(official.map((r) => r.id));
  return [...official, ...base.filter((r) => !ids.has(r.id))];
}
