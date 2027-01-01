# Matterya Home Feed — Instagram ranking research brief (launch day)

Synthesized for the Matterya living ranking system. Sources: Buffer (2026), Mosseri Instagram Ranking Explained (2023), Meta Transparency cards (Feed / Feed Recommendations / Explore / Stories / Reels, 2025–2026), TechCrunch (2018), secondary notes; Reddit creator lore treated as folklore only.

## A. Ranking stages

Meta does **not** run one algorithm. Feed (connected), Feed Recommendations, Stories, Explore, and Reels each have their own stack.

**Connected Feed:** inventory (followees) → lightweight candidate cut (~500) → multi-task predictions (dwell, like, comment, share, skip, sound-on…) → score → diversity re-rank (content-type balance, same-author caps).

**Feed Recommendations:** public inventory under Recommendation Guidelines → interest signals → predicted value (follow, Interested, dwell, skip…).

**Explore:** retrieval (≤~1500) → early two-tower (~100) → late multi-task (like/save/share).

**2018 baseline still maps:** Interest / Recency / Relationship + Frequency / Following breadth / Usage depth.

## B. Signal buckets (ordinal weights only — Meta publishes no numbers)

1. **Viewer activity / interest** — highest overall for Feed  
2. **Relationship / history with author** — very high on Stories & connected Feed  
3. **Watch / dwell** — very high for video/Reels (Mosseri/Buffer 2026: watch time is a top-3 signal)  
4. **Timeliness / recency** — high and rising (more impressions to &lt;24h posts)  
5. **Sends / reshare** — high for unconnected discovery (sends &gt; likes for non-followers)  
6. **Likes per reach** — slightly more weight for reaching followers  
7. **Post popularity / velocity / format** — higher on Explore than Feed  
8. **Original content** — hard prior on recommendations (aggregators demoted)  
9. **Negative / integrity gates** — hard filters + Recommendation Guidelines  

### Buffer 2026 creator principles (Mosseri series)

| Principle | Matterya launch mapping |
|-----------|-------------------------|
| Originality | Prefer first-party / non-seed inventory; quarantine seed authors for real viewers |
| Recency | `w_r ≈ 0.7`, half-life ~22–48h |
| Breaking / audition | Explore ε≈0.12 arterial inject + small-account bridging slots |
| Model size | Stay on interpretable MVP score; grow models later without changing gates |

## C. Filter bubbles

**Created by:** engagement personalization + similarity retrieval (Explore/Reels) → confirmation loops.

**Mitigated (weakly disclosed) by:** diversity re-rank, Favorites / Following chrono, Not Interested / Hide, audition for small accounts, separate surfaces (Stories vs Reels).

**Matterya must:** keep affinity + fixed exploration budget (~0.12) + author/type consecutive caps + bridging/cross-hub slots + measurable Intra-List Diversity / novelty (not dwell-only).

## D. Multi-scale living system

| Scale | IG analogue | Matterya |
|-------|-------------|----------|
| Single user | Per-user prediction stack | Affinity + personal ledger (seen-once) |
| Bubble / group | Interest clusters / co-engagement | Affinity neighborhoods / Sparks topics |
| Cell | Geo/language/hub of creators | Country / hub / local inventory pools |
| Cells communicating | Explore audition, suggested posts, sends | Cross-hub explore, share edges, bridging creators |

Home should feel like **tissue**: dense local capillaries (followees + strong affinity) with occasional **arterial** cross-cell injects so the organism does not infarct into one niche.

## E. Launch MVP (ship now)

1. Hard **seen-once** for every post (image + video) — never re-recommend  
2. Hard author + media-type consecutive caps; weave images among video  
3. Score ≈ affinity + recency + explore_bonus (ε≈0.12); soft boost followees &lt;6h  
4. Video-dense head; official @matterya must-see pin  
5. Simple negatives (hide / not-interested) → session demote  

**Later:** two-tower retrieval, originality classifier, bridging objective, “Why this post”, live organism reports UI.

## F. Risks

| Risk | Mitigation |
|------|------------|
| Repetition | Seen-once ledger + caps + weave |
| Opacity | Log top rank reasons; Favorites-like pin |
| Seed pollution | Quarantine seed emails; rate-limit affinity; exploration traffic |

## Bottom line

Copy IG’s **architecture pattern** (inventory → candidates → multi-prediction → diversity), not their model size. For launch: **relationship + dwell + recency + hard diversity + small explore + hard seen-once** beats a deeper black box.
