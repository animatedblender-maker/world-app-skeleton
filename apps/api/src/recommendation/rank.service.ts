/**
 * Server-side recommendation ranker (scale path).
 *
 * Planes:
 *  - Events: entity_engagement_events (+ Kafka matterya.engagement)
 *  - Features: entity_personality, recsys_user_creator_affinity, recsys_item_stats
 *  - KNN: entity_neighbors (cosine on feature_vector) + interest bubbles
 *  - Rank: multi-source score + bubble soft-filter + diversity re-rank
 *  - Log: recommendation_decisions (warehouse fact)
 *
 * Not a toy client shuffle — this is the serving contract clients call as we scale.
 */
import { randomUUID } from 'node:crypto';
import { pool } from '../db.js';
import {
  bubbleMatchScore,
  loadInterestBubbles,
  loadNeighborEngagementBoosts,
  rebuildNeighborsForEntity,
  upsertPersonalityFeatureVector,
} from './knn.service.js';
import { mmrPick } from './social-score.js';
import { loadMediaFeaturesForPosts } from './mind-media.js';
import { annCandidates, mindEmbeddingsEnabled } from './mind-embeddings.js';
import {
  mindMultimodalEnabled,
  multimodalAnnCandidates,
} from './mind-multimodal.js';
import { loadInterestControls } from './mind-interest-controls.js';
import {
  loadSessionFeatures,
  sessionMatchScore,
} from './mind-session.js';
import { loadCreatorOpportunity } from './mind-opportunity.js';
import {
  emptyFeatures,
  loadRankerWeights,
  mindTrainedRankerEnabled,
  trainedScore,
  type RankerFeatures,
} from './mind-trained-ranker.js';
import {
  hubsExampleAgeBoost,
  hubsExpectedWatchTimeScore,
  type HubsItemStats,
} from './hubs-youtube-dnn.js';

export type RankSurface =
  | 'home_for_you'
  | 'home_following'
  | 'sparks'
  | 'hubs_for_you'
  | 'explore';

export type RankRequest = {
  entityId: string;
  surface: RankSurface | string;
  candidateIds: string[];
  sessionId?: string | null;
  followingIds?: string[];
  limit?: number;
};

export type RankedItem = {
  id: string;
  score: number;
  sources: string[];
};

export type RankResponse = {
  requestId: string;
  policyVersion: string;
  surface: string;
  items: RankedItem[];
  latencyMs: number;
  featureHits: {
    affinityCreators: number;
    itemStats: number;
    personality: boolean;
    transcriptReady?: number;
    topicHits?: number;
    annHits?: number;
    /** MIND-015 light: viewer had <25 interest events. */
    coldStart?: boolean;
    /** Items that received an explicit cold-start prior boost. */
    coldStartHits?: number;
    sessionHits?: number;
    opportunityHits?: number;
    trainedRanker?: boolean;
    controlMutes?: number;
  };
};

/** Phase 3b: cold-start + session + opportunity + optional logistic. */
const POLICY_VERSION = mindTrainedRankerEnabled()
  ? 'server.v6-logistic'
  : 'server.v6-adaptive';

/** Interest events below this → cold-start prior blend (country/hub/popular/ANN). */
export const COLD_START_EVENT_THRESHOLD = 25;

/** Short-lived rank cache — same candidate set within ~20s reuses work (feed soft-rerank). */
const RANK_CACHE_TTL_MS = 20_000;
const rankCache = new Map<
  string,
  { at: number; response: RankResponse }
>();

function rankCacheKey(input: RankRequest): string {
  const ids = (input.candidateIds ?? []).slice(0, 120).join(',');
  return `${input.entityId}|${input.surface}|${input.limit ?? 48}|${ids}`;
}

const POSITIVE_TYPES = new Set([
  'EngagementLiked',
  'EngagementSaved',
  'EngagementWatchComplete',
  'EngagementScrollDwell',
  'EngagementShared',
  'EngagementCommented',
  'EngagementHubVideoOpened',
  'EngagementPersonFollowed',
]);

const NEGATIVE_TYPES = new Set([
  'EngagementScrollSkip',
  'EngagementHide',
  'EngagementNotInterested',
  'EngagementUnliked',
  'EngagementUnsaved',
  'EngagementPersonUnfollowed',
]);

function isUuid(s: string): boolean {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(
    s
  );
}

/**
 * Rank candidate post IDs for a user + surface.
 * Unknown IDs are kept at the end with low score (client may mix non-UUID hub seeds).
 */
