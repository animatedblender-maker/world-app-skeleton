import { Injectable } from '@angular/core';
import { environment } from '../../../envirnoments/envirnoment';
import { AuthService } from './auth.service';

/**
 * Thin port of iOS RemoteConfigClient — GET /v1/config.
 * Kill switches + thin_* / seed_catalog_public flags. No UI.
 */
@Injectable({ providedIn: 'root' })
export class RemoteConfigService {
  private version = '';
  private flags: Record<string, unknown> = {};
  private fetchedAt = 0;
  private ttlSec = 60;
  private inflight: Promise<void> | null = null;

  constructor(private auth: AuthService) {}

  bool(key: string, def = false): boolean {
    const v = this.flags[key];
    if (typeof v === 'boolean') return v;
    if (typeof v === 'number') return v !== 0;
    if (typeof v === 'string') {
      const s = v.trim().toLowerCase();
      if (s === 'true' || s === '1') return true;
      if (s === 'false' || s === '0') return false;
    }
    return def;
  }

  int(key: string, def = 0): number {
    const v = this.flags[key];
    if (typeof v === 'number' && Number.isFinite(v)) return Math.trunc(v);
    if (typeof v === 'string') {
      const n = Number(v);
      if (Number.isFinite(n)) return Math.trunc(n);
    }
    return def;
  }

  get currentVersion(): string {
    return this.version;
  }

  /** Refresh if TTL expired. Safe to call often. */
  async refreshIfNeeded(): Promise<void> {
    const age = (Date.now() - this.fetchedAt) / 1000;
    if (this.fetchedAt && age < this.ttlSec && Object.keys(this.flags).length) return;
    await this.fetch();
  }

  async fetch(): Promise<void> {
    if (this.inflight) return this.inflight;
    this.inflight = this.fetchInner().finally(() => {
      this.inflight = null;
    });
    return this.inflight;
  }

  private async fetchInner(): Promise<void> {
    const base = (environment.apiBaseUrl || '').replace(/\/$/, '');
    if (!base) return;
    const url = new URL(`${base}/v1/config`);
    if (this.version) url.searchParams.set('v', this.version);

    const headers: Record<string, string> = { accept: 'application/json' };
    try {
      const token = await this.auth.getAccessToken(2000);
      if (token) headers['authorization'] = `Bearer ${token}`;
    } catch {
      // anonymous config allowed
    }

    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 8000);
    try {
      const res = await fetch(url.toString(), { headers, signal: controller.signal });
      if (!res.ok) return;
      const json = (await res.json()) as any;
      if (!json?.ok) return;
      if (typeof json.ttlSec === 'number' && json.ttlSec > 0) this.ttlSec = json.ttlSec;
      if (json.unchanged === true) {
        this.fetchedAt = Date.now();
        return;
      }
      if (typeof json.version === 'string') this.version = json.version;
      if (json.flags && typeof json.flags === 'object') {
        this.flags = json.flags as Record<string, unknown>;
      }
      this.fetchedAt = Date.now();
    } catch {
      // keep last flags offline
    } finally {
      clearTimeout(timer);
    }
  }
}
