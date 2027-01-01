import Foundation

// MARK: - Negative feedback for home ranking (RecSys Phase 0)
//
// Hide = remove this post from my feed (this device / account local + signal).
// Not interested = down-rank this post + author affinity penalty.

@MainActor
final class FeedFeedbackStore {
    static let shared = FeedFeedbackStore()

    private let hideKey = "feed.feedback.hidden.v1"
    private let notInterestedKey = "feed.feedback.not_interested.v1"
    private let authorPenaltyKey = "feed.feedback.author_penalty.v1"
    private let authorLikeKey = "feed.feedback.author_like.v1"
    private let contentSkipKey = "feed.feedback.content_skip.v1"

    private(set) var hiddenPostIDs: Set<String> = []
    private(set) var notInterestedPostIDs: Set<String> = []
    /// authorID → penalty strength 0…1 (higher = more suppressed)
    private(set) var authorPenalties: [String: Double] = [:]
    /// authorID → like affinity 0…3 (liked creators rise on Home)
    private(set) var authorLikeBoost: [String: Double] = [:]
    /// contentKey / postID → skip count (session+durable soft suppress)
    private(set) var contentSkipPenalty: [String: Double] = [:]

    private init() {
        hiddenPostIDs = Set(UserDefaults.standard.stringArray(forKey: hideKey) ?? [])
        notInterestedPostIDs = Set(UserDefaults.standard.stringArray(forKey: notInterestedKey) ?? [])
        if let data = UserDefaults.standard.data(forKey: authorPenaltyKey),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            authorPenalties = decoded
        }
        if let data = UserDefaults.standard.data(forKey: authorLikeKey),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            authorLikeBoost = decoded
        }
        if let data = UserDefaults.standard.data(forKey: contentSkipKey),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            contentSkipPenalty = decoded
        }
    }

    /// Snapshot for off-main FeedCompositionEngine (value copy).
    func affinitySnapshot() -> (likes: [String: Double], skips: [String: Double], penalties: [String: Double]) {
        (authorLikeBoost, contentSkipPenalty, authorPenalties)
    }

    /// Like / unlike — personal Home affinity beyond Phase-0 unviewed+follows.
    func noteLike(authorID: String, liked: Bool) {
        guard !authorID.isEmpty else { return }
        let prior = authorLikeBoost[authorID] ?? 0
        if liked {
            authorLikeBoost[authorID] = min(3.0, prior + 1.0)
        } else {
            authorLikeBoost[authorID] = max(0, prior - 1.0)
        }
        persistAffinity()
    }

    /// Fast scroll-past — soft demote this content key / author next open.
    func noteSkip(post: CountryPost) {
        let key = post.homeFeedContentKey.isEmpty ? post.id : post.homeFeedContentKey
        guard !key.isEmpty else { return }
        let prior = contentSkipPenalty[key] ?? 0
        contentSkipPenalty[key] = min(4.0, prior + 1.0)
        if contentSkipPenalty.count > 800 {
            let top = contentSkipPenalty.sorted { $0.value > $1.value }.prefix(600).map { ($0.key, $0.value) }
            contentSkipPenalty = Dictionary(uniqueKeysWithValues: top)
        }
        persistAffinity()
    }

    /// Meaningful dwell on a card — mild author pull.
    func noteDwell(authorID: String, durationMs: Int) {
        guard !authorID.isEmpty, durationMs >= 3_000 else { return }
        let prior = authorLikeBoost[authorID] ?? 0
        authorLikeBoost[authorID] = min(3.0, prior + 0.15)
        persistAffinity()
    }

    func isHidden(_ postID: String) -> Bool {
        hiddenPostIDs.contains(postID) || notInterestedPostIDs.contains(postID)
    }

    func authorPenalty(for authorID: String) -> Double {
        authorPenalties[authorID] ?? 0
    }

    /// Hide this post from the feed (local + engagement signal).
    func hide(post: CountryPost) {
        guard !post.id.isEmpty else { return }
        hiddenPostIDs.insert(post.id)
        persist()
        EngagementTracker.shared.enqueueRecommendationEvent(
            type: "hide",
            contentId: post.id,
            authorId: post.authorID,
            surface: RecommendationSurface.homeForYou.rawValue,
            meta: ["action": "hide"]
        )
        SparkDiscoveryEngine.markImpressed(post.id)
    }

    /// Not interested — hide post and mildly suppress the creator.
    /// Durable: merges author into server `mutedCreators` so ranking honors it across devices.
    func notInterested(post: CountryPost) {
        guard !post.id.isEmpty else { return }
        notInterestedPostIDs.insert(post.id)
        hiddenPostIDs.insert(post.id)
        let prior = authorPenalties[post.authorID] ?? 0
        authorPenalties[post.authorID] = min(1, prior + 0.35)
        persist()
        EngagementTracker.shared.enqueueRecommendationEvent(
            type: "not_interested",
            contentId: post.id,
            authorId: post.authorID,
            surface: RecommendationSurface.homeForYou.rawValue,
            meta: [
                "action": "not_interested",
                "authorPenalty": String(format: "%.2f", authorPenalties[post.authorID] ?? 0),
            ]
        )
        SparkDiscoveryEngine.markImpressed(post.id)
        let authorID = post.authorID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !authorID.isEmpty else { return }
        Task {
            _ = await MindInterestClient.patchInterests(mutedCreators: [authorID], replace: false)
        }
    }

    func filterOutFeedback(_ posts: [CountryPost]) -> [CountryPost] {
        posts.filter { !isHidden($0.id) }
    }

    private func persistAffinity() {
        if let data = try? JSONEncoder().encode(authorLikeBoost) {
            UserDefaults.standard.set(data, forKey: authorLikeKey)
        }
        if let data = try? JSONEncoder().encode(contentSkipPenalty) {
            UserDefaults.standard.set(data, forKey: contentSkipKey)
        }
    }

    private func persist() {
        UserDefaults.standard.set(Array(hiddenPostIDs.prefix(2_000)), forKey: hideKey)
        UserDefaults.standard.set(Array(notInterestedPostIDs.prefix(2_000)), forKey: notInterestedKey)
        persistAffinity()
        if let data = try? JSONEncoder().encode(authorPenalties) {
            UserDefaults.standard.set(data, forKey: authorPenaltyKey)
        }
    }
}

// MARK: - Home feed mode (legacy)

/// Dual chips removed — home is one Phase-0 recsys stream (`homeForYou` policy:
/// following priority + discovery). Kept as a thin alias for any residual call sites.
enum HomeFeedMode: String, CaseIterable, Identifiable, Sendable {
    case forYou

    var id: String { rawValue }
    var title: String { "Home" }
    var surface: RecommendationSurface { .homeForYou }
}