export async function rankCandidates(input: RankRequest): Promise<RankResponse> {
  const started = Date.now();
  const requestId = randomUUID();
  const entityId = String(input.entityId ?? '').trim();
  const surface = String(input.surface ?? 'home_for_you').slice(0, 40);
  const limit = Math.min(Math.max(Number(input.limit) || 48, 1), 200);
  const sessionId = input.sessionId ? String(input.sessionId).slice(0, 128) : null;

  const rawIds = Array.isArray(input.candidateIds)
    ? input.candidateIds.map((id) => String(id).trim()).filter(Boolean)
    : [];
  // Dedupe preserve order
  const seen = new Set<string>();
  const candidateIds: string[] = [];
  for (const id of rawIds) {
    if (seen.has(id)) continue;
    seen.add(id);
    candidateIds.push(id);
    if (candidateIds.length >= 500) break;
  }

  if (!entityId || candidateIds.length === 0) {
    return {
      requestId,
      policyVersion: POLICY_VERSION,
      surface,
      items: candidateIds.slice(0, limit).map((id) => ({
        id,
        score: 0,
        sources: ['passthrough'],
      })),
      latencyMs: Date.now() - started,
      featureHits: {
        affinityCreators: 0,
        itemStats: 0,
        personality: false,
        transcriptReady: 0,
        topicHits: 0,
        annHits: 0,
        coldStart: true,
        coldStartHits: 0,
        sessionHits: 0,
        opportunityHits: 0,
        trainedRanker: mindTrainedRankerEnabled(),
        controlMutes: 0,
      },
    };
  }

  // Cache hit — IG-class: soft re-rank must be sub-50ms when candidates unchanged.
  const ck = rankCacheKey({
    entityId,
    surface,
    candidateIds,
    sessionId,
    followingIds: input.followingIds,
    limit,
  });
  const cached = rankCache.get(ck);
  if (cached && Date.now() - cached.at < RANK_CACHE_TTL_MS) {
    return {
      ...cached.response,
      requestId,
      latencyMs: Date.now() - started,
    };
  }

  const following = new Set(
    (input.followingIds ?? []).map((x) => String(x).trim()).filter(Boolean)
  );
  const uuidCandidates = candidateIds.filter(isUuid);

  // Parallel feature reads (affinity + KNN bubbles + neighbor collab + media §7 + profile country)
  const publicSurface =
    surface === 'home_for_you' ||
    surface === 'hubs_for_you' ||
    surface === 'sparks' ||
    surface === 'explore' ||
    surface === 'home_following';
  const hubsYoutubeDnn = surface === 'hubs_for_you' || surface.includes('hubs');
  const [
    affinityMap,
    itemStatsDetailed,
    postMeta,
    hidden,
    bubbles,
    neighborBoosts,
    mediaFeatures,
    viewerCountry,
    controls,
    sessionFeatures,
  ] = await Promise.all([
    loadCreatorAffinity(entityId),
    loadItemStatsDetailed(uuidCandidates),
    loadPostMeta(uuidCandidates),
    loadHiddenContent(entityId),
    loadInterestBubbles(entityId),
    loadNeighborEngagementBoosts(entityId),
    publicSurface
      ? loadMediaFeaturesForPosts(uuidCandidates)
      : Promise.resolve(
          new Map<
            string,
            { topics: string[]; transcriptReady: boolean; language: string | null }
          >()
        ),
    loadViewerCountry(entityId),
    loadInterestControls(entityId),
    loadSessionFeatures(entityId, sessionId),
  ]);
  // Home/Sparks keep quality_score prior; hubs_for_you uses expected-watch-time below.
  const itemStats = new Map<string, number>();
  for (const [id, st] of itemStatsDetailed) itemStats.set(id, st.quality_score);

  const mutedCreatorSet = new Set(controls.mutedCreators);
  const mutedHubSet = new Set(controls.mutedHubs);
  const boostedTopicSet = new Set(controls.boostedTopics);

  // Phase 2b text ANN (Home/Hubs) + Phase 4.v2 Sparks multimodal thumb ANN.
  // Never blocks ranking hard; missing embed = UNKNOWN.
  let annIdSet = new Set<string>();
  let mmAnnIdSet = new Set<string>();
  // Weak hub-only queries (e.g. just "social") collapse every viewer into the same
  // viral-hashtag multimodal cluster. Blend hubs + media + country + recent likes.
  const hubKeys = topAffinityKeys(bubbles?.hubs, 6);
  const mediaKeys = topAffinityKeys(bubbles?.media, 4);
  const countryKeys = topAffinityKeys(bubbles?.countries, 3);
  const boostKeys = [...boostedTopicSet].slice(0, 4);
  const recentSnippets = await loadRecentInterestSnippets(entityId, 6);
  const annQueryText = buildAnnQueryText({
    boostKeys,
    hubKeys,
    mediaKeys,
    countryKeys,
    recentSnippets,
    surface,
  });

  // Sparks surface: multimodal ANN. Home: text ANN + multimodal (Sparks + images).
  const wantMm =
    mindMultimodalEnabled() &&
    (surface === 'sparks' || surface === 'home_for_you' || surface === 'explore');
  if (wantMm) {
    try {
      const mmIds = await multimodalAnnCandidates({
        queryText: annQueryText,
        limit: surface === 'sparks' ? 32 : 20,
        excludeIds: [],
      });
      mmAnnIdSet = new Set(mmIds);
      const missing = mmIds.filter((id) => !postMeta.has(id) && isUuid(id));
      if (missing.length) {
        const extraMeta = await loadPostMeta(missing);
        for (const [k, v] of extraMeta) postMeta.set(k, v);
      }
    } catch {
      /* ignore */
    }
  }
  if (publicSurface && surface !== 'sparks' && mindEmbeddingsEnabled()) {
    try {
      const annIds = await annCandidates({
        queryText: annQueryText,
        limit: 24,
        excludeIds: [],
      });
      annIdSet = new Set(annIds);
      const missing = annIds.filter((id) => !postMeta.has(id) && isUuid(id));
      if (missing.length) {
        const extraMeta = await loadPostMeta(missing);
        for (const [k, v] of extraMeta) postMeta.set(k, v);
      }
    } catch {
      /* ignore */
    }
  }

  const scorePool = [...new Set([...candidateIds, ...annIdSet, ...mmAnnIdSet])];
  const authorIdsForOpp = [
    ...new Set(
      [...scorePool]
        .map((id) => postMeta.get(id)?.authorId)
        .filter((x): x is string => !!x)
    ),
  ];
  const opportunityMap = publicSurface
    ? await loadCreatorOpportunity(authorIdsForOpp)
    : new Map<string, number>();
  const useTrained = mindTrainedRankerEnabled();
  const rankerWeights = useTrained ? loadRankerWeights() : null;

  type Scored = {
    id: string;
    score: number;
    sources: string[];
    authorId: string | null;
  };

  const scored: Scored[] = [];
  const coldStart =
    !bubbles || bubbles.eventsCounted < COLD_START_EVENT_THRESHOLD;
  let transcriptReadyHits = 0;
  let topicHitCount = 0;
  let annHitCount = 0;
  let mmAnnHitCount = 0;
  let coldStartHits = 0;
  let sessionHits = 0;
  let opportunityHits = 0;
  let controlMutes = 0;
  for (const id of scorePool) {
    if (hidden.has(id)) continue;

    const meta = postMeta.get(id);
    const authorId = meta?.authorId ?? null;
    const hubSlug = (meta?.hubSlug ?? '').trim().toLowerCase();

    // MIND-019 explicit mutes — hard skip (user agency).
    if (authorId && mutedCreatorSet.has(authorId)) {
      controlMutes += 1;
      continue;
    }
    if (hubSlug && mutedHubSet.has(hubSlug)) {
      controlMutes += 1;
      continue;
    }

    const sources: string[] = [];
    let score = 0.01;
    let gotColdPrior = false;
    const feat: RankerFeatures = emptyFeatures();
    if (coldStart) feat.coldStart = 1;

    // Chrono preference — flatten personalization toward recency.
    const chronoMul = controls.chronoPreferred ? 0.35 : 1;

    // Following relationship
    if (authorId && following.has(authorId)) {
      score += 3.0 * chronoMul;
      sources.push('following');
      feat.following = 1;
    }

    // Personalized creator affinity (sparse for cold-start users — still apply when present)
    if (authorId && affinityMap.has(authorId)) {
      const a = affinityMap.get(authorId)!;
      const weight = coldStart ? 1.4 : 2.2;
      const contrib = Math.max(-2, Math.min(4, a * weight)) * chronoMul;
      score += contrib;
      sources.push('affinity');
      feat.affinity = Math.min(1, Math.abs(a));
    }

    // Global item quality (cold start / social proof) — heavier when cold.
    // hubs_for_you: YouTube DNN expected-watch-time (not CTR/quality alone).
    const stDetailed = itemStatsDetailed.get(id);
    const st = itemStats.get(id);
    if (hubsYoutubeDnn) {
      const ewt = hubsExpectedWatchTimeScore(stDetailed);
      if (ewt !== 0 || stDetailed) {
        const weight = coldStart ? 2.1 : 2.6;
        score += Math.max(-2.0, Math.min(5.5, ewt * weight));
        sources.push(coldStart ? 'cold_prior_ewt' : 'expected_watch_time');
        feat.itemStats = Math.min(1, Math.abs(ewt));
        if (coldStart) gotColdPrior = true;
      }
    } else if (st) {
      const weight = coldStart ? 1.55 : 1.15;
      score += Math.max(-1.5, Math.min(3.6, st * weight));
      sources.push(coldStart ? 'cold_prior_quality' : 'item_stats');
      feat.itemStats = Math.min(1, Math.abs(st));
      if (coldStart) gotColdPrior = true;
    }

    // Freshness from feed_at — cold users lean newer editorial inventory.
    // hubs_for_you: example-age prior exp(-age_h/240) so new LongForm can surface.
    if (meta?.createdAt) {
      const ageH = (Date.now() - meta.createdAt.getTime()) / 3_600_000;
      if (hubsYoutubeDnn) {
        const ageBoost = hubsExampleAgeBoost(ageH);
        score += ageBoost * (coldStart ? 2.4 : 1.85) * (controls.chronoPreferred ? 1.35 : 1);
        sources.push('example_age');
        feat.fresh = ageBoost;
        if (coldStart && ageH < 168) gotColdPrior = true;
      } else if (ageH < 24) {
        const freshBoost = (coldStart ? 1.8 : 1.2) - ageH / 24;
        score += controls.chronoPreferred ? freshBoost * 2.2 : freshBoost;
        sources.push(coldStart ? 'cold_prior_fresh' : 'fresh');
        feat.fresh = 1;
        if (coldStart) gotColdPrior = true;
      } else if (ageH < 168) {
        score += coldStart ? 0.55 : 0.3;
        feat.fresh = 0.4;
        if (coldStart) {
          sources.push('cold_prior_fresh');
          gotColdPrior = true;
        }
      }
    }

    // Interest bubbles — warm: soft boost/demote. Cold: country/hub priors only (no outside demote).
    const bubble = bubbleMatchScore(bubbles, {
      authorId,
      countryCode: meta?.countryCode,
      hubSlug: meta?.hubSlug,
      mediaType: meta?.mediaType,
      isSpark: meta?.isSpark,
    });
    if (!coldStart) {
      score += bubble.score * 2.4 * chronoMul;
      feat.bubble = bubble.score;
      if (bubble.inBubble && bubble.reasons[0] !== 'cold_start') {
        sources.push('bubble');
      } else if (!bubble.inBubble) {
        score -= 1.15; // exploration still possible after demote
        sources.push('outside_bubble');
      }
    } else {
      // MIND-015 light: profile country + any sparse hub keys as soft priors.
      const postCc = (meta?.countryCode ?? '').trim().toLowerCase();
      if (viewerCountry && postCc && postCc === viewerCountry) {
        score += 1.1;
        sources.push('cold_prior_country');
        gotColdPrior = true;
      }
      if (hubSlug && bubbles?.hubs.has(hubSlug)) {
        score += 0.85;
        sources.push('cold_prior_hub');
        gotColdPrior = true;
      } else if (
        bubble.reasons.includes('country_bubble') ||
        bubble.reasons.includes('hub_bubble')
      ) {
        score += bubble.score * 1.2;
        sources.push('cold_prior_bubble');
        gotColdPrior = true;
      }
      sources.push('cold_start');
    }

    // KNN collaborative: content / creators neighbors liked (skip hard rely when cold)
    const knnContent = neighborBoosts.content.get(id);
    if (knnContent && !coldStart) {
      score += Math.min(2.5, knnContent * 0.85) * chronoMul;
      sources.push('knn');
      feat.knn = Math.min(1, knnContent);
    } else if (authorId && neighborBoosts.creators.has(authorId) && !coldStart) {
      score +=
        Math.min(1.8, (neighborBoosts.creators.get(authorId) ?? 0) * 0.55) * chronoMul;
      sources.push('knn_creator');
      feat.knn = 0.5;
    }

    // MIND §7 Phase 2a — soft topic boost from transcript features (Public only).
    const media = mediaFeatures.get(id);
    if (media?.transcriptReady) transcriptReadyHits += 1;
    if (media && media.topics.length > 0) {
      let overlap = 0;
      for (const t of media.topics) {
        if (bubbles?.hubs.has(t) || boostedTopicSet.has(t.toLowerCase())) overlap += 1;
      }
      if (overlap > 0) {
        const boost = Math.min(1.2, overlap * 0.45) * chronoMul;
        score += boost + (boostedTopicSet.size ? 0.35 : 0);
        sources.push('media_topic');
        topicHitCount += 1;
        feat.mediaTopic = Math.min(1, overlap / 3);
      }
    }
    if (hubSlug && boostedTopicSet.has(hubSlug)) {
      score += 0.9 * chronoMul;
      sources.push('media_topic');
      feat.mediaTopic = Math.max(feat.mediaTopic, 0.7);
    }

    // Phase 2b — soft ANN boost; Phase 3a cold-start leans harder on ANN exploration.
    if (annIdSet.has(id)) {
      score += (coldStart ? 1.85 : 1.35) * chronoMul;
      sources.push(coldStart ? 'cold_prior_ann' : 'ann');
      annHitCount += 1;
      feat.ann = 1;
      if (coldStart) gotColdPrior = true;
    }
    // Phase 4.v2 — Sparks multimodal thumb ANN (visual + caption).
    if (mmAnnIdSet.has(id)) {
      score += (coldStart ? 2.1 : 1.65) * chronoMul;
      sources.push(coldStart ? 'cold_prior_mm_ann' : 'mm_ann');
      mmAnnHitCount += 1;
      feat.ann = 1;
      if (coldStart) gotColdPrior = true;
    }

    // MIND-017 session soft blend
    const sess = sessionMatchScore(sessionFeatures, {
      authorId,
      countryCode: meta?.countryCode,
      hubSlug: meta?.hubSlug,
      mediaType: meta?.mediaType,
      isSpark: meta?.isSpark,
    });
    if (sess.hit) {
      score += sess.score * 1.6 * chronoMul;
      sources.push('session');
      sessionHits += 1;
      feat.session = sess.score;
    }

    // MIND-018 creator opportunity
    if (authorId && opportunityMap.has(authorId)) {
      const opp = opportunityMap.get(authorId)!;
      score += Math.min(1.1, opp * 1.0);
      sources.push('opportunity');
      opportunityHits += 1;
      feat.opportunity = opp;
    }

    // MIND-016 optional logistic blend (replaces raw score scale when enabled)
    if (useTrained && rankerWeights) {
      const ts = trainedScore(feat, rankerWeights);
      score = score * 0.35 + ts * 0.65;
      sources.push('trained');
    }

    // Surface policy tweaks
    if (surface === 'home_following') {
      if (!(authorId && following.has(authorId))) {
        score -= 10; // hard soft-block non-follows
      } else {
        score += 1;
      }
    }
    if (surface === 'sparks') {
      if (meta?.isSpark === false) score -= 2.5;
      else if (meta?.isSpark === true) {
        score += 0.6;
        sources.push('surface_fit');
      }
    }
    if (hubsYoutubeDnn && meta?.isSpark) {
      // Sparks must not leak into Hubs LongForm pool.
      score -= 1.5;
    }
    if (hubsYoutubeDnn && authorId && following.has(authorId)) {
      // followingIds passed from hubs for-you (same as Home).
      sources.push('hubs_following');
    }

    if (sources.length === 0) sources.push('explore');
    if (gotColdPrior) coldStartHits += 1;

    scored.push({ id, score, sources, authorId });
  }

  // Sort by score, then MMR diversity (creator window + exclusive-family gap).
  scored.sort((a, b) => b.score - a.score);
  const byId = new Map(scored.map((s) => [s.id, s]));
  const picked = mmrPick(
    scored.map((s) => ({
      id: s.id,
      score: s.score,
      authorId: s.authorId,
    })),
    {
      limit,
      lambda: 0.74,
      maxSameCreator: surface === 'sparks' ? 1 : 2,
      creatorWindow: 8,
      exclusiveFamilies: ['tiktok', 'image', 'tiktok_image'],
      exclusiveEveryN: surface === 'home_for_you' ? 4 : 3,
    }
  )
    .map((p) => byId.get(p.id))
    .filter((s): s is (typeof scored)[number] => !!s);

  const latencyMs = Date.now() - started;

  const featureHits = {
    affinityCreators: affinityMap.size,
    itemStats: itemStats.size,
    personality: !!bubbles && bubbles.eventsCounted > 0,
    transcriptReady: transcriptReadyHits,
    topicHits: topicHitCount,
    annHits: annHitCount,
    mmAnnHits: mmAnnHitCount,
    coldStart,
    coldStartHits,
    sessionHits,
    opportunityHits,
    trainedRanker: useTrained,
    controlMutes,
    /** What Voyage actually searched — Ops /mind lane uses this to explain clones. */
    annQuery: annQueryText.slice(0, 180),
  };

  // Fire-and-forget warehouse log + optional affinity refresh
  void logDecision({
    requestId,
    entityId,
    surface,
    sessionId,
    candidateCount: candidateIds.length,
    items: picked,
    latencyMs,
    featureHits,
  }).catch(() => {});

  // Keep personality warm while traffic is live
  if (Math.random() < 0.15) {
    void refreshUserFeatures(entityId).catch(() => {});
  }

  const response: RankResponse = {
    requestId,
    policyVersion: POLICY_VERSION,
    surface,
    items: picked.map((p) => ({
      id: p.id,
      score: Math.round(p.score * 1000) / 1000,
      sources: p.sources,
    })),
    latencyMs,
    featureHits,
  };

  rankCache.set(ck, { at: Date.now(), response });
  // Bound memory
  if (rankCache.size > 500) {
    const first = rankCache.keys().next().value;
    if (first) rankCache.delete(first);
  }

  return response;
}

