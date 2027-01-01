/**
 * Slug-first Hubs shelves — thin cards, cursor pages.
 *
 * Clients must NOT download the full catalog. They request:
 *   GET /v1/hubs/for-you?limit=20&cursor=&session=
 *   GET /v1/hubs/shelves/:slug?limit=20&cursor=
 *
 * Each item is a thin card (id, slug, title, poster, play URL, author).
 * Full post bodies / comments load only on open.
 */
import { pool } from '../db.js';
import { freshenMediaUrlString, freshenThumbUrlString } from '../media/r2-playback.js';
import { playbackFieldsForStreamUid } from '../media/cloudflare-stream.js';
import {
  hubsEmptyForViewer,
  isAppReviewViewer,
  seedAuthorSqlFilter,
  seedHubCatalogSqlFilter,
  viewerSeesThinCatalog,
} from '../catalog/seed-catalog.js';
import {
  adultContentSqlFilter,
  rebrandCompetitorNames,
  textLooksNsfw,
  viewerIsUnder18,
} from '../moderation/nsfw.js';
import {
  canonicalVideoAliasKeys,
  canonicalVideoKey,
  loadCommittedBatch,
  loadDeliveredCanonicalKeys,
  orderRowsByIds,
  reserveDeliveryBatch,
} from './delivery.service.js';
import {
  MIND_POLICY_VERSION,
  mindLedgerEnabled,
  newMindRequestId,
} from './mind-contracts.js';
import type { CandidateMix } from './mind-candidates.js';
import { assertSurfaceNamespace } from './mind-isolation.js';
import {
  loadUnseenOfficialHomePosts,
  prependOfficialMustSee,
} from './matterya-official-must-see.js';
import { rankCandidates } from './rank.service.js';
import { applyLivingHomePostPass } from './home-living-rank.js';
import {
  mergeFollowGraphIntoHomePool,
  softFetchHomeFollowGraph,
} from './home-follow-graph.js';
import {
  fetchHubsFollowGraphCandidates,
  fetchHubsFreshExploreCandidates,
  fetchHubsSimilarToRecentCandidates,
  HUBS_FRESH_EXPLORE_FRACTION,
  loadHubsFollowingIds,
  mergeHubsYoutubeDnnPool,
  type HubsCandidateSource,
  type HubsDnnRow,
} from './hubs-youtube-dnn.js';


export const HUB_PARENT_SLUGS = [
  'comedy',
  'music',
  'travel',
  'nature',
  'food',
  'sports',
  'tech',
  'fitness',
  'film',
  'culture',
  'history',
  'education',
  'animals',
  'cars',
  'news',
  'fashion',
  'gaming',
  'kids',
  'social',
  'daily',
] as const;

export type HubParentSlug = (typeof HUB_PARENT_SLUGS)[number];

/**
 * Keyword shelves — matched with word boundaries (see `wordHit`).
 * Avoid short stems that sit inside unrelated words (sea⊂Sean, band⊂husband, art⊂party…).
 * Prefer specific multi-word phrases; raise score weight for longer terms.
 */
const KEYWORD_BUCKETS: { category: HubParentSlug; words: string[] }[] = [
  { category: 'comedy', words: ['comedy', 'funny', 'humor', 'humour', 'joke', 'sketch comedy', 'standup', 'stand-up', 'sitcom', 'prank', 'parody', 'satire', 'slapstick', 'outtakes', 'blooper'] },
  { category: 'music', words: ['music video', 'music', 'song', 'jazz', 'blues', 'concert', 'orchestra', 'singer', 'piano', 'guitar', 'opera', 'symphony', 'choir', 'melody', 'soundtrack', 'hip hop', 'hip-hop', 'rap song', 'album'] },
  { category: 'travel', words: ['travel', 'tourist', 'tourism', 'voyage', 'journey', 'city walk', 'city tour', 'paris', 'london', 'tokyo', 'abroad', 'cruise', 'railway', 'airport', 'hotel', 'backpack', 'road trip'] },
  { category: 'nature', words: ['nature', 'forest', 'wildlife', 'mountain', 'river', 'ocean', 'lake', 'garden', 'flower', 'landscape', 'weather', 'storm', 'volcano', 'glacier', 'timelapse', 'time lapse', 'national park', 'wilderness'] },
  { category: 'food', words: ['food', 'recipe', 'cooking', 'cook', 'kitchen', 'breakfast', 'dinner', 'coffee', 'restaurant', 'bakery', 'bread', 'fruit', 'vegetable', 'meal', 'chef', 'cuisine', 'baking'] },
  { category: 'sports', words: ['sports', 'sport', 'football', 'baseball', 'basketball', 'soccer', 'tennis', 'golf', 'olympics', 'olympic', 'racing', 'boxing', 'wrestling', 'athletic', 'stadium', 'nba', 'nfl', 'fifa', 'world cup'] },
  { category: 'tech', words: ['technology', 'tech talk', 'computer', 'robot', 'robotics', 'electronics', 'engineering', 'invention', 'rocket', 'satellite', 'digital', 'software', 'hardware', 'artificial intelligence', 'machine learning', 'smartphone', 'ps5', 'iphone'] },
  { category: 'fitness', words: ['fitness', 'exercise', 'workout', 'yoga', 'gym', 'aerobics', 'strength training', 'crossfit', 'calisthenics', 'bodybuilding'] },
  { category: 'film', words: ['full movie', 'movie', 'cinema', 'trailer', 'cartoon', 'animation', 'animated', 'feature film', 'disney', 'film', 'silent film', 'short film'] },
  { category: 'culture', words: ['culture', 'museum', 'ballet', 'theatre', 'theater', 'architecture', 'literature', 'poetry', 'art museum', 'art history', 'cultural'] },
  { category: 'history', words: ['history', 'historical', 'world war', 'wwii', 'ww2', 'civil war', 'newsreel', 'archival', 'ancient', 'medieval', 'empire', 'dynasty'] },
  { category: 'education', words: ['education', 'classroom', 'lesson', 'how to', 'howto', 'tutorial', 'instruction', 'lecture', 'course', 'teaching', 'learn english', 'learn spanish', 'learn french', 'learn german', 'learn italian', 'learn greek', 'language learning'] },
  { category: 'animals', words: ['animals', 'animal', 'wildlife', 'dog farm', 'dogs', 'dog', 'cats', 'cat', 'pets', 'pet', 'birds', 'bird', 'horse', 'zoo', 'puppy', 'kitten', 'leopard', 'lion', 'tiger', 'elephant'] },
  { category: 'cars', words: ['cars', 'car review', 'automobile', 'motorcycle', 'vehicle', 'truck', 'supercar', 'hypercar', 'tesla', 'porsche', 'ferrari', 'lamborghini', 'bmw', 'honda', 'ford', 'chevrolet'] },
  { category: 'news', words: ['news', 'breaking news', 'broadcast', 'reporter', 'headline', 'bulletin', 'newscast', 'news anchor', 'journalism'] },
  { category: 'fashion', words: ['fashion', 'runway', 'wardrobe', 'haute couture', 'streetwear', 'clothing brand', 'beauty tutorial', 'makeup tutorial'] },
  { category: 'gaming', words: ['gaming', 'video game', 'videogame', 'gameplay', 'arcade', 'nintendo', 'playstation', 'xbox', 'steam', 'esports', 'speedrun'] },
  { category: 'kids', words: ['for kids', 'kids', 'children', 'nursery rhyme', 'story time', 'storytime', 'babies', 'toddler', 'cartoon for kids'] },
  { category: 'social', words: ['social media', 'community', 'wedding', 'friends', 'family life', 'street interview', 'vlog'] },
  { category: 'daily', words: ['daily vlog', 'morning routine', 'evening routine', 'housework', 'domestic', 'day in the life'] },
];

/** Whole-word / phrase hit — blocks sea⊂Sean, band⊂husband, art⊂party, cat⊂location. */
function wordHit(blob: string, word: string): boolean {
  const w = word.trim().toLowerCase();
  if (!w) return false;
  const escaped = w.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  return new RegExp(`(?:^|[^a-z0-9])${escaped}(?:[^a-z0-9]|$)`, 'i').test(blob);
}

export type ThinShelfCard = {
  id: string;
  slug: string;
  title: string | null;
  body: string | null;
  media_type: string;
  media_url: string | null;
  thumb_url: string | null;
  like_count: number;
  comment_count: number;
  created_at: string;
  /** Present when API selects it — R2 sync bumps this so feed can float updates. */
  updated_at?: string;
  country_code: string | null;
  country_name: string | null;
  author_id: string;
  author_name: string | null;
  author_username: string | null;
  author_avatar: string | null;
  /** Share → origin post id for comments (hub/spark stamps or DB shared_post_id). */
  shared_post_id: string | null;
  /** Alias of shared_post_id for clients that read origin_sid. */
  origin_sid: string | null;
  /** 18+ / NSFW — hidden from under-18 accounts. */
  is_adult?: boolean;
  moderation_status?: string | null;
  /** Cloudflare Stream HLS when ingested — iOS prefers this over progressive R2 MP4. */
  playback?: { hls: string; poster: string | null } | null;
  stream_uid?: string | null;
};

export type ShelfPage = {
  slug: string;
  items: ThinShelfCard[];
  nextCursor: string | null;
  count: number;
};

export type ForYouPage = {
  surface: 'hubs_for_you';
  items: ThinShelfCard[];
  nextCursor: string | null;
  slugsUsed: string[];
  count: number;
  session: string;
  batchId?: string | null;
  deliveryPolicy?: 'ledger' | 'cursor';
  requestId?: string;
  modelVersion?: string;
  candidateMix?: CandidateMix[];
  /** App Review thin viewer — client must not refill from local cache/top-ups. */
  reviewThin?: boolean;
};

type RawPostRow = {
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
  /** greatest(updated_at, created_at) when selected for home feed ranking. */
  feed_at?: Date | string | null;
  /** Cloudflare Stream UID when R2→Stream ingest completed. */
  stream_uid?: string | null;
  stream_ready_at?: Date | string | null;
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

/** Extract origin post id from hub/spark share stamps before body scrub. */
function originSidFromBody(body: string | null | undefined): string | null {
  if (!body) return null;
  const hub = body.match(/__hub_origin__\|(?:[^|\n]*\|)*sid=([^|\n]+)/i);
  if (hub?.[1]?.trim()) return hub[1].trim();
  const spark = body.match(/__spark_share__\|(?:[^|\n]*\|)*sid=([^|\n]+)/i);
  if (spark?.[1]?.trim()) return spark[1].trim();
  return null;
}

/** Whether posts.hub_slug exists (migration may lag deploy). */
let hubSlugColumnReady: boolean | null = null;

async function hasHubSlugColumn(): Promise<boolean> {
  // Fast path: never block /v1/feed on information_schema (was ~1.6s cold).
  // Default false → `null::text as hub_slug` (safe). Background-verify once per process.
  if (hubSlugColumnReady != null) return hubSlugColumnReady;
  hubSlugColumnReady = false;
  void pool
    .query<{ exists: boolean }>(
      `select exists (
         select 1 from information_schema.columns
         where table_schema = 'public'
           and table_name = 'posts'
           and column_name = 'hub_slug'
       ) as exists`
    )
    .then((res) => {
      hubSlugColumnReady = Boolean(res.rows[0]?.exists);
    })
    .catch(() => {
      hubSlugColumnReady = false;
    });
  return false;
}

export function normalizeParentSlug(raw: string | null | undefined): HubParentSlug {
  const s = String(raw ?? '')
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9_]+/g, '_');
  if (!s) return 'daily';
  if ((HUB_PARENT_SLUGS as readonly string[]).includes(s)) return s as HubParentSlug;
  // persona → parent (music_jazz → music)
  const parent = s.split('_')[0];
  if ((HUB_PARENT_SLUGS as readonly string[]).includes(parent)) {
    return parent as HubParentSlug;
  }
  return 'daily';
}

