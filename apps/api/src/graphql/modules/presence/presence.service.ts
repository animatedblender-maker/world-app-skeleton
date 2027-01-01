// apps/api/src/graphql/modules/presence/presence.service.ts
import { pool } from '../../../db.js';
import {
  clampGlobePresenceArgs,
  loadCountryCentroids,
  mergePresenceSlots,
  type GlobePresenceDotsResult,
} from './globe-presence-geo.js';

export type AuthedUser = {
  id: string;
  email?: string;
  role?: string;
};

export type GlobalStats = {
  totalUsers: number;
  onlineNow: number;
  ttlSeconds: number;
  computedAt: string;
};

export type CountryStats = {
  iso: string;
  name: string | null;
  totalUsers: number;
  onlineNow: number;
  ttlSeconds: number;
  computedAt: string;
};

export type HeartbeatResult = {
  ok: boolean;
  ttlSeconds: number;
  lastSeen: string;
};

export class PresenceService {
  // ✅ "Online" definition: is_online=true and last_seen_at within TTL
  private readonly ttlSeconds = Number(process.env.PRESENCE_TTL_SECONDS ?? 70);

  getTTL(): number {
    return this.ttlSeconds;
  }

  private nowIso(): string {
    return new Date().toISOString();
  }

  async globalStats(): Promise<GlobalStats> {
    const ttl = this.ttlSeconds;

    // total users = profiles count
    const totalQ = await pool.query<{ n: string }>(
      `select count(*)::text as n from public.profiles`
    );

    // online = presence rows fresh within TTL
    const onlineQ = await pool.query<{ n: string }>(
      `
      select count(*)::text as n
      from public.user_presence
      where is_online = true
        and last_seen_at > (now() - ($1 || ' seconds')::interval)
      `,
      [ttl]
    );

    return {
      totalUsers: Number(totalQ.rows?.[0]?.n ?? 0),
      onlineNow: Number(onlineQ.rows?.[0]?.n ?? 0),
      ttlSeconds: ttl,
      computedAt: this.nowIso(),
    };
  }

  async countryStats(iso: string): Promise<CountryStats> {
    const ttl = this.ttlSeconds;
    const want = String(iso || '').trim().toUpperCase();

    // total in country = profiles with country_code = ISO
    const totalQ = await pool.query<{ n: string; country_name: string | null }>(
      `
      select
        count(*)::text as n,
        max(country_name) as country_name
      from public.profiles
      where upper(coalesce(country_code,'')) = $1
      `,
      [want]
    );

    // online in country = presence fresh within TTL & country_code match
    const onlineQ = await pool.query<{ n: string }>(
      `
      select count(*)::text as n
      from public.user_presence
      where is_online = true
        and last_seen_at > (now() - ($1 || ' seconds')::interval)
        and upper(coalesce(country_code,'')) = $2
      `,
      [ttl, want]
    );

    return {
      iso: want,
      name: totalQ.rows?.[0]?.country_name ?? null,
      totalUsers: Number(totalQ.rows?.[0]?.n ?? 0),
      onlineNow: Number(onlineQ.rows?.[0]?.n ?? 0),
      ttlSeconds: ttl,
      computedAt: this.nowIso(),
    };
  }

  async heartbeat(user: AuthedUser, iso?: string | null): Promise<HeartbeatResult> {
    const ttl = this.ttlSeconds;
    const lastSeen = this.nowIso();

    // pull user's current profile location (preferred)
    const profQ = await pool.query<{
      country_code: string | null;
      country_name: string | null;
      city_name: string | null;
    }>(
      `
      select country_code, country_name, city_name
      from public.profiles
      where user_id = $1
      limit 1
      `,
      [user.id]
    );

    const prof = profQ.rows?.[0];

    // allow iso override (some clients only know ISO)
    const countryCode = (iso ?? prof?.country_code ?? null);
    const countryName = prof?.country_name ?? null;
    const cityName = prof?.city_name ?? null;

    await pool.query(
      `
      insert into public.user_presence (user_id, country_code, country_name, city_name, is_online, last_seen_at)
      values ($1, $2, $3, $4, true, $5)
      on conflict (user_id) do update set
        country_code = excluded.country_code,
        country_name = excluded.country_name,
        city_name    = excluded.city_name,
        is_online    = true,
        last_seen_at = excluded.last_seen_at
      `,
      [user.id, countryCode, countryName, cityName, lastSeen]
    );

    return { ok: true, ttlSeconds: ttl, lastSeen };
  }