/** Profile country for cold-start geographic prior (MIND-015 light). */
async function loadViewerCountry(entityId: string): Promise<string | null> {
  if (!isUuid(entityId)) return null;
  try {
    const { rows } = await pool.query<{ country_code: string | null }>(
      `
      select lower(nullif(trim(country_code), '')) as country_code
      from public.profiles
      where user_id = $1::uuid
      limit 1
      `,
      [entityId]
    );
    return rows[0]?.country_code ?? null;
  } catch {
    return null;
  }
}

async function loadCreatorAffinity(entityId: string): Promise<Map<string, number>> {
  const map = new Map<string, number>();
  try {
    const { rows } = await pool.query<{ creator_id: string; score: number }>(
      `
      select creator_id::text, score
      from public.recsys_user_creator_affinity
      where entity_id = $1::uuid
      order by score desc
      limit 400
      `,
      [entityId]
    );
    for (const r of rows) map.set(r.creator_id, Number(r.score) || 0);
  } catch {
    // table may not exist until migration
  }

  // Fallback: derive from recent engagement if affinity empty
  if (map.size === 0) {
    try {
      const { rows } = await pool.query<{ author_id: string; s: number }>(
        `
        select author_id::text, sum(strength)::real as s
        from public.entity_engagement_events
        where entity_id = $1::uuid
          and author_id is not null
          and occurred_at > now() - interval '30 days'
        group by author_id
        order by s desc
        limit 200
        `,
        [entityId]
      );
      for (const r of rows) {
        if (r.author_id) map.set(r.author_id, Number(r.s) || 0);
      }
    } catch {
      /* ignore */
    }
  }
  return map;
}

