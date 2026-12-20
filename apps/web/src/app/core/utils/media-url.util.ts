import { SUPABASE_URL } from '../../config/supabase.config';
import { bunnyPlayUrl, bunnyRewriteUrl, looksLikeBunnyCDNUrl } from './bunny-media.util';

const DICEBEAR_BASE = 'https://api.dicebear.com/7.x/identicon/svg?seed=';
const AVATARS_PUBLIC = `${SUPABASE_URL}/storage/v1/object/public/avatars/`;
const AVATARS_SIGN = `${SUPABASE_URL}/storage/v1/object/sign/avatars/`;
const OBJECT_PREFIX = `${SUPABASE_URL}/storage/v1/object/`;

/** Resolve profile avatar paths/URLs for <img src> (matches iOS MediaService.normalizedAvatarURL). */
export function resolveAvatarUrl(
  url: string | null | undefined,
  seed?: string | null
): string {
  const raw = String(url || '').trim();
  if (raw) {
    if (raw.startsWith('data:') || raw.startsWith('blob:')) return raw;

    // Signed storage URLs expire — always prefer public avatar object path.
    if (raw.includes('/storage/v1/object/sign/avatars/')) {
      const marker = '/storage/v1/object/sign/avatars/';
      const idx = raw.indexOf(marker);
      const pathPart = raw
        .slice(idx + marker.length)
        .split('?')[0]
        .split('#')[0];
      const decoded = decodeURIComponent(pathPart).replace(/^\/+/, '');
      if (decoded) return `${AVATARS_PUBLIC}${decoded}`;
    }

    const storageMatch = raw.match(
      /\/storage\/v1\/object\/(?:sign|public)\/avatars\/([^?#]+)/i
    );
    if (storageMatch?.[1]) {
      const normalizedPath = decodeURIComponent(storageMatch[1]).replace(/^\/+/, '');
      return `${AVATARS_PUBLIC}${normalizedPath}`;
    }

    if (/^https?:\/\//i.test(raw) || raw.startsWith('//')) {
      const absolute = raw.startsWith('//') ? `https:${raw}` : raw;
      return absolute.split('?')[0].split('#')[0];
    }

    if (raw.startsWith('/storage/')) {
      const path = raw.split('?')[0];
      if (path.includes('/sign/avatars/') || path.includes('/public/avatars/')) {
        const key = path.replace(/^.*\/(?:sign|public)\/avatars\//, '');
        return `${AVATARS_PUBLIC}${decodeURIComponent(key).replace(/^\/+/, '')}`;
      }
      return `${SUPABASE_URL}${path}`;
    }

    if (raw.startsWith('/')) {
      if (raw.includes('/storage/v1/object/')) {
        return resolveAvatarUrl(`${SUPABASE_URL}${raw.split('?')[0]}`, seed);
      }
      const key = raw.replace(/^\/+/, '').replace(/^avatars\//, '');
      return `${AVATARS_PUBLIC}${key}`;
    }

    // Bare storage key: userId/file.ext or file.ext
    let key = raw.replace(/^\/+/, '');
    if (key.startsWith('avatars/')) key = key.slice('avatars/'.length);
    if (key.startsWith(OBJECT_PREFIX) || key.startsWith(AVATARS_PUBLIC) || key.startsWith(AVATARS_SIGN)) {
      return resolveAvatarUrl(key, seed);
    }
    return `${AVATARS_PUBLIC}${key}`;
  }

  const fallback = String(seed || '').trim();
  return fallback ? `${DICEBEAR_BASE}${encodeURIComponent(fallback)}` : '';
}

/** Resolve post/media URLs that may be bare storage keys or JSON payloads. */
export function resolveMediaUrl(url: string | Record<string, unknown> | null | undefined): string {
  // Instant Bunny slug path (iOS MediaURLResolver.bunnyOnly) — skip signed R2 round-trips.
  const bunny = bunnyPlayUrl(url);
  if (bunny) return bunny;

  // Thin/API rows sometimes deserialize media_url as an object — never String(obj).
  if (url && typeof url === 'object') {
    const parsed = url as Record<string, unknown>;
    if (Array.isArray(parsed['urls'])) {
      return resolveMediaUrl(String((parsed['urls'] as unknown[])[0] || ''));
    }
    if (parsed['url'] != null) return resolveMediaUrl(String(parsed['url']));
    try {
      return resolveMediaUrl(JSON.stringify(url));
    } catch {
      return '';
    }
  }

  let raw = String(url || '').trim();
  if (!raw) return '';
  if (raw === '[object Object]') return '';

  if (raw.startsWith('{') || raw.startsWith('[')) {
    try {
      const parsed = JSON.parse(raw) as any;
      if (parsed?.r2_key) {
        const fromKey = bunnyPlayUrl({ r2_key: parsed.r2_key, urls: parsed.urls });
        if (fromKey) return fromKey;
      }
      if (Array.isArray(parsed?.urls)) raw = String(parsed.urls[0] || '');
      else if (parsed?.url) raw = String(parsed.url);
    } catch {
      // keep raw
    }
  }

  if (!raw) return '';
  if (raw.startsWith('data:') || raw.startsWith('blob:')) return raw;
  if (/^https?:\/\//i.test(raw) || raw.startsWith('//')) {
    const absolute = raw.startsWith('//') ? `https:${raw}` : raw;
    if (looksLikeBunnyCDNUrl(absolute)) return absolute.split('?')[0];
    const rewritten = bunnyRewriteUrl(absolute);
    if (rewritten) return rewritten;
    return absolute;
  }
  if (raw.startsWith('/storage/')) return `${SUPABASE_URL}${raw.split('?')[0]}`;
  if (raw.startsWith('/')) return `${SUPABASE_URL}${raw}`;

  const key = raw.replace(/^\/+/, '').replace(/^posts\//, '');
  return `${SUPABASE_URL}/storage/v1/object/public/posts/${key}`;
}

/**
 * True when a post should render as in-feed video (not a plain photo).
 * Prefer playable URL / JSON payload over a wrong media_type=image stamp —
 * mistagged thin cards were painting Home as a photo wall.
 */
export function postLooksLikeVideo(post: {
  media_type?: string | null;
  media_url?: string | Record<string, unknown> | null;
  thumb_url?: string | null;
} | null | undefined): boolean {
  if (!post) return false;
  const t = String(post.media_type || '').toLowerCase();
  if (t === 'video' || t === 'reel' || t === 'spark' || t === 'long_form' || t === 'hub') {
    return true;
  }

  const playable = resolveMediaUrl(post.media_url || '').toLowerCase();
  if (playable && /\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(playable)) return true;

  const raw =
    typeof post.media_url === 'object' && post.media_url
      ? JSON.stringify(post.media_url).toLowerCase()
      : String(post.media_url || '').toLowerCase();
  if (raw && raw !== '[object object]') {
    if (
      raw.includes('"kind":"spark"') ||
      raw.includes('"kind":"longform"') ||
      raw.includes('"reel":true') ||
      raw.includes('"types":["video"]') ||
      raw.includes('/shortform/') ||
      raw.includes('/longform/') ||
      raw.includes('shortform/') ||
      raw.includes('longform/') ||
      /\.mp4|\.webm|\.mov|\.m4v/i.test(raw)
    ) {
      return true;
    }
  }

  if (t === 'story' || t === 'moment') {
    return /\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(playable);
  }

  return false;
}
