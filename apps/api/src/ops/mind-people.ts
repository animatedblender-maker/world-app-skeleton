/**
 * MIND Ops — per-user interest dossier (real Public profiles only).
 * Search + full “what we know” payload for /mind People tab.
 *
 * Pipeline seed owners use `@seed.matterya.internal` (see content-pipeline/owners.ts).
 * Those — plus harness/test Matterya emails — are excluded from People.
 */
import { pool } from '../db.js';
import { freshenThumbUrlString } from '../media/r2-playback.js';
import { loadInterestBubbles } from '../recommendation/knn.service.js';
import { buildStrongLikesBrief } from './mind-likes-brief.js';

const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

/** SQL fragment: profile alias `p` is a real human (not pipeline seed / harness). */
const REAL_USER_SQL = `
  coalesce(p.deleted_at, null) is null
  and coalesce(p.account_status, 'active') not in ('deleted', 'banned')
  and coalesce(p.email, '') not ilike '%@seed.matterya.internal'
  and coalesce(p.email, '') not ilike '%@matterya.dev'
  and coalesce(p.email, '') not ilike 'ios.test%@gmail.com'
  and coalesce(p.email, '') not ilike 'flutter_test%@%'
  and coalesce(p.email, '') not ilike 'android_crash_test%@%'
  and coalesce(p.email, '') not ilike 'iostester@%'
  and coalesce(p.bio, '') is distinct from 'Matterya seed profile'
`;

function isUuid(s: string): boolean {
  return UUID_RE.test(s);
}

/** True when this email/bio marks a seed or automated test account. */
export function isSeedOrHarnessProfile(opts: {
  email?: string | null;
  bio?: string | null;
}): boolean {
  const email = String(opts.email || '').toLowerCase();
  const bio = String(opts.bio || '');
  if (email.endsWith('@seed.matterya.internal')) return true;
  if (email.endsWith('@matterya.dev')) return true;
  if (email.startsWith('ios.test') && email.endsWith('@gmail.com')) return true;
  if (email.startsWith('flutter_test')) return true;
  if (email.startsWith('android_crash_test')) return true;
  if (email.startsWith('iostester@')) return true;
  if (bio === 'Matterya seed profile') return true;
  return false;
}

function topMap(
  m: Map<string, number> | Record<string, number> | null | undefined,
  limit = 12
): { key: string; score: number }[] {
  const entries: [string, number][] = [];
  if (!m) return [];
  if (m instanceof Map) {
    for (const [k, v] of m) entries.push([k, Number(v) || 0]);
  } else {
    for (const [k, v] of Object.entries(m)) entries.push([k, Number(v) || 0]);
  }
  return entries
    .filter(([k, v]) => k && Number.isFinite(v) && v !== 0)
    .sort((a, b) => b[1] - a[1])
    .slice(0, limit)
    .map(([key, score]) => ({ key, score: Math.round(score * 1000) / 1000 }));
}

export type PeopleSearchHit = {
  userId: string;
  displayName: string;
  username: string | null;
  avatarUrl: string | null;
  countryCode: string | null;
  countryName: string | null;
  events7d: number;
  affinityCreators: number;
};

