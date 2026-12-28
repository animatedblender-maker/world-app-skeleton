/**
 * MIND-025 — Thin creator insights read API (owner-only).
 *
 * Organic engagement + delivery proxies are always returned.
 * Ads / economy (§14) is a separate audit slice from existing ad_* tables —
 * never mixed into organic counts, never payout math, never Masquerade prefs.
 *
 * Kill switch: MIND_ADS_INSIGHTS_ENABLED (default on). When off, economy stays
 * organic_only and ads is null (legacy product gate).
 */
import { pool } from '../db.js';

export type CreatorInsightsAdsAudit = {
  isAdvertiser: boolean;
  campaigns: number;
  campaignsActive: number;
  impressions7d: number;
  clicks7d: number;
  walletBalanceCents: number | null;
  note: string;
};

/** Creator-side (host) earn from ads viewed on their Hubs posts — Studio ledger. */
export type CreatorInsightsHostEarn = {
  channelId: string | null;
  credits7d: number;
  amountMinor7d: number;
  availableMinor: number | null;
  lifetimeEarnedMinor: number | null;
  payoutsLive: boolean;
  note: string;
};

export type CreatorInsightsEconomy = {
  /**
   * organic_only = ads insights disabled or no advertiser/host ledger signal.
   * ads_audit = advertiser and/or host earn slice present (still no auction).
   */
  mode: 'organic_only' | 'ads_audit';
  ads: CreatorInsightsAdsAudit | null;
  host: CreatorInsightsHostEarn | null;
};

export type CreatorInsights = {
  userId: string;
  posts30d: number;
  sparks30d: number;
  engagementReceived7d: number;
  positives7d: number;
  negatives7d: number;
  deliveries7d: number;
  topHubs: { key: string; count: number }[];
  /** Always describes the organic block. */
  note: string;
  economy: CreatorInsightsEconomy;
};

/** Product gate for §14 ads audit on creator insights (default on). */
export function mindAdsInsightsEnabled(): boolean {
  const v = process.env.MIND_ADS_INSIGHTS_ENABLED;
  if (v == null || v === '') return true;
  return v === '1' || v.toLowerCase() === 'true' || v === 'yes';
}

async function loadAdsAudit(userId: string): Promise<CreatorInsightsAdsAudit | null> {
  let isAdvertiser = false;
  let walletBalanceCents: number | null = null;
  try {
    const { rows } = await pool.query<{
      user_id: string;
      wallet_balance_cents: number | null;
    }>(
      `
      select user_id, wallet_balance_cents
      from public.ad_advertisers
      where user_id = $1::uuid
      limit 1
      `,
      [userId]
    );
    if (!rows[0]) return null;
    isAdvertiser = true;
    const bal = rows[0].wallet_balance_cents;
    walletBalanceCents =
      bal == null || Number.isNaN(Number(bal)) ? null : Number(bal);
  } catch {
    // wallet column may be missing on older envs — retry without it.
    try {
      const { rows } = await pool.query<{ user_id: string }>(
        `
        select user_id
        from public.ad_advertisers
        where user_id = $1::uuid
        limit 1
        `,
        [userId]
      );
      if (!rows[0]) return null;
      isAdvertiser = true;
      walletBalanceCents = null;
    } catch {
      return null;
    }
  }

  let campaigns = 0;
  let campaignsActive = 0;
  try {
    const { rows } = await pool.query<{ n: number; active: number }>(
      `
      select
        count(*)::int as n,
        count(*) filter (where status = 'active')::int as active
      from public.ad_campaigns
      where advertiser_user_id = $1::uuid
      `,
      [userId]
    );
    campaigns = Number(rows[0]?.n) || 0;
    campaignsActive = Number(rows[0]?.active) || 0;
  } catch {
    campaigns = 0;
    campaignsActive = 0;
  }

  let impressions7d = 0;
  let clicks7d = 0;
  try {
    const { rows } = await pool.query<{ impressions: number; clicks: number }>(
      `
      select
        count(*) filter (where i.viewed_at is not null)::int as impressions,
        count(*) filter (where i.clicked_at is not null)::int as clicks
      from public.ad_impressions i
      join public.ad_campaigns c on c.id = i.campaign_id
      where c.advertiser_user_id = $1::uuid
        and i.served_at > now() - interval '7 days'
      `,
      [userId]
    );
    impressions7d = Number(rows[0]?.impressions) || 0;
    clicks7d = Number(rows[0]?.clicks) || 0;
  } catch {
    impressions7d = 0;
    clicks7d = 0;
  }

  return {
    isAdvertiser,
    campaigns,
    campaignsActive,
    impressions7d,
    clicks7d,
    walletBalanceCents,
    note:
      'Ads audit only — from ad_campaigns / ad_impressions / ad_advertisers. No payout math, no rank auction, no Masquerade signals.',
  };
}

function studioPayoutsLive(): boolean {
  const v = String(process.env.STUDIO_PAYOUTS_LIVE ?? '')
    .trim()
    .toLowerCase();
  return v === '1' || v === 'true' || v === 'yes' || v === 'on';
}

