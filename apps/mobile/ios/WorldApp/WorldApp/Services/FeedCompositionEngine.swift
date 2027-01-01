import Foundation

// MARK: - Constrained re-ranker (RecSys Phase 0)
//
// Heavy ranker scores items independently; this optimizes the *list*:
// creator diversity, novelty, exploration budget, hard eligibility.
// Greedy constrained re-rank from the recommendation roadmap §10.
//
// **Off-main safe:** pure value transforms + SparkDiscoveryEngine (NSLock).
// Called from `HomeFeedStore.rankForSessionAsync` via `Task.detached`.

enum FeedCompositionEngine {
    /// Assemble a page from ranked candidates under surface policy.
    /// - Parameters:
    ///   - candidates: pre-scored / pre-ordered pool (following first, then discovery, …)
    ///   - policy: surface policy
    ///   - blockedAuthorIDs: hard eligibility (blocks/mutes)
    ///   - alreadyServedIDs: session / page de-dupe
    ///   - followingIDs: relationship boost context
    /// Personal affinity snapshot (likes / skips / author penalties) — off-main safe value copy.
    struct AffinityContext: Sendable {
        var authorLikes: [String: Double] = [:]
        var contentSkips: [String: Double] = [:]
        var authorPenalties: [String: Double] = [:]
    }

    static func compose(
        candidates: [CountryPost],
        policy: RecommendationSurfacePolicy,
        blockedAuthorIDs: Set<String> = [],
        alreadyServedIDs: Set<String> = [],
        followingIDs: Set<String> = [],
        limit: Int? = nil,
        sessionSeed: UInt64 = 0,
        affinity: AffinityContext = AffinityContext()
    ) -> [CountryPost] {
        let pageLimit = max(1, limit ?? policy.pageSize)
        let scored = scoreCandidates(
            candidates,
            policy: policy,
            blockedAuthorIDs: blockedAuthorIDs,
            alreadyServedIDs: alreadyServedIDs,
            followingIDs: followingIDs,
            sessionSeed: sessionSeed,
            affinity: affinity
        )
        return greedyRerank(scored, policy: policy, limit: pageLimit).map(\.post)
    }

    /// Same as `compose` but returns candidates with source attribution for decision logs.
    static func composeDetailed(
        candidates: [CountryPost],
        policy: RecommendationSurfacePolicy,
        blockedAuthorIDs: Set<String> = [],
        alreadyServedIDs: Set<String> = [],
        followingIDs: Set<String> = [],
        limit: Int? = nil,
        sessionSeed: UInt64 = 0,
        affinity: AffinityContext = AffinityContext()
    ) -> [RecommendationCandidate] {
        let pageLimit = max(1, limit ?? policy.pageSize)
        let scored = scoreCandidates(
            candidates,
            policy: policy,
            blockedAuthorIDs: blockedAuthorIDs,
            alreadyServedIDs: alreadyServedIDs,
            followingIDs: followingIDs,
            sessionSeed: sessionSeed,
            affinity: affinity
        )
        return greedyRerank(scored, policy: policy, limit: pageLimit)
    }

    // MARK: - Eligibility + base score

