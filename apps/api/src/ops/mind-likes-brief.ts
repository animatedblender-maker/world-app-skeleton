/**
 * Strong “what they actually like” brief:
 * 1) Cluster posts they engaged with via Voyage title/body embeddings
 * 2) Ask SpaceXAI (xAI Grok) for a grounded natural-language analyst write-up
 *
 * Fail-open: caller keeps the heuristic prose if this returns null.
 */
import { pool } from '../db.js';

const POSITIVE = [
  'EngagementLiked',
  'EngagementSaved',
  'EngagementWatchComplete',
  'EngagementScrollDwell',
  'EngagementShared',
  'EngagementCommented',
  'EngagementHubVideoOpened',
] as const;

const WEIGHT: Record<string, number> = {
  EngagementLiked: 4,
  EngagementSaved: 5,
  EngagementWatchComplete: 3,
  EngagementScrollDwell: 1.2,
  EngagementShared: 4.5,
  EngagementCommented: 3.5,
  EngagementHubVideoOpened: 2,
};

function isUuid(s: string): boolean {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(
    s
  );
}

function xaiKey(): string | null {
  return process.env.XAI_API_KEY?.trim() || null;
}

function briefModel(): string {
  return process.env.MIND_LIKES_BRIEF_MODEL?.trim() || 'grok-4.5';
}

/**
 * Grok briefs cost Console credits. Default OFF — Voyage clusters only.
 * Set MIND_LIKES_BRIEF_LLM=1 to enable paid SpaceXAI prose.
 */
function llmBriefEnabled(): boolean {
  const v = process.env.MIND_LIKES_BRIEF_LLM?.trim().toLowerCase();
  return v === '1' || v === 'true' || v === 'yes' || v === 'on';
}

function parseVector(raw: unknown): number[] | null {
  if (Array.isArray(raw)) {
    const v = raw.map((x) => Number(x));
    return v.every((n) => Number.isFinite(n)) ? v : null;
  }
  if (typeof raw === 'string') {
    const s = raw.trim().replace(/^\[/, '').replace(/\]$/, '');
    if (!s) return null;
    const v = s.split(',').map((x) => Number(x.trim()));
    return v.every((n) => Number.isFinite(n)) ? v : null;
  }
  return null;
}

function cosine(a: number[], b: number[]): number {
  let dot = 0;
  let na = 0;
  let nb = 0;
  const n = Math.min(a.length, b.length);
  for (let i = 0; i < n; i++) {
    const x = a[i]!;
    const y = b[i]!;
    dot += x * y;
    na += x * x;
    nb += y * y;
  }
  const d = Math.sqrt(na) * Math.sqrt(nb);
  return d > 1e-12 ? dot / d : 0;
}

type EngagedPost = {
  id: string;
  title: string;
  snippet: string;
  author: string;
  media: string;
  hub: string;
  score: number;
  events: number;
  embedding: number[] | null;
};

function kmeans(
  points: number[][],
  k: number,
  iters = 12
): { labels: number[]; centroids: number[][] } {
  const n = points.length;
  const dim = points[0]?.length || 0;
  const kk = Math.max(1, Math.min(k, n));
  if (!n || !dim) return { labels: [], centroids: [] };

  // Init: spread picks
  const centroids: number[][] = [];
  const step = Math.max(1, Math.floor(n / kk));
  for (let i = 0; i < kk; i++) {
    centroids.push([...points[Math.min(n - 1, i * step)]!]);
  }

  const labels = new Array(n).fill(0);
  for (let iter = 0; iter < iters; iter++) {
    for (let i = 0; i < n; i++) {
      let best = 0;
      let bestSim = -2;
      for (let c = 0; c < kk; c++) {
        const sim = cosine(points[i]!, centroids[c]!);
        if (sim > bestSim) {
          bestSim = sim;
          best = c;
        }
      }
      labels[i] = best;
    }
    const sums = Array.from({ length: kk }, () => new Array(dim).fill(0));
    const counts = new Array(kk).fill(0);
    for (let i = 0; i < n; i++) {
      const c = labels[i]!;
      counts[c] += 1;
      const p = points[i]!;
      for (let d = 0; d < dim; d++) sums[c]![d] += p[d]!;
    }
    for (let c = 0; c < kk; c++) {
      if (counts[c] === 0) continue;
      for (let d = 0; d < dim; d++) {
        centroids[c]![d] = sums[c]![d]! / counts[c];
      }
    }
  }
  return { labels, centroids };
}

