import { Injectable } from '@angular/core';
import { environment } from '../../../envirnoments/envirnoment';
import { AuthService } from './auth.service';
import type { CountryPost } from '../models/post.model';

export type SurfaceCandidateMix = { lane: string; count: number };

export type SurfacePage = {
  items: CountryPost[];
  nextCursor: string | null;
  surface: string;
  modelVersion: string | null;
  candidateMix: SurfaceCandidateMix[];
  deliveryPolicy: string | null;
  requestId: string | null;
  session: string | null;
  /** Review accounts — stop GraphQL refill when true (iOS reviewThin). */
  reviewThin: boolean;
};

/**
 * iOS compact exclude: ≤32 ids / ~900 chars so query strings stay thin.
 * Server `/v1/feed` + `/v1/sparks` only match post UUIDs (`/^[0-9a-f-]{36}$/i`).
 * Drop R2 paths / content keys so they cannot bloat the query into timeouts.
 */
const SERVER_EXCLUDE_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function compactExcludeIds(ids: string[], maxIds = 32, maxChars = 900): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  let chars = 0;
  for (const raw of ids) {
    const id = String(raw || '').trim().toLowerCase();
    if (!SERVER_EXCLUDE_UUID.test(id) || seen.has(id)) continue;
    const next = chars === 0 ? id.length : chars + 1 + id.length;
    if (out.length >= maxIds || next > maxChars) break;
    seen.add(id);
    out.push(id);
    chars = next;
  }
  return out;
}

export function newIdempotencyKey(): string {
  try {
    if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
      return crypto.randomUUID();
    }
  } catch {
    // fall through
  }
  return `ik_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 10)}`;
}

/**
 * Mirrors iOS SurfacePageClient — thin REST pages for Home / Sparks / Hubs.
 * Paths: GET /v1/feed, GET /v1/sparks, GET /v1/hubs/for-you, GET /v1/hubs/shelves/:slug
 */
@Injectable({ providedIn: 'root' })
export class SurfacePageService {
  constructor(private auth: AuthService) {}

  async fetchHomeFeed(
    limit = 24,
    cursor?: string | null,
    opts?: {
      excludeIds?: string[];
      session?: string | null;
      idempotencyKey?: string | null;
    }
  ): Promise<SurfacePage | null> {
    const q: Record<string, string> = {
      limit: String(Math.min(Math.max(limit, 1), 48)),
    };
    if (cursor) q['cursor'] = cursor;
    if (opts?.session) q['session'] = opts.session;
    if (opts?.idempotencyKey) q['idempotencyKey'] = opts.idempotencyKey;
    if (opts?.excludeIds?.length) {
      const compact = compactExcludeIds(opts.excludeIds);
      if (compact.length) q['exclude'] = compact.join(',');
    }
    return this.get('/v1/feed', q);
  }

  async fetchSparks(
    limit = 20,
    cursor?: string | null,
    slug?: string | null,
    opts?: {
      excludeIds?: string[];
      idempotencyKey?: string | null;
      /** iOS MIND session — rotate per Home visit / Sparks open so pools differ. */
      session?: string | null;
    }
  ): Promise<SurfacePage | null> {
    const q: Record<string, string> = {
      limit: String(Math.min(Math.max(limit, 1), 40)),
    };
    if (cursor) q['cursor'] = cursor;
    if (slug) q['slug'] = slug;
    if (opts?.session) q['session'] = opts.session;
    if (opts?.idempotencyKey) q['idempotencyKey'] = opts.idempotencyKey;
    if (opts?.excludeIds?.length) {
      const compact = compactExcludeIds(opts.excludeIds);
      if (compact.length) q['exclude'] = compact.join(',');
    }
    return this.get('/v1/sparks', q);
  }