/** Same idea as iOS HubCategoryClassifier — cheap keyword scores with word boundaries. */
export function classifyHubSlug(input: {
  title?: string | null;
  body?: string | null;
  seedSlug?: string | null;
  creator?: string | null;
}): HubParentSlug {
  // Explicit stored slug wins only when it is a known parent (else re-classify).
  const rawSeed = String(input.seedSlug ?? '').trim();
  if (rawSeed) {
    const normalized = normalizeParentSlug(rawSeed);
    // normalizeParentSlug maps unknown → daily; treat bare unknown seeds as empty.
    const seedLower = rawSeed.toLowerCase().replace(/[^a-z0-9_]+/g, '_');
    const seedKnown =
      (HUB_PARENT_SLUGS as readonly string[]).includes(seedLower) ||
      (HUB_PARENT_SLUGS as readonly string[]).includes(seedLower.split('_')[0] || '');
    if (seedKnown) return normalized;
  }

  // Title carries the strongest signal; body/creator are weaker (often channel noise).
  const titleBlob = String(input.title ?? '').toLowerCase();
  const weakBlob = [input.body ?? '', input.creator ?? ''].join(' ').toLowerCase();

  const scores = new Map<string, number>();
  for (const bucket of KEYWORD_BUCKETS) {
    let score = 0;
    for (const word of bucket.words) {
      const weight = word.length >= 10 ? 5 : word.length >= 6 ? 3 : 2;
      if (wordHit(titleBlob, word)) score += weight * 2; // title hits count double
      else if (wordHit(weakBlob, word)) score += weight;
    }
    if (score > 0) scores.set(bucket.category, (scores.get(bucket.category) ?? 0) + score);
  }

  let best: string | null = null;
  let bestScore = 0;
  for (const [k, v] of scores) {
    if (v > bestScore) {
      best = k;
      bestScore = v;
    }
  }
  // Topic overrides — beat misleading single tokens (e.g. "Music Case" true crime).
  const overrideBlob = `${titleBlob} ${weakBlob}`;
  if (wordHit(overrideBlob, 'true crime') || wordHit(overrideBlob, 'forensic files') || wordHit(overrideBlob, 'serial killer')) {
    return 'history';
  }
  if (wordHit(overrideBlob, 'wildlife') || wordHit(overrideBlob, 'snow leopard')) {
    return 'animals';
  }

  // Require a clearer hit so weak single-token noise does not steal shelves.
  if (best && bestScore >= 4) return best as HubParentSlug;
  return 'daily';
}

function encodeCursor(createdAt: string, id: string): string {
  return Buffer.from(`${createdAt}|${id}`, 'utf8').toString('base64url');
}

function decodeCursor(cursor: string | null | undefined): { createdAt: string; id: string } | null {
  if (!cursor) return null;
  try {
    const raw = Buffer.from(String(cursor), 'base64url').toString('utf8');
    const pipe = raw.indexOf('|');
    if (pipe <= 0) return null;
    const createdAt = raw.slice(0, pipe);
    const id = raw.slice(pipe + 1);
    if (!createdAt || !id) return null;
    return { createdAt, id };
  } catch {
    return null;
  }
}

function toIso(v: Date | string): string {
  if (v instanceof Date) return v.toISOString();
  const d = new Date(v);
  return Number.isFinite(d.getTime()) ? d.toISOString() : String(v);
}

