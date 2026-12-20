/**
 * Bunny CDN slug helpers — Instagram-class Sparks/Feed film without /v1/playback.
 * Mirrors iOS MediaURLResolver.bunnyCDNURL (bunnyOnlyNoR2Backup).
 *
 * Pack slug = object key under media.matterya.com (case-sensitive):
 *   ShortForm/<Country>/<id>/video.mp4
 *   LongForm/<Country>/<ytId>/video.mp4
 *   <Country>/<tiktokId>/video.mp4
 */

export const BUNNY_MEDIA_HOST = 'https://media.matterya.com';

const VIDEO_EXT = /\.(mp4|webm|mov|m4v)$/i;

/** Memory cache: pack slug → durable Bunny play URL. */
const slugPlayCache = new Map<string, string>();
const warmStarted = new Set<string>();

/** Extract Matterya pack object key with original casing (Bunny is case-sensitive). */
export function extractMediaObjectKey(
  raw: string | Record<string, unknown> | null | undefined
): string | null {
  if (raw == null) return null;

  if (typeof raw === 'object') {
    const obj = raw as Record<string, unknown>;
    const fromKey = normalizeObjectKey(String(obj['r2_key'] || ''));
    if (fromKey) return fromKey;
    if (Array.isArray(obj['urls']) && obj['urls'].length) {
      return extractMediaObjectKey(String(obj['urls'][0] || ''));
    }
    if (obj['url'] != null) return extractMediaObjectKey(String(obj['url']));
    try {
      return extractMediaObjectKey(JSON.stringify(raw));
    } catch {
      return null;
    }
  }

  let s = String(raw || '').trim();
  if (!s || s === '[object Object]') return null;

  if (s.startsWith('{') || s.startsWith('[')) {
    try {
      const parsed = JSON.parse(s) as Record<string, unknown>;
      const fromKey = normalizeObjectKey(String(parsed['r2_key'] || ''));
      if (fromKey) return fromKey;
      if (Array.isArray(parsed['urls']) && parsed['urls'].length) {
        return extractMediaObjectKey(String(parsed['urls'][0] || ''));
      }
      if (parsed['url'] != null) return extractMediaObjectKey(String(parsed['url']));
    } catch {
      // fall through
    }
  }

  // JSON fragment with r2_key still embedded in a larger string
  const jsonKey = s.match(/"r2_key"\s*:\s*"([^"]+)"/i);
  if (jsonKey?.[1]) {
    const k = normalizeObjectKey(jsonKey[1]);
    if (k) return k;
  }

  try {
    if (s.startsWith('//')) s = `https:${s}`;
    const u = new URL(s);
    const host = u.hostname.toLowerCase();
    let path = u.pathname.replace(/^\/+/, '');

    if (host === 'media.matterya.com' || host.endsWith('.b-cdn.net')) {
      return normalizeObjectKey(path);
    }

    if (
      host.includes('r2.cloudflarestorage.com') ||
      host.includes('r2.dev') ||
      path.toLowerCase().includes('matterya-sparks/')
    ) {
      const marker = 'matterya-sparks/';
      const lower = path.toLowerCase();
      const idx = lower.indexOf(marker);
      if (idx >= 0) {
        // Preserve casing from original path after the marker.
        path = path.slice(idx + marker.length);
      }
      return normalizeObjectKey(path);
    }
  } catch {
    // bare key?
  }

  if (
    /^(ShortForm|LongForm|Posts)\//i.test(s) ||
    /^[A-Za-z][A-Za-z0-9_]*\/[^/]+\//.test(s)
  ) {
    return normalizeObjectKey(s.split('?')[0].split('#')[0]);
  }

  return null;
}