  async globePresenceDots(
    precision = 3,
    maxPoints = 4096
  ): Promise<GlobePresenceDotsResult> {
    const ttl = this.ttlSeconds;
    const { precision: safePrecision, maxPoints: safeMaxPoints, cellSize } =
      clampGlobePresenceArgs(precision, maxPoints);

    const [onlineQ, bucketQ] = await Promise.all([
      pool.query<{ n: string }>(
        `
        select count(*)::text as n
        from public.user_presence
        where is_online = true
          and last_seen_at > (now() - ($1 || ' seconds')::interval)
        `,
        [ttl]
      ),
      pool.query<{ cc: string; slot: number; n: number }>(
        `
        select
          upper(trim(country_code)) as cc,
          mod(abs(hashtext(user_id::text)), 256)::int as slot,
          count(*)::int as n
        from public.user_presence
        where is_online = true
          and last_seen_at > (now() - ($1 || ' seconds')::interval)
          and country_code is not null
          and trim(country_code) <> ''
        group by cc, slot
        `,
        [ttl]
      ),
    ]);

    const centroids = loadCountryCentroids();
    const dots = mergePresenceSlots(bucketQ.rows, centroids, cellSize, safeMaxPoints);

    return {
      dots,
      totalOnline: Number(onlineQ.rows?.[0]?.n ?? 0),
      precision: safePrecision,
      maxPoints: safeMaxPoints,
      computedAt: this.nowIso(),
    };
  }

  async setActiveConversation(
    user: AuthedUser,
    conversationId?: string | null
  ): Promise<boolean> {
    const trimmed = String(conversationId ?? '').trim();
    const activeConversationId = trimmed.length > 0 ? trimmed : null;
    const lastSeen = this.nowIso();

    try {
      await pool.query(
        `
        insert into public.user_presence (user_id, is_online, last_seen_at, active_conversation_id)
        values ($1, true, $2, $3)
        on conflict (user_id) do update set
          is_online = true,
          last_seen_at = excluded.last_seen_at,
          active_conversation_id = excluded.active_conversation_id
        `,
        [user.id, lastSeen, activeConversationId]
      );
    } catch (err: any) {
      // Schema lag: column missing → still mark online so chat/presence do not hard-fail.
      const msg = String(err?.message ?? err);
      if (!msg.includes('active_conversation_id')) throw err;
      console.warn('[presence] active_conversation_id unavailable; heartbeat without it');
      await pool.query(
        `
        insert into public.user_presence (user_id, is_online, last_seen_at)
        values ($1, true, $2)
        on conflict (user_id) do update set
          is_online = true,
          last_seen_at = excluded.last_seen_at
        `,
        [user.id, lastSeen]
      );
    }

    return true;
  }

  async isViewingConversation(
    userId: string,
    conversationId: string,
    maxAgeSeconds = 45
  ): Promise<boolean> {
    const wantUser = String(userId || '').trim();
    const wantConversation = String(conversationId || '').trim();
    if (!wantUser || !wantConversation) return false;

    try {
      const { rows } = await pool.query<{
        active_conversation_id: string | null;
        last_seen_at: string;
      }>(
        `
        select active_conversation_id, last_seen_at
        from public.user_presence
        where user_id = $1
        limit 1
        `,
        [wantUser]
      );

      const row = rows?.[0];
      if (!row?.active_conversation_id) return false;
      if (String(row.active_conversation_id) !== wantConversation) return false;

      const lastSeenMs = Date.parse(row.last_seen_at);
      if (!Number.isFinite(lastSeenMs)) return false;

      const ageSeconds = (Date.now() - lastSeenMs) / 1000;
      return ageSeconds >= 0 && ageSeconds <= maxAgeSeconds;
    } catch (err: any) {
      // Never block message notifications on presence schema issues.
      console.warn(
        '[presence] isViewingConversation failed; treating as not viewing',
        err?.message ?? err
      );
      return false;
    }
  }

  async setOffline(user: AuthedUser): Promise<boolean> {
    try {
      await pool.query(
        `
        update public.user_presence
        set is_online = false,
            active_conversation_id = null,
            last_seen_at = now()
        where user_id = $1
        `,
        [user.id]
      );
    } catch (err: any) {
      const msg = String(err?.message ?? err);
      if (!msg.includes('active_conversation_id')) throw err;
      await pool.query(
        `
        update public.user_presence
        set is_online = false,
            last_seen_at = now()
        where user_id = $1
        `,
        [user.id]
      );
    }

    return true;
  }
}