  /**
   * iOS SurfacePageClient.fetchSparksPages — walk /v1/sparks until `want` unviewed
   * items (or maxPages). Used by Sparks player + Home top-up so pools advance.
   */
  async fetchSparksPages(
    want: number,
    opts?: {
      startingCursor?: string | null;
      maxPages?: number;
      excludeIds?: string[];
      session?: string | null;
      skipIds?: Set<string> | string[];
    }
  ): Promise<{ items: CountryPost[]; nextCursor: string | null; session: string | null }> {
    const out: CountryPost[] = [];
    // iOS SurfacePageClient: wire exclude = in-pager/lastHead only.
    // Viewed ledger stays client-side (skipIds) so the API window stays deep.
    const wireExclude = compactExcludeIds(
      [...(opts?.excludeIds || [])].filter(Boolean),
      32,
      900
    );
    const clientSkip = new Set<string>(
      opts?.skipIds
        ? [...(opts.skipIds instanceof Set ? opts.skipIds : opts.skipIds)].filter(Boolean)
        : []
    );
    const seen = new Set<string>(wireExclude);
    let cursor = opts?.startingCursor ?? null;
    let session = opts?.session ?? null;
    let pages = 0;
    let apiEmptyStreak = 0;
    const maxPages = Math.max(1, opts?.maxPages ?? 6);
    const pageSize = Math.min(40, Math.max(want, 24));
    while (out.length < want && pages < maxPages) {
      pages += 1;
      const page = await this.fetchSparks(pageSize, cursor, null, {
        session,
        excludeIds: wireExclude.length ? wireExclude : undefined,
        idempotencyKey: newIdempotencyKey(),
      });
      if (!page) break;
      if (page.session) session = page.session;
      const apiCount = page.items?.length || 0;
      let absorbed = 0;
      for (const p of page.items || []) {
        if (!p?.id || seen.has(p.id)) continue;
        seen.add(p.id);
        // Client-filter viewed / soft-skip — do not starve the wire pager.
        if (clientSkip.has(p.id)) continue;
        out.push(p);
        absorbed += 1;
        if (out.length >= want) break;
      }
      cursor = page.nextCursor;
      if (!page.nextCursor) break;
      if (apiCount === 0) {
        // Truly empty API leaf — give up after two blanks.
        apiEmptyStreak += 1;
        if (apiEmptyStreak >= 2) break;
        continue;
      }
      apiEmptyStreak = 0;
      // API returned rows but all were already in skip/viewed — keep walking the
      // cursor. Stopping here left Sparks/Home stuck on the same first pages.
    }
    return { items: out, nextCursor: cursor, session };
  }

  async fetchHubsForYou(
    limit = 36,
    cursor?: string | null,
    opts?: { session?: string | null }
  ): Promise<SurfacePage | null> {
    const q: Record<string, string> = {
      limit: String(Math.min(Math.max(limit, 1), 80)),
    };
    if (cursor) q['cursor'] = cursor;
    if (opts?.session) q['session'] = opts.session;
    return this.get('/v1/hubs/for-you', q);
  }

  async fetchHubsShelf(
    slug: string,
    limit = 36,
    cursor?: string | null
  ): Promise<SurfacePage | null> {
    const clean = String(slug || '')
      .trim()
      .toLowerCase();
    if (!clean) return null;
    const q: Record<string, string> = {
      limit: String(Math.min(Math.max(limit, 1), 80)),
    };
    if (cursor) q['cursor'] = cursor;
    return this.get(`/v1/hubs/shelves/${encodeURIComponent(clean)}`, q);
  }

