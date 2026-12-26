import type { CountryPost } from '../models/post.model';
import { resolveMediaUrl } from './media-url.util';

/**
 * iOS SparkDiscoveryEngine.discoveryKeys — every identity for the same clip
 * (post id, share id, spark origin, r2/pack/content key) so watched originals
 * and feed shares never reappear as fresh in Sparks.
 */
export function sparkDiscoveryKeys(post: CountryPost | null | undefined): string[] {
  if (!post?.id) return [];
  const keys: string[] = [];
  const add = (raw: string | null | undefined) => {
    const n = String(raw || '')
      .trim()
      .toLowerCase();
    if (!n || keys.includes(n)) return;
    keys.push(n);
  };
  add(post.id);
  add(post.shared_post_id);
  add(sparkOriginId(post.body));
  add(extractR2Key(post));
  const hk = homeFeedContentKey(post);
  if (hk.startsWith('spark:')) {
    add(hk.slice('spark:'.length));
  } else if (hk.startsWith('r2:')) {
    add(hk.slice('r2:'.length));
    add(hk);
  } else if (hk.startsWith('pack:')) {
    add(hk);
    add(hk.slice('pack:'.length));
  } else if (hk.startsWith('clip:')) {
    add(hk.slice('clip:'.length));
    add(hk);
  } else if (hk.startsWith('media:') || hk.startsWith('imgcap:')) {
    add(hk);
  }
  // Persist full content key so thin cards with new UUIDs still match.
  if (hk) add(hk);
  return keys;
}

/**
 * iOS CountryPost.homeFeedContentKey — collapse original Spark/Hub + re-shares
 * of the same underlying clip so Feed/Sparks never stack duplicates or neighbors.
 */
export function homeFeedContentKey(post: CountryPost | null | undefined): string {
  if (!post?.id) return '';
  const id = String(post.id).trim().toLowerCase();

  const origin = sparkOriginId(post.body);
  if (origin) return `clip:${origin}`;

  const r2 = extractR2Key(post);
  if (r2) {
    const pack = r2PackFolderID(r2);
    if (pack) return `pack:${pack}`;
    return `r2:${r2}`;
  }

  const shared = String(post.shared_post_id || '').trim().toLowerCase();
  if (shared && (isSparkish(post) || hasMedia(post))) {
    return `clip:${shared}`;
  }

  const media =
    resolveMediaUrl(post.media_url || '') ||
    resolveMediaUrl(post.thumb_url || '') ||
    '';
  if (media) {
    const bare = media.split('?')[0].split('#')[0].toLowerCase();
    const pack = r2PackFolderID(bare);
    if (pack) return `pack:${pack}`;
    const objectKey = r2ObjectKey(bare);
    if (objectKey) return `r2:${objectKey}`;
    if (
      /r2|\.mp4|\.webm|\.mov|video|\.jpe?g|\.png|\.webp|\.gif|image/i.test(bare) ||
      hasMedia(post)
    ) {
      return `media:${bare}`;
    }
  }

  if (isSparkish(post) || looksVideo(post)) {
    return `clip:${id}`;
  }

  const mt = String(post.media_type || '').toLowerCase();
  if (mt === 'image' || mt === 'photo' || mt === 'gif' || looksImage(post)) {
    const caption = String(post.title || post.body || '')
      .trim()
      .toLowerCase();
    if (caption.length >= 12) return `imgcap:${caption.slice(0, 160)}`;
  }

  return `id:${id}`;
}

/**
 * One card per content key (iOS dedupeHomeFeedContent).
 * Default preserves input order (MIND / thin spine). Pass `byRecency` only for
 * unordered pools where share-over-original + newest-first matter more than rank.
 */
export function dedupeHomeFeedContent(
  posts: CountryPost[],
  opts?: { byRecency?: boolean }
): CountryPost[] {
  if (!posts?.length) return [];
  if (opts?.byRecency) {
    const ranked = posts.slice().sort((a, b) => {
      const aShare = isFeedShare(a) ? 1 : 0;
      const bShare = isFeedShare(b) ? 1 : 0;
      if (aShare !== bShare) return bShare - aShare;
      return postTime(b) - postTime(a);
    });
    const seenIds = new Set<string>();
    const seenKeys = new Set<string>();
    const unique: CountryPost[] = [];
    for (const post of ranked) {
      if (!post?.id || seenIds.has(post.id)) continue;
      seenIds.add(post.id);
      const key = homeFeedContentKey(post);
      if (!key || seenKeys.has(key)) continue;
      seenKeys.add(key);
      unique.push(post);
    }
    return unique.sort((a, b) => postTime(b) - postTime(a));
  }

  // Preserve order: first wins; upgrade slot to a feed-share of the same key.
  const out: CountryPost[] = [];
  const indexByKey = new Map<string, number>();
  const seenIds = new Set<string>();
  for (const post of posts) {
    if (!post?.id || seenIds.has(post.id)) continue;
    seenIds.add(post.id);
    const key = homeFeedContentKey(post);
    if (!key) {
      out.push(post);
      continue;
    }
    const prevIdx = indexByKey.get(key);
    if (prevIdx == null) {
      indexByKey.set(key, out.length);
      out.push(post);
      continue;
    }
    const prev = out[prevIdx];
    if (isFeedShare(post) && !isFeedShare(prev)) {
      out[prevIdx] = post;
    }
  }
  return out;
}

