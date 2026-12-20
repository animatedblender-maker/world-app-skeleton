import { Injectable } from '@angular/core';

import type { CountryPost } from '../models/post.model';
import { PostsService } from './posts.service';

/**
 * Warm /post/:id (and Hubs watch for hub videos) while the user dwells on a clip.
 * Navigation then paints from seed + cache instead of a cold lazy chunk + network.
 */
@Injectable({ providedIn: 'root' })
export class PostDetailWarmService {
  private static readonly maxCached = 48;
  private static readonly dwellMs = 280;

  private byId = new Map<string, CountryPost>();
  private inflight = new Map<string, Promise<CountryPost | null>>();
  private dwellTimers = new Map<string, number>();
  private postChunkReady = false;
  private hubsChunkReady = false;
  private sparksChunkReady = false;

  constructor(private posts: PostsService) {}

  peek(id: string | null | undefined): CountryPost | null {
    const key = String(id || '').trim();
    if (!key) return null;
    return this.byId.get(key) || null;
  }

  remember(post: CountryPost | null | undefined): void {
    const id = String(post?.id || '').trim();
    if (!id || !post) return;
    this.byId.set(id, post);
    while (this.byId.size > PostDetailWarmService.maxCached) {
      const oldest = this.byId.keys().next().value;
      if (!oldest) break;
      this.byId.delete(oldest);
    }
  }

  /** Feed: user stopped on a video card. */
  onFeedDwell(post: CountryPost | null | undefined): void {
    if (!post?.id) return;
    this.remember(post);
    this.warmPostChunk();
    if (this.looksLikeHubVideo(post)) this.warmHubsWatchChunk();
    if (this.posts.isSpark(post)) this.warmSparksChunk();
    this.scheduleFetch(post.id);
  }

  /** Public — Feed openSpark / strip hover before navigate. */
  warmSparksRoute(): void {
    this.warmSparksChunk();
  }

  warmHubsWatchRoute(): void {
    this.warmHubsWatchChunk();
  }

  /** Sparks player: active reel settled. */
  onSparksDwell(post: CountryPost | null | undefined): void {
    if (!post?.id) return;
    this.remember(post);
    this.warmPostChunk();
    this.warmSparksChunk();
    this.scheduleFetch(post.id);
  }

  /** Immediate warm (tap / open about to happen). */
  warmNow(post: CountryPost | null | undefined): void {
    if (!post?.id) return;
    this.remember(post);
    this.warmPostChunk();
    if (this.looksLikeHubVideo(post)) this.warmHubsWatchChunk();
    void this.ensureFetched(post.id);
  }

  navigateState(post: CountryPost): { post: CountryPost; seedPost: CountryPost } {
    this.remember(post);
    this.warmPostChunk();
    return { post, seedPost: post };
  }

  private scheduleFetch(id: string): void {
    const existing = this.dwellTimers.get(id);
    if (existing != null) {
      try {
        window.clearTimeout(existing);
      } catch {
        // ignore
      }
    }
    const handle = window.setTimeout(() => {
      this.dwellTimers.delete(id);
      void this.ensureFetched(id);
    }, PostDetailWarmService.dwellMs);
    this.dwellTimers.set(id, handle);
  }

  private async ensureFetched(id: string): Promise<CountryPost | null> {
    const key = String(id || '').trim();
    if (!key) return null;
    const cached = this.byId.get(key);
    // Already have a rich object from feed/sparks — still refresh in background once.
    const pending = this.inflight.get(key);
    if (pending) return pending;

    const work = (async () => {
      try {
        const fetched = await this.posts.getPostById(key);
        if (fetched) this.remember(fetched);
        return fetched || cached || null;
      } catch {
        return cached || null;
      } finally {
        this.inflight.delete(key);
      }
    })();
    this.inflight.set(key, work);
    return work;
  }

  private warmPostChunk(): void {
    if (this.postChunkReady) return;
    this.postChunkReady = true;
    void import('../../pages/post.page').catch(() => {
      this.postChunkReady = false;
    });
  }

  private warmHubsWatchChunk(): void {
    if (this.hubsChunkReady) return;
    this.hubsChunkReady = true;
    void import('../../pages/hubs-watch.page').catch(() => {
      this.hubsChunkReady = false;
    });
  }

  private warmSparksChunk(): void {
    if (this.sparksChunkReady) return;
    this.sparksChunkReady = true;
    void import('../../pages/reels.page').catch(() => {
      this.sparksChunkReady = false;
    });
  }

  private looksLikeHubVideo(post: CountryPost): boolean {
    if (this.posts.isSpark(post)) return false;
    const id = String(post.id || '').toLowerCase();
    if (id.startsWith('hub_') || id.startsWith('ia_')) return true;
    return String(post.external_ref_type || '').toLowerCase() === 'hub';
  }
}