    private static func scoreCandidates(
        _ candidates: [CountryPost],
        policy: RecommendationSurfacePolicy,
        blockedAuthorIDs: Set<String>,
        alreadyServedIDs: Set<String>,
        followingIDs: Set<String>,
        sessionSeed: UInt64 = 0,
        affinity: AffinityContext = AffinityContext()
    ) -> [RecommendationCandidate] {
        var out: [RecommendationCandidate] = []
        var seen = Set<String>()
        let now = Date().timeIntervalSince1970

        for (index, post) in candidates.enumerated() {
            guard seen.insert(post.id).inserted else { continue }
            if alreadyServedIDs.contains(post.id) { continue }
            // Hard eligibility: blocked/muted authors (caller supplies set — MainActor-safe).
            if blockedAuthorIDs.contains(post.authorID) { continue }
            // Local not-interested author floor (≥0.7) — faster than waiting for 0.85 block.
            if (affinity.authorPenalties[post.authorID] ?? 0) >= 0.7 { continue }

            // Surface format gates.
            switch policy.surface {
            case .sparks:
                guard ReelsRankingEngine.isSparkEligible(post) || post.hasVideo || post.playableVideoURL != nil
                else { continue }
            case .hubsForYou, .hubsFollowing:
                guard !post.isReel, post.hasVideo || post.playableVideoURL != nil || post.isHubSeedVideo
                else { continue }
            case .homeForYou, .homeFollowing, .explore:
                guard !post.isStory else { continue }
            default:
                break
            }

            let viewed = SparkDiscoveryEngine.isViewed(post)
                && !(PlayPlatformBridge.isWrittenHomePost(post) && !PlayPlatformBridge.isHomeImageCard(post))
            if policy.preferUnviewed, viewed, !policy.allowRecycleWhenExhausted {
                continue
            }

            var sources: [RecommendationCandidateSource] = []
            var score = 1.0 - Double(index) * 0.001 // preserve incoming order as weak prior

            if followingIDs.contains(post.authorID) {
                sources.append(.following)
                // Soft boost — hard +2.5 pinned every follow to the same head forever.
                score += 1.55
                // Followee posts <6h — recsys §6.4 "show follows' new posts first".
                if let created = post.createdDate {
                    let ageHours = max(0, now - created.timeIntervalSince1970) / 3600
                    if ageHours < 6 { score += 2.2 }
                }
            }
            // Personal like affinity (exceeds Phase-0 unviewed+follows).
            if let like = affinity.authorLikes[post.authorID], like > 0 {
                score += min(2.4, like * 0.85)
            }
            let skipKey = post.homeFeedContentKey.isEmpty ? post.id : post.homeFeedContentKey
            if let skips = affinity.contentSkips[skipKey], skips > 0 {
                score -= min(4.0, skips * 1.6)
            }
            if let pen = affinity.authorPenalties[post.authorID], pen > 0 {
                score -= pen * 3.5
            }
            // Per-session jitter so the same candidate pool never freezes into one order.
            if sessionSeed != 0 {
                score += sessionJitter(postID: post.id, seed: sessionSeed)
            }
            if let created = post.createdDate {
                let ageHours = max(0, now - created.timeIntervalSince1970) / 3600
                if ageHours < 24 {
                    sources.append(.fresh)
                    score += max(0, 1.2 - ageHours / 24)
                } else if ageHours < 48 {
                    score += 0.35
                }
            }
            if post.isSparkFeedShare || post.isReel || PlayPlatformBridge.isSparkFeedCard(post) {
                sources.append(.sparksShare)
            }
            // Hubs-badge cards must compete with Sparks density on Home.
            if PlayPlatformBridge.isHubFeedCardVideo(post)
                || PlayPlatformBridge.isHubOriginShare(post)
                || post.isHubOriginFeedShare {
                sources.append(.hubsShare)
                score += 0.95
            }
            if PlayPlatformBridge.isWrittenHomePost(post) {
                sources.append(.written)
                // No score boost — boosting stacked every text card at the feed head.
                // Placement is handled by weave (~1 written / 3–4 media).
            }
            if sources.isEmpty {
                sources.append(.explore)
            }
            if policy.preferUnviewed, !viewed {
                score += 1.5
            } else if viewed {
                score -= 3.0
            }

            // Exploration: slight boost for never-seen so cold items can enter.
            if policy.explorationBudget > 0, !viewed,
               !followingIDs.contains(post.authorID) {
                score += policy.explorationBudget * 1.1
                if !sources.contains(.exploration) {
                    sources.append(.exploration)
                }
            }

            out.append(
                RecommendationCandidate(
                    post: post,
                    sources: sources,
                    baseScore: score,
                    retrievalReason: sources.map(\.rawValue).joined(separator: ",")
                )
            )
        }
        // Prefer unviewed videos. Written/text stay in the fresh pool.
        // NEVER empty / thin the page — that left Home on 1 card + forever spinner.
        if policy.preferUnviewed {
            func isFreshVideo(_ c: RecommendationCandidate) -> Bool {
                (PlayPlatformBridge.isWrittenHomePost(c.post) && !PlayPlatformBridge.isHomeImageCard(c.post))
                    || !SparkDiscoveryEngine.isViewed(c.post)
            }
            let fresh = out.filter(isFreshVideo)
            let viewed = out.filter { !isFreshVideo($0) }
            let minHead = max(policy.pageSize, 24)
            if fresh.count >= minHead {
                out = fresh
            } else {
                // Recycle LRV under the fresh spine so Feed never collapses.
                out = fresh + viewed
            }
        }
        return out.sorted { $0.baseScore > $1.baseScore }
    }

    // MARK: - Greedy list re-rank

    private static func greedyRerank(
        _ candidates: [RecommendationCandidate],
        policy: RecommendationSurfacePolicy,
        limit: Int
    ) -> [RecommendationCandidate] {
        guard !candidates.isEmpty else { return [] }
        var remaining = candidates
        var selected: [RecommendationCandidate] = []
        var selectedIDs = Set<String>()
        let exploreSlots = max(0, Int((Double(limit) * policy.explorationBudget).rounded()))
        var exploreUsed = 0

        while selected.count < limit, !remaining.isEmpty {
            var bestIndex: Int?
            var bestMarginal = -Double.infinity

            for (i, c) in remaining.enumerated() {
                if selectedIDs.contains(c.id) { continue }
                let marginal = marginalScore(
                    c,
                    selected: selected,
                    policy: policy,
                    exploreSlots: exploreSlots,
                    exploreUsed: exploreUsed
                )
                if marginal > bestMarginal {
                    bestMarginal = marginal
                    bestIndex = i
                }
            }

            guard let idx = bestIndex else { break }
            let pick = remaining.remove(at: idx)
            selected.append(pick)
            selectedIDs.insert(pick.id)
            let isExplore = !pick.sources.contains(.following)
                && pick.sources.contains(.exploration)
            if isExplore { exploreUsed += 1 }
        }

        return selected
    }