/**
 * Full recsys_item_stats row for YouTube DNN expected-watch-time ranking.
 * Columns: impressions, dwells, likes, hides, not_interested, watch_complete, quality_score.
 * Home/Sparks still use quality_score derived from this map.
 */
async function loadItemStatsDetailed(
  ids: string[]
): Promise<Map<string, HubsItemStats>> {
  const map = new Map<string, HubsItemStats>();
  if (!ids.length) return map;
  try {
    const { rows } = await pool.query<{
      content_id: string;
      impressions: string | number;
      dwells: string | number;
      likes: string | number;
      hides: string | number;
      not_interested: string | number;
      watch_complete: string | number;
      quality_score: number;
    }>(
      `
      select content_id::text,
             impressions, dwells, likes, hides, not_interested,
             watch_complete, quality_score
      from public.recsys_item_stats
      where content_id = any($1::uuid[])
      `,
      [ids]
    );
    for (const r of rows) {
      map.set(r.content_id, {
        impressions: Number(r.impressions) || 0,
        dwells: Number(r.dwells) || 0,
        likes: Number(r.likes) || 0,
        hides: Number(r.hides) || 0,
        not_interested: Number(r.not_interested) || 0,
        watch_complete: Number(r.watch_complete) || 0,
        quality_score: Number(r.quality_score) || 0,
      });
    }
  } catch {
    /* ignore */
  }
  return map;
}

