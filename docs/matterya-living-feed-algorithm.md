# Matterya Living Feed Algorithm

**Status:** Launch MVP (2027-01-01)  
**Surfaces:** Home Feed (iOS + web) first; Sparks / Hubs follow the same organism later  
**Research:** `docs/matterya-feed-algorithm-research-brief.md`

---

## 1. What we are building

A **living ranking organism** that:

1. Serves each real user a personalized Home slate  
2. **Never re-recommends a post once that user has seen it**  
3. Stays diverse (author / media-type caps + explore budget)  
4. Can be **zoomed** from one user → affinity bubble → cell → communicating cells  
5. Emits **live reports** (coverage, novelty, bubble risk, delivery health)

Instagram’s pattern (inventory → candidates → multi-signal score → diversity re-rank), adapted to Matterya’s ledger + hubs + official must-see.

---

## 2. Pipeline (one breath of the organism)

```mermaid
flowchart TB
  subgraph Inventory
    F[Follow graph]
    A[Affinity / interest]
    H[Hubs LongForm]
    S[Sparks ShortForm]
    I[Images]
    O["@matterya official must-see"]
  end

  subgraph Gates
    L[Seen-once ledger<br/>feed_video_delivery]
    N[NSFW / integrity]
    Seed[Exclude seed authors for real viewers]
  end

  subgraph Rank
    Score["Score = affinity + recency + follow_boost + explore_ε"]
    Div[Diversity re-rank<br/>author + family caps]
    Weave[Variety weave<br/>shortform / hub / image / tiktok]
  end

  subgraph Serve
    Pin[Official pins first]
    Page["/v1/feed page"]
    Client[iOS / web softMerge + tip warm]
  end

  Inventory --> Gates --> Rank --> Serve
  Page -->|reserveDeliveryBatch| L
  Client -->|dwell / watch / image glance| L
```

---

## 3. Zoom levels (the living being)

```mermaid
flowchart LR
  U["👤 User<br/>personal affinity + seen ledger"]
  B["🫧 Bubble<br/>co-engagement / topic cluster"]
  C["🧬 Cell<br/>country / hub / language pool"]
  N["🌐 Tissue<br/>cells exchange via explore + shares"]

  U --> B --> C --> N
  N -.->|bridging slots ε≈0.12| U
```

| Zoom | What moves | What we measure |
|------|------------|-----------------|
| **User** | Affinity weights, seen-once keys, follow boosts | Novelty %, repeat rate = 0, tip TTFB |
| **Bubble** | Shared interests across users who engage similarly | Intra-bubble diversity, echo score |
| **Cell** | Hub / country inventory health | Fill rate, cold inventory depth |
| **Tissue** | Cross-cell explore / official broadcasts | Bridging rate, official must-see completion |

---

## 4. Filter bubbles — threat and countermeasure

```mermaid
flowchart TB
  Eng[Engagement personalization] -->|amplifies| Echo[Echo chamber]
  Echo -->|same creators / topics| Bore[Repetition + boredom]
  Bore -->|churn| Leave[User leaves]

  Cap[Author + type consecutive caps] --> Healthy
  Exp[Explore budget ε≈0.12] --> Healthy
  Seen[Hard seen-once] --> Healthy
  Bridge[Cross-hub bridging slots] --> Healthy[Healthy tissue]
  Neg[Not interested / hide] --> Healthy
```

**Launch rule:** repetition is a product bug. Seen-once is enforced on:

- API `feed_video_delivery` (auth Home)  
- iOS `SparkDiscoveryEngine` + `liveOnlyPosts` (no warm recycle)  
- web viewed content keys + image focus dwell  

---

## 5. Score (MVP formula)

For candidate \(i\) for user \(u\):

\[
score(u,i) =
w_a \cdot affinity(u, author_i, topic_i)
+ w_r \cdot recency(age_i)
+ w_f \cdot followBoost(u, author_i)
+ w_e \cdot exploreBonus(i)
- w_p \cdot sameAuthorPenalty
- w_m \cdot sameFamilyPenalty
\]

Launch weights (tunable via remote config later):

| Term | Weight | Notes |
|------|--------|-------|
| affinity | 1.0 | like / dwell≥3s / skip on-device + server |
| recency | 0.7 | half-life ~22–48h |
| follow &lt;6h | 0.5 | soft pin for followees |
| explore ε | 0.12 | random / low-affinity inject |
| same-author | hard cap | max 1 in window |
| same-family | hard cap | image/tiktok exclusive every N |

Official posts: **hard prepend** until one ledger exposure (not scored away).

---

## 6. Seen-once contract

1. **Delivery** (server): first `/v1/feed` reserve → `feed_video_delivery`  
2. **Sight** (client): video `onViewed` / image dwell ≥ ~0.9s → local watch ledger  
3. **Recommend**: neither server nor client may place a seen key in a ranked slate again  

Inventory exhaustion → empty cold + network walk — **never** silent reshuffle of the watched set.

---

## 7. Live reports (organism vitals)

Expose under MIND / ops (incremental):

| Metric | Meaning |
|--------|---------|
| `repeat_rate` | Seen keys reappearing in slates (must be ~0) |
| `novelty@N` | Fraction of first-N cards never seen |
| `official_completion` | % real users with official post delivered |
| `echo_score` | Same-author / same-topic concentration |
| `tip_ready_ms` | Time to first frame on tip |
| `cell_fill` | Per-hub cold inventory depth |

---

## 8. Ship checklist (today)

- [x] Hard seen-once iOS + web + API image fill  
- [x] Official must-see-once Home  
- [x] Tip first-frame paint (no void black wait)  
- [x] Research brief + this living-system doc  
- [x] Illustrations: `docs/feed-algorithm-illustrations/` (pipeline, zoom, bubbles, vitals)  
- [x] Organism vitals API: `GET /mind/api/organism?hours=24`  
- [x] MIND Live panel card for organism vitals  
- [x] Home living post-pass on clean tip: caps + freshness + ε≈0.12 explore (`home-living-rank.ts`)  
- [ ] Follow-graph soft lane (WIP stays in scratch — do not ship until reviewed)  
- [ ] “Why this post” + Not interested persistence  

---

## 9. Team reading order

1. This doc (organism map)  
2. Open `docs/feed-algorithm-illustrations/index.html` in a browser (drawings)  
3. `matterya-feed-algorithm-research-brief.md` (IG / Buffer / Meta sources)  
4. `recommendation/matterya-official-must-see.ts`  
5. `recommendation/delivery.service.ts` + `recommendation/mind-organism.ts`  
6. iOS `HomeFeedStore.liveOnlyPosts` / web `preferUnwatchedKeepingVideoFloor`  
7. Live ops: `/mind/api/organism` (auth) — tissue / cell / bubble / user sample  

### Commits (Feed hour)

| SHA | What |
|-----|------|
| `213b1783` | Official @matterya must-see-once on Home |
| `0c48c8a4` | Hard seen-once iOS + web + API image fill + research brief |
| `c8519f62` | Tip first-frame paint (zero black wait) |
