/**
 * Honest Home Feed media — no invented posters (YouTube hqdefault, Frame0, logos).
 * Posts without a real playable video or loadable image URL must be dropped from Feed.
 */
import { bunnyPlayUrl, looksLikeBunnyCDNUrl } from './bunny-media.util';
import { postLooksLikeVideo, resolveMediaUrl } from './media-url.util';

export type FeedMediaPost = {
  id?: string;
  media_type?: string | null;
  media_url?: string | Record<string, unknown> | null;
  thumb_url?: string | null;
};

const IMAGE_EXT = /\.(jpe?g|png|gif|webp|avif|heic|bmp)(\?|#|$)/i;
const VIDEO_EXT = /\.(mp4|webm|mov|m4v|m3u8)(\?|#|$)/i;

/** Private account R2 hosts 403 in the browser — never use as <img>/<video poster>. */
function isPrivateR2Host(url: string): boolean {
  return /r2\.cloudflarestorage\.com/i.test(url);
}

/** Bunny frame0_* paths often 404 — not real Feed media. */
function isDeadBunnyFrame0(url: string): boolean {
  return looksLikeBunnyCDNUrl(url) && /frame0_/i.test(url);
}

/** Invented / third-party stand-ins — never allowed on Feed. */
function isInventedFallback(url: string): boolean {
  const u = url.toLowerCase();
  if (u.includes('i.ytimg.com')) return true;
  if (u.includes('hqdefault') || u.includes('mqdefault') || u.includes('sddefault')) return true;
  if (u.includes('dicebear.com')) return true;
  if (/\/(logo|matterya-app-icon)\.png(\?|#|$)/i.test(u)) return true;
  if (u.includes('assets/logo') || u.includes('assets/matterya-app-icon')) return true;
  return false;
}

function isHttpUrl(url: string): boolean {
  return /^https?:\/\//i.test(url) || url.startsWith('//');
}

/** Playable film URL for Feed video cards (Bunny slug or resolved media_url). */
export function feedPlayUrl(post: FeedMediaPost | null | undefined): string {
  if (!post) return '';
  const bunny = bunnyPlayUrl(post.media_url || '');
  if (bunny) return bunny;
  const resolved = resolveMediaUrl(post.media_url || '');
  if (!resolved) return '';
  if (isPrivateR2Host(resolved)) return '';
  if (isInventedFallback(resolved)) return '';
  if (isDeadBunnyFrame0(resolved)) return '';
  // Still image must not mount as <video src>.
  if (IMAGE_EXT.test(resolved) && !VIDEO_EXT.test(resolved)) return '';
  if (VIDEO_EXT.test(resolved)) return resolved;
  // Bunny / media.matterya.com pack URLs without a clear extension still play.
  if (/media\.matterya\.com/i.test(resolved) || /\.b-cdn\.net/i.test(resolved)) {
    return resolved;
  }
  // Signed/public Matterya storage video without extension in path.
  if (/matterya/i.test(resolved) && !IMAGE_EXT.test(resolved)) {
    return resolved;
  }
  return '';
}

/**
 * Real image URL for photo posts or video thumbs.
 * Never invents YouTube/Frame0/logo stand-ins.
 */
export function feedImageUrl(post: FeedMediaPost | null | undefined): string {
  if (!post) return '';
  const candidates = [post.media_url, post.thumb_url];
  for (const raw of candidates) {
    if (raw == null || raw === '') continue;
    // Prefer thumb for video cards when media_url is the film.
    const resolved = resolveMediaUrl(raw);
    if (!resolved) continue;
    if (isPrivateR2Host(resolved)) continue;
    if (isInventedFallback(resolved)) continue;
    if (isDeadBunnyFrame0(resolved)) continue;
    if (VIDEO_EXT.test(resolved)) continue;
    if (!isHttpUrl(resolved) && !resolved.startsWith('data:') && !resolved.startsWith('blob:')) {
      continue;
    }
    // Accept clear images, or Matterya CDN thumbs without extension.
    if (IMAGE_EXT.test(resolved) || /media\.matterya\.com/i.test(resolved) || /supabase/i.test(resolved)) {
      return resolved;
    }
  }
  return '';
}

/** Photo-only display URL (never the video file). */
export function feedPhotoUrl(post: FeedMediaPost | null | undefined): string {
  if (!post || postLooksLikeVideo(post)) {
    // Video posts: only thumb_url (not media_url film).
    if (!post) return '';
    const thumb = resolveMediaUrl(post.thumb_url || '');
    if (!thumb) return '';
    if (isPrivateR2Host(thumb) || isInventedFallback(thumb) || isDeadBunnyFrame0(thumb)) return '';
    if (VIDEO_EXT.test(thumb)) return '';
    return thumb;
  }
  return feedImageUrl(post);
}

/** True when Feed may show this post (has real video play URL or real image). */
export function hasUsableFeedMedia(post: FeedMediaPost | null | undefined): boolean {
  if (!post) return false;
  const t = String(post.media_type || '').toLowerCase();
  if (t === 'none' || t === 'text') return false;
  if (postLooksLikeVideo(post)) {
    return !!feedPlayUrl(post);
  }
  return !!feedPhotoUrl(post);
}

/** Filter a list — drop posts without usable media. */
export function keepUsableFeedMedia<T extends FeedMediaPost>(posts: T[]): T[] {
  return (posts || []).filter((p) => hasUsableFeedMedia(p));
}