    private static func marginalScore(
        _ c: RecommendationCandidate,
        selected: [RecommendationCandidate],
        policy: RecommendationSurfacePolicy,
        exploreSlots: Int,
        exploreUsed: Int
    ) -> Double {
        var s = c.baseScore

        // Creator repetition penalty (soft constraint).
        let window = selected.suffix(max(1, policy.creatorWindow))
        let sameCreator = window.filter { $0.post.authorID == c.post.authorID }.count
        if sameCreator >= policy.maxSameCreatorInWindow {
            s -= 20.0
        } else if sameCreator > 0 {
            s -= Double(sameCreator) * 3.2
        }

        // Consecutive same author — hard reject when alternatives exist (recsys §6.4).
        if let last = selected.last, last.post.authorID == c.post.authorID {
            s -= 100.0
        }

        // Near-duplicate body / media key.
        if let last = selected.last {
            if last.post.homeFeedContentKey == c.post.homeFeedContentKey {
                s -= 100.0
            }
        }

        // Exploration budget: prefer explore candidates while slots remain.
        let isExplore = !c.sources.contains(.following) && c.sources.contains(.exploration)
        if exploreSlots > 0 {
            if isExplore, exploreUsed < exploreSlots {
                s += 1.4
            } else if !isExplore, exploreUsed < exploreSlots, selected.count >= limitHint(policy) {
                // Leave room for exploration near page end.
                s -= 0.3
            }
        }

        // Novelty vs recently viewed (session / origin key).
        if SparkDiscoveryEngine.isViewed(c.post) {
            s -= 2.5
        }

        // Format diversity: after a Spark streak, prefer Hubs or written (and vice versa).
        if policy.surface == .homeForYou {
            let recent = selected.suffix(4)
            let sparkStreak = recent.filter {
                PlayPlatformBridge.isSparkFeedCard($0.post) || $0.post.isReel
            }.count
            let hubStreak = recent.filter {
                PlayPlatformBridge.isHubFeedCardVideo($0.post)
                    || PlayPlatformBridge.isHubOriginShare($0.post)
            }.count
            let writtenStreak = recent.filter {
                PlayPlatformBridge.isWrittenHomePost($0.post)
            }.count
            let imageStreak = recent.filter { PlayPlatformBridge.isHomeImageCard($0.post) }.count
            let mediaStreak = sparkStreak + hubStreak
            let isHub = PlayPlatformBridge.isHubFeedCardVideo(c.post)
                || PlayPlatformBridge.isHubOriginShare(c.post)
            let isSpark = PlayPlatformBridge.isSparkFeedCard(c.post) || c.post.isReel
            let isWritten = PlayPlatformBridge.isWrittenHomePost(c.post)
            let isImage = PlayPlatformBridge.isHomeImageCard(c.post)
            if isHub, sparkStreak >= 3 { s += 2.8 }
            if isSpark, hubStreak >= 2 { s += 1.2 }
            if isSpark, sparkStreak >= 3 { s -= 1.4 }
            // Break photo piles — consecutive / head image streaks lose hard.
            if isImage, imageStreak >= 1 { s -= 8.0 }
            if isImage, imageStreak >= 2 { s -= 100.0 }
            if isImage, selected.count < 12, imageStreak >= 1 { s -= 6.0 }
            if (isSpark || isHub), imageStreak >= 1 { s += 3.2 }
            // Media-type streak: ≤3 same family in a row (recsys §6.4).
            if isSpark, sparkStreak >= 3 { s -= 100.0 }
            if isHub, hubStreak >= 3 { s -= 100.0 }
            // Rare pull after a long media streak (~50) — never a written pile at the head.
            if isWritten, mediaStreak >= 50, writtenStreak == 0 { s += 1.0 }
            if isWritten, writtenStreak >= 1 { s -= 3.0 }
        }

        return s
    }

    private static func limitHint(_ policy: RecommendationSurfacePolicy) -> Int {
        max(1, policy.pageSize - max(1, Int(Double(policy.pageSize) * policy.explorationBudget)))
    }

    /// Deterministic 0…~1.8 noise from post id + session seed (stable within open, new each open).
    private static func sessionJitter(postID: String, seed: UInt64) -> Double {
        var h: UInt64 = seed ^ 0x9E3779B97F4A7C15
        for b in postID.utf8 {
            h = h &* 1_099_511_628_211 &+ UInt64(b)
        }
        h ^= h >> 33
        h &*= 0xFF51AFD7ED558CCD
        h ^= h >> 33
        return Double(h % 1_800) / 1_000.0
    }
}