function normalizeObjectKey(key: string): string | null {
  let k = String(key || '')
    .trim()
    .replace(/^\/+/, '')
    .split('?')[0]
    .split('#')[0];
  if (!k) return null;
  // Drop accidental host prefix if pasted as path.
  k = k.replace(/^media\.matterya\.com\//i, '');
  k = k.replace(/^Matterya-Storage\.b-cdn\.net\//i, '');
  return k || null;
}

/** Pack folder slug (without trailing video.mp4) — cache identity for cards/film. */
export function packSlugFromKey(key: string | null | undefined): string | null {
  const k = normalizeObjectKey(String(key || ''));
  if (!k) return null;
  return k.replace(/\/video\.(mp4|webm|mov|m4v)$/i, '').replace(/\/+$/, '') || k;
}

export function looksLikeBunnyCDNUrl(url: string | null | undefined): boolean {
  const s = String(url || '').trim().toLowerCase();
  if (!s) return false;
  try {
    const u = new URL(s.startsWith('//') ? `https:${s}` : s);
    const host = u.hostname.toLowerCase();
    return host === 'media.matterya.com' || host.endsWith('.b-cdn.net');
  } catch {
    return false;
  }
}

export function looksLikeRewriteableMediaKey(key: string): boolean {
  const lower = key.toLowerCase();
  if (VIDEO_EXT.test(lower)) return true;
  if (
    lower.startsWith('shortform/') ||
    lower.startsWith('longform/') ||
    lower.startsWith('posts/')
  ) {
    return true;
  }
  // Country-root TikTok: Country/id/...
  return lower.split('/').filter(Boolean).length >= 2;
}

/** Instant Bunny play URL from any media_url / R2 / r2_key blob. */
export function bunnyPlayUrl(
  raw: string | Record<string, unknown> | null | undefined
): string | null {
  const key = extractMediaObjectKey(raw);
  if (!key || !looksLikeRewriteableMediaKey(key)) return null;
  const slug = packSlugFromKey(key) || key;
  const cached = slugPlayCache.get(slug);
  if (cached) return cached;
  const url = `${BUNNY_MEDIA_HOST}/${key}`;
  slugPlayCache.set(slug, url);
  if (slugPlayCache.size > 8000) {
    const first = slugPlayCache.keys().next().value;
    if (first) slugPlayCache.delete(first);
  }
  return url;
}

/** Rewrite a concrete HTTPS URL onto Bunny when the object key is extractable. */
export function bunnyRewriteUrl(url: string | null | undefined): string | null {
  const s = String(url || '').trim();
  if (!s) return null;
  if (looksLikeBunnyCDNUrl(s)) {
    const key = extractMediaObjectKey(s);
    if (key) {
      const slug = packSlugFromKey(key) || key;
      slugPlayCache.set(slug, s.split('?')[0]);
    }
    return s.split('?')[0];
  }
  return bunnyPlayUrl(s);
}

/**
 * True when the post can play via stable Bunny slug (skip /v1/playback).
 * Matches iOS bunnyOnlyNoR2Backup for Feed/Sparks/Hubs.
 */
export function canPlayViaBunnySlug(post: {
  media_url?: string | Record<string, unknown> | null;
  thumb_url?: string | null;
} | null | undefined): boolean {
  if (!post) return false;
  return !!bunnyPlayUrl(post.media_url || post.thumb_url || '');
}

/** Remember a resolved play URL under its pack slug. */
export function cacheBunnyPlayUrl(url: string, rawHint?: string | null): void {
  const u = String(url || '').trim();
  if (!u || !looksLikeBunnyCDNUrl(u)) return;
  const key = extractMediaObjectKey(rawHint || u) || extractMediaObjectKey(u);
  if (!key) return;
  const slug = packSlugFromKey(key) || key;
  slugPlayCache.set(slug, u.split('?')[0]);
}

export function cachedBunnyPlayUrlForSlug(slug: string | null | undefined): string | null {
  const s = String(slug || '').trim();
  if (!s) return null;
  return slugPlayCache.get(s) || null;
}

/**
 * Fire-and-forget Range warm for tip+ahead (browser HTTP cache).
 * Instagram-class: next swipe already has bytes.
 */
export function warmBunnyRange(url: string | null | undefined, bytes = 512 * 1024): void {
  const u = String(url || '').trim();
  if (!u || !looksLikeBunnyCDNUrl(u)) return;
  if (warmStarted.has(u)) return;
  warmStarted.add(u);
  if (warmStarted.size > 400) {
    const first = warmStarted.values().next().value;
    if (first) warmStarted.delete(first);
  }
  try {
    const init: RequestInit & { priority?: string } = {
      method: 'GET',
      headers: { Range: `bytes=0-${Math.max(64 * 1024, bytes) - 1}` },
      mode: 'cors',
      credentials: 'omit',
      priority: 'low',
    };
    void fetch(u, init).catch(() => undefined);
  } catch {
    // ignore
  }
}

/** Warm a window of posts by Bunny slug (no API). */
export function warmBunnyWindow(
  posts: Array<{ media_url?: string | Record<string, unknown> | null } | null | undefined>,
  opts: { bytes?: number } = {}
): void {
  const bytes = opts.bytes ?? 384 * 1024;
  for (const p of posts) {
    if (!p) continue;
    const url = bunnyPlayUrl(p.media_url);
    if (url) warmBunnyRange(url, bytes);
  }
}