  private async get(path: string, query: Record<string, string>): Promise<SurfacePage | null> {
    const base = (environment.apiBaseUrl || '').replace(/\/$/, '');
    if (!base) return null;
    const url = new URL(`${base}${path}`);
    for (const [k, v] of Object.entries(query)) {
      if (v != null && v !== '') url.searchParams.set(k, v);
    }

    const headers: Record<string, string> = { accept: 'application/json' };
    try {
      const token = await this.auth.getAccessToken();
      if (token) headers['authorization'] = `Bearer ${token}`;
    } catch {
      // anonymous thin pages are allowed
    }

    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 8000);
    try {
      const res = await fetch(url.toString(), { headers, signal: controller.signal });
      if (!res.ok) return null;
      const json = (await res.json()) as any;
      if (!json?.ok || !Array.isArray(json.items)) return null;
      const items = (json.items as any[])
        .map((row) => this.mapThinCard(row))
        .filter((p): p is CountryPost => !!p);
      const mixRaw = Array.isArray(json.candidateMix) ? json.candidateMix : [];
      const candidateMix: SurfaceCandidateMix[] = mixRaw
        .map((row: any) => ({
          lane: String(row?.lane || '').trim(),
          count: Number(row?.count ?? 0),
        }))
        .filter((row: SurfaceCandidateMix) => !!row.lane);
      return {
        items,
        nextCursor:
          typeof json.nextCursor === 'string'
            ? json.nextCursor
            : typeof json.next_cursor === 'string'
              ? json.next_cursor
              : null,
        surface: typeof json.surface === 'string' ? json.surface : path,
        modelVersion:
          typeof json.modelVersion === 'string'
            ? json.modelVersion
            : typeof json.model_version === 'string'
              ? json.model_version
              : null,
        candidateMix,
        deliveryPolicy:
          typeof json.deliveryPolicy === 'string'
            ? json.deliveryPolicy
            : typeof json.delivery_policy === 'string'
              ? json.delivery_policy
              : null,
        requestId:
          typeof json.requestId === 'string'
            ? json.requestId
            : typeof json.request_id === 'string'
              ? json.request_id
              : null,
        session: typeof json.session === 'string' ? json.session : null,
        reviewThin:
          json.reviewThin === true ||
          json.review_thin === true ||
          String(json.deliveryPolicy || json.delivery_policy || '')
            .toLowerCase()
            .includes('review'),
      };
    } catch {
      return null;
    } finally {
      clearTimeout(timer);
    }
  }

  /** Same shape as iOS SurfacePageClient.mapThinCard */
  mapThinCard(row: any): CountryPost | null {
    const id = String(row?.id || '').trim();
    if (!id) return null;
    const authorId = String(row?.author_id || 'unknown');
    const created = String(row?.created_at || new Date().toISOString());
    let externalRefType = row?.external_ref_type ?? null;
    // iOS mapThinCard: stamp LongForm / hub_* cards as hub when missing.
    if (!externalRefType) {
      const mediaType = String(row?.media_type || '').toLowerCase();
      const mediaBlob = typeof row?.media_url === 'string'
        ? row.media_url
        : row?.media_url
          ? JSON.stringify(row.media_url)
          : '';
      const looksLongForm =
        /\/longform\//i.test(mediaBlob) ||
        /"kind"\s*:\s*"longform"/i.test(mediaBlob) ||
        mediaType === 'long_form' ||
        mediaType === 'hub';
      if (
        looksLongForm ||
        id.startsWith('hub_') ||
        row?.hub_slug ||
        row?.parent_hub_slug
      ) {
        externalRefType = 'hub';
      }
    }
    // Keep media_url as a string — object payloads break resolveMediaUrl / isVideo
    // and Home paints thumbs as plain photos.
    let mediaUrl: string | null = row?.media_url ?? null;
    if (mediaUrl && typeof mediaUrl === 'object') {
      try {
        mediaUrl = JSON.stringify(mediaUrl);
      } catch {
        mediaUrl = null;
      }
    } else if (mediaUrl != null) {
      mediaUrl = String(mediaUrl);
    }
    let mediaType = String(row?.media_type ?? 'none');
    // Upgrade mistagged image/none cards when the payload is clearly video —
    // otherwise Home paints them as plain photo posts.
    if (
      typeof mediaUrl === 'string' &&
      (/\.mp4|\.webm|\.mov|"types"\s*:\s*\[\s*"video"/i.test(mediaUrl) ||
        /"kind"\s*:\s*"spark"/i.test(mediaUrl) ||
        /"kind"\s*:\s*"longform"/i.test(mediaUrl) ||
        /"reel"\s*:\s*true/i.test(mediaUrl) ||
        /\/shortform\//i.test(mediaUrl) ||
        /\/longform\//i.test(mediaUrl))
    ) {
      const mt = mediaType.toLowerCase();
      if (!mt || mt === 'none' || mt === 'image' || mt === 'photo' || mt === 'gif' || mt === 'picture') {
        mediaType = 'video';
      }
    }
    return {
      id,
      title: row?.title ?? null,
      body: row?.body ?? '',
      media_type: mediaType,
      media_url: mediaUrl,
      thumb_url: row?.thumb_url ?? null,
      media_caption: null,
      shared_post_id: row?.shared_post_id ?? row?.origin_sid ?? null,
      shared_post: null,
      visibility: 'public',
      like_count: Number(row?.like_count ?? 0),
      comment_count: Number(row?.comment_count ?? 0),
      view_count: Number(row?.view_count ?? 0),
      liked_by_me: !!row?.liked_by_me,
      created_at: created,
      updated_at: created,
      author_id: authorId,
      country_name: row?.country_name ?? null,
      country_code: row?.country_code ?? null,
      city_name: row?.city_name ?? null,
      author: {
        user_id: authorId,
        display_name: row?.author_name ?? null,
        username: row?.author_username ?? null,
        avatar_url: row?.author_avatar ?? null,
        country_name: row?.country_name ?? null,
        country_code: row?.country_code ?? null,
        is_verified: row?.author_is_verified === true || row?.is_verified === true ? true : null,
      },
      external_ref_type: externalRefType,
      external_ref_id: row?.external_ref_id ?? null,
      link_url: null,
      link_title: null,
      link_source_name: null,
      link_published_at: null,
      link_image_url: null,
      link_snippet: null,
      is_adult: row?.is_adult === true,
      moderation_status: row?.moderation_status ?? null,
    };
  }
}