async function loadHostEarn(userId: string): Promise<CreatorInsightsHostEarn | null> {
  let channelId: string | null = null;
  try {
    const { rows } = await pool.query<{ id: string }>(
      `
      select id::text as id
      from public.channels
      where owner_user_id = $1::uuid
      order by created_at asc
      limit 1
      `,
      [userId]
    );
    channelId = rows[0]?.id ?? null;
  } catch {
    return null;
  }
  if (!channelId) return null;

  let credits7d = 0;
  let amountMinor7d = 0;
  try {
    const { rows } = await pool.query<{ n: number; amount: number }>(
      `
      select
        count(*)::int as n,
        coalesce(sum(amount_minor), 0)::int as amount
      from public.studio_earn_ledger
      where channel_id = $1::uuid
        and entry_type = 'credit'
        and source_ref like 'ad_impression:%'
        and created_at > now() - interval '7 days'
      `,
      [channelId]
    );
    credits7d = Number(rows[0]?.n) || 0;
    amountMinor7d = Number(rows[0]?.amount) || 0;
  } catch {
    credits7d = 0;
    amountMinor7d = 0;
  }

  let availableMinor: number | null = null;
  let lifetimeEarnedMinor: number | null = null;
  try {
    const { rows } = await pool.query<{
      available_minor: number;
      lifetime_earned_minor: number;
    }>(
      `
      select available_minor, lifetime_earned_minor
      from public.studio_earn_balances
      where channel_id = $1::uuid
      limit 1
      `,
      [channelId]
    );
    if (rows[0]) {
      availableMinor = Number(rows[0].available_minor) || 0;
      lifetimeEarnedMinor = Number(rows[0].lifetime_earned_minor) || 0;
    }
  } catch {
    availableMinor = null;
    lifetimeEarnedMinor = null;
  }

  // Only surface host slice when there is ledger activity or a balance row.
  if (
    credits7d === 0 &&
    amountMinor7d === 0 &&
    availableMinor == null &&
    lifetimeEarnedMinor == null
  ) {
    return {
      channelId,
      credits7d: 0,
      amountMinor7d: 0,
      availableMinor: 0,
      lifetimeEarnedMinor: 0,
      payoutsLive: studioPayoutsLive(),
      note:
        'Host channel found; no ads revshare credits yet. Credits land when ads are viewed on your Hubs posts (idempotent ad_impression:* ledger).',
    };
  }

  return {
    channelId,
    credits7d,
    amountMinor7d,
    availableMinor: availableMinor ?? 0,
    lifetimeEarnedMinor: lifetimeEarnedMinor ?? 0,
    payoutsLive: studioPayoutsLive(),
    note:
      'Creator host earn from studio_earn_ledger (ads revshare). Withdrawals stay closed until STUDIO_PAYOUTS_LIVE. Not mixed into organic metrics.',
  };
}

export async function getCreatorInsights(
  userId: string
): Promise<CreatorInsights | null> {
  if (!userId) return null;

  let posts30d = 0;
  let sparks30d = 0;
  try {
    const { rows } = await pool.query<{ posts: number; sparks: number }>(
      `
      select
        count(*)::int as posts,
        count(*) filter (
          where is_reel = true or lower(coalesce(media_type, '')) in ('reel', 'spark')
        )::int as sparks
      from public.posts
      where author_id = $1::uuid
        and created_at > now() - interval '30 days'
        and coalesce(moderation_status, 'active') not in ('deleted')
      `,
      [userId]
    );
    posts30d = Number(rows[0]?.posts) || 0;
    sparks30d = Number(rows[0]?.sparks) || 0;
  } catch {
    /* ignore */
  }

  let engagementReceived7d = 0;
  let positives7d = 0;
  let negatives7d = 0;
  try {
    const { rows } = await pool.query<{
      n: number;
      pos: number;
      neg: number;
    }>(
      `
      select
        count(*)::int as n,
        count(*) filter (where strength > 0)::int as pos,
        count(*) filter (where strength < 0)::int as neg
      from public.entity_engagement_events
      where author_id = $1::uuid
        and occurred_at > now() - interval '7 days'
      `,
      [userId]
    );
    engagementReceived7d = Number(rows[0]?.n) || 0;
    positives7d = Number(rows[0]?.pos) || 0;
    negatives7d = Number(rows[0]?.neg) || 0;
  } catch {
    /* ignore */
  }

  let deliveries7d = 0;
  try {
    const { rows } = await pool.query<{ n: number }>(
      `
      select count(*)::int as n
      from public.feed_video_delivery d
      join public.posts p on p.id::text = d.canonical_video_id
      where p.author_id = $1::uuid
        and d.created_at > now() - interval '7 days'
      `,
      [userId]
    );
    deliveries7d = Number(rows[0]?.n) || 0;
  } catch {
    deliveries7d = 0;
  }

  let topHubs: { key: string; count: number }[] = [];
  try {
    const { rows } = await pool.query<{ hub: string; n: number }>(
      `
      select lower(hub_slug) as hub, count(*)::int as n
      from public.posts
      where author_id = $1::uuid
        and hub_slug is not null
        and created_at > now() - interval '90 days'
      group by 1
      order by n desc
      limit 8
      `,
      [userId]
    );
    topHubs = rows
      .filter((r) => r.hub)
      .map((r) => ({ key: r.hub, count: Number(r.n) || 0 }));
  } catch {
    topHubs = [];
  }

  let economy: CreatorInsightsEconomy = {
    mode: 'organic_only',
    ads: null,
    host: null,
  };
  if (mindAdsInsightsEnabled()) {
    const [ads, host] = await Promise.all([
      loadAdsAudit(userId),
      loadHostEarn(userId),
    ]);
    if (ads || host) {
      economy = { mode: 'ads_audit', ads, host };
    }
  }

  return {
    userId,
    posts30d,
    sparks30d,
    engagementReceived7d,
    positives7d,
    negatives7d,
    deliveries7d,
    topHubs,
    note: 'Organic engagement + delivery only. Ads advertiser + host earn live under economy.* when enabled.',
    economy,
  };
}