async function loadPostMeta(
  ids: string[]
): Promise<
  Map<
    string,
    {
      authorId: string | null;
      createdAt: Date | null;
      isSpark: boolean;
      countryCode: string | null;
      hubSlug: string | null;
      mediaType: string | null;
    }
  >
> {
  const map = new Map<
    string,
    {
      authorId: string | null;
      createdAt: Date | null;
      isSpark: boolean;
      countryCode: string | null;
      hubSlug: string | null;
      mediaType: string | null;
    }
  >();
  if (!ids.length) return map;
  try {
    const { rows } = await pool.query<{
      id: string;
      author_id: string | null;
      created_at: Date;
      updated_at: Date | null;
      is_reel: boolean | null;
      media_type: string | null;
      country_code: string | null;
      hub_slug: string | null;
    }>(
      `
      select id::text, author_id::text, created_at, updated_at, is_reel, media_type,
             country_code, hub_slug
      from public.posts
      where id = any($1::uuid[])
      `,
      [ids]
    );
    for (const r of rows) {
      const created = r.created_at ? new Date(r.created_at) : null;
      const updated = r.updated_at ? new Date(r.updated_at) : null;
      // Freshness uses feed_at so R2-synced updates score as recent.
      const feedAt =
        created && updated
          ? created > updated
            ? created
            : updated
          : updated ?? created;
      const mt = (r.media_type ?? '').toLowerCase();
      map.set(r.id, {
        authorId: r.author_id,
        createdAt: feedAt,
        isSpark: !!(r.is_reel || mt === 'reel' || mt === 'spark'),
        countryCode: r.country_code,
        hubSlug: r.hub_slug,
        mediaType: r.media_type,
      });
    }
  } catch {
    // hub_slug may be missing pre-migration — retry without it.
    try {
      const { rows } = await pool.query<{
        id: string;
        author_id: string | null;
        created_at: Date;
        updated_at: Date | null;
        is_reel: boolean | null;
        media_type: string | null;
        country_code: string | null;
      }>(
        `
        select id::text, author_id::text, created_at, updated_at, is_reel, media_type, country_code
        from public.posts
        where id = any($1::uuid[])
        `,
        [ids]
      );
      for (const r of rows) {
        const created = r.created_at ? new Date(r.created_at) : null;
        const updated = r.updated_at ? new Date(r.updated_at) : null;
        const feedAt =
          created && updated
            ? created > updated
              ? created
              : updated
            : updated ?? created;
        const mt = (r.media_type ?? '').toLowerCase();
        map.set(r.id, {
          authorId: r.author_id,
          createdAt: feedAt,
          isSpark: !!(r.is_reel || mt === 'reel' || mt === 'spark'),
          countryCode: r.country_code,
          hubSlug: null,
          mediaType: r.media_type,
        });
      }
    } catch {
      /* ignore */
    }
  }
  return map;
}