async function loadEngagedPosts(
  entityId: string,
  days: number
): Promise<EngagedPost[]> {
  const { rows } = await pool.query<{
    content_id: string;
    event_type: string;
    n: string;
    title: string | null;
    body: string | null;
    hub_slug: string | null;
    media_type: string | null;
    author_name: string | null;
    author_username: string | null;
    embedding: unknown;
  }>(
    `
    select
      e.content_id::text,
      e.event_type,
      count(*)::text as n,
      max(p.title) as title,
      max(left(coalesce(p.body, ''), 220)) as body,
      max(lower(coalesce(nullif(trim(e.hub_slug), ''), ''))) as hub_slug,
      max(lower(coalesce(nullif(trim(e.media_type), ''), nullif(trim(p.media_type), ''), ''))) as media_type,
      max(pr.display_name) as author_name,
      max(pr.username) as author_username,
      (array_agg(emb.embedding::text) filter (where emb.embedding is not null))[1] as embedding
    from public.entity_engagement_events e
    join public.posts p on p.id = e.content_id
    left join public.profiles pr on pr.user_id = p.author_id
    left join public.mind_content_embeddings emb on emb.post_id = p.id
    where e.entity_id = $1::uuid
      and e.occurred_at > now() - ($2::int * interval '1 day')
      and e.event_type = any($3::text[])
      and e.content_id is not null
      and p.visibility = 'public'
    group by e.content_id, e.event_type
    `,
    [entityId, days, [...POSITIVE]]
  );

  const byId = new Map<string, EngagedPost>();
  for (const r of rows) {
    const n = Number(r.n) || 0;
    if (n <= 0) continue;
    const w = (WEIGHT[r.event_type] ?? 1) * n;
    let p = byId.get(r.content_id);
    if (!p) {
      const title = String(r.title || '').trim() || '(untitled)';
      const snippet = `${title} ${r.body || ''}`
        .replace(/__\w+__\|?/g, ' ')
        .replace(/#[\w\u0600-\u06ff]+/g, ' ')
        .replace(/\s+/g, ' ')
        .trim()
        .slice(0, 160);
      p = {
        id: r.content_id,
        title,
        snippet,
        author:
          (r.author_username && `@${r.author_username}`) ||
          r.author_name ||
          'unknown',
        media: (r.media_type || '').trim(),
        hub: (r.hub_slug || '').trim(),
        score: 0,
        events: 0,
        embedding: parseVector(r.embedding),
      };
      byId.set(r.content_id, p);
    }
    p.score += w;
    p.events += n;
    if (!p.embedding) p.embedding = parseVector(r.embedding);
  }
  return [...byId.values()].sort((a, b) => b.score - a.score);
}

type ClusterEvidence = {
  id: number;
  size: number;
  weight: number;
  examples: string[];
  creators: string[];
  hubs: string[];
  medias: string[];
};

function buildClusters(posts: EngagedPost[], maxClusters = 5): ClusterEvidence[] {
  const withEmb = posts.filter((p) => p.embedding && p.embedding.length >= 32);
  if (withEmb.length < 3) {
    // Single bag from top posts when embeddings are sparse.
    const top = posts.slice(0, 12);
    return [
      {
        id: 0,
        size: top.length,
        weight: top.reduce((s, p) => s + p.score, 0),
        examples: top.map((p) => `“${p.title.slice(0, 70)}” (${p.author})`),
        creators: [...new Set(top.map((p) => p.author))].slice(0, 6),
        hubs: [...new Set(top.map((p) => p.hub).filter((h) => h && h !== 'none'))].slice(
          0,
          6
        ),
        medias: [...new Set(top.map((p) => p.media).filter(Boolean))].slice(0, 4),
      },
    ];
  }

  const k = Math.min(
    maxClusters,
    Math.max(2, Math.round(Math.sqrt(withEmb.length / 2)))
  );
  const { labels } = kmeans(
    withEmb.map((p) => p.embedding!),
    k
  );

  const buckets = new Map<number, EngagedPost[]>();
  for (let i = 0; i < withEmb.length; i++) {
    const c = labels[i] ?? 0;
    const list = buckets.get(c) || [];
    list.push(withEmb[i]!);
    buckets.set(c, list);
  }

  return [...buckets.entries()]
    .map(([id, list]) => {
      const sorted = [...list].sort((a, b) => b.score - a.score);
      return {
        id,
        size: sorted.length,
        weight: sorted.reduce((s, p) => s + p.score, 0),
        examples: sorted
          .slice(0, 5)
          .map((p) => `“${p.title.slice(0, 70)}” (${p.author})`),
        creators: [...new Set(sorted.map((p) => p.author))].slice(0, 5),
        hubs: [
          ...new Set(sorted.map((p) => p.hub).filter((h) => h && h !== 'none')),
        ].slice(0, 5),
        medias: [...new Set(sorted.map((p) => p.media).filter(Boolean))].slice(
          0,
          4
        ),
      };
    })
    .sort((a, b) => b.weight - a.weight);
}

async function callGrokBrief(args: {
  displayName: string;
  days: number;
  positiveEvents: number;
  uniquePosts: number;
  uniqueCreators: number;
  clusters: ClusterEvidence[];
  topCreators: string[];
}): Promise<string | null> {
  const key = xaiKey();
  if (!key) return null;

  const clusterBlock = args.clusters
    .map(
      (c, i) =>
        `Cluster ${i + 1} (n=${c.size}, weight=${Math.round(c.weight)}):\n` +
        `  examples: ${c.examples.join('; ')}\n` +
        `  creators: ${c.creators.join(', ') || '—'}\n` +
        `  hubs: ${c.hubs.join(', ') || '—'}\n` +
        `  formats: ${c.medias.join(', ') || '—'}`
    )
    .join('\n\n');

  const system = `You are a product analyst writing an internal taste brief for Matterya Ops.
Write clear natural-language paragraphs about what this user likes to WATCH / engage with.
Rules:
- Ground every claim in the evidence clusters and examples. Cite example titles in quotes.
- Do not invent posts, creators, or topics that are not supported by the evidence.
- Prefer concrete themes (cooking DIY, gaming desks, cars, comedy, etc.) over vague words like "social" or "content".
- Ignore empty hubs named "none".
- 3–6 short paragraphs. No bullet lists. No markdown headings.
- End with one sentence on confidence (high/medium/low) based on evidence richness.`;

  const user = `Viewer: ${args.displayName}
Window: last ${args.days} days
Stats: ${args.positiveEvents} positive engagements · ${args.uniquePosts} posts · ${args.uniqueCreators} creators
Creators they return to: ${args.topCreators.join(', ') || 'unknown'}

Evidence clusters (Voyage title/body neighborhoods of posts they actually engaged with):
${clusterBlock}

Write the brief now.`;

  try {
    const ctrl = new AbortController();
    const t = setTimeout(() => ctrl.abort(), 45_000);
    const res = await fetch('https://api.x.ai/v1/chat/completions', {
      method: 'POST',
      signal: ctrl.signal,
      headers: {
        Authorization: `Bearer ${key}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        model: briefModel(),
        temperature: 0.35,
        max_tokens: 900,
        messages: [
          { role: 'system', content: system },
          { role: 'user', content: user },
        ],
      }),
    });
    clearTimeout(t);
    if (!res.ok) {
      const body = await res.text().catch(() => '');
      console.warn('[mind-likes-brief] xAI', res.status, body.slice(0, 240));
      return null;
    }
    const json = (await res.json()) as {
      choices?: Array<{ message?: { content?: string } }>;
    };
    const text = String(json.choices?.[0]?.message?.content || '').trim();
    return text || null;
  } catch (err: any) {
    console.warn('[mind-likes-brief] xAI failed', err?.message ?? err);
    return null;
  }
}

export type StrongLikesBrief = {
  text: string;
  summaryLine: string;
  method: 'clusters+llm' | 'clusters-only';
  clusterCount: number;
  embeddedPosts: number;
  model: string | null;
};

/** Strong brief or null (caller should keep heuristic). */
export async function buildStrongLikesBrief(
  entityId: string,
  opts?: { days?: number; displayName?: string | null }
): Promise<StrongLikesBrief | null> {
  if (!isUuid(entityId)) return null;
  const days = Math.min(Math.max(opts?.days ?? 30, 7), 90);
  const posts = await loadEngagedPosts(entityId, days);
  if (posts.length < 3) return null;

  const clusters = buildClusters(posts.slice(0, 80), 5);
  const embeddedPosts = posts.filter((p) => p.embedding).length;
  const topCreators = [
    ...new Map(
      posts.map((p) => [p.author, p.score] as const)
    ).entries(),
  ]
    .sort((a, b) => b[1] - a[1])
    .slice(0, 6)
    .map(([label]) => label);

  const displayName = opts?.displayName?.trim() || 'This user';
  const positiveEvents = posts.reduce((s, p) => s + p.events, 0);

  // Paid path — opt-in only (MIND_LIKES_BRIEF_LLM=1).
  if (llmBriefEnabled() && xaiKey()) {
    const llm = await callGrokBrief({
      displayName,
      days,
      positiveEvents,
      uniquePosts: posts.length,
      uniqueCreators: new Set(posts.map((p) => p.author)).size,
      clusters,
      topCreators,
    });
    if (llm) {
      const first =
        llm.split(/\n\n+/)[0]?.replace(/\s+/g, ' ').trim() || llm.slice(0, 220);
      return {
        text: llm,
        summaryLine: first.slice(0, 280),
        method: 'clusters+llm',
        clusterCount: clusters.length,
        embeddedPosts,
        model: briefModel(),
      };
    }
  }

  // Default: free Voyage cluster prose (no Grok spend).
  const lines = clusters.map((c, i) => {
    const examples = c.examples.slice(0, 3).join('; ') || 'related clips';
    const creators = c.creators.slice(0, 3).join(', ') || 'mixed creators';
    return (
      `They like to watch a cluster of ${c.size} similar posts — for example ${examples}. ` +
      `Creators in this neighborhood include ${creators}.`
    );
  });
  const text =
    `${displayName} shows ${clusters.length} distinct “likes to watch” neighborhoods over the last ${days} days ` +
    `(${embeddedPosts} of ${posts.length} engaged posts had Voyage title/body embeddings).\n\n` +
    lines.join('\n\n') +
    `\n\nThis report uses engagement + Voyage clusters only (no LLM spend). ` +
    `Set MIND_LIKES_BRIEF_LLM=1 on the API to enable optional SpaceXAI prose.`;

  return {
    text,
    summaryLine: `${displayName} likes to watch ${clusters.length} distinct content neighborhoods (${posts.length} engaged posts, ${days}d).`,
    method: 'clusters-only',
    clusterCount: clusters.length,
    embeddedPosts,
    model: null,
  };
}