/** Search real profiles by name / username / uuid (excludes seeds + harness). */
export async function searchPeople(
  query: string,
  limit = 20
): Promise<PeopleSearchHit[]> {
  const q = String(query || '').trim();
  const lim = Math.min(Math.max(limit, 1), 40);
  if (!q) {
    // Default: most active *real* users (7d engagement). Scan a wider eng pool
    // then filter seeds — otherwise top-N engagers are almost all seed owners.
    const { rows } = await pool.query<{
      user_id: string;
      display_name: string | null;
      username: string | null;
      avatar_url: string | null;
      country_code: string | null;
      country_name: string | null;
      events7d: string;
      affinity_creators: string;
    }>(
      `
      with eng as (
        select entity_id, count(*)::int as n
        from public.entity_engagement_events
        where occurred_at > now() - interval '7 days'
        group by entity_id
      )
      select
        p.user_id::text,
        p.display_name,
        p.username,
        p.avatar_url,
        p.country_code,
        p.country_name,
        coalesce(e.n, 0)::text as events7d,
        coalesce((
          select count(*)::int from public.recsys_user_creator_affinity a
          where a.entity_id = p.user_id
        ), 0)::text as affinity_creators
      from public.profiles p
      join eng e on e.entity_id = p.user_id
      where ${REAL_USER_SQL}
      order by e.n desc
      limit $1
      `,
      [lim]
    );
    return rows.map((r) => ({
      userId: r.user_id,
      displayName: r.display_name || r.username || 'User',
      username: r.username,
      avatarUrl: r.avatar_url,
      countryCode: r.country_code,
      countryName: r.country_name,
      events7d: Number(r.events7d) || 0,
      affinityCreators: Number(r.affinity_creators) || 0,
    }));
  }

  if (isUuid(q)) {
    const { rows } = await pool.query<{
      user_id: string;
      display_name: string | null;
      username: string | null;
      avatar_url: string | null;
      country_code: string | null;
      country_name: string | null;
      email: string | null;
      bio: string | null;
    }>(
      `
      select p.user_id::text, p.display_name, p.username, p.avatar_url,
             p.country_code, p.country_name, p.email, p.bio
      from public.profiles p
      where p.user_id = $1::uuid
        and ${REAL_USER_SQL}
      limit 1
      `,
      [q]
    );
    if (!rows[0]) return [];
    const r = rows[0];
    return [
      {
        userId: r.user_id,
        displayName: r.display_name || r.username || 'User',
        username: r.username,
        avatarUrl: r.avatar_url,
        countryCode: r.country_code,
        countryName: r.country_name,
        events7d: 0,
        affinityCreators: 0,
      },
    ];
  }

  const like = `%${q.replace(/[%_]/g, '')}%`;
  const { rows } = await pool.query<{
    user_id: string;
    display_name: string | null;
    username: string | null;
    avatar_url: string | null;
    country_code: string | null;
    country_name: string | null;
    events7d: string;
    affinity_creators: string;
  }>(
    `
    select
      p.user_id::text,
      p.display_name,
      p.username,
      p.avatar_url,
      p.country_code,
      p.country_name,
      coalesce((
        select count(*)::int from public.entity_engagement_events e
        where e.entity_id = p.user_id and e.occurred_at > now() - interval '7 days'
      ), 0)::text as events7d,
      coalesce((
        select count(*)::int from public.recsys_user_creator_affinity a
        where a.entity_id = p.user_id
      ), 0)::text as affinity_creators
    from public.profiles p
    where ${REAL_USER_SQL}
      and (
        p.display_name ilike $1
        or p.username ilike $1
        or p.email ilike $1
      )
    order by 7 desc nulls last, p.display_name asc nulls last
    limit $2
    `,
    [like, lim]
  );
  return rows.map((r) => ({
    userId: r.user_id,
    displayName: r.display_name || r.username || 'User',
    username: r.username,
    avatarUrl: r.avatar_url,
    countryCode: r.country_code,
    countryName: r.country_name,
    events7d: Number(r.events7d) || 0,
    affinityCreators: Number(r.affinity_creators) || 0,
  }));
}

type MmLanePost = {
  postId: string;
  title: string;
  bodyPreview: string;
  thumbUrl: string | null;
  mediaType: string | null;
  authorName: string | null;
  authorUsername: string | null;
  hits: number;
  surfaces: string[];
  sources: string[];
  captionClone: boolean;
};

/**
 * Visual “lane” for Ops: posts most often tagged mm_ann (or cold_prior_mm_ann)
 * in this user’s recent recommendation_decisions — with live thumbs + titles.
 */
