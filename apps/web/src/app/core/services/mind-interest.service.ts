import { Injectable } from '@angular/core';
import { environment } from '../../../envirnoments/envirnoment';
import { AuthService } from './auth.service';

export type WhyPostReason = { code: string; label: string };

/**
 * Thin REST client for MIND interest controls + why-this-post.
 * Mirrors iOS MindInterestClient for durable mute + explain surfaces.
 */
@Injectable({ providedIn: 'root' })
export class MindInterestService {
  constructor(private auth: AuthService) {}

  private apiBase(): string {
    return (environment.apiBaseUrl || 'https://api.matterya.com').replace(/\/$/, '');
  }

  /** Merge creators into server mutedCreators (durable across devices). */
  async muteCreators(creatorIds: string[]): Promise<boolean> {
    const ids = [
      ...new Set(
        (creatorIds || [])
          .map((id) => String(id || '').trim())
          .filter(Boolean)
      ),
    ];
    if (!ids.length) return false;
    return this.patchInterests({ mutedCreators: ids, mode: 'merge' });
  }

  async patchInterests(body: {
    mutedHubs?: string[];
    mutedCreators?: string[];
    boostedTopics?: string[];
    chronoPreferred?: boolean;
    mode?: 'merge' | 'replace';
  }): Promise<boolean> {
    try {
      const token = await this.auth.getAccessToken(2500);
      if (!token) return false;
      const res = await fetch(`${this.apiBase()}/v1/me/interests`, {
        method: 'PATCH',
        headers: {
          Authorization: `Bearer ${token}`,
          'Content-Type': 'application/json',
          Accept: 'application/json',
        },
        body: JSON.stringify({
          mode: body.mode === 'replace' ? 'replace' : 'merge',
          mutedHubs: body.mutedHubs,
          mutedCreators: body.mutedCreators,
          boostedTopics: body.boostedTopics,
          chronoPreferred: body.chronoPreferred,
        }),
      });
      if (!res.ok) return false;
      const json = (await res.json()) as { ok?: boolean };
      return json?.ok === true;
    } catch {
      return false;
    }
  }

  /** Why you're seeing this Home card. */
  async whyPost(postId: string): Promise<WhyPostReason[]> {
    const id = String(postId || '').trim();
    if (!id) return [];
    try {
      const token = await this.auth.getAccessToken(2500);
      if (!token) return [];
      const url = new URL(`${this.apiBase()}/v1/recommendation/why-post`);
      url.searchParams.set('postId', id);
      const res = await fetch(url.toString(), {
        headers: {
          Authorization: `Bearer ${token}`,
          Accept: 'application/json',
        },
      });
      if (!res.ok) return [];
      const json = (await res.json()) as {
        ok?: boolean;
        reasons?: Array<{ code?: string; label?: string }>;
      };
      if (json?.ok !== true || !Array.isArray(json.reasons)) return [];
      return json.reasons
        .map((r) => ({
          code: String(r?.code || '').trim(),
          label: String(r?.label || r?.code || '').trim(),
        }))
        .filter((r) => r.label);
    } catch {
      return [];
    }
  }
}
