import { Injectable } from '@angular/core';
import { environment } from '../../../envirnoments/envirnoment';
import { AuthService } from './auth.service';
import type { CountryPost } from '../models/post.model';
import { resolveMediaUrl } from '../utils/media-url.util';
import {
  bunnyPlayUrl,
  cacheBunnyPlayUrl,
  canPlayViaBunnySlug,
  looksLikeBunnyCDNUrl,
  packSlugFromKey,
  extractMediaObjectKey,
  warmBunnyRange,
} from '../utils/bunny-media.util';

type CacheEntry = { url: string; mediaUrlPayload?: string | null; cachedAt: number; slug?: string };

/**
 * Playback resolver — Bunny slug first (Instagram-class Sparks/Feed).
 * Mirrors iOS MediaURLResolver.bunnyOnlyNoR2Backup: never wait on /v1/playback
 * when an r2_key / media.matterya.com path is already on the card.
 */
@Injectable({ providedIn: 'root' })
export class R2PlaybackService {
  private cache = new Map<string, CacheEntry>();
  private inflight = new Map<string, Promise<string | null>>();
  private readonly cacheTTL = 20 * 3600 * 1000;

  /** Match iOS: play media.matterya.com direct; no R2 backup round-trip. */
  static readonly bunnyOnlyNoR2Backup = true;

  constructor(private auth: AuthService) {}

  async playURL(postID: string, fallback?: string | null): Promise<string | null> {
    const key = String(postID || '').trim();
    if (!key) return fallback || null;

    const hit = this.cache.get(key);
    if (hit && Date.now() - hit.cachedAt < this.cacheTTL) return hit.url;

    // Instant slug path from fallback media blob / URL.
    const bunny = bunnyPlayUrl(fallback || '');
    if (bunny) {
      this.remember(key, bunny, fallback || null);
      return bunny;
    }

    if (R2PlaybackService.bunnyOnlyNoR2Backup) {
      return fallback || null;
    }

    const existing = this.inflight.get(key);
    if (existing) {
      const resolved = await existing;
      return resolved || fallback || null;
    }

    const task = this.fetchAndCache(key, fallback || null);
    this.inflight.set(key, task);
    try {
      return (await task) || fallback || null;
    } finally {
      this.inflight.delete(key);
    }
  }

  /**
   * Stamp Bunny play URLs onto posts instantly (slug rewrite).
   * Does not await /v1/playback when every target already has a pack key.
   */
  async freshenPosts(posts: CountryPost[], max = 12): Promise<CountryPost[]> {
    if (!posts?.length) return posts;

    // Instant pass: rewrite every card that has an extractable pack slug.
    let changed = false;
    const stamped = posts.map((p) => {
      if (!p?.id) return p;
      const bunny = bunnyPlayUrl(p.media_url || '');
      if (!bunny) return p;
      this.remember(p.id, bunny, p.media_url || null);
      warmBunnyRange(bunny, 256 * 1024);
      const next = this.stampBunnyOnPost(p, bunny);
      if (next !== p) changed = true;
      return next;
    });

    if (R2PlaybackService.bunnyOnlyNoR2Backup) {
      return changed ? stamped : posts;
    }

    // Legacy: only API-freshen cards that still need signed R2.
    const targets = stamped.filter((p) => p?.id && this.needsFreshen(p)).slice(0, max);
    if (!targets.length) return stamped;

    const settled = await Promise.all(
      targets.map(async (p) => {
        const url = await this.playURL(p.id, resolveMediaUrl(p.media_url || ''));
        return url ? ([p.id, url] as const) : null;
      })
    );
    const byId = new Map<string, string>();
    for (const row of settled) {
      if (row) byId.set(row[0], row[1]);
    }
    return stamped.map((p) => {
      const fresh = byId.get(p.id);
      if (!fresh) return p;
      return this.stampBunnyOnPost(p, fresh);
    });
  }

  /** Sync: Bunny slug or cache — never blocks paint. */
  resolvedSrc(post: CountryPost): string {
    const hit = this.cache.get(post.id);
    if (hit && Date.now() - hit.cachedAt < this.cacheTTL) return hit.url;
    const bunny = bunnyPlayUrl(post.media_url || '');
    if (bunny) {
      this.remember(post.id, bunny, post.media_url || null);
      return bunny;
    }
    return resolveMediaUrl(post.media_url || post.thumb_url || '');
  }

  /** Warm tip+ahead Range bytes by slug (no API). */
  warmSlugs(posts: CountryPost[], bytes = 384 * 1024): void {
    for (const p of posts) {
      if (!p) continue;
      const url = this.resolvedSrc(p);
      if (url) warmBunnyRange(url, bytes);
    }
  }

  invalidate(postID: string): void {
    const key = String(postID || '').trim();
    this.cache.delete(key);
  }

  private stampBunnyOnPost(p: CountryPost, fresh: string): CountryPost {
    const keepSpark =
      this.looksLikeSparkPayload(p.media_url) ||
      ['reel', 'spark'].includes(String(p.media_type || '').toLowerCase());
    const key = extractMediaObjectKey(p.media_url) || extractMediaObjectKey(fresh);
    if (keepSpark) {
      return {
        ...p,
        media_type: p.media_type === 'spark' ? 'spark' : 'reel',
        media_url: JSON.stringify({
          urls: [fresh],
          types: ['video'],
          reel: true,
          kind: 'spark',
          r2_key: key || undefined,
          signed_at: new Date().toISOString(),
        }),
      };
    }
    // Preserve r2_key identity when stamping a bare URL.
    if (key && typeof p.media_url === 'string' && p.media_url.trim().startsWith('{')) {
      try {
        const parsed = JSON.parse(p.media_url) as Record<string, unknown>;
        return {
          ...p,
          media_url: JSON.stringify({
            ...parsed,
            urls: [fresh],
            types: parsed['types'] || ['video'],
            r2_key: parsed['r2_key'] || key,
          }),
        };
      } catch {
        // fall through
      }
    }
    return { ...p, media_url: fresh };
  }