export async function loadMultimodalLaneForUser(
  entityId: string,
  opts?: { hours?: number; limit?: number; decisionLimit?: number }
): Promise<{
  windowHours: number;
  decisionRows: number;
  mmTaggedItems: number;
  /** Latest Voyage query text logged on decisions (after personalization fix). */
  annQuery: string | null;
  uniqueAuthors: number;
  captionCloneGroups: number;
  posts: MmLanePost[];
}> {
  const hours = Math.min(Math.max(opts?.hours ?? 48, 1), 168);
  const limit = Math.min(Math.max(opts?.limit ?? 32, 1), 48);
  const decisionLimit = Math.min(Math.max(opts?.decisionLimit ?? 80, 10), 200);
  const empty = {
    windowHours: hours,
    decisionRows: 0,
    mmTaggedItems: 0,
    annQuery: null as string | null,
    uniqueAuthors: 0,
    captionCloneGroups: 0,
    posts: [] as MmLanePost[],
  };
  if (!isUuid(entityId)) return empty;

  const { rows } = await pool.query<{
    surface: string;
    sources: unknown;
    meta: unknown;
    created_at: Date;
  }>(
    `
    select surface, sources, meta, created_at
    from public.recommendation_decisions
    where entity_id = $1::uuid
      and created_at > now() - ($2::int * interval '1 hour')
    order by created_at desc nulls last
    limit $3
    `,
    [entityId, hours, decisionLimit]
  );

  let annQuery: string | null = null;
  for (const row of rows) {
    const meta = row.meta as { featureHits?: { annQuery?: string } } | null;
    const q = meta?.featureHits?.annQuery;
    if (typeof q === 'string' && q.trim()) {
      annQuery = q.trim();
      break;
    }
  }

  type Agg = {
    hits: number;
    surfaces: Set<string>;
    sourceTags: Set<string>;
  };
  const agg = new Map<string, Agg>();
  let mmTaggedItems = 0;

  for (const row of rows) {
    const list = Array.isArray(row.sources) ? row.sources : [];
    for (const raw of list) {
      const item = raw as { id?: string; sources?: string[] };
      const id = String(item?.id || '').trim();
      if (!isUuid(id)) continue;
      const tags = Array.isArray(item.sources) ? item.sources.map(String) : [];
      const isMm = tags.some(
        (t) => t === 'mm_ann' || t === 'cold_prior_mm_ann'
      );
      if (!isMm) continue;
      mmTaggedItems += 1;
      let cur = agg.get(id);
      if (!cur) {
        cur = { hits: 0, surfaces: new Set(), sourceTags: new Set() };
        agg.set(id, cur);
      }
      cur.hits += 1;
      if (row.surface) cur.surfaces.add(row.surface);
      for (const t of tags) cur.sourceTags.add(t);
    }
  }

  const ranked = [...agg.entries()]
    .sort((a, b) => b[1].hits - a[1].hits)
    .slice(0, limit);
  if (!ranked.length) {
    return {
      ...empty,
      decisionRows: rows.length,
      mmTaggedItems,
      annQuery,
    };
  }

  const ids = ranked.map(([id]) => id);
  const { rows: posts } = await pool.query<{
    id: string;
    title: string | null;
    body: string | null;
    thumb_url: string | null;
    thumb_path: string | null;
    media_path: string | null;
    media_url: string | null;
    media_type: string | null;
    author_name: string | null;
    author_username: string | null;
  }>(
    `
    select p.id::text, p.title, p.body, p.thumb_url, p.thumb_path, p.media_path, p.media_url, p.media_type,
           pr.display_name as author_name, pr.username as author_username
    from public.posts p
    left join public.profiles pr on pr.user_id = p.author_id
    where p.id = any($1::uuid[])
    `,
    [ids]
  );
  const byId = new Map(posts.map((p) => [p.id, p]));

  const captionKey = (title: string, body: string) =>
    `${title} ${body}`
      .toLowerCase()
      .replace(/#[\w\u0600-\u06ff]+/g, ' ')
      .replace(/\s+/g, ' ')
      .trim()
      .slice(0, 48);

  const out: MmLanePost[] = [];
  const authorSet = new Set<string>();
  const captionCounts = new Map<string, number>();
  for (const [id, a] of ranked) {
    const p = byId.get(id);
    let thumbUrl: string | null = null;
    if (p) {
      try {
        thumbUrl =
          (await freshenThumbUrlString(
            p.thumb_url,
            p.thumb_path,
            p.media_path || p.media_url
          )) ||
          (p.thumb_url && /^https?:\/\//i.test(p.thumb_url) ? p.thumb_url : null);
      } catch {
        thumbUrl =
          p.thumb_url && /^https?:\/\//i.test(p.thumb_url) ? p.thumb_url : null;
      }
    }
    const title = String(p?.title || '').trim() || '(untitled)';
    const bodyPreview = String(p?.body || '')
      .replace(/__\w+__\|?/g, ' ')
      .replace(/\s+/g, ' ')
      .trim()
      .slice(0, 120);
    const ck = captionKey(title, bodyPreview);
    if (ck.length >= 8) captionCounts.set(ck, (captionCounts.get(ck) || 0) + 1);
    const authorKey = p?.author_username || p?.author_name || '';
    if (authorKey) authorSet.add(authorKey.toLowerCase());
    out.push({
      postId: id,
      title,
      bodyPreview,
      thumbUrl,
      mediaType: p?.media_type ?? null,
      authorName: p?.author_name ?? null,
      authorUsername: p?.author_username ?? null,
      hits: a.hits,
      surfaces: [...a.surfaces].sort(),
      sources: [...a.sourceTags].sort(),
      captionClone: false,
    });
  }
  for (const post of out) {
    const ck = captionKey(post.title, post.bodyPreview);
    post.captionClone = ck.length >= 8 && (captionCounts.get(ck) || 0) > 1;
  }
  const captionCloneGroups = [...captionCounts.values()].filter((n) => n > 1).length;

  return {
    windowHours: hours,
    decisionRows: rows.length,
    mmTaggedItems,
    annQuery,
    uniqueAuthors: authorSet.size,
    captionCloneGroups,
    posts: out,
  };
}

const LIKES_REPORT_POSITIVE = [
  'EngagementLiked',
  'EngagementSaved',
  'EngagementWatchComplete',
  'EngagementScrollDwell',
  'EngagementShared',
  'EngagementCommented',
  'EngagementHubVideoOpened',
] as const;

const LIKES_REPORT_WEIGHT: Record<string, number> = {
  EngagementLiked: 4,
  EngagementSaved: 5,
  EngagementWatchComplete: 3,
  EngagementScrollDwell: 1.2,
  EngagementShared: 4.5,
  EngagementCommented: 3.5,
  EngagementHubVideoOpened: 2,
};

function cleanSnippet(title: string | null, body: string | null): string {
  return `${title || ''} ${body || ''}`
    .replace(/__\w+__\|?/g, ' ')
    .replace(/#[\w\u0600-\u06ff]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
}

function humanList(items: string[], max = 4): string {
  const list = items.map((s) => s.trim()).filter(Boolean).slice(0, max);
  if (!list.length) return '';
  if (list.length === 1) return list[0]!;
  if (list.length === 2) return `${list[0]} and ${list[1]}`;
  return `${list.slice(0, -1).join(', ')}, and ${list[list.length - 1]}`;
}

/** Lightweight theme tags from titles/snippets for prose (not model inference). */
function themeFromText(text: string): string[] {
  const t = text.toLowerCase();
  const themes: Array<[string, RegExp]> = [
    ['cooking and recipes', /\b(pancake|recipe|cook|baking|food|kitchen|meal|homemade)\b/],
    ['gaming and desks/setups', /\b(gaming|gamer|desk|ultradesk|pc setup|monitor|keyboard)\b/],
    ['cars and builds', /\b(car|carro|auto|project|engine|drift|toyota|bmw)\b/],
    ['DIY and makers', /\b(diy|homemade|build|craft|maker|workshop)\b/],
    ['comedy and laughs', /\b(funny|comedy|joke|lol|😂|🙃)\b/],
    ['sports', /\b(nba|soccer|football|match|athlete|sport)\b/],
    ['music and dance', /\b(music|song|dance|dj|concert)\b/],
    ['travel', /\b(travel|trip|tour|hotel|flight)\b/],
    ['tech and gadgets', /\b(tech|gadget|iphone|android|ai|software)\b/],
  ];
  return themes.filter(([, re]) => re.test(t)).map(([name]) => name);
}

function formatLabel(media: string): string {
  const m = media.toLowerCase();
  if (m === 'spark' || m === 'reel') return 'short Sparks / reels';
  if (m === 'video') return 'videos';
  if (m === 'image' || m === 'photo') return 'image posts';
  if (!m || m === 'none') return '';
  return m;
}

function hubLabel(hub: string): string {
  const h = hub.toLowerCase().trim();
  if (!h || h === 'none' || h === 'null' || h === 'undefined') return '';
  if (h === 'social') return 'general social clips';
  if (h === 'daily') return 'daily life';
  return h.replace(/_/g, ' ');
}

function buildNaturalLikesProse(args: {
  days: number;
  displayName: string | null;
  positiveEvents: number;
  uniquePosts: number;
  uniqueCreators: number;
  topPosts: Array<{
    title: string;
    snippet: string;
    authorLabel: string;
    score: number;
    byType: Record<string, number>;
  }>;
  topCreators: Array<{ label: string; score: number; events: number }>;
  topHubs: Array<[string, number]>;
  topMedia: Array<[string, number]>;
  topTypes: Array<[string, number]>;
  topCountries: Array<[string, number]>;
}): { text: string; summaryLine: string } {
  const who = args.displayName?.trim() || 'This user';
  const watchedish = args.topPosts.filter(
    (p) =>
      (p.byType.EngagementWatchComplete || 0) > 0 ||
      (p.byType.EngagementScrollDwell || 0) > 0 ||
      (p.byType.EngagementLiked || 0) > 0 ||
      (p.byType.EngagementSaved || 0) > 0
  );
  const examples = (watchedish.length ? watchedish : args.topPosts)
    .slice(0, 5)
    .map((p) => {
      const title = p.title.replace(/\s+/g, ' ').trim().slice(0, 70);
      return title && title !== '(untitled)' ? `“${title}”` : null;
    })
    .filter((x): x is string => !!x);

  const themeCounts = new Map<string, number>();
  for (const p of args.topPosts) {
    for (const th of themeFromText(`${p.title} ${p.snippet}`)) {
      themeCounts.set(th, (themeCounts.get(th) || 0) + p.score);
    }
  }
  const themes = [...themeCounts.entries()]
    .sort((a, b) => b[1] - a[1])
    .map(([name]) => name)
    .slice(0, 4);

  const formats = args.topMedia
    .map(([m]) => formatLabel(m))
    .filter(Boolean)
    .slice(0, 3);
  const hubs = args.topHubs
    .map(([h]) => hubLabel(h))
    .filter(Boolean)
    .slice(0, 4);
  const countries = args.topCountries
    .map(([c]) => c.toUpperCase())
    .filter((c) => c && c !== 'ZZ' && c !== 'XX')
    .slice(0, 4);
  const creators = args.topCreators.slice(0, 4).map((c) => c.label);

  const likes = args.topTypes.find(([t]) => t === 'EngagementLiked')?.[1] || 0;
  const completes =
    args.topTypes.find(([t]) => t === 'EngagementWatchComplete')?.[1] || 0;
  const dwells =
    args.topTypes.find(([t]) => t === 'EngagementScrollDwell')?.[1] || 0;
  const saves = args.topTypes.find(([t]) => t === 'EngagementSaved')?.[1] || 0;

  const paras: string[] = [];

  paras.push(
    `${who} has ${args.positiveEvents} positive engagements across ${args.uniquePosts} posts and ${args.uniqueCreators} creators in the last ${args.days} days` +
      (formats.length ? `, mostly ${humanList(formats)}` : '') +
      '.'
  );

  if (themes.length && examples.length) {
    paras.push(
      `They like to watch ${humanList(themes)}. Concrete examples from their history include ${humanList(examples, 4)}.`
    );
  } else if (examples.length) {
    paras.push(
      `They like to watch clips such as ${humanList(examples, 5)}.`
    );
  } else {
    paras.push(
      'Their engagement is real, but post titles are too sparse to name clear themes yet.'
    );
  }

  if (creators.length) {
    paras.push(
      `Creators they come back to include ${humanList(creators)}.`
    );
  }

  const flavor: string[] = [];
  if (hubs.length) flavor.push(`hub signals lean toward ${humanList(hubs)}`);
  if (countries.length) {
    flavor.push(`geo tags on engaged posts include ${humanList(countries)}`);
  }
  if (flavor.length) {
    paras.push(`${flavor.join('; ')}.`);
  }

  const actions: string[] = [];
  if (completes) actions.push(`finished ${completes} watches`);
  if (likes) actions.push(`liked ${likes} times`);
  if (saves) actions.push(`saved ${saves} posts`);
  if (dwells) actions.push(`lingered on ${dwells} clips`);
  if (actions.length) {
    paras.push(`In this window they ${humanList(actions)}.`);
  }

  paras.push(
    'This write-up is grounded only in what they watched, liked, saved, shared, or commented on — not multimodal discovery suggestions.'
  );

  const summaryLine =
    themes.length && examples.length
      ? `${who} likes to watch ${humanList(themes)} — e.g. ${humanList(examples, 3)}.`
      : examples.length
        ? `${who} likes to watch ${humanList(examples, 4)}.`
        : `${who}: ${args.positiveEvents} positive engagements on ${args.uniquePosts} posts (${args.days}d).`;

  return { text: paras.join('\n\n'), summaryLine };
}

/**
 * Human-analysis report: what this user **actually** engaged with
 * (watches / likes / saves / …) — not multimodal discovery suggestions.
 */
export async function buildActualLikesReport(
  entityId: string,
  opts?: { days?: number; topPosts?: number; topCreators?: number }
): Promise<{
  windowDays: number;
  positiveEvents: number;
  uniquePosts: number;
  uniqueCreators: number;
  text: string;
  summaryLine: string;
  method?: string;
  clusterCount?: number;
  embeddedPosts?: number;
  model?: string | null;
}> {
  const days = Math.min(Math.max(opts?.days ?? 30, 7), 90);
  const topPostsN = Math.min(Math.max(opts?.topPosts ?? 15, 5), 30);
  const topCreatorsN = Math.min(Math.max(opts?.topCreators ?? 10, 3), 20);
  const empty = {
    windowDays: days,
    positiveEvents: 0,
    uniquePosts: 0,
    uniqueCreators: 0,
    text: `No positive engagement in the last ${days} days.`,
    summaryLine: 'Insufficient engagement to describe tastes.',
    method: 'none',
  };
  if (!isUuid(entityId)) return empty;

  const [nameRes, { rows }] = await Promise.all([
    pool.query<{ display_name: string | null; username: string | null }>(
      `
      select display_name, username
      from public.profiles
      where user_id = $1::uuid
      limit 1
      `,
      [entityId]
    ),
    pool.query<{
      content_id: string;
      event_type: string;
      n: string;
      title: string | null;
      body: string | null;
      hub_slug: string | null;
      media_type: string | null;
      country_code: string | null;
      author_id: string | null;
      author_name: string | null;
      author_username: string | null;
    }>(
      `
      select
        e.content_id::text,
        e.event_type,
        count(*)::text as n,
        max(p.title) as title,
        max(left(coalesce(p.body, ''), 200)) as body,
        -- posts.hub_slug may be absent on older DBs; events carry hub_slug at ingest.
        max(lower(coalesce(nullif(trim(e.hub_slug), ''), ''))) as hub_slug,
        max(lower(coalesce(nullif(trim(e.media_type), ''), nullif(trim(p.media_type), ''), ''))) as media_type,
        max(lower(coalesce(nullif(trim(e.country_code), ''), ''))) as country_code,
        max(p.author_id::text) as author_id,
        max(pr.display_name) as author_name,
        max(pr.username) as author_username
      from public.entity_engagement_events e
      join public.posts p on p.id = e.content_id
      left join public.profiles pr on pr.user_id = p.author_id
      where e.entity_id = $1::uuid
        and e.occurred_at > now() - ($2::int * interval '1 day')
        and e.event_type = any($3::text[])
        and e.content_id is not null
        and p.visibility = 'public'
      group by e.content_id, e.event_type
      `,
      [entityId, days, [...LIKES_REPORT_POSITIVE]]
    ),
  ]);

  if (!rows.length) return empty;
  const displayName =
    nameRes.rows[0]?.display_name?.trim() ||
    nameRes.rows[0]?.username?.trim() ||
    null;

  type PostAgg = {
    id: string;
    score: number;
    events: number;
    title: string;
    snippet: string;
    hub: string;
    media: string;
    authorId: string | null;
    authorLabel: string;
    byType: Record<string, number>;
  };
  const byPost = new Map<string, PostAgg>();
  const byCreator = new Map<
    string,
    { label: string; score: number; events: number }
  >();
  const byHub = new Map<string, number>();
  const byMedia = new Map<string, number>();
  const byCountry = new Map<string, number>();
  const byType = new Map<string, number>();
  let positiveEvents = 0;

  for (const r of rows) {
    const n = Number(r.n) || 0;
    if (n <= 0) continue;
    const w = (LIKES_REPORT_WEIGHT[r.event_type] ?? 1) * n;
    positiveEvents += n;
    byType.set(r.event_type, (byType.get(r.event_type) || 0) + n);

    let p = byPost.get(r.content_id);
    if (!p) {
      const snippet = cleanSnippet(r.title, r.body);
      p = {
        id: r.content_id,
        score: 0,
        events: 0,
        title: String(r.title || '').trim() || '(untitled)',
        snippet: snippet.slice(0, 140),
        hub: (r.hub_slug || '').trim(),
        media: (r.media_type || '').trim(),
        authorId: r.author_id,
        authorLabel:
          (r.author_username && `@${r.author_username}`) ||
          r.author_name ||
          'unknown',
        byType: {},
      };
      byPost.set(r.content_id, p);
    }
    p.score += w;
    p.events += n;
    p.byType[r.event_type] = (p.byType[r.event_type] || 0) + n;

    if (r.author_id) {
      const c = byCreator.get(r.author_id) || {
        label:
          (r.author_username && `@${r.author_username}`) ||
          r.author_name ||
          r.author_id.slice(0, 8),
        score: 0,
        events: 0,
      };
      c.score += w;
      c.events += n;
      byCreator.set(r.author_id, c);
    }
    const hub = (r.hub_slug || '').trim();
    if (hub && hub !== 'none') {
      byHub.set(hub, (byHub.get(hub) || 0) + w);
    }
    const media = (r.media_type || '').trim();
    if (media && media !== 'none') {
      byMedia.set(media, (byMedia.get(media) || 0) + w);
    }
    const cc = (r.country_code || '').trim();
    if (cc) {
      byCountry.set(cc, (byCountry.get(cc) || 0) + w);
    }
  }

  const topPosts = [...byPost.values()]
    .sort((a, b) => b.score - a.score)
    .slice(0, topPostsN);
  const topCreators = [...byCreator.entries()]
    .map(([id, v]) => ({ id, ...v }))
    .sort((a, b) => b.score - a.score)
    .slice(0, topCreatorsN);
  const topHubs = [...byHub.entries()]
    .sort((a, b) => b[1] - a[1])
    .slice(0, 8);
  const topMedia = [...byMedia.entries()]
    .sort((a, b) => b[1] - a[1])
    .slice(0, 6);
  const topTypes = [...byType.entries()]
    .sort((a, b) => b[1] - a[1])
    .slice(0, 8);
  const topCountries = [...byCountry.entries()]
    .sort((a, b) => b[1] - a[1])
    .slice(0, 6);

  // Prefer Voyage clusters + SpaceXAI brief when available.
  try {
    const strong = await buildStrongLikesBrief(entityId, {
      days,
      displayName,
    });
    if (strong?.text) {
      return {
        windowDays: days,
        positiveEvents,
        uniquePosts: byPost.size,
        uniqueCreators: byCreator.size,
        text: strong.text,
        summaryLine: strong.summaryLine,
        method: strong.method,
        clusterCount: strong.clusterCount,
        embeddedPosts: strong.embeddedPosts,
        model: strong.model,
      };
    }
  } catch (err: any) {
    console.warn('[mind-people] strong likes brief failed', err?.message ?? err);
  }

  const prose = buildNaturalLikesProse({
    days,
    displayName,
    positiveEvents,
    uniquePosts: byPost.size,
    uniqueCreators: byCreator.size,
    topPosts,
    topCreators,
    topHubs,
    topMedia,
    topTypes,
    topCountries,
  });

  return {
    windowDays: days,
    positiveEvents,
    uniquePosts: byPost.size,
    uniqueCreators: byCreator.size,
    text: prose.text,
    summaryLine: prose.summaryLine,
    method: 'heuristic',
  };
}

/** Full Ops dossier — everything MIND knows about one real user. */
export async function getUserDossier(userId: string): Promise<Record<string, unknown> | null> {
  const id = String(userId || '').trim();
  if (!isUuid(id)) return null;

  const profileQ = pool.query<{
    user_id: string;
    display_name: string | null;
    username: string | null;
    email: string | null;
    avatar_url: string | null;
    country_code: string | null;
    country_name: string | null;
    city_name: string | null;
    bio: string | null;
    birthdate: string | null;
    is_verified: boolean | null;
    is_private: boolean | null;
    account_status: string | null;
    created_at: Date | null;
    last_seen: Date | null;
  }>(
    `
    select user_id::text, display_name, username, email, avatar_url,
           country_code, country_name, city_name, bio, birthdate::text,
           is_verified, is_private, account_status, created_at, last_seen
    from public.profiles
    where user_id = $1::uuid
    limit 1
    `,
    [id]
  );

  const personalityQ = pool.query<{
    events_counted: string | null;
    model_version: string | null;
    feature_version: string | null;
    updated_at: Date | null;
    window_end: Date | null;
    country_affinity: unknown;
    hub_affinity: unknown;
    creator_affinity: unknown;
    media_affinity: unknown;
    traits: unknown;
  }>(
    `
    select events_counted::text, model_version, feature_version, updated_at, window_end,
           country_affinity, hub_affinity, creator_affinity, media_affinity, traits
    from public.entity_personality
    where entity_id = $1::uuid
    limit 1
    `,
    [id]
  );

  const affinityQ = pool.query<{
    creator_id: string;
    score: string;
    positive_events: string;
    negative_events: string;
    last_event_at: Date | null;
    display_name: string | null;
    username: string | null;
  }>(
    `
    select a.creator_id::text, a.score::text, a.positive_events::text, a.negative_events::text,
           a.last_event_at, p.display_name, p.username
    from public.recsys_user_creator_affinity a
    left join public.profiles p on p.user_id = a.creator_id
    where a.entity_id = $1::uuid
    order by a.score desc nulls last
    limit 40
    `,
    [id]
  );

  const eventsQ = pool.query<{
    event_type: string;
    n: string;
  }>(
    `
    select event_type, count(*)::text as n
    from public.entity_engagement_events
    where entity_id = $1::uuid
      and occurred_at > now() - interval '7 days'
    group by event_type
    order by count(*) desc
    limit 30
    `,
    [id]
  );

  const recentQ = pool.query<{
    event_type: string;
    content_id: string | null;
    hub_slug: string | null;
    country_code: string | null;
    media_type: string | null;
    is_spark: boolean | null;
    surface: string | null;
    occurred_at: Date;
  }>(
    `
    select event_type, content_id::text, hub_slug, country_code, media_type,
           is_spark, surface, occurred_at
    from public.entity_engagement_events
    where entity_id = $1::uuid
    order by occurred_at desc nulls last
    limit 40
    `,
    [id]
  );

  const deliveryQ = pool.query<{
    surface: string;
    n: string;
  }>(
    `
    select surface, count(*)::text as n
    from public.feed_video_delivery
    where user_id = $1::uuid
    group by surface
    order by count(*) desc
    `,
    [id]
  );

  const decisionsQ = pool.query<{
    surface: string;
    policy_version: string | null;
    served_count: string | null;
    latency_ms: string | null;
    meta: unknown;
    created_at: Date;
  }>(
    `
    select surface, policy_version, served_count::text, latency_ms::text, meta, created_at
    from public.recommendation_decisions
    where entity_id = $1::uuid
    order by created_at desc nulls last
    limit 15
    `,
    [id]
  );

  const neighborsQ = pool.query<{
    neighbor_id: string;
    distance: string;
    display_name: string | null;
    username: string | null;
  }>(
    `
    select n.neighbor_id::text, n.distance::text, p.display_name, p.username
    from public.entity_neighbors n
    left join public.profiles p on p.user_id = n.neighbor_id
    where n.entity_id = $1::uuid
    order by n.distance asc nulls last
    limit 12
    `,
    [id]
  );

  const followingQ = pool.query<{ n: string }>(
    `
    select count(*)::text as n from public.user_follows
    where follower_id = $1::uuid
    `,
    [id]
  ).catch(() => ({ rows: [{ n: '0' }] as { n: string }[] }));

  const followersQ = pool.query<{ n: string }>(
    `
    select count(*)::text as n from public.user_follows
    where following_id = $1::uuid
    `,
    [id]
  ).catch(() => ({ rows: [{ n: '0' }] as { n: string }[] }));

  const postsQ = pool.query<{ n: string; sparks: string; videos: string }>(
    `
    select
      count(*)::text as n,
      count(*) filter (where media_type = 'reel')::text as sparks,
      count(*) filter (where media_type = 'video')::text as videos
    from public.posts
    where author_id = $1::uuid
    `,
    [id]
  ).catch(() => ({ rows: [{ n: '0', sparks: '0', videos: '0' }] }));

  const [
    profileRes,
    personalityRes,
    affinityRes,
    eventsRes,
    recentRes,
    deliveryRes,
    decisionsRes,
    neighborsRes,
    followingRes,
    followersRes,
    postsRes,
    bubbles,
    multimodalLane,
    actualLikesReport,
  ] = await Promise.all([
    profileQ,
    personalityQ,
    affinityQ,
    eventsQ,
    recentQ,
    deliveryQ,
    decisionsQ,
    neighborsQ,
    followingQ,
    followersQ,
    postsQ,
    loadInterestBubbles(id),
    loadMultimodalLaneForUser(id, { hours: 48, limit: 32 }),
    buildActualLikesReport(id, { days: 30 }),
  ]);

  const profile = profileRes.rows[0];
  if (!profile) return null;
  // Never serve pipeline seed / harness accounts as “real user” dossiers.
  if (isSeedOrHarnessProfile({ email: profile.email, bio: profile.bio })) {
    return null;
  }

  const personality = personalityRes.rows[0] || null;

  const hubTop = bubbles
    ? topMap(bubbles.hubs, 16)
    : topMap(
        (personality?.hub_affinity as Record<string, number>) || null,
        16
      );
  const countryTop = bubbles
    ? topMap(bubbles.countries, 12)
    : topMap(
        (personality?.country_affinity as Record<string, number>) || null,
        12
      );
  const mediaTop = bubbles
    ? topMap(bubbles.media, 10)
    : topMap(
        (personality?.media_affinity as Record<string, number>) || null,
        10
      );

  const annHitsRecent = decisionsRes.rows
    .map((d) => {
      const meta = d.meta as {
        featureHits?: { annHits?: number; mmAnnHits?: number; topicHits?: number };
      } | null;
      return {
        at: d.created_at,
        surface: d.surface,
        annHits: meta?.featureHits?.annHits ?? null,
        mmAnnHits: meta?.featureHits?.mmAnnHits ?? null,
        topicHits: meta?.featureHits?.topicHits ?? null,
        served: Number(d.served_count) || 0,
        latencyMs: Number(d.latency_ms) || 0,
        policy: d.policy_version,
      };
    })
    .slice(0, 15);

  return {
    profile: {
      userId: profile.user_id,
      displayName: profile.display_name || profile.username || 'User',
      username: profile.username,
      email: profile.email,
      avatarUrl: profile.avatar_url,
      countryCode: profile.country_code,
      countryName: profile.country_name,
      cityName: profile.city_name,
      bio: profile.bio,
      birthdate: profile.birthdate,
      isVerified: !!profile.is_verified,
      isPrivate: !!profile.is_private,
      accountStatus: profile.account_status,
      createdAt: profile.created_at,
      lastSeen: profile.last_seen,
    },
    social: {
      following: Number(followingRes.rows[0]?.n) || 0,
      followers: Number(followersRes.rows[0]?.n) || 0,
      posts: Number(postsRes.rows[0]?.n) || 0,
      sparks: Number(postsRes.rows[0]?.sparks) || 0,
      videos: Number(postsRes.rows[0]?.videos) || 0,
    },
    interests: {
      hubs: hubTop,
      countries: countryTop,
      media: mediaTop,
      eventsCounted:
        bubbles?.eventsCounted ?? (Number(personality?.events_counted) || 0),
      modelVersion: personality?.model_version ?? null,
      featureVersion: personality?.feature_version ?? null,
      personalityUpdatedAt: personality?.updated_at ?? null,
      hasFeatureVector: !!(bubbles?.featureVector && bubbles.featureVector.length > 0),
      featureVectorDims: bubbles?.featureVector?.length ?? 0,
      traits: personality?.traits ?? null,
    },
    creatorAffinity: affinityRes.rows.map((r) => ({
      creatorId: r.creator_id,
      name: r.display_name || r.username || r.creator_id.slice(0, 8),
      username: r.username,
      score: Number(r.score) || 0,
      positives: Number(r.positive_events) || 0,
      negatives: Number(r.negative_events) || 0,
      lastEventAt: r.last_event_at,
    })),
    engagement7d: eventsRes.rows.map((r) => ({
      type: r.event_type,
      count: Number(r.n) || 0,
    })),
    recentEvents: recentRes.rows.map((r) => ({
      type: r.event_type,
      contentId: r.content_id,
      hubSlug: r.hub_slug,
      countryCode: r.country_code,
      mediaType: r.media_type,
      isSpark: r.is_spark,
      surface: r.surface,
      at: r.occurred_at,
    })),
    deliveriesBySurface: deliveryRes.rows.map((r) => ({
      surface: r.surface,
      count: Number(r.n) || 0,
    })),
    recentDecisions: annHitsRecent,
    /** Visual Sparks/Home mm_ann cluster — thumbs + titles for Ops eyeballing. */
    multimodalLane,
    /** Human-analysis text: what they actually watched/liked (not mm discovery). */
    actualLikesReport,
    neighbors: neighborsRes.rows.map((r) => ({
      neighborId: r.neighbor_id,
      name: r.display_name || r.username || r.neighbor_id.slice(0, 8),
      username: r.username,
      distance: Number(r.distance) || 0,
    })),
    summary: {
      coldStart: (bubbles?.eventsCounted ?? 0) < 25,
      knownInterestSignals:
        hubTop.length +
        countryTop.length +
        affinityRes.rows.length +
        (Number(eventsRes.rows.reduce((s, r) => s + (Number(r.n) || 0), 0)) || 0),
    },
  };
}