async function loadHiddenContent(entityId: string): Promise<Set<string>> {
  const set = new Set<string>();
  try {
    const { rows } = await pool.query<{ content_id: string }>(
      `
      select content_id::text
      from public.entity_engagement_events
      where entity_id = $1::uuid
        and event_type in ('EngagementHide', 'EngagementNotInterested')
        and content_id is not null
        and occurred_at > now() - interval '90 days'
      limit 2000
      `,
      [entityId]
    );
    for (const r of rows) if (r.content_id) set.add(r.content_id);
  } catch {
    /* ignore */
  }
  return set;
}

function topAffinityKeys(
  map: Map<string, number> | Record<string, number> | null | undefined,
  n: number
): string[] {
  if (!map) return [];
  const entries =
    map instanceof Map
      ? [...map.entries()]
      : Object.entries(map).map(([k, v]) => [k, Number(v) || 0] as [string, number]);
  return entries
    .filter(([k, v]) => k && Math.abs(v) > 0.01)
    .sort((a, b) => Math.abs(b[1]) - Math.abs(a[1]))
    .slice(0, n)
    .map(([k]) => String(k).trim().toLowerCase())
    .filter(Boolean);
}

/** Recent positive watches/likes → short title/body tokens for ANN personalization. */
async function loadRecentInterestSnippets(
  entityId: string,
  limit = 6
): Promise<string[]> {
  if (!isUuid(entityId)) return [];
  try {
    const { rows } = await pool.query<{ snippet: string | null }>(
      `
      select left(
        nullif(trim(regexp_replace(
          coalesce(p.title, '') || ' ' || coalesce(p.body, ''),
          '__[a-z0-9_]+__\\|?', ' ', 'gi'
        )), ''),
        80
      ) as snippet
      from public.entity_engagement_events e
      join public.posts p on p.id = e.content_id
      where e.entity_id = $1::uuid
        and e.event_type = any($2::text[])
        and e.occurred_at > now() - interval '14 days'
        and p.visibility = 'public'
      order by e.occurred_at desc nulls last
      limit $3
      `,
      [entityId, [...POSITIVE_TYPES], Math.min(Math.max(limit, 1), 12)]
    );
    const out: string[] = [];
    const seen = new Set<string>();
    for (const r of rows) {
      const s = String(r.snippet || '')
        .replace(/#\S+/g, ' ') // drop viral hashtag spam from query
        .replace(/\s+/g, ' ')
        .trim();
      if (s.length < 4) continue;
      const key = s.toLowerCase().slice(0, 40);
      if (seen.has(key)) continue;
      seen.add(key);
      out.push(s.slice(0, 60));
      if (out.length >= limit) break;
    }
    return out;
  } catch {
    return [];
  }
}

function buildAnnQueryText(args: {
  boostKeys: string[];
  hubKeys: string[];
  mediaKeys: string[];
  countryKeys: string[];
  recentSnippets: string[];
  surface: string;
}): string {
  const parts = [
    ...args.boostKeys,
    ...args.hubKeys,
    ...args.mediaKeys,
    ...args.countryKeys,
    ...args.recentSnippets,
  ]
    .map((x) => String(x || '').trim())
    .filter(Boolean);
  // Generic single hub like "social" alone → always the same Voyage neighborhood.
  const unique = [...new Set(parts.map((p) => p.toLowerCase()))];
  const weakOnly =
    unique.length <= 1 &&
    (unique[0] === 'social' || unique[0] === 'daily' || unique[0] === 'spark');
  if (!parts.length || weakOnly) {
    if (args.recentSnippets.length) {
      return args.recentSnippets.join(' ').slice(0, 220);
    }
    return args.surface === 'sparks'
      ? 'funny dance food travel music sports'
      : 'matterya hubs travel music comedy food nature';
  }
  return parts.join(' ').slice(0, 220);
}

async function logDecision(args: {
  requestId: string;
  entityId: string;
  surface: string;
  sessionId: string | null;
  candidateCount: number;
  items: { id: string; score: number; sources: string[] }[];
  latencyMs: number;
  featureHits?: {
    affinityCreators: number;
    itemStats: number;
    personality: boolean;
    transcriptReady?: number;
    topicHits?: number;
    annHits?: number;
    coldStart?: boolean;
    coldStartHits?: number;
    sessionHits?: number;
    opportunityHits?: number;
    trainedRanker?: boolean;
    controlMutes?: number;
    annQuery?: string;
  };
}): Promise<void> {
  const uuidItems = args.items.filter((i) => isUuid(i.id));
  try {
    await pool.query(
      `
      insert into public.recommendation_decisions (
        request_id, entity_id, surface, policy_version, session_id,
        candidate_count, served_count, item_ids, scores, sources, latency_ms, meta
      )
      values (
        $1, $2::uuid, $3, $4, $5,
        $6, $7, $8::uuid[], $9::real[], $10::jsonb, $11, $12::jsonb
      )
      `,
      [
        args.requestId,
        args.entityId,
        args.surface,
        POLICY_VERSION,
        args.sessionId,
        args.candidateCount,
        uuidItems.length,
        uuidItems.map((i) => i.id),
        uuidItems.map((i) => i.score),
        JSON.stringify(uuidItems.map((i) => ({ id: i.id, sources: i.sources }))),
        args.latencyMs,
        JSON.stringify({
          nonUuidDropped: args.items.length - uuidItems.length,
          featureHits: args.featureHits ?? null,
        }),
      ]
    );
  } catch (err) {
    // Never drop silently — empty /mind Live panels look like MIND is dead.
    console.warn(
      '[rank] recommendation_decisions insert failed',
      err instanceof Error ? err.message : err
    );
  }
}

/**
 * Roll engagement facts → online features (affinity + item stats + personality stub).
 * Safe to call often; designed for post-ingest + cron.
 */
export async function refreshUserFeatures(
  entityId: string
): Promise<{ ok: boolean; knnNeighbors?: number }> {
  if (!entityId || !isUuid(entityId)) return { ok: false };

  try {
    // Creator affinity from 30d window
    await pool.query(
      `
      insert into public.recsys_user_creator_affinity as t
        (entity_id, creator_id, score, positive_events, negative_events, last_event_at, updated_at)
      select
        entity_id,
        author_id as creator_id,
        sum(strength)::real as score,
        count(*) filter (where strength > 0)::int,
        count(*) filter (where strength < 0)::int,
        max(occurred_at),
        now()
      from public.entity_engagement_events
      where entity_id = $1::uuid
        and author_id is not null
        and occurred_at > now() - interval '30 days'
      group by entity_id, author_id
      on conflict (entity_id, creator_id) do update set
        score = excluded.score,
        positive_events = excluded.positive_events,
        negative_events = excluded.negative_events,
        last_event_at = excluded.last_event_at,
        updated_at = now()
      `,
      [entityId]
    );
  } catch {
    /* table missing */
  }

  try {
    // Touch personality row so reports / KNN have a home
    await pool.query(
      `
      insert into public.entity_personality (entity_id, events_counted, window_end, updated_at, model_version)
      select
        $1::uuid,
        count(*)::bigint,
        max(occurred_at),
        now(),
        'rules-v1'
      from public.entity_engagement_events
      where entity_id = $1::uuid
        and occurred_at > now() - interval '30 days'
      on conflict (entity_id) do update set
        events_counted = excluded.events_counted,
        window_end = excluded.window_end,
        updated_at = now(),
        model_version = 'rules-v1'
      `,
      [entityId]
    );
  } catch {
    /* ignore */
  }

  // Build feature_vector + cosine KNN neighbors (interest-bubble collab).
  await upsertPersonalityFeatureVector(entityId);
  const knn = await rebuildNeighborsForEntity(entityId);

  return { ok: true, knnNeighbors: knn.neighbors };
}

/**
 * Aggregate global item stats from engagement (batch job / cron).
 */
export async function refreshItemStats(hours = 72): Promise<{ updated: number }> {
  const h = Math.min(Math.max(hours, 1), 720);
  try {
    const { rowCount } = await pool.query(
      `
      insert into public.recsys_item_stats as t
        (content_id, impressions, dwells, likes, hides, not_interested, watch_complete, quality_score, updated_at)
      select
        content_id,
        count(*) filter (where event_type in ('EngagementImpression', 'EngagementViewportVisible'))::bigint,
        count(*) filter (where event_type = 'EngagementScrollDwell')::bigint,
        count(*) filter (where event_type = 'EngagementLiked')::bigint,
        count(*) filter (where event_type = 'EngagementHide')::bigint,
        count(*) filter (where event_type = 'EngagementNotInterested')::bigint,
        count(*) filter (where event_type = 'EngagementWatchComplete')::bigint,
        (
          coalesce(sum(strength) filter (where strength > 0), 0)
          - coalesce(sum(abs(strength)) filter (where strength < 0), 0) * 1.2
        )::real,
        now()
      from public.entity_engagement_events
      where content_id is not null
        and occurred_at > now() - make_interval(hours => $1::int)
      group by content_id
      on conflict (content_id) do update set
        impressions = excluded.impressions,
        dwells = excluded.dwells,
        likes = excluded.likes,
        hides = excluded.hides,
        not_interested = excluded.not_interested,
        watch_complete = excluded.watch_complete,
        quality_score = excluded.quality_score,
        updated_at = now()
      `,
      [h]
    );
    return { updated: rowCount ?? 0 };
  } catch {
    return { updated: 0 };
  }
}

// silence unused lint for sets used as documentation of taxonomy
void POSITIVE_TYPES;
void NEGATIVE_TYPES;