  private remember(postId: string, url: string, mediaHint: string | Record<string, unknown> | null): void {
    const key = extractMediaObjectKey(mediaHint) || extractMediaObjectKey(url);
    const slug = key ? packSlugFromKey(key) || key : undefined;
    cacheBunnyPlayUrl(url, typeof mediaHint === 'string' ? mediaHint : url);
    this.cache.set(postId, {
      url,
      mediaUrlPayload: typeof mediaHint === 'string' ? mediaHint : url,
      cachedAt: Date.now(),
      slug,
    });
    if (this.cache.size > 4000) {
      const first = this.cache.keys().next().value;
      if (first) this.cache.delete(first);
    }
  }

  private looksLikeSparkPayload(mediaUrl: string | null | undefined): boolean {
    const raw = String(mediaUrl || '').trim();
    if (!raw.startsWith('{') && !raw.startsWith('[')) return false;
    try {
      const parsed = JSON.parse(raw) as any;
      return (
        parsed?.kind === 'spark' ||
        parsed?.source === 'r2_spark_share' ||
        parsed?.reel === true ||
        parsed?.spark === true
      );
    } catch {
      return false;
    }
  }

  private needsFreshen(post: CountryPost): boolean {
    // Bunny-only: never API-freshen when slug rewrite works.
    if (R2PlaybackService.bunnyOnlyNoR2Backup && canPlayViaBunnySlug(post)) {
      return false;
    }
    const raw = String(post.media_url || '').trim();
    if (!raw) return true;
    if (looksLikeBunnyCDNUrl(resolveMediaUrl(raw))) return false;
    if (raw.startsWith('{') || raw.startsWith('[')) {
      try {
        const parsed = JSON.parse(raw) as any;
        if (parsed?.r2_key || parsed?.source === 'r2_spark_share' || parsed?.kind === 'spark') {
          return true;
        }
        const first = String(parsed?.urls?.[0] || parsed?.url || '');
        if (/media\.matterya\.com\/LongForm\//i.test(first) || /\/LongForm\//i.test(first)) {
          return true;
        }
        if (/r2\.cloudflarestorage\.com/i.test(first) && /X-Amz-/i.test(first)) return true;
        const signedAt = Date.parse(String(parsed?.signed_at || ''));
        if (Number.isFinite(signedAt) && Date.now() - signedAt > 6 * 3600 * 1000) return true;
      } catch {
        return true;
      }
    }
    if (/media\.matterya\.com\/LongForm\//i.test(raw) || /\/LongForm\//i.test(raw)) return true;
    if (/r2\.cloudflarestorage\.com/i.test(raw) && /X-Amz-/i.test(raw)) return true;
    if (/X-Amz-Date=(\d{8}T\d{6}Z)/i.test(raw)) {
      const m = raw.match(/X-Amz-Date=(\d{8}T\d{6}Z)/i);
      if (m?.[1]) {
        const y = m[1].slice(0, 4);
        const mo = m[1].slice(4, 6);
        const d = m[1].slice(6, 8);
        const hh = m[1].slice(9, 11);
        const mm = m[1].slice(11, 13);
        const ss = m[1].slice(13, 15);
        const signed = Date.parse(`${y}-${mo}-${d}T${hh}:${mm}:${ss}Z`);
        if (Number.isFinite(signed) && Date.now() - signed > 6 * 3600 * 1000) return true;
      }
    }
    return false;
  }

  private async fetchAndCache(postID: string, fallback: string | null): Promise<string | null> {
    try {
      const media = await this.fetchPlaybackREST(postID);
      if (media?.url) {
        const bunny = bunnyPlayUrl(media.r2_key || media.url) || media.url;
        this.remember(postID, bunny, media.media_url || media.url);
        return bunny;
      }
    } catch {
      // fall through
    }
    return fallback;
  }

  private async fetchPlaybackREST(
    postID: string
  ): Promise<{ url: string; media_url?: string | null; r2_key?: string | null } | null> {
    const base = (environment.apiBaseUrl || '').replace(/\/$/, '');
    if (!base) return null;
    const headers = await this.authHeaders();
    const res = await fetch(`${base}/v1/playback/${encodeURIComponent(postID)}`, {
      headers,
      signal: AbortSignal.timeout(5000),
    });
    if (!res.ok) return null;
    const body = (await res.json()) as any;
    if (!body?.url) return null;
    return {
      url: String(body.url),
      media_url: body.media_url ?? null,
      r2_key: body.r2_key ?? null,
    };
  }

  private async authHeaders(): Promise<Record<string, string>> {
    const headers: Record<string, string> = { accept: 'application/json' };
    try {
      const token = await this.auth.getAccessToken();
      if (token) headers['authorization'] = `Bearer ${token}`;
    } catch {
      // anonymous
    }
    return headers;
  }
}
