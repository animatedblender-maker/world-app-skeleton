/**
 * Living Feed organism vitals — multi-scale reports for MIND / ops.
 *
 * Zoom: user → bubble → cell → tissue.
 * Launch targets: repeat_rate ≈ 0, novelty@N → 1, official must-see completion.
 */
import { pool } from '../db.js';

export type OrganismVitals = {
  generatedAt: string;
  windowHours: number;
  tissue: {
    deliveries24h: number;
    uniqueViewers24h: number;
    officialCompletionApprox: number | null;
    bridgingExploreSlotsTarget: number;
  };
  cell: {
    bySurface: Array<{ surface: string; deliveries24h: number; uniqueViewers24h: number }>;
  };
  bubble: {
    /** Proxy echo: share of deliveries from top-author concentration (lower is healthier). */
    topAuthorShare24h: number | null;
    note: string;
  };
  userSample: {
    /** Recent users with delivery activity — for drill-down links in MIND. */
    recentUserIds: string[];
  };
  targets: {
    repeat_rate: string;
    novelty_at_n: string;
    echo_score: string;
    tip_ready_ms: string;
    official_completion: string;
  };
};

const EXPLORE_EPSILON = 0.12;

export async function loadOrganismVitals(
  windowHours = 24,
): Promise<OrganismVitals> {
  const hours = Math.max(1, Math.min(168, Math.floor(windowHours)));
  const generatedAt = new Date().toISOString();

  const tissue = {
    deliveries24h: 0,
    uniqueViewers24h: 0,
    officialCompletionApprox: null as number | null,
    bridgingExploreSlotsTarget: EXPLORE_EPSILON,
  };
  const cell = {
    bySurface: [] as Array<{
      surface: string;
      deliveries24h: number;
      uniqueViewers24h: number;
    }>,
  };
  const bubble = {
    topAuthorShare24h: null as number | null,
    note: 'Echo proxy from delivery author concentration; lower is healthier tissue.',
  };
  const userSample = { recentUserIds: [] as string[] };

  try {
    const { rows } = await pool.query<{
      deliveries: string;
      viewers: string;
    }>(
      `
      select
        count(*)::text as deliveries,
        count(distinct user_id)::text as viewers
      from public.feed_video_delivery
      where delivered_at > now() - ($1::text || ' hours')::interval
    `,
      [String(hours)],
    );
    const r = rows[0];
    if (r) {
      tissue.deliveries24h = Number(r.deliveries) || 0;
      tissue.uniqueViewers24h = Number(r.viewers) || 0;
    }
  } catch {
    /* schema drift */
  }

  try {
    const { rows } = await pool.query<{
      surface: string;
      deliveries: string;
      viewers: string;
    }>(
      `
      select
        surface,
        count(*)::text as deliveries,
        count(distinct user_id)::text as viewers
      from public.feed_video_delivery
      where delivered_at > now() - ($1::text || ' hours')::interval
      group by surface
      order by count(*) desc
    `,
      [String(hours)],
    );
    cell.bySurface = rows.map((x) => ({
      surface: x.surface,
      deliveries24h: Number(x.deliveries) || 0,
      uniqueViewers24h: Number(x.viewers) || 0,
    }));
  } catch {
    /* ignore */
  }

  // Official completion: viewers who received official author vs Home viewers in window.
  try {
    const { ensureMatteryaOfficialUser } = await import(
      '../matterya-official.js'
    );
    const officialId = await ensureMatteryaOfficialUser();
    const { rows } = await pool.query<{
      viewers: string;
      official_viewers: string;
    }>(
      `
      with win as (
        select user_id, post_id
        from public.feed_video_delivery
        where delivered_at > now() - ($1::text || ' hours')::interval
          and surface = 'home_for_you'
      )
      select
        (select count(distinct user_id)::text from win) as viewers,
        (
          select count(distinct w.user_id)::text
          from win w
          join public.posts p on p.id = w.post_id
          where p.author_id = $2::uuid
        ) as official_viewers
    `,
      [String(hours), officialId],
    );
    const r = rows[0];
    const viewers = Number(r?.viewers) || 0;
    const officialViewers = Number(r?.official_viewers) || 0;
    if (viewers > 0) {
      tissue.officialCompletionApprox = Math.min(
        1,
        officialViewers / viewers,
      );
    }
  } catch {
    tissue.officialCompletionApprox = null;
  }

  // Echo proxy: top author's share of deliveries in window (needs posts.author_id).
  try {
    const { rows } = await pool.query<{
      total: string;
      top_n: string;
    }>(
      `
      with d as (
        select p.author_id, count(*)::bigint as n
        from public.feed_video_delivery d
        join public.posts p on p.id = d.post_id
        where d.delivered_at > now() - ($1::text || ' hours')::interval
          and d.surface = 'home_for_you'
          and p.author_id is not null
        group by p.author_id
      ),
      totals as (
        select coalesce(sum(n), 0)::bigint as total,
               coalesce(max(n), 0)::bigint as top_n
        from d
      )
      select total::text, top_n::text from totals
    `,
      [String(hours)],
    );
    const total = Number(rows[0]?.total) || 0;
    const topN = Number(rows[0]?.top_n) || 0;
    if (total > 0) {
      bubble.topAuthorShare24h = topN / total;
    }
  } catch {
    bubble.topAuthorShare24h = null;
  }

  try {
    const { rows } = await pool.query<{ user_id: string }>(
      `
      select user_id::text as user_id
      from public.feed_video_delivery
      where delivered_at > now() - ($1::text || ' hours')::interval
      group by user_id
      order by max(delivered_at) desc
      limit 12
    `,
      [String(hours)],
    );
    userSample.recentUserIds = rows.map((r) => r.user_id).filter(Boolean);
  } catch {
    /* ignore */
  }

  return {
    generatedAt,
    windowHours: hours,
    tissue,
    cell,
    bubble,
    userSample,
    targets: {
      repeat_rate: '≈0 (hard seen-once)',
      novelty_at_n: '→1.0 for first-N cold cards',
      echo_score: 'watch topAuthorShare; caps + explore lower it',
      tip_ready_ms: '~0 (frame-0 paint before play)',
      official_completion: '→100% real users on Home',
    },
  };
}
