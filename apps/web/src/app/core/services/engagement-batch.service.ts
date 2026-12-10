import { Injectable } from '@angular/core';
import { environment } from '../../../envirnoments/envirnoment';
import { AuthService } from './auth.service';

export type EngagementEvent = {
  type: string;
  contentId?: string | null;
  authorId?: string | null;
  countryCode?: string | null;
  hubSlug?: string | null;
  mediaType?: string | null;
  isSpark?: boolean;
  durationMs?: number | null;
  progress?: number | null;
  surface?: string | null;
  occurredAt?: string;
  meta?: Record<string, string>;
};

/**
 * Minimal port of iOS EngagementTracker → POST /v1/engagement/batch.
 * Batches ranked_served / impressions / watch_* / scroll_skip for MIND ledger.
 */
@Injectable({ providedIn: 'root' })
export class EngagementBatchService {
  private sessionId =
    typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
      ? crypto.randomUUID()
      : `web_${Date.now().toString(36)}`;
  private queue: EngagementEvent[] = [];
  private flushTimer: number | null = null;
  private flushing = false;

  constructor(private auth: AuthService) {}

  get currentSessionId(): string {
    return this.sessionId;
  }

  /** Impression / ranked_served / viewport_visible / hide / not_interested. */
  enqueueRecommendation(
    type: string,
    opts?: {
      contentId?: string | null;
      authorId?: string | null;
      surface?: string | null;
      meta?: Record<string, string>;
    }
  ): void {
    const meta: Record<string, string> = {
      schemaVersion: '1',
      sessionId: this.sessionId,
      ...(opts?.meta || {}),
    };
    this.enqueue({
      type,
      contentId: opts?.contentId ?? null,
      authorId: opts?.authorId ?? null,
      surface: opts?.surface ?? null,
      meta,
    });
  }

  /** Fire ranked_served for a thin page head (home / sparks / hubs). */
  rankedServed(
    surface: string,
    items: Array<{ id: string; author_id?: string | null }>,
    extraMeta?: Record<string, string>
  ): void {
    const head = items.slice(0, 48);
    for (const item of head) {
      if (!item?.id) continue;
      this.enqueueRecommendation('ranked_served', {
        contentId: item.id,
        authorId: item.author_id ?? null,
        surface,
        meta: extraMeta,
      });
    }
  }

  enqueue(event: EngagementEvent): void {
    this.queue.push({
      ...event,
      occurredAt: event.occurredAt || new Date().toISOString(),
    });
    if (this.queue.length >= 12) {
      void this.flushNow();
    } else {
      this.scheduleFlush();
    }
  }

  private scheduleFlush(): void {
    if (this.flushTimer != null) return;
    this.flushTimer = window.setTimeout(() => {
      this.flushTimer = null;
      void this.flushNow();
    }, 3500);
  }

  async flushNow(): Promise<void> {
    if (this.flushTimer != null) {
      window.clearTimeout(this.flushTimer);
      this.flushTimer = null;
    }
    if (this.flushing || !this.queue.length) return;
    this.flushing = true;
    const batch = this.queue.splice(0, this.queue.length);
    try {
      const token = await this.auth.getAccessToken(2500);
      if (!token) {
        // Put back — anonymous sessions skip ledger until signed in.
        this.queue.unshift(...batch);
        if (this.queue.length > 200) this.queue.length = 200;
        return;
      }
      const base = (environment.apiBaseUrl || '').replace(/\/$/, '');
      if (!base) return;

      const body = {
        sessionId: this.sessionId,
        events: batch.map((e) => {
          const dict: Record<string, unknown> = {
            type: e.type,
            occurredAt: e.occurredAt || new Date().toISOString(),
            deviceClass: 'desktop',
          };
          if (e.contentId) dict['contentId'] = e.contentId;
          if (e.authorId) dict['authorId'] = e.authorId;
          if (e.countryCode) dict['countryCode'] = e.countryCode;
          if (e.hubSlug) dict['hubSlug'] = e.hubSlug;
          if (e.mediaType) dict['mediaType'] = e.mediaType;
          if (e.isSpark) dict['isSpark'] = true;
          if (e.durationMs != null) dict['durationMs'] = e.durationMs;
          if (e.progress != null) dict['progress'] = e.progress;
          if (e.surface) dict['surface'] = e.surface;
          if (e.meta && Object.keys(e.meta).length) dict['meta'] = e.meta;
          return dict;
        }),
      };

      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), 12000);
      try {
        await fetch(`${base}/v1/engagement/batch`, {
          method: 'POST',
          headers: {
            'content-type': 'application/json',
            authorization: `Bearer ${token}`,
            accept: 'application/json',
          },
          body: JSON.stringify(body),
          signal: controller.signal,
        });
      } finally {
        clearTimeout(timer);
      }
    } catch {
      // Drop on hard failure — avoid retry storms (iOS same).
    } finally {
      this.flushing = false;
    }
  }
}