/** True when the card can paint a still before AV (Instagram-class: never black video tiles). */
function thinCardHasUsablePoster(card: ThinShelfCard): boolean {
  const thumb = String(card.thumb_url ?? '').trim();
  if (thumb) {
    const lower = thumb.toLowerCase();
    // YouTube / signed Frame0 / any image URL — client still validates; empty was the black flash.
    if (
      lower.includes('ytimg.com') ||
      lower.includes('frame0_') ||
      /\.(webp|jpe?g|png)(\?|#|$)/i.test(lower) ||
      lower.startsWith('http')
    ) {
      return true;
    }
  }
  const media = String(card.media_url ?? '').trim();
  if (media.startsWith('{')) {
    try {
      const obj = JSON.parse(media) as { posters?: Record<string, string> };
      const p = obj.posters?.['512'] || obj.posters?.['1080'] || obj.posters?.['256'];
      if (p && String(p).trim().startsWith('http')) return true;
    } catch {
      /* ignore */
    }
  }
  const mt = String(card.media_type ?? '').toLowerCase();
  // Pure image cards use media_url as the picture.
  if ((mt === 'image' || mt === 'photo' || mt === 'gif') && media.startsWith('http')) {
    return true;
  }
  // Non-video text cards need no poster.
  if (!mt || mt === 'text' || mt === 'none') return true;
  if (!media) return true;
  return false;
}

/** Lift nested posters.512 into thumb_url when DB thumb is empty. */
function promoteEmbeddedPosterToThumb(card: ThinShelfCard): ThinShelfCard {
  if (String(card.thumb_url ?? '').trim()) return card;
  const media = String(card.media_url ?? '').trim();
  if (!media.startsWith('{')) return card;
  try {
    const obj = JSON.parse(media) as { posters?: Record<string, string> };
    const p = obj.posters?.['512'] || obj.posters?.['1080'] || obj.posters?.['256'];
    if (p && String(p).trim().startsWith('http')) {
      return { ...card, thumb_url: String(p).trim() };
    }
  } catch {
    /* ignore */
  }
  return card;
}

/**
 * Home Feed: never ship a video card without a still. Missing Frame0 → black enter-frame on iOS.
 * Image/text cards pass through. Dropped videos are skipped (client top-ups fill).
 */
function requireHomeFeedPosters(items: ThinShelfCard[]): ThinShelfCard[] {
  return items
    .map(promoteEmbeddedPosterToThumb)
    .filter((card) => {
      if (thinCardHasUsablePoster(card)) return true;
      const mt = String(card.media_type ?? '').toLowerCase();
      const looksVideo =
        mt.includes('video') ||
        mt === 'reel' ||
        mt === 'spark' ||
        /\.mp4|m3u8|video/i.test(String(card.media_url ?? ''));
      if (!looksVideo) return true;
      return false;
    });
}

type FreshenCardMode = 'full' | 'home';

/**
 * Re-presign media so clients never open dead/403 R2 links.
 * - `full` (Hubs/shelves): media + Frame0 thumb + embedded posters.
 * - `home`: play URL only — iOS Feed uses no posters (`showsPosterUnderlay: false`);
 *   skipping thumb/poster resign cut multi-second freshen + empty-page rescues.
 */
async function freshenCardMedia(
  items: ThinShelfCard[],
  mode: FreshenCardMode = 'full'
): Promise<ThinShelfCard[]> {
  if (!items.length) return items;
  // Higher concurrency — feed pages were spending multi-seconds on serial-ish R2 re-sign.
  const concurrency = mode === 'home' ? 16 : 12;
  const out: ThinShelfCard[] = new Array(items.length);
  let idx = 0;
  async function worker() {
    while (idx < items.length) {
      const i = idx++;
      const card = items[i];
      let next = card;
      const fresh = await freshenMediaUrlString(card.media_url);
      if (fresh) {
        next = { ...next, media_url: fresh };
      }
      if (mode === 'home') {
        // Cheap YouTube hqdefault for LongForm cards only (no R2 round-trip).
        const ytThumb = synthesizeThumbFromMedia(next.media_url ?? card.media_url);
        if (ytThumb) next = { ...next, thumb_url: ytThumb };
        out[i] = next;
        continue;
      }
      // LongForm list photos: YouTube hqdefault (frame0_*.webp is often missing in R2 →
      // re-signed ghost URLs 404 and Hubs tiles stay black). Non-LongForm keeps live thumb.
      const ytThumb = synthesizeThumbFromMedia(next.media_url ?? card.media_url);
      if (ytThumb) {
        next = { ...next, thumb_url: ytThumb };
      } else {
        const liveThumb = await freshenThumbUrlString(next.thumb_url, null, next.media_url);
        if (liveThumb) {
          next = { ...next, thumb_url: liveThumb };
        }
      }
      // Nested media_url.posters ladder often still carries Aug-expired embeds — refresh in place.
      const withPosters = await freshenEmbeddedPosters(next.media_url);
      if (withPosters) {
        next = { ...next, media_url: withPosters };
      }
      next = promoteEmbeddedPosterToThumb(next);
      out[i] = next;
    }
  }
  await Promise.all(Array.from({ length: Math.min(concurrency, items.length) }, () => worker()));
  return out;
}

/** Re-sign media_url JSON `posters.{256|512|1080}` when present (expired embeds → 403 on device). */
async function freshenEmbeddedPosters(mediaUrl: string | null | undefined): Promise<string | null> {
  if (!mediaUrl) return null;
  const raw = String(mediaUrl).trim();
  if (!raw.startsWith('{')) return null;
  try {
    const obj = JSON.parse(raw) as Record<string, unknown>;
    const posters = obj.posters;
    if (!posters || typeof posters !== 'object') return null;
    const nextPosters: Record<string, string> = {
      ...(posters as Record<string, string>),
    };
    let changed = false;
    for (const key of ['1080', '512', '256'] as const) {
      const cur = nextPosters[key];
      if (!cur) continue;
      const live = await freshenThumbUrlString(cur, null, raw);
      if (live && live !== cur) {
        nextPosters[key] = live;
        changed = true;
      }
    }
    if (!changed) return null;
    obj.posters = nextPosters;
    obj.signed_at = new Date().toISOString();
    return JSON.stringify(obj);
  } catch {
    return null;
  }
}

function synthesizeThumbFromMedia(mediaUrl: string | null | undefined): string | null {
  if (!mediaUrl) return null;
  const raw = String(mediaUrl);
  const patterns = [
    /[Ll]ong[Ff]orm\/[^/"'\\]+\/([A-Za-z0-9_-]{6,20})(?:\/|\.mp4|"|'|\?|$)/,
    /[Ll]ong[Ff]orm%2F[^/%]+%2F([A-Za-z0-9_-]{6,20})/,
  ];
  for (const re of patterns) {
    const m = raw.match(re);
    if (!m?.[1]) continue;
    const id = m[1];
    // TikTok spark folders are long pure digit ids — not YouTube posters.
    if (id.length >= 15 && /^\d+$/.test(id)) continue;
    if (id.length >= 6 && id.length <= 20) {
      return `https://i.ytimg.com/vi/${id}/hqdefault.jpg`;
    }
  }
  return null;
}

function rowToCard(row: RawPostRow, slug: HubParentSlug): ThinShelfCard {
  // Capture origin BEFORE stripping stamps — feed comments need this.
  const stampSid = originSidFromBody(row.body);
  const dbShared =
    row.shared_post_id && String(row.shared_post_id).trim()
      ? String(row.shared_post_id).trim()
      : null;
  const originSid =
    stampSid && stampSid !== row.id
      ? stampSid
      : dbShared && dbShared !== row.id
        ? dbShared
        : null;

  // Strip internal markers from body for thin cards (keep short).
  let body = row.body ?? '';
  if (body.includes('__')) {
    body = body
      .split('\n')
      .filter((line) => !line.trim().startsWith('__'))
      .join('\n')
      .trim();
  }
  if (body.length > 180) body = body.slice(0, 177) + '…';

  // Prefer YouTube hqdefault for LongForm — DB thumb_url often points at missing frame0_*.webp.
  const thumb =
    synthesizeThumbFromMedia(row.media_url) ||
    (row.thumb_url && String(row.thumb_url).trim()) ||
    null;

  const createdIso = toIso(row.created_at);
  // Real updated_at only — never map feed_at here (that made every bumped post show "Edited").
  const updatedIso =
    row.updated_at != null ? toIso(row.updated_at) : createdIso;
  const status = String(row.moderation_status ?? 'active').toLowerCase();
  const isAdult =
    status === 'sensitive' || textLooksNsfw(row.title, row.body, body);
  const streamUid =
    row.stream_uid && String(row.stream_uid).trim()
      ? String(row.stream_uid).trim()
      : null;
  // Cloudflare Stream HLS off by default (quota full). Opt-in STREAM_PLAYBACK=1 only.
  let playback: ThinShelfCard['playback'] = null;
  const streamPlaybackOn = process.env.STREAM_PLAYBACK?.trim() === '1';
  if (streamPlaybackOn && streamUid) {
    const fields = playbackFieldsForStreamUid(streamUid);
    if (fields.hls) {
      playback = { hls: fields.hls, poster: fields.poster };
    }
  }
  return {
    id: row.id,
    slug,
    title: rebrandCompetitorNames(row.title),
    body: rebrandCompetitorNames(body || null),
    // Preserve none/text/image — defaulting to 'video' hid written posts on thin cards.
    media_type: row.media_type || 'none',
    media_url: row.media_url,
    thumb_url: (playback?.poster && !thumb) ? playback.poster : thumb,
    like_count: Number(row.like_count) || 0,
    comment_count: Number(row.comment_count) || 0,
    created_at: createdIso,
    updated_at: updatedIso,
    country_code: row.country_code,
    country_name: row.country_name,
    author_id: row.author_id,
    author_name: row.author_name,
    author_username: row.author_username,
    author_avatar: row.author_avatar,
    shared_post_id: originSid,
    origin_sid: originSid,
    is_adult: isAdult,
    moderation_status: status,
    stream_uid: streamUid,
    playback,
  };
}

async function queryVideoPage(opts: {
  limit: number;
  cursor?: string | null;
  /** When hub_slug column exists, push filter into SQL. */
  sqlSlug?: string | null;
  viewerEmail?: string | null;
}): Promise<RawPostRow[]> {
  // Cap high enough for For-you over-fetch (want*10) while classify fills sparse chips.
  const limit = Math.min(Math.max(opts.limit || 40, 1), 200);
  const cur = decodeCursor(opts.cursor);
  const hasCol = await hasHubSlugColumn();

  const slugSelect = hasCol ? 'p.hub_slug' : 'null::text as hub_slug';
  const params: unknown[] = [];
  const email = opts.viewerEmail ?? null;
  // Hubs shelves = long-form video. Keep reel/spark out (Sparks have their own surface).
  // Index-friendly created_at walk — same fix as home feed (greatest() scanned multi-seconds).
  let where = `
    p.visibility = 'public'
    and p.media_type = 'video'
    and p.media_url is not null
    and length(trim(p.media_url)) > 8
    and coalesce(p.body, '') not ilike '%__story__%'
    and coalesce(p.body, '') not ilike '%__spark__%'
    ${seedAuthorSqlFilter('pr', email)}
    ${seedHubCatalogSqlFilter('p', email)}
  `;

  if (hasCol && opts.sqlSlug) {
    params.push(normalizeParentSlug(opts.sqlSlug));
    where += ` and (
      lower(coalesce(p.hub_slug, '')) = $${params.length}
      or lower(coalesce(p.hub_slug, '')) like $${params.length} || '\\_%'
    )`;
  }

  if (cur) {
    params.push(cur.createdAt, cur.id);
    where += ` and (p.created_at, p.id) < ($${params.length - 1}::timestamptz, $${params.length}::uuid)`;
  }

  params.push(limit);
  const sql = `
    select
      p.id,
      p.title,
      p.body,
      p.media_type,
      p.media_url, p.media_path,
      p.thumb_url,
      p.stream_uid,
      p.like_count,
      p.comment_count,
      p.created_at,
      p.updated_at,
      p.created_at as feed_at,
      p.country_code,
      p.country_name,
      p.author_id,
      p.shared_post_id,
      ${slugSelect},
      pr.display_name as author_name,
      pr.username as author_username,
      pr.avatar_url as author_avatar
    from public.posts p
    left join public.profiles pr on pr.user_id = p.author_id
    where ${where}
    order by p.created_at desc, p.id desc
    limit $${params.length}
  `;

  try {
    const timed = await Promise.race([
      pool.query<RawPostRow>(sql, params),
      new Promise<'timeout'>((resolve) => setTimeout(() => resolve('timeout'), 7000)),
    ]);
    if (timed === 'timeout') {
      console.error('[hubs] queryVideoPage timed out after 7s');
      return [];
    }
    return timed.rows;
  } catch (err: any) {
    console.error('[hubs] queryVideoPage failed', err?.message ?? err);
    return [];
  }
}

function classifyRow(row: RawPostRow): HubParentSlug {
  return classifyHubSlug({
    title: row.title,
    body: row.body,
    seedSlug: row.hub_slug,
    creator: row.author_name ?? row.author_username,
  });
}

/**
 * One shelf page for a parent slug (chip).
 * Scans video posts with cursor until `limit` matches (or stream ends).
 */
export async function fetchShelfPage(input: {
  slug: string;
  limit?: number;
  cursor?: string | null;
  viewerEmail?: string | null;
  viewerUserId?: string | null;
}): Promise<ShelfPage> {
  const slug = normalizeParentSlug(input.slug);
  // App Review tester only: empty Hubs (everyone else gets full LongForm catalog).
  if (hubsEmptyForViewer(input.viewerEmail, input.viewerUserId)) {
    return { slug, items: [], nextCursor: null, count: 0 };
  }
  const want = Math.min(Math.max(Number(input.limit) || 36, 1), 80);
  const hasCol = await hasHubSlugColumn();

  const items: ThinShelfCard[] = [];
  const seen = new Set<string>();
  let cursor = input.cursor ?? null;
  let guard = 0;
  // SQL filter only helps when hub_slug is filled. If column exists but is empty,
  // SQL returns zero rows forever — fall back to classify scan (pre-migration path).
  let useSqlSlug = hasCol;
  let didClassifyFallback = false;

  while (items.length < want && guard < 16) {
    guard += 1;
    // Over-fetch so classification still fills chips when hub_slug is sparse/unfilled.
    const batchSize = useSqlSlug ? Math.max(want * 4, 64) : Math.max(want * 8, 120);
    const rows = await queryVideoPage({
      limit: batchSize,
      cursor,
      sqlSlug: useSqlSlug ? slug : null,
      viewerEmail: input.viewerEmail,
    });
    if (rows.length === 0) {
      if (useSqlSlug && !didClassifyFallback && items.length < want && !input.cursor) {
        // Column present but thin/unfilled for this chip — classify path over the library.
        useSqlSlug = false;
        didClassifyFallback = true;
        cursor = null;
        guard = 0;
        continue;
      }
      cursor = null;
      break;
    }

    for (const row of rows) {
      const rowSlug = classifyRow(row);
      cursor = encodeCursor(toIso(row.created_at), row.id);
      if (rowSlug !== slug) continue;
      if (seen.has(row.id)) continue;
      seen.add(row.id);
      items.push(rowToCard(row, rowSlug));
      if (items.length >= want) break;
    }

    // SQL hub_slug filter returned a thin chip → classify-scan the broader library once.
    if (
      useSqlSlug &&
      !didClassifyFallback &&
      items.length < want &&
      !input.cursor &&
      guard >= 1
    ) {
      useSqlSlug = false;
      didClassifyFallback = true;
      cursor = null;
      guard = 0;
      continue;
    }

    if (rows.length < batchSize) break;
  }

  const nextCursor =
    items.length >= want && cursor
      ? cursor
      : items.length > 0 && cursor
        ? cursor
        : null;

  // Live signed media_url so iOS never opens a 403 public r2.dev link from shelves.
  const liveItems = await freshenCardMedia(items);
  return {
    slug,
    items: liveItems,
    nextCursor: items.length > 0 ? nextCursor : null,
    count: liveItems.length,
  };
}

/**
 * For you — round-robin parent slugs, unviewed-agnostic on server
 * (client still demotes viewed). Thin page only.
 */
export async function fetchForYouPage(input: {
  limit?: number;
  cursor?: string | null;
  session?: string | null;
  viewerUserId?: string | null;
  viewerEmail?: string | null;
  idempotencyKey?: string | null;
}): Promise<ForYouPage> {
  const want = Math.min(Math.max(Number(input.limit) || 36, 1), 80);
  const session =
    String(input.session ?? '').trim().slice(0, 64) ||
    `s${Date.now().toString(36)}`;
  const viewerId = input.viewerUserId ? String(input.viewerUserId).trim() : '';
  const idem =
    String(input.idempotencyKey ?? '').trim().slice(0, 128) || null;

  // App Review tester only: empty Hubs for-you.
  if (hubsEmptyForViewer(input.viewerEmail, viewerId || null)) {
    return {
      surface: 'hubs_for_you',
      items: [],
      nextCursor: null,
      slugsUsed: [],
      count: 0,
      session,
      batchId: null,
      deliveryPolicy: 'cursor',
      requestId: newMindRequestId(),
      modelVersion: MIND_POLICY_VERSION,
      reviewThin: true,
    };
  }

  if (viewerId && idem) {
    const prior = await loadCommittedBatch(viewerId, 'hubs_for_you', idem);
    if (prior?.videoIds.length) {
      const rows = await loadRawPostsByIds(prior.videoIds);
      const items = orderRowsByIds(rows, prior.videoIds).map((row) =>
        rowToCard(row, classifyRow(row))
      );
      const liveItems = await freshenCardMedia(items);
      return {
        surface: 'hubs_for_you',
        items: liveItems,
        nextCursor: input.cursor ?? null,
        slugsUsed: [...new Set(liveItems.map((i) => i.slug))],
        count: liveItems.length,
        session,
        batchId: prior.batchId,
        deliveryPolicy: 'ledger',
        requestId: newMindRequestId(),
        modelVersion: MIND_POLICY_VERSION,
      };
    }
  }

  // Rotate slug order by session hash for variety across opens.
  let order = [...HUB_PARENT_SLUGS];
  let seed = 0;
  for (let i = 0; i < session.length; i++) seed = (seed * 31 + session.charCodeAt(i)) >>> 0;
  if (order.length > 1) {
    const rot = seed % order.length;
    order = [...order.slice(rot), ...order.slice(0, rot)];
  }

  // Large candidate window so round-robin can fill dense pages from the R2 long-form library.
  const batch = await queryVideoPage({
    limit: Math.min(want * (viewerId ? 14 : 10), 220),
    cursor: input.cursor,
    viewerEmail: input.viewerEmail,
  });

  const buckets = new Map<string, RawPostRow[]>();
  let lastCursor: string | null = null;
  for (const row of batch) {
    const slug = classifyRow(row);
    lastCursor = encodeCursor(toIso(row.created_at), row.id);
    const list = buckets.get(slug) ?? [];
    list.push(row);
    buckets.set(slug, list);
  }

  const queues = new Map<string, RawPostRow[]>();
  for (const s of order) {
    const q = buckets.get(s);
    if (q?.length) queues.set(s, [...q]);
  }
  for (const [s, q] of buckets) {
    if (!queues.has(s) && q.length) queues.set(s, [...q]);
  }

  const woven: RawPostRow[] = [];
  const slugsUsed = new Set<string>();
  let progressed = true;
  // Logged-in: over-fetch slug baseline; YouTube DNN sources expand the pool below.
  const slugCandidateWant = viewerId ? Math.min(want * 4, 120) : want;
  while (woven.length < slugCandidateWant && progressed) {
    progressed = false;
    for (const s of order) {
      const q = queues.get(s);
      if (!q?.length) continue;
      const next = q.shift()!;
      woven.push(next);
      slugsUsed.add(s);
      progressed = true;
      if (woven.length >= slugCandidateWant) break;
    }
  }

  // YouTube DNN candidate generation (logged-in only): union tagged sources → hundreds.
  let followingIds: string[] = [];
  const sourceById = new Map<string, HubsCandidateSource>();
  for (const row of woven) sourceById.set(row.id, 'slug_round_robin');
  let sourceCounts: Record<HubsCandidateSource, number> = {
    slug_round_robin: woven.length,
    follow_graph: 0,
    similar_to_recent: 0,
    fresh_explore: 0,
  };
  let candidatePool: RawPostRow[] = woven;

  if (viewerId) {
    const poolWant = Math.min(Math.max(want * 5, 96), 200);
    const freshWant = Math.max(
      4,
      Math.ceil(poolWant * HUBS_FRESH_EXPLORE_FRACTION)
    );
    const hasCol = await hasHubSlugColumn();
    const slugSelect = hasCol ? 'p.hub_slug' : 'null::text as hub_slug';
    const under18 = await viewerIsUnder18(viewerId);
    const viewerEmail = input.viewerEmail ?? null;

    followingIds = await loadHubsFollowingIds(viewerId).catch((err: any) => {
      console.warn('[hubs/for-you] following ids failed', err?.message ?? err);
      return [] as string[];
    });

    const softTimeout = <T>(p: Promise<T>, ms: number, fallback: T): Promise<T> =>
      Promise.race([
        p,
        new Promise<T>((resolve) => setTimeout(() => resolve(fallback), ms)),
      ]);

    const [followTagged, similarTagged, freshTagged] = await Promise.all([
      followingIds.length
        ? softTimeout(
            fetchHubsFollowGraphCandidates({
              followingIds,
              limit: Math.min(Math.ceil(poolWant * 0.25), 40),
              slugSelect,
              under18,
              viewerEmail,
            }),
            2500,
            []
          )
        : Promise.resolve([]),
      softTimeout(
        fetchHubsSimilarToRecentCandidates({
          viewerId,
          limit: Math.min(Math.ceil(poolWant * 0.2), 32),
          slugSelect,
          under18,
          viewerEmail,
          excludeIds: woven.map((r) => r.id),
        }),
        3500,
        []
      ),
      softTimeout(
        fetchHubsFreshExploreCandidates({
          limit: freshWant + 4,
          slugSelect,
          under18,
          viewerEmail,
        }),
        2500,
        []
      ),
    ]);

    const merged = mergeHubsYoutubeDnnPool({
      slugRows: woven as unknown as HubsDnnRow[],
      followRows: followTagged,
      similarRows: similarTagged,
      freshRows: freshTagged,
      poolWant,
    });
    sourceCounts = merged.sourceCounts;
    sourceById.clear();
    candidatePool = merged.pool.map((t) => {
      sourceById.set(t.row.id, t.source);
      return t.row as unknown as RawPostRow;
    });
    for (const row of candidatePool) {
      slugsUsed.add(classifyRow(row));
    }
  }

  let servedRows = candidatePool.slice(0, want);
  let batchId: string | null = null;
  let deliveryPolicy: 'ledger' | 'cursor' = 'cursor';
  const requestId = newMindRequestId();
  assertSurfaceNamespace('hubs_for_you', 'public');

  if (viewerId && candidatePool.length && mindLedgerEnabled()) {
    const delivered = await loadDeliveredCanonicalKeys(viewerId, 'hubs_for_you');
    let eligible = candidatePool.filter(
      (row) => !canonicalVideoAliasKeys(row).some((k) => delivered.has(k))
    );
    eligible = dedupeHomeMediaRows(eligible);

    if (eligible.length) {
      let rankedIds = eligible.map((r) => r.id);
      try {
        const ranked = await rankCandidates({
          entityId: viewerId,
          surface: 'hubs_for_you',
          candidateIds: rankedIds,
          followingIds,
          sessionId: session,
          limit: Math.min(eligible.length, want * 2),
        });
        if (ranked.items.length) rankedIds = ranked.items.map((i) => i.id);
      } catch (err: any) {
        console.warn('[hubs/for-you] rankCandidates failed', err?.message ?? err);
      }

      const byId = new Map(eligible.map((r) => [r.id, r]));
      const rankedRows = rankedIds
        .map((id) => byId.get(id))
        .filter((r): r is RawPostRow => !!r);

      const reserved = await reserveDeliveryBatch({
        userId: viewerId,
        surface: 'hubs_for_you',
        idempotencyKey: idem || `hubs:${session}:${requestId}`,
        candidates: rankedRows.map((r) => ({
          id: r.id,
          canonicalKey: canonicalVideoKey(r),
        })),
        limit: want,
      });

      if (reserved && reserved.videoIds.length) {
        servedRows = orderRowsByIds(rankedRows, reserved.videoIds);
        batchId = reserved.batchId;
        deliveryPolicy = 'ledger';
      } else {
        servedRows = rankedRows.slice(0, want);
      }
    } else {
      // Entire woven window already delivered — Hubs is a browse catalog, so
      // recycle instead of returning empty (that wiped Matterya Hubs for every
      // signed-in non-Review account after one full pass).
      servedRows = candidatePool.slice(0, want);
      deliveryPolicy = 'cursor';
      console.warn(
        '[hubs/for-you] delivery ledger exhausted — recycling woven window',
        { viewerId, woven: candidatePool.length }
      );
    }
  }

  const items = servedRows.map((row) => rowToCard(row, classifyRow(row)));
  const liveItems = await freshenCardMedia(items);
  const slugCounts = new Map<string, number>();
  for (const card of liveItems) {
    const s = card.slug || 'unknown';
    slugCounts.set(s, (slugCounts.get(s) ?? 0) + 1);
  }
  const servedSourceCounts = new Map<string, number>();
  for (const row of servedRows) {
    const src = sourceById.get(row.id) ?? 'slug_round_robin';
    servedSourceCounts.set(src, (servedSourceCounts.get(src) ?? 0) + 1);
  }
  const laneForSource = (src: string): string => {
    if (src === 'follow_graph') return 'hubs_follow_graph';
    if (src === 'similar_to_recent') return 'hubs_similar_to_recent';
    if (src === 'fresh_explore') return 'hubs_fresh_explore';
    return 'hubs_slug_rotate';
  };
  return {
    surface: 'hubs_for_you',
    items: liveItems,
    nextCursor: lastCursor,
    slugsUsed: [...slugsUsed],
    count: liveItems.length,
    session,
    batchId,
    deliveryPolicy,
    requestId,
    modelVersion: MIND_POLICY_VERSION,
    candidateMix: [
      { lane: 'hubs_slug_rotate', count: sourceCounts.slug_round_robin },
      { lane: 'hubs_follow_graph', count: sourceCounts.follow_graph },
      { lane: 'hubs_similar_to_recent', count: sourceCounts.similar_to_recent },
      { lane: 'hubs_fresh_explore', count: sourceCounts.fresh_explore },
      ...[...servedSourceCounts.entries()].map(([src, count]) => ({
        lane: `served:${laneForSource(src)}`,
        count,
      })),
      ...[...slugCounts.entries()].map(([lane, count]) => ({
        lane: `hub:${lane}`,
        count,
      })),
    ],
  };
}

/** Neighbor parent slug for warm (next in hub order). */
export function neighborSlug(slug: string): HubParentSlug {
  const s = normalizeParentSlug(slug);
  const i = HUB_PARENT_SLUGS.indexOf(s);
  if (i < 0) return 'daily';
  return HUB_PARENT_SLUGS[(i + 1) % HUB_PARENT_SLUGS.length];
}

export type SurfacePage = {
  surface: string;
  items: ThinShelfCard[];
  nextCursor: string | null;
  count: number;
  batchId?: string | null;
  deliveryPolicy?: 'ledger' | 'cursor';
  requestId?: string;
  modelVersion?: string;
  candidateMix?: CandidateMix[];
  /** App Review thin viewer — client must not refill from local cache/top-ups. */
  reviewThin?: boolean;
};

function tallyCandidateMix(
  rows: RawPostRow[],
  mapFamily: (row: RawPostRow) => string
): CandidateMix[] {
  const counts = new Map<string, number>();
  for (const row of rows) {
    const lane = mapFamily(row);
    counts.set(lane, (counts.get(lane) ?? 0) + 1);
  }
  return [...counts.entries()]
    .map(([lane, count]) => ({ lane, count }))
    .sort((a, b) => b.count - a.count);
}

/** Four-lane cursor: spark / hub / image / text page independently on Home. */
type HomeLaneCursor = { createdAt: string; id: string } | null;
type HomeFeedCursor = {
  spark: HomeLaneCursor;
  hub: HomeLaneCursor;
  image: HomeLaneCursor;
  text: HomeLaneCursor;
};

function encodeHomeFeedCursor(cur: HomeFeedCursor): string | null {
  const lanes: HomeLaneCursor[] = [cur.spark, cur.hub, cur.image, cur.text];
  if (lanes.every((l) => !l)) return null;
  // v3|sparkAt|sparkId|hubAt|hubId|imageAt|imageId|textAt|textId
  const parts = ['v3'];
  for (const lane of lanes) {
    parts.push(lane?.createdAt ?? '-', lane?.id ?? '-');
  }
  return Buffer.from(parts.join('|'), 'utf8').toString('base64url');
}

function laneFromParts(at: string | undefined, id: string | undefined): HomeLaneCursor {
  if (!at || !id || at === '-' || id === '-') return null;
  return { createdAt: at, id };
}

function decodeHomeFeedCursor(cursor: string | null | undefined): HomeFeedCursor {
  const empty: HomeFeedCursor = { spark: null, hub: null, image: null, text: null };
  if (!cursor) return empty;
  try {
    const raw = Buffer.from(String(cursor), 'base64url').toString('utf8');
    if (raw.startsWith('v3|')) {
      const parts = raw.split('|');
      // v3 + 8 fields
      if (parts.length >= 9) {
        return {
          spark: laneFromParts(parts[1], parts[2]),
          hub: laneFromParts(parts[3], parts[4]),
          image: laneFromParts(parts[5], parts[6]),
          text: laneFromParts(parts[7], parts[8]),
        };
      }
    }
    if (raw.startsWith('v2|')) {
      const parts = raw.split('|');
      // v2 media+text → map media→spark, text→image (compat while clients refresh).
      if (parts.length >= 5) {
        return {
          spark: laneFromParts(parts[1], parts[2]),
          hub: null,
          image: laneFromParts(parts[3], parts[4]),
          text: null,
        };
      }
    }
  } catch {
    /* fall through to legacy */
  }
  const legacy = decodeCursor(cursor);
  return { ...empty, spark: legacy };
}

type HomeLaneKind = 'spark' | 'hub' | 'image' | 'text';

function isHomeImageRow(row: RawPostRow): boolean {
  const mt = String(row.media_type ?? '')
    .trim()
    .toLowerCase();
  return mt === 'image' || mt === 'photo' || mt === 'gif';
}

function isHomeTextRow(row: RawPostRow): boolean {
  const mt = String(row.media_type ?? '')
    .trim()
    .toLowerCase();
  if (mt === 'none' || mt === 'text') return true;
  if (mt === 'image' || mt === 'photo' || mt === 'gif') return false;
  if (mt === 'video' || mt === 'reel' || mt === 'spark' || mt === 'story' || mt === 'moment') {
    return false;
  }
  const media = row.media_url;
  if (media == null || String(media).trim() === '') {
    const body = String(row.body ?? '').trim();
    const title = String(row.title ?? '').trim();
    return body.length > 0 || title.length > 0;
  }
  return false;
}

/** ShortForm / spark stamps — never LongForm hubs. */
function mediaLooksSpark(row: RawPostRow): boolean {
  const mt = String(row.media_type ?? '')
    .trim()
    .toLowerCase();
  if (mt === 'reel' || mt === 'spark') return true;
  const body = String(row.body ?? '').toLowerCase();
  if (body.includes('__spark__') || body.includes('__spark_share__')) return true;
  const blob = `${row.media_url ?? ''}`.toLowerCase();
  if (blob.includes('/longform/')) return false;
  if (blob.includes('/shortform/')) return true;
  // TikTok country-root packs: `"kind":"spark"` / `"reel":true` in media_url JSON.
  if (/"kind"\s*:\s*"spark"/i.test(blob) || /"reel"\s*:\s*true/i.test(blob)) return true;
  if (homeMediaLooksTikTokCountry(blob)) return true;
  return false;
}

/** LongForm / hub stamps — never Sparks ShortForm. */
function mediaLooksHub(row: RawPostRow): boolean {
  const body = String(row.body ?? '').toLowerCase();
  if (body.includes('__spark__') || body.includes('__spark_share__')) return false;
  if (body.includes('__hub_origin__') || body.includes('__hub_channel__')) return true;
  const blob = `${row.media_url ?? ''}`.toLowerCase();
  if (blob.includes('/shortform/')) return false;
  if (blob.includes('/longform/')) return true;
  return false;
}

/** YouTube Shorts under ShortForm/ — preferred Sparks on Home. */
function mediaLooksShortFormSpark(row: RawPostRow): boolean {
  const blob = `${row.media_url ?? ''}`.toLowerCase();
  if (blob.includes('/longform/')) return false;
  return blob.includes('/shortform/');
}

/** TikTok packs live at `<Country>/<digits>/video.mp4` (not ShortForm/LongForm/Posts). */
function homeMediaLooksTikTokCountry(blob: string): boolean {
  const lower = blob.toLowerCase();
  if (lower.includes('/shortform/') || lower.includes('/longform/') || lower.includes('/posts/')) {
    return false;
  }
  return /(?:united_states|germany|albania|egypt|kosovo)\/\d{8,}\//i.test(lower);
}

type HomeContentFamily = 'shortform' | 'tiktok' | 'hub' | 'image' | 'other';

/** TikTok + stills share one budget so image firehose cannot flood Home. */
function isExclusiveHomeFamily(fam: HomeContentFamily | null | undefined): boolean {
  return fam === 'tiktok' || fam === 'image';
}

function homeContentFamily(row: RawPostRow): HomeContentFamily {
  const blob = `${row.media_url ?? ''}\n${row.thumb_url ?? ''}`.toLowerCase();
  // Country-pack stills count as TikTok family (same repeat budget).
  if (homeMediaLooksTikTokCountry(blob)) return 'tiktok';
  const mt = String(row.media_type ?? '')
    .trim()
    .toLowerCase();
  if (mt === 'image' || mt === 'photo' || mt === 'gif') return 'image';
  if (mediaLooksHub(row)) return 'hub';
  if (mediaLooksShortFormSpark(row)) return 'shortform';
  if (mediaLooksSpark(row)) return 'tiktok'; // stamped spark without ShortForm path
  return 'other';
}

/**
 * Variety weave — ShortForm/Hub preferred; TikTok+image capped (~1 per 4 cards)
 * and never adjacent. Matches Instagram/TikTok list diversity serving.
 */
function weaveHomeFeedVariety(input: {
  shortform: RawPostRow[];
  tiktok: RawPostRow[];
  hub: RawPostRow[];
  image: RawPostRow[];
  want: number;
  /** Rotate which family leads on first page. */
  rotationOffset?: number;
  /** Max TikTok+image cards per this many slots. */
  exclusiveEveryN?: number;
}): RawPostRow[] {
  const queues: Record<HomeContentFamily, RawPostRow[]> = {
    shortform: [...input.shortform],
    tiktok: [...input.tiktok],
    hub: [...input.hub],
    image: [...input.image],
    other: [],
  };
  // Prefer ShortForm + hub; TikTok/image appear sparsely in the rotation.
  const baseRotation: HomeContentFamily[] = [
    'shortform',
    'hub',
    'shortform',
    'hub',
    'image',
    'shortform',
    'hub',
    'tiktok',
  ];
  const offset = Math.abs(input.rotationOffset ?? 0) % baseRotation.length;
  const rotation = [
    ...baseRotation.slice(offset),
    ...baseRotation.slice(0, offset),
  ];
  const exclusiveEveryN = Math.max(2, input.exclusiveEveryN ?? 4);

  const woven: RawPostRow[] = [];
  const seen = new Set<string>();
  const seenMedia = new Set<string>();
  let rot = 0;
  let guard = 0;
  const want = Math.max(1, input.want);

  const takeFrom = (family: HomeContentFamily): RawPostRow | null => {
    const q = queues[family];
    while (q.length) {
      const row = q.shift()!;
      if (seen.has(row.id)) continue;
      if (isHomeTextRow(row)) continue;
      const aliases = homeMediaAliasKeys(row);
      if (aliases.some((k) => seenMedia.has(k))) continue;
      seen.add(row.id);
      for (const k of aliases) seenMedia.add(k);
      return row;
    }
    return null;
  };

  const exclusiveCount = () =>
    woven.filter((r) => isExclusiveHomeFamily(homeContentFamily(r))).length;

  const canTakeExclusive = (): boolean => {
    const n = exclusiveCount();
    return n < Math.max(1, Math.ceil((woven.length + 1) / exclusiveEveryN));
  };

  while (woven.length < want && guard < want * 10) {
    guard += 1;
    const prefer = rotation[rot % rotation.length]!;
    rot += 1;
    const prevFamily =
      woven.length > 0 ? homeContentFamily(woven[woven.length - 1]!) : null;
    const prevExclusive = isExclusiveHomeFamily(prevFamily);

    let picked: RawPostRow | null = null;
    const tryFam = (fam: HomeContentFamily): RawPostRow | null => {
      if (fam === prevFamily) return null;
      if (isExclusiveHomeFamily(fam)) {
        if (prevExclusive) return null;
        if (!canTakeExclusive()) return null;
      }
      return takeFrom(fam);
    };

    if (prefer !== prevFamily) {
      picked = tryFam(prefer);
    }

    if (!picked) {
      for (const fam of ['shortform', 'hub', 'other', 'image', 'tiktok'] as HomeContentFamily[]) {
        picked = tryFam(fam);
        if (picked) break;
      }
    }
    // Last resort: non-exclusive only (never flood page with TikTok/image).
    if (!picked) {
      for (const fam of ['shortform', 'hub', 'other'] as HomeContentFamily[]) {
        picked = takeFrom(fam);
        if (picked) break;
      }
    }
    if (!picked) break;
    woven.push(picked);
  }
  return woven;
}

/** Re-interleave after ranker so auth delivery doesn't re-cluster TikToks. */
function diversifyHomeRows(rows: RawPostRow[], want: number): RawPostRow[] {
  if (rows.length <= 2) return rows.slice(0, want);
  const buckets: Record<HomeContentFamily, RawPostRow[]> = {
    shortform: [],
    tiktok: [],
    hub: [],
    image: [],
    other: [],
  };
  for (const row of rows) {
    buckets[homeContentFamily(row)].push(row);
  }
  return weaveHomeFeedVariety({
    shortform: buckets.shortform,
    tiktok: buckets.tiktok,
    hub: buckets.hub,
    image: buckets.image,
    want,
    rotationOffset: 0,
  });
}

const HOME_FEED_SELECT = (slugSelect: string) => `
      p.id, p.title, p.body, p.media_type, p.media_url, p.media_path, p.thumb_url,
      p.stream_uid,
      p.like_count, p.comment_count, p.created_at, p.updated_at,
      p.created_at as feed_at,
      p.country_code, p.country_name,
      p.author_id, p.shared_post_id, ${slugSelect},
      coalesce(p.moderation_status, 'active') as moderation_status,
      pr.display_name as author_name, pr.username as author_username, pr.avatar_url as author_avatar
`;

async function fetchHomeLaneRows(opts: {
  kind: HomeLaneKind;
  limit: number;
  cursor: HomeLaneCursor;
  slugSelect: string;
  under18: boolean;
  viewerEmail?: string | null;
  viewerUserId?: string | null;
}): Promise<RawPostRow[]> {
  // App Review tester: no pipeline LongForm on Home hub lane.
  if (opts.kind === 'hub' && hubsEmptyForViewer(opts.viewerEmail, opts.viewerUserId))
    return [];
  const want = Math.min(Math.max(opts.limit, 1), 32);
  const params: unknown[] = [];
  const adult = adultContentSqlFilter(opts.under18, 'p');
  const email = opts.viewerEmail ?? null;
  let where = `
    p.visibility = 'public'
    and coalesce(p.moderation_status, 'active') not in ('hidden', 'deleted')
    and coalesce(p.body, '') not ilike '%__story__%'
    ${adult}
    ${seedAuthorSqlFilter('pr', email)}
    ${opts.kind === 'hub' ? '' : seedHubCatalogSqlFilter('p', email)}
  `;

  if (opts.kind === 'spark') {
    // Fast path: media_path / media_type only — never ILIKE the media_url JSON blob
    // (that forced a ~2s seq scan on posts).
    where += `
      and p.media_type in ('video', 'reel', 'spark')
      and p.media_url is not null
      and length(trim(p.media_url)) > 8
      and coalesce(p.media_path, '') not like '%/LongForm/%'
      and (
        p.media_type in ('reel', 'spark')
        or coalesce(p.media_path, '') like '%/ShortForm/%'
        or coalesce(p.body, '') like '%__spark__%'
      )
    `;
  } else if (opts.kind === 'hub') {
    // Index-friendly: LongForm path only (body markers were OR'd and skipped the hub index).
    where += `
      and p.media_type = 'video'
      and p.media_url is not null
      and length(trim(p.media_url)) > 8
      and p.media_path like '%/LongForm/%'
    `;
  } else if (opts.kind === 'image') {
    // Over-fetch a bit — caller dedupes near-identical media/captions.
    where += `
      and lower(coalesce(p.media_type, '')) in ('image', 'photo', 'gif')
      and p.media_url is not null
      and length(trim(p.media_url)) > 4
    `;
  } else {
    // Pure text / status posts — never video or image cards.
    // Drop DE/AT forum corpus from Home (German/Austrian written source).
    where += `
      and lower(coalesce(p.media_type, '')) not in ('story', 'moment', 'video', 'reel', 'spark', 'image', 'photo', 'gif')
      and coalesce(p.body, '') not ilike '%__spark__%'
      and coalesce(p.body, '') not ilike '%__hub_origin__%'
      and upper(coalesce(p.country_code, '')) not in ('DE', 'AT')
      and (
        lower(coalesce(p.media_type, '')) in ('none', 'text')
        or (
          (p.media_url is null or length(trim(coalesce(p.media_url, p.media_path, ''))) < 4)
          and (
            length(trim(coalesce(p.body, ''))) > 0
            or length(trim(coalesce(p.title, ''))) > 0
          )
        )
      )
    `;
  }

  if (opts.cursor) {
    params.push(opts.cursor.createdAt, opts.cursor.id);
    where += ` and (p.created_at, p.id) < ($${params.length - 1}::timestamptz, $${params.length}::uuid)`;
  }
  params.push(want);
  // Sparks: two index-friendly queries (ShortForm first). Avoid media_url JSON ILIKE.
  if (opts.kind === 'spark') {
    const sfWant = Math.ceil(want * 0.65);
    const otherWant = want;
    const cursorSql = opts.cursor
      ? ` and (p.created_at, p.id) < ($1::timestamptz, $2::uuid)`
      : '';
    const adult = adultContentSqlFilter(opts.under18, 'p');
    const email = opts.viewerEmail ?? null;
    const baseFast = `
      p.visibility = 'public'
      and coalesce(p.moderation_status, 'active') not in ('hidden', 'deleted')
      and p.media_type in ('video', 'reel', 'spark')
      and p.media_url is not null
      ${adult}
      ${seedAuthorSqlFilter('pr', email)}
      ${seedHubCatalogSqlFilter('p', email)}
      ${cursorSql}
    `;
    const orderBy = `order by p.created_at desc, p.id desc`;
    const sfParams = opts.cursor
      ? [opts.cursor.createdAt, opts.cursor.id, sfWant]
      : [sfWant];
    const otherParams = opts.cursor
      ? [opts.cursor.createdAt, opts.cursor.id, otherWant]
      : [otherWant];
    const limSf = `$${sfParams.length}`;
    const limOther = `$${otherParams.length}`;
    const [sf, other] = await Promise.all([
      pool.query<RawPostRow>(
        `select ${HOME_FEED_SELECT(opts.slugSelect)}
         from public.posts p
         left join public.profiles pr on pr.user_id = p.author_id
         where ${baseFast}
           and p.media_path like '%/ShortForm/%'
         ${orderBy}
         limit ${limSf}`,
        sfParams
      ),
      pool.query<RawPostRow>(
        `select ${HOME_FEED_SELECT(opts.slugSelect)}
         from public.posts p
         left join public.profiles pr on pr.user_id = p.author_id
         where ${baseFast}
           and coalesce(p.media_path, '') not like '%/ShortForm/%'
           and coalesce(p.media_path, '') not like '%/LongForm/%'
           and (
             p.media_type in ('reel', 'spark')
             or coalesce(p.body, '') like '%__spark__%'
           )
         ${orderBy}
         limit ${limOther}`,
        otherParams
      ),
    ]);
    const seen = new Set<string>();
    const out: RawPostRow[] = [];
    for (const row of [...sf.rows, ...other.rows]) {
      if (seen.has(row.id)) continue;
      seen.add(row.id);
      out.push(row);
      if (out.length >= want) break;
    }
    return out;
  }

  const sql = `
    select ${HOME_FEED_SELECT(opts.slugSelect)}
    from public.posts p
    left join public.profiles pr on pr.user_id = p.author_id
    where ${where}
    order by p.created_at desc, p.id desc
    limit $${params.length}
  `;
  const { rows } = await pool.query<RawPostRow>(sql, params);
  return rows;
}

function advanceLaneCursor(
  rows: RawPostRow[],
  consumed: number,
  prior: HomeLaneCursor
): HomeLaneCursor {
  if (consumed <= 0) return prior;
  const last = rows[Math.min(consumed, rows.length) - 1];
  if (!last) return prior;
  return { createdAt: toIso(last.created_at), id: last.id };
}

/** Collapse image re-seeds that share the same file / caption. */
function dedupeHomeImageRows(rows: RawPostRow[]): RawPostRow[] {
  return dedupeHomeMediaRows(rows);
}

/**
 * One card per underlying clip. Pipeline seeds original + feed share for the same
 * R2 pack — without this, Home shows the same video from two people a few rows apart.
 * Prefer the share (social context) when both are present.
 */
function dedupeHomeMediaRows(rows: RawPostRow[]): RawPostRow[] {
  const best = new Map<string, RawPostRow>();
  for (const row of rows) {
    const key = homeMediaDedupeKey(row);
    const prev = best.get(key);
    if (!prev) {
      best.set(key, row);
      continue;
    }
    const rowShare = isHomeFeedShareRow(row);
    const prevShare = isHomeFeedShareRow(prev);
    if (rowShare && !prevShare) best.set(key, row);
  }
  return [...best.values()];
}

function isHomeFeedShareRow(row: RawPostRow): boolean {
  if (row.shared_post_id && String(row.shared_post_id).trim()) return true;
  const body = String(row.body ?? '');
  return (
    body.includes('__spark__') ||
    body.includes('__hub_origin__') ||
    body.includes('__shared_post__')
  );
}

function homeImageDedupeKey(row: RawPostRow): string {
  return homeMediaDedupeKey(row);
}

/** Stable identity for the underlying media file / share origin. */
function homeMediaDedupeKey(row: RawPostRow): string {
  // Prefer shared canonical helper (TikTok pack + image paths).
  return canonicalVideoKey(row);
}

/** Extra aliases so share+original collide even when one side only has id / shared_post_id. */
function homeMediaAliasKeys(row: RawPostRow): string[] {
  const keys = new Set<string>([homeMediaDedupeKey(row)]);
  const shared = String(row.shared_post_id ?? '').trim().toLowerCase();
  if (shared) keys.add(`clip:${shared}`);
  const mt = String(row.media_type ?? '').toLowerCase();
  if (mt === 'video' || mt === 'reel' || mt === 'spark' || mt === 'image' || mt === 'photo' || mt === 'gif') {
    keys.add(`clip:${String(row.id).toLowerCase()}`);
  }
  const media = String(row.media_url ?? '');
  const r2 = media.match(/"r2_key"\s*:\s*"([^"]+)"/i)?.[1];
  if (r2) keys.add(`r2:${r2.toLowerCase()}`);
  return [...keys];
}

/**
 * Home feed thin page — even mix of Sparks, Hubs, images, and text.
 * Four independent cursors so ShortForm flood never buries LongForm / written.
 * Lanes use created_at (index-friendly).
 */
export async function fetchHomeFeedPage(input: {
  limit?: number;
  cursor?: string | null;
  viewerUserId?: string | null;
  viewerEmail?: string | null;
  /** Architecture §5 — retry same key returns the committed batch. */
  idempotencyKey?: string | null;
  /** Client session — rotates first-page mix so each open isn't identical. */
  session?: string | null;
  /** Client watched / already-in-pager UUIDs — watch-once on top of delivery ledger. */
  excludeIds?: string[] | null;
}): Promise<SurfacePage> {
  const want = Math.min(Math.max(Number(input.limit) || 24, 1), 64);
  const viewerId = input.viewerUserId ? String(input.viewerUserId).trim() : '';
  const viewerEmail = input.viewerEmail ?? null;
  const idem =
    String(input.idempotencyKey ?? '').trim().slice(0, 128) || null;
  const sessionSeed = hashSessionSeed(
    String(input.session ?? '').trim() || idem || viewerId || 'anon'
  );
  const clientExclude = new Set(
    (input.excludeIds || [])
      .map((id) => String(id || '').trim().toLowerCase())
      .filter((id) => /^[0-9a-f-]{36}$/i.test(id))
      .slice(0, 800)
  );

  // App Review tester: empty Home Feed (everyone else keeps full catalog).
  if (isAppReviewViewer(viewerEmail, viewerId || null)) {
    return {
      surface: 'home_for_you',
      items: [],
      nextCursor: null,
      count: 0,
      batchId: null,
      deliveryPolicy: 'cursor',
      requestId: newMindRequestId(),
      modelVersion: MIND_POLICY_VERSION,
      reviewThin: true,
    };
  }

  // Authenticated replay of an in-flight/timeout batch.
  if (viewerId && idem) {
    const prior = await loadCommittedBatch(viewerId, 'home_for_you', idem);
    if (prior?.videoIds.length) {
      const rows = await loadRawPostsByIds(prior.videoIds);
      const items = orderRowsByIds(rows, prior.videoIds).map((row) =>
        rowToCard(row, classifyRow(row))
      );
      let liveItems: ThinShelfCard[];
      try {
        liveItems = await freshenCardMedia(items, 'home');
      } catch {
        liveItems = items;
      }
      return {
        surface: 'home_for_you',
        items: liveItems,
        nextCursor: input.cursor ?? null,
        count: liveItems.length,
        batchId: prior.batchId,
        deliveryPolicy: 'ledger',
        requestId: newMindRequestId(),
        modelVersion: MIND_POLICY_VERSION,
      };
    }
  }

  // Text lane paused — forum/written cards were freezing Home scroll.
  // Variety weave: ShortForm Sparks / TikTok / Hubs / images — never long same-family runs.
  // Over-fetch sparks so ShortForm stock survives after TikTok split + dedupe.
  const perLane = Math.max(
    4,
    Math.ceil(want / 3) + (viewerId ? 2 : 1)
  );
  // Modest over-fetch — large sparkLaneWant was wasting DB time on every page.
  const sparkLaneWant = Math.max(perLane + 4, Math.ceil(want * 0.5) + (viewerId ? 4 : 2));
  const imageLaneWant = perLane + 4;
  const homeCur = decodeHomeFeedCursor(input.cursor);
  const __tp = Date.now();
  const [hasCol, under18] = await Promise.all([
    hasHubSlugColumn(),
    viewerIsUnder18(input.viewerUserId),
  ]);
  const slugSelect = hasCol ? 'p.hub_slug' : 'null::text as hub_slug';
  if (process.env.FEED_PROFILE === '1') console.log('[feed-prof] meta', Date.now()-__tp);

  let sparkRows: RawPostRow[] = [];
  let hubRows: RawPostRow[] = [];
  let imageRows: RawPostRow[] = [];
  let followingIds: string[] = [];
  let followRows: RawPostRow[] = [];
  const followWant = Math.max(12, Math.ceil(want * 0.35));
  // Soft follow_graph — never block / empty the three-lane feed on follows latency.
  const followFetch = viewerId
    ? softFetchHomeFollowGraph<RawPostRow>({
        viewerId,
        limit: Math.min(followWant + 8, 40),
        selectSql: HOME_FEED_SELECT(slugSelect),
        under18,
        viewerEmail,
        mediaAliasKeys: homeMediaAliasKeys,
      })
    : Promise.resolve({ followingIds: [] as string[], followRows: [] as RawPostRow[] });
  try {
    const timed = await Promise.race([
      Promise.all([
        fetchHomeLaneRows({
          kind: 'spark',
          limit: sparkLaneWant,
          cursor: homeCur.spark,
          slugSelect,
          under18,
          viewerEmail,
          viewerUserId: viewerId || null,
        }),
        fetchHomeLaneRows({
          kind: 'hub',
          limit: perLane,
          cursor: homeCur.hub,
          slugSelect,
          under18,
          viewerEmail,
          viewerUserId: viewerId || null,
        }),
        fetchHomeLaneRows({
          kind: 'image',
          limit: imageLaneWant,
          cursor: homeCur.image,
          slugSelect,
          under18,
          viewerEmail,
          viewerUserId: viewerId || null,
        }),
      ]),
      new Promise<'timeout'>((resolve) => setTimeout(() => resolve('timeout'), 7000)),
    ]);
    if (process.env.FEED_PROFILE === '1') console.log('[feed-prof] lanes', Date.now()-__tp);
    if (timed === 'timeout') {
      console.error('[feed] three-lane query timed out after 7s');
      return {
        surface: 'home_for_you',
        items: [],
        nextCursor: null,
        count: 0,
      };
    }
    // Collapse original + feed-share of the same R2 clip before weave.
    sparkRows = dedupeHomeMediaRows(timed[0].filter(mediaLooksSpark));
    hubRows = dedupeHomeMediaRows(timed[1].filter(mediaLooksHub));
    imageRows = dedupeHomeImageRows(timed[2].filter(isHomeImageRow));
    const followHit = await followFetch;
    followingIds = followHit.followingIds;
    followRows = dedupeHomeMediaRows(followHit.followRows);
  } catch (err: any) {
    console.error('[feed] three-lane query failed', err?.message ?? err);
    return {
      surface: 'home_for_you',
      items: [],
      nextCursor: null,
      count: 0,
    };
  }

  // Session mix: skip a few newest per lane so each open differs.
  if (!input.cursor) {
    const skipSpark = sessionSeed % 6;
    const skipHub = (sessionSeed >>> 3) % 6;
    const skipImage = (sessionSeed >>> 6) % 6;
    if (sparkRows.length > skipSpark + 2) sparkRows = sparkRows.slice(skipSpark);
    if (hubRows.length > skipHub + 2) hubRows = hubRows.slice(skipHub);
    if (imageRows.length > skipImage + 2) imageRows = imageRows.slice(skipImage);
  }

  const shortformRows = sparkRows.filter(mediaLooksShortFormSpark);
  const tiktokRows = sparkRows.filter((r) => !mediaLooksShortFormSpark(r));
  const candidateWant = viewerId ? Math.min(want * 3, 96) : want;
  // Three-lane weave only — cursor advancement must ignore follow_graph extras.
  const wovenCore = weaveHomeFeedVariety({
    shortform: shortformRows,
    tiktok: tiktokRows,
    hub: hubRows,
    image: imageRows,
    want: candidateWant,
    rotationOffset: sessionSeed % 7,
  });

  // Cursor advancement — approximate consumption from how many spark/hub/image ids were woven.
  const wovenIds = new Set(wovenCore.map((r) => r.id));
  const sparkConsumed = sparkRows.filter((r) => wovenIds.has(r.id)).length;
  const hubConsumed = hubRows.filter((r) => wovenIds.has(r.id)).length;
  const imageConsumed = imageRows.filter((r) => wovenIds.has(r.id)).length;
  const lanes: { kind: HomeLaneKind; rows: RawPostRow[]; i: number }[] = [
    { kind: 'spark', rows: sparkRows, i: sparkConsumed },
    { kind: 'hub', rows: hubRows, i: hubConsumed },
    { kind: 'image', rows: imageRows, i: imageConsumed },
  ];

  // Dedupe follow_graph against spark/hub/image lanes, then merge before rank.
  const laneIdSet = new Set(
    [...sparkRows, ...hubRows, ...imageRows].map((r) => r.id),
  );
  const laneMedia = new Set(
    [...sparkRows, ...hubRows, ...imageRows].flatMap((r) => homeMediaAliasKeys(r)),
  );
  const followClean = followRows
    .filter(
      (r) =>
        !laneIdSet.has(r.id) &&
        !homeMediaAliasKeys(r).some((k) => laneMedia.has(k)),
    )
    .slice(0, followWant);
  const { pool: wovenMerged, followPinIds } = mergeFollowGraphIntoHomePool({
    woven: wovenCore,
    followRows: followClean,
    want: candidateWant,
    mediaAliasKeys: homeMediaAliasKeys,
  });
  const woven = wovenMerged;

  const wovenUnwatched = clientExclude.size
    ? woven.filter((row) => {
        if (clientExclude.has(String(row.id).toLowerCase())) return false;
        if (row.shared_post_id && clientExclude.has(String(row.shared_post_id).toLowerCase())) {
          return false;
        }
        return true;
      })
    : woven;

  // @matterya official posts — every real user must see each one once on Home.
  // Served first; ledger reserve marks them seen. Seeds / anon skipped.
  let officialMustSee: RawPostRow[] = [];
  if (viewerId) {
    try {
      officialMustSee = (await loadUnseenOfficialHomePosts({
        viewerUserId: viewerId,
        viewerEmail,
        under18,
        hasHubSlug: hasCol,
      })) as RawPostRow[];
      if (clientExclude.size && officialMustSee.length) {
        officialMustSee = officialMustSee.filter(
          (row) => !clientExclude.has(String(row.id).toLowerCase())
        );
      }
    } catch (err: any) {
      console.warn('[feed] official must-see failed', err?.message ?? err);
      officialMustSee = [];
    }
  }

  let servedRows = prependOfficialMustSee(
    wovenUnwatched.slice(0, want),
    officialMustSee
  ).slice(0, want);
  let batchId: string | null = null;
  let deliveryPolicy: 'ledger' | 'cursor' = 'cursor';
  const requestId = newMindRequestId();
  assertSurfaceNamespace('home_for_you', 'public');

  if (
    viewerId &&
    (wovenUnwatched.length || officialMustSee.length) &&
    mindLedgerEnabled()
  ) {
    const delivered = await loadDeliveredCanonicalKeys(viewerId, 'home_for_you');
    let eligible = wovenUnwatched.filter(
      (row) => !canonicalVideoAliasKeys(row).some((k) => delivered.has(k))
    );
    // Prefer share over original when both somehow remain.
    eligible = dedupeHomeMediaRows(eligible);
    // Official must-see first so reserveDeliveryBatch always enrolls them.
    eligible = prependOfficialMustSee(eligible, officialMustSee);

    if (eligible.length) {
      let rankedIds = eligible.map((r) => r.id);
      try {
        const ranked = await rankCandidates({
          entityId: viewerId,
          surface: 'home_for_you',
          candidateIds: rankedIds.filter(
            (id) => !officialMustSee.some((o) => o.id === id)
          ),
          followingIds,
          limit: Math.min(eligible.length, want * 2),
        });
        if (ranked.items.length) {
          const officialIds = new Set(officialMustSee.map((o) => o.id));
          rankedIds = [
            ...officialMustSee.map((o) => o.id),
            ...ranked.items.map((i) => i.id).filter((id) => !officialIds.has(id)),
          ];
        }
      } catch (err: any) {
        console.warn('[feed] rankCandidates failed', err?.message ?? err);
      }

      const byId = new Map(eligible.map((r) => [r.id, r]));
      const rankedRows = rankedIds
        .map((id) => byId.get(id))
        .filter((r): r is RawPostRow => !!r);
      // Ranker can re-cluster TikTok — re-weave for variety before delivery reserve.
      // Keep official pins ahead of diversify scramble.
      const diversified = prependOfficialMustSee(
        diversifyHomeRows(
          rankedRows.filter((r) => !officialMustSee.some((o) => o.id === r.id)),
          Math.min(rankedRows.length, want * 2)
        ),
        officialMustSee
      );

      const reserved = await reserveDeliveryBatch({
        userId: viewerId,
        surface: 'home_for_you',
        idempotencyKey: idem || `home:${requestId}`,
        candidates: diversified.map((r) => ({
          id: r.id,
          canonicalKey: canonicalVideoKey(r),
        })),
        limit: want,
      });

      if (reserved && reserved.videoIds.length) {
        const reservedOfficial = officialMustSee.filter((o) =>
          reserved.videoIds.includes(o.id)
        );
        servedRows = prependOfficialMustSee(
          diversifyHomeRows(
            orderRowsByIds(diversified, reserved.videoIds).filter(
              (r) => !reservedOfficial.some((o) => o.id === r.id)
            ),
            want
          ),
          reservedOfficial
        ).slice(0, want);
        batchId = reserved.batchId;
        deliveryPolicy = 'ledger';
      } else {
        // Ledger unavailable — still exclude delivered client-side this response.
        servedRows = diversified.slice(0, want);
      }
    } else {
      // Entire woven window already in the delivery ledger.
      // Keep items empty and advance cursors (hasMore below) so the client can
      // walk /v1/feed — never re-serve delivered ids (Home at-most-once).
      // Official must-see already filtered against the ledger — if empty here, done.
      servedRows = [];
    }
  }

  // Ledger / weave produced zero video rows — fill with image cards only so the
  // client does not hit items=[] (scroll stall). Never re-serve ledger-delivered
  // media (images included — launch rule: seen once, never again).
  if (!servedRows.length && imageRows.length) {
    let imageFill = dedupeHomeImageRows(imageRows);
    if (viewerId && mindLedgerEnabled()) {
      const delivered = await loadDeliveredCanonicalKeys(viewerId, 'home_for_you');
      imageFill = imageFill.filter(
        (row) => !canonicalVideoAliasKeys(row).some((k) => delivered.has(k))
      );
      if (imageFill.length) {
        const reservedImages = await reserveDeliveryBatch({
          userId: viewerId,
          surface: 'home_for_you',
          idempotencyKey: idem || `home-img:${requestId}`,
          candidates: imageFill.map((r) => ({
            id: r.id,
            canonicalKey: canonicalVideoKey(r),
          })),
          limit: want,
        });
        if (reservedImages?.videoIds.length) {
          imageFill = orderRowsByIds(imageFill, reservedImages.videoIds);
          batchId = reservedImages.batchId;
          deliveryPolicy = 'ledger';
        }
      }
    }
    servedRows = prependOfficialMustSee(imageFill, officialMustSee).slice(0, want);
    if (!batchId) {
      deliveryPolicy = officialMustSee.length ? deliveryPolicy : 'cursor';
    }
  }

  // Living organism post-pass: author/family caps → freshness floor → ε≈0.12 explore.
  // Official must-see + fresh follow pins stay protected at the head (re-pinned after).
  if (servedRows.length) {
    const protectIds = new Set([
      ...officialMustSee.map((o) => o.id),
      ...followPinIds,
    ]);
    const byId = new Map(
      [...servedRows, ...wovenUnwatched].map((r) => [r.id, r] as const),
    );
    const toLiving = (r: RawPostRow) => ({
      id: r.id,
      author_id: r.author_id,
      created_at: r.created_at,
      like_count: r.like_count,
      comment_count: r.comment_count,
      family: homeContentFamily(r),
    });
    const livingBody = applyLivingHomePostPass({
      body: servedRows.map(toLiving),
      candidatePool: wovenUnwatched.map(toLiving),
      want,
      protectIds,
    });
    servedRows = livingBody
      .map((r) => byId.get(r.id))
      .filter((r): r is RawPostRow => !!r);
  }

  // Final pin: keep reserved official must-see at the front after diversify/fill.
  if (officialMustSee.length && servedRows.length) {
    const present = officialMustSee.filter((o) =>
      servedRows.some((r) => r.id === o.id)
    );
    if (present.length) {
      servedRows = prependOfficialMustSee(servedRows, present).slice(0, want);
    }
  }

  const items = servedRows.map((row) => rowToCard(row, classifyRow(row)));
  let liveItems: ThinShelfCard[];
  const __tf = Date.now();
  try {
    // Home: play-URL freshen only — no poster resign / requireHomeFeedPosters.
    // iOS Feed paints void under film (no posters); filtering videos without stills
    // emptied pages and triggered expensive rescue freshen.
    liveItems = await freshenCardMedia(items, 'home');
  } catch (err: any) {
    console.error('[feed] freshenCardMedia failed', err?.message ?? err);
    liveItems = items;
  }
  if (process.env.FEED_PROFILE === '1') console.log('[feed-prof] freshen', Date.now()-__tf, 'n='+items.length);

  const sparkLane = lanes.find((l) => l.kind === 'spark')!;
  const hubLane = lanes.find((l) => l.kind === 'hub')!;
  const imageLane = lanes.find((l) => l.kind === 'image')!;
  const advanced: HomeFeedCursor = {
    spark: advanceLaneCursor(sparkRows, sparkLane.i, homeCur.spark),
    hub: advanceLaneCursor(hubRows, hubLane.i, homeCur.hub),
    image: advanceLaneCursor(imageRows, imageLane.i, homeCur.image),
    // Freeze text cursor — lane paused so old cursors don't resurrect forum rows.
    text: homeCur.text,
  };
  // Keep paging while the page filled, or lanes still have a full unread slice.
  // Thin App Review catalogs (seed/hubs hidden) must not advertise hasMore forever —
  // that left iOS with 2 posts and an endless bottom spinner.
  const pageFull = liveItems.length >= Math.min(want, 8);
  const lanesHaveMore =
    sparkRows.length >= perLane ||
    hubRows.length >= perLane ||
    imageRows.length >= perLane;
  // Review thin catalog: never empty-walk forever (spinner). Full catalog: allow ledger walks.
  const emptyLedgerWalk =
    liveItems.length === 0 &&
    lanesHaveMore &&
    !viewerSeesThinCatalog(viewerEmail, viewerId || null);
  const hasMore =
    pageFull || (liveItems.length > 0 && lanesHaveMore) || emptyLedgerWalk;

  const servedIds = new Set(liveItems.map((i) => i.id));
  const servedRaw = servedRows.filter((r) => servedIds.has(r.id));
  const familyMix = tallyCandidateMix(servedRaw, (r) => {
    const fam = homeContentFamily(r);
    if (fam === 'shortform') return 'home_shortform';
    if (fam === 'tiktok') return 'home_tiktok';
    if (fam === 'hub') return 'home_hub';
    if (fam === 'image') return 'home_image';
    return `home_${fam}`;
  });

  // Feed-ahead Stream: ingest this page + the next woven videos *before* the finger
  // gets there (first paint can still be R2; next users / twin shares get HLS).
  const __te = Date.now();
  try {
    const { enqueueHotStreamFromCards } = await import('../media/stream-hot-queue.js');
    const aheadRaw = wovenUnwatched
      .filter((r) => !servedIds.has(r.id) && !r.stream_uid)
      .slice(0, Math.max(want * 2, 36));
    enqueueHotStreamFromCards([
      ...liveItems,
      ...aheadRaw.map((r) => ({
        id: r.id,
        title: r.title,
        media_url: r.media_url,
        media_path: r.media_path ?? null,
        media_type: r.media_type,
        stream_uid: r.stream_uid,
      })),
    ]);
  } catch (err: any) {
    console.warn('[feed] stream-ahead enqueue', err?.message ?? err);
  }
  if (process.env.FEED_PROFILE === '1') console.log('[feed-prof] enqueue', Date.now()-__te, 'total', Date.now()-__tp);

  return {
    surface: 'home_for_you',
    items: liveItems,
    nextCursor: hasMore ? encodeHomeFeedCursor(advanced) : null,
    count: liveItems.length,
    batchId,
    deliveryPolicy,
    requestId,
    modelVersion: MIND_POLICY_VERSION,
    candidateMix: familyMix,
  };
}

/** Stable 32-bit mix from a session string (first-page rotation). */
function hashSessionSeed(raw: string): number {
  let h = 2166136261 >>> 0;
  for (let i = 0; i < raw.length; i++) {
    h ^= raw.charCodeAt(i);
    h = Math.imul(h, 16777619) >>> 0;
  }
  return h >>> 0;
}

/** Hydrate thin-feed rows by id (idempotent batch replay). */
async function loadRawPostsByIds(ids: string[]): Promise<RawPostRow[]> {
  const clean = [...new Set(ids.map((id) => String(id).trim()).filter(Boolean))].slice(
    0,
    80
  );
  if (!clean.length) return [];
  const hasCol = await hasHubSlugColumn();
  const slugSelect = hasCol ? 'p.hub_slug' : 'null::text as hub_slug';
  try {
    const { rows } = await pool.query<RawPostRow>(
      `
      select
        p.id, p.title, p.body, p.media_type, p.media_url, p.media_path, p.thumb_url,
      p.stream_uid,
        p.like_count, p.comment_count, p.created_at, p.updated_at,
        p.country_code, p.country_name, p.author_id, p.shared_post_id,
        p.moderation_status, ${slugSelect},
        pr.display_name as author_name,
        pr.username as author_username,
        pr.avatar_url as author_avatar
      from public.posts p
      left join public.profiles pr on pr.user_id = p.author_id
      where p.id = any($1::uuid[])
      `,
      [clean]
    );
    return rows;
  } catch (err: any) {
    console.warn('[feed] loadRawPostsByIds failed', err?.message ?? err);
    return [];
  }
}

/**
 * Sparks thin page — reels/sparks only, optional slug filter.
 *
 * Logged-in: newest-first candidate pool → rankCandidates (`sparks`) with
 * multimodal mm_ann soft-boost → serve top page. Guests stay chronological.
 * No delivery ledger (endless via client excludeIds + cursor).
 */
export async function fetchSparksPage(input: {
  limit?: number;
  cursor?: string | null;
  slug?: string | null;
  viewerUserId?: string | null;
  viewerEmail?: string | null;
  /** Already-watched / already-in-pager IDs — keep Sparks endless with fresh clips. */
  excludeIds?: string[] | null;
}): Promise<SurfacePage> {
  const requestId = newMindRequestId();
  // App Review tester: empty Sparks too (same thin Review surface as Feed/Hubs).
  if (isAppReviewViewer(input.viewerEmail, input.viewerUserId)) {
    return {
      surface: 'sparks',
      items: [],
      nextCursor: null,
      count: 0,
      batchId: null,
      deliveryPolicy: 'cursor',
      requestId,
      modelVersion: MIND_POLICY_VERSION,
      reviewThin: true,
    };
  }
  // Pre-KNN: larger pages + feed_at so the full R2 spark library is reachable newest-first.
  const want = Math.min(Math.max(Number(input.limit) || 24, 1), 48);
  const viewerId = input.viewerUserId?.trim() || null;
  // Logged-in: over-fetch a rank pool; guests: fetch exactly one page.
  const poolWant = viewerId
    ? Math.min(Math.max(want * 4, want), 96)
    : want;
  const focus = input.slug ? normalizeParentSlug(input.slug) : null;
  const cur = decodeCursor(input.cursor);
  const hasCol = await hasHubSlugColumn();
  const slugSelect = hasCol ? 'p.hub_slug' : 'null::text as hub_slug';
  const under18 = await viewerIsUnder18(input.viewerUserId);
  const exclude = (input.excludeIds || [])
    .map((id) => String(id || '').trim())
    .filter((id) => /^[0-9a-f-]{36}$/i.test(id))
    .slice(0, 800);
  const params: unknown[] = [];
  // Sparks = real short video only (spark stamps). Never Hubs LongForm or image memes.
  let where = `
    p.visibility = 'public'
    and lower(coalesce(p.media_type, '')) in ('reel', 'spark', 'video')
    and p.media_url is not null
    and length(trim(p.media_url)) > 8
    and lower(coalesce(p.body, '')) not like '%__story__%'
    and lower(coalesce(p.body, '')) not like '%__hub_channel__%'
    and lower(coalesce(p.body, '')) not like '%__hub_origin__%'
    and coalesce(p.media_path, '') not like '%/LongForm/%'
    and coalesce(p.moderation_status, 'active') not in ('hidden', 'deleted')
    ${adultContentSqlFilter(under18, 'p')}
    ${seedAuthorSqlFilter('pr', input.viewerEmail)}
    and (
      lower(coalesce(p.media_type, '')) in ('reel', 'spark')
      or lower(coalesce(p.body, '')) like '%__spark__|%'
      or lower(coalesce(p.body, '')) like '%__spark_share__|%'
    )
  `;
  if (exclude.length) {
    params.push(exclude);
    where += ` and p.id <> all($${params.length}::uuid[])`;
  }
  if (hasCol && focus) {
    params.push(focus);
    where += ` and (
      lower(coalesce(p.hub_slug, '')) = $${params.length}
      or lower(coalesce(p.hub_slug, '')) like $${params.length} || '\\_%'
    )`;
  }
  if (cur) {
    params.push(cur.createdAt, cur.id);
    where += ` and (greatest(p.updated_at, p.created_at), p.id) < ($${params.length - 1}::timestamptz, $${params.length}::uuid)`;
  }
  // Over-fetch for slug focus in memory, and for logged-in rank pool.
  const fetchLimit = focus && !hasCol ? Math.max(poolWant * 4, poolWant) : poolWant;
  params.push(fetchLimit);
  const sql = `
    select
      p.id, p.title, p.body, p.media_type, p.media_url, p.media_path, p.thumb_url,
      p.stream_uid,
      p.like_count, p.comment_count, p.created_at, p.updated_at,
      greatest(p.updated_at, p.created_at) as feed_at,
      p.country_code, p.country_name,
      p.author_id, p.shared_post_id, ${slugSelect},
      coalesce(p.moderation_status, 'active') as moderation_status,
      pr.display_name as author_name, pr.username as author_username, pr.avatar_url as author_avatar
    from public.posts p
    left join public.profiles pr on pr.user_id = p.author_id
    where ${where}
    order by greatest(p.updated_at, p.created_at) desc, p.id desc
    limit $${params.length}
  `;
  const { rows } = await pool.query<RawPostRow>(sql, params);
  const poolRows: RawPostRow[] = [];
  let windowCursor: string | null = null;
  for (const row of rows) {
    const slug = classifyRow(row);
    windowCursor = encodeCursor(toIso(row.feed_at ?? row.updated_at ?? row.created_at), row.id);
    if (focus && slug !== focus) continue;
    poolRows.push(row);
    if (poolRows.length >= poolWant) break;
  }

  let servedRows = poolRows.slice(0, want);
  if (viewerId && poolRows.length > 1) {
    try {
      const ranked = await rankCandidates({
        entityId: viewerId,
        surface: 'sparks',
        candidateIds: poolRows.map((r) => r.id),
        limit: Math.min(poolRows.length, want),
      });
      if (ranked.items.length) {
        const byId = new Map(poolRows.map((r) => [r.id, r]));
        const ordered = ranked.items
          .map((i) => byId.get(i.id))
          .filter((r): r is RawPostRow => !!r);
        // Append any pool rows the ranker dropped so the page stays full.
        const seen = new Set(ordered.map((r) => r.id));
        for (const row of poolRows) {
          if (seen.has(row.id)) continue;
          ordered.push(row);
        }
        servedRows = ordered.slice(0, want);
      }
    } catch (err: any) {
      console.warn('[sparks] rankCandidates failed', err?.message ?? err);
    }
  }

  const items = servedRows.map((row) => rowToCard(row, classifyRow(row)));
  const liveItems = await freshenCardMedia(items);
  // Advance past the whole candidate window (not only served) so the next
  // page walks further into the catalog; client excludeIds covers re-sees.
  const hasMore = poolRows.length >= Math.min(poolWant, want) || rows.length >= fetchLimit;
  return {
    surface: focus ? `sparks:${focus}` : 'sparks',
    items: liveItems,
    nextCursor: hasMore ? windowCursor : null,
    count: liveItems.length,
    batchId: null,
    deliveryPolicy: 'cursor',
    requestId,
    modelVersion: MIND_POLICY_VERSION,
  };
}
