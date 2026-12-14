import { Injectable } from '@angular/core';
import type { CountryPost } from '../models/post.model';

export type ContentCacheKey = 'homeFeed' | 'sparksViewed' | 'masqueradeFeed';

type FeedCacheBlob = {
  at: number;
  posts: CountryPost[];
  sparksRail?: CountryPost[];
  surface?: string | null;
  modelVersion?: string | null;
  cursor?: string | null;
  session?: string | null;
};

/**
 * Thin web port of iOS ContentCache — local-first Home paint + soft-merge support.
 * sessionStorage for hot feed; localStorage for durable viewed ids.
 */
@Injectable({ providedIn: 'root' })
export class ContentCacheService {
  static readonly maxCachedPosts = 120;
  /** Prefer cache younger than this for instant first paint. */
  static readonly freshMs = 15 * 60 * 1000;

  private memory = new Map<string, FeedCacheBlob>();

  posts(key: ContentCacheKey): CountryPost[] | null {
    const blob = this.readFeed(key);
    return blob?.posts?.length ? blob.posts : null;
  }

  feedBlob(key: ContentCacheKey): FeedCacheBlob | null {
    return this.readFeed(key);
  }

  setHomeFeed(opts: {
    posts: CountryPost[];
    sparksRail?: CountryPost[];
    surface?: string | null;
    modelVersion?: string | null;
    cursor?: string | null;
    session?: string | null;
  }): void {
    const blob: FeedCacheBlob = {
      at: Date.now(),
      posts: (opts.posts || []).slice(0, ContentCacheService.maxCachedPosts),
      sparksRail: (opts.sparksRail || []).slice(0, 24),
      surface: opts.surface ?? null,
      modelVersion: opts.modelVersion ?? null,
      cursor: opts.cursor ?? null,
      session: opts.session ?? null,
    };
    this.memory.set('homeFeed', blob);
    try {
      sessionStorage.setItem('matterya.cache.homeFeed.v6', JSON.stringify(blob));
    } catch {
      // quota / private
    }
  }

  isFresh(key: ContentCacheKey, maxAgeMs = ContentCacheService.freshMs): boolean {
    const blob = this.readFeed(key);
    if (!blob?.at || !blob.posts?.length) return false;
    return Date.now() - blob.at < maxAgeMs;
  }

  invalidate(...keys: ContentCacheKey[]): void {
    for (const key of keys) {
      this.memory.delete(key);
      try {
        if (key === 'homeFeed') {
          sessionStorage.removeItem('matterya.cache.homeFeed.v6');
          sessionStorage.removeItem('matterya.cache.homeFeed.v5');
          sessionStorage.removeItem('matterya.cache.homeFeed.v4');
          sessionStorage.removeItem('matterya.cache.homeFeed.v3');
          sessionStorage.removeItem('matterya.cache.homeFeed.v2');
          sessionStorage.removeItem('matterya.cache.homeFeed.v1');
        }
        if (key === 'masqueradeFeed') {
          sessionStorage.removeItem('matterya.cache.masqueradeFeed.v1');
        }
      } catch {
        // ignore
      }
    }
  }

  /**
   * Soft-merge: pin painted head, append unique newcomers.
   * Never full-replaces a non-empty list (iOS softMergePreservingHead spirit).
   */
  softMergePreservingHead(
    current: CountryPost[],
    incoming: CountryPost[],
    pinCount?: number
  ): CountryPost[] {
    const clean = (incoming || []).filter((p) => !!p?.id);
    if (!clean.length) return current.slice();
    if (!current.length) return clean.slice(0, ContentCacheService.maxCachedPosts);

    const pin = Math.max(
      1,
      Math.min(pinCount ?? current.length, current.length)
    );
    const head = current.slice(0, pin);
    const below = current.slice(pin);
    const seen = new Set(head.map((p) => p.id));
    const preservedBelow: CountryPost[] = [];
    for (const post of below) {
      if (!post?.id || seen.has(post.id)) continue;
      seen.add(post.id);
      preservedBelow.push(post);
    }
    const newcomers: CountryPost[] = [];
    for (const post of clean) {
      if (!post?.id || seen.has(post.id)) continue;
      seen.add(post.id);
      newcomers.push(post);
    }
    return [...head, ...preservedBelow, ...newcomers].slice(
      0,
      ContentCacheService.maxCachedPosts
    );
  }

  getViewedIds(storageKey: string): string[] {
    try {
      const raw = localStorage.getItem(storageKey);
      if (!raw) return [];
      const parsed = JSON.parse(raw) as unknown;
      if (!Array.isArray(parsed)) return [];
      return parsed.map((x) => String(x)).filter(Boolean).slice(-2000);
    } catch {
      return [];
    }
  }

  setViewedIds(storageKey: string, ids: Iterable<string>): void {
    try {
      localStorage.setItem(
        storageKey,
        JSON.stringify([...ids].filter(Boolean).slice(-2000))
      );
    } catch {
      // ignore
    }
  }

  private readFeed(key: ContentCacheKey): FeedCacheBlob | null {
    const mem = this.memory.get(key);
    if (mem?.posts?.length) return mem;
    // v6: deep Sparks/Hubs pool refill + FILO viewed — drop sticky same-clip v5 heads.
    const storageKey =
      key === 'homeFeed'
        ? 'matterya.cache.homeFeed.v6'
        : key === 'masqueradeFeed'
          ? 'matterya.cache.masqueradeFeed.v1'
          : null;
    if (!storageKey) return null;
    try {
      const raw = sessionStorage.getItem(storageKey);
      if (!raw) return null;
      const parsed = JSON.parse(raw) as FeedCacheBlob;
      if (!parsed?.posts?.length) return null;
      this.memory.set(key, parsed);
      return parsed;
    } catch {
      return null;
    }
  }
}