/**
 * Reorder so the same content key never sits next to itself.
 * Keeps relative preference; pulls a later different-key item forward when needed.
 */
export function breakAdjacentSameMedia(posts: CountryPost[]): CountryPost[] {
  if (posts.length <= 1) return posts.slice();
  const pool = posts.slice();
  const out: CountryPost[] = [];
  while (pool.length) {
    const prevKey = out.length ? homeFeedContentKey(out[out.length - 1]) : '';
    let idx = 0;
    if (prevKey) {
      const found = pool.findIndex((p) => homeFeedContentKey(p) !== prevKey);
      idx = found >= 0 ? found : 0;
    }
    out.push(pool.splice(idx, 1)[0]);
  }
  return out;
}

function sparkOriginId(body: string | null | undefined): string | null {
  const raw = String(body || '');
  // __spark__|…|sid=uuid or __hub_origin__|sid=uuid
  const m =
    raw.match(/(?:^|\n)__spark__\|[^\n]*?\bsid=([0-9a-f-]{8,})/i) ||
    raw.match(/(?:^|\n)__hub_origin__\|[^\n]*?\bsid=([0-9a-f-]{8,})/i) ||
    raw.match(/\bsid=([0-9a-f-]{36})\b/i);
  const id = m?.[1]?.trim().toLowerCase();
  return id || null;
}

function extractR2Key(post: CountryPost): string | null {
  const raw: unknown = post.media_url;
  if (raw && typeof raw === 'object') {
    const obj = raw as Record<string, unknown>;
    const key = String(obj['r2_key'] || '').trim().toLowerCase();
    if (key) return key;
  }
  const s = String(raw || '');
  const json = s.match(/"r2_key"\s*:\s*"([^"]+)"/i);
  if (json?.[1]) return json[1].trim().toLowerCase();
  return null;
}

function r2PackFolderID(lower: string): string | null {
  const m = lower.match(/\/((?:ss|fy|om|pn|au)_[a-z0-9]+)(?:\/|$)/i);
  return m?.[1]?.toLowerCase() || null;
}

function r2ObjectKey(lower: string): string | null {
  if (
    !lower.includes('r2.cloudflarestorage.com') &&
    !lower.includes('r2.dev') &&
    !lower.includes('matterya-sparks')
  ) {
    return null;
  }
  const marker = 'matterya-sparks/';
  const idx = lower.indexOf(marker);
  if (idx < 0) return null;
  const key = lower
    .slice(idx + marker.length)
    .split('?')[0]
    .replace(/^\/+|\/+$/g, '');
  return key || null;
}

function isSparkish(post: CountryPost): boolean {
  const t = String(post.media_type || (post as { post_type?: string }).post_type || '').toLowerCase();
  if (t === 'reel' || t === 'spark' || t === 'shortform') return true;
  const body = String(post.body || '');
  return body.includes('__spark__|') || body.startsWith('__spark__|');
}

function isFeedShare(post: CountryPost): boolean {
  const body = String(post.body || '');
  return (
    !!post.shared_post_id ||
    body.includes('__spark__|') ||
    body.includes('__hub_origin__|') ||
    body.includes('__share__|')
  );
}

function hasMedia(post: CountryPost): boolean {
  return !!(post.media_url || post.thumb_url || looksVideo(post) || looksImage(post));
}

function looksVideo(post: CountryPost): boolean {
  const t = String(post.media_type || '').toLowerCase();
  if (t === 'video' || t === 'reel' || t === 'spark' || t === 'gifv') return true;
  const u = String(post.media_url || '').toLowerCase();
  return /\.(mp4|webm|mov|m4v)(\?|#|"|$)/i.test(u);
}

function looksImage(post: CountryPost): boolean {
  const t = String(post.media_type || '').toLowerCase();
  return t === 'image' || t === 'photo' || t === 'gif';
}

function postTime(post: CountryPost): number {
  const raw = (post as any).created_at || (post as any).createdAt || '';
  const t = Date.parse(String(raw));
  return Number.isFinite(t) ? t : 0;
}
