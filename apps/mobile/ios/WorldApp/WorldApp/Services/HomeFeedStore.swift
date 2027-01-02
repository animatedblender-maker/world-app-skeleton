import Foundation
import Observation
import SwiftUI
import UIKit

/// Cursor page for home feed — opaque to the UI.
struct HomeFeedPage: Sendable {
    let items: [CountryPost]
    /// Opaque `before` cursor (ISO8601 createdAt of last item) for GraphQL `recentPosts(before:)`.
    let nextCursor: String?
    let hasMore: Bool
    let feedSessionId: String
}

/// Shadow card while a video (or video share) is uploading — first feed card under home rails.
struct FeedUploadPlaceholder: Identifiable, Equatable {
    let id: String
    var caption: String
    var previewImage: UIImage?
    /// 0…1
    var progress: Double
    var phaseLabel: String
    var isHub: Bool
    var failedMessage: String?

    var progressText: String {
        if let failedMessage { return failedMessage }
        let pct = Int((min(1, max(0, progress)) * 100).rounded())
        return "\(phaseLabel) · \(pct)%"
    }
}

/// Home-feed state machine: cache → first page → prefetch → SWR.
/// Keeps heavy work out of `FeedView` (architecture phase 1–3 for this stage).
@MainActor
@Observable
final class HomeFeedStore {
    static let shared = HomeFeedStore()

    /// Full in-memory pool (not all rendered — `windowLimit` controls LazyVStack).
    private(set) var posts: [CountryPost] = []
    /// How many posts the list may render (snaps to full pool — LazyVStack virtualizes).
    private(set) var windowLimit = 12
    private(set) var isBootstrapping = true
    private(set) var isRefreshing = false
    private(set) var isLoadingMore = false
    private(set) var hasMore = true
    private(set) var errorMessage: String?
    private(set) var feedSessionId = UUID().uuidString
    /// True once we painted anything (cache/demo/network).
    private(set) var didPaint = false
    /// Launch SLOs: emit visible/interactive once at first scrollable paint (not after full reshape).
    private var didEmitLaunchPaintMilestones = false
    /// Uploading / sharing video shadows — first cards under Sparks / Continue / New rails.
    private(set) var pendingUploads: [FeedUploadPlaceholder] = []
    /// Single home surface — Phase-0 recsys (following priority + discovery in one stream).
    private let homeSurface: RecommendationSurface = .homeForYou

    private var nextCursor: String?
    /// App Review thin catalog — server returned intentional empty; never refill from
    /// ContentCache, Sparks/Hubs top-ups, or seed_catalog_public endless walk.
    private var catalogForcedEmpty = false
    /// Bumps cancel obsolete network merges / load-more.
    private var generation = 0
    private var pendingLoadMoreTask: Task<Void, Never>?
    /// True for the whole loadMore body — spinner `isLoadingMore` alone allowed parallel storms.
    private var loadMoreInFlight = false
    /// Architecture: if near-tail while in-flight, run one more page when the flight ends.
    private var loadMoreQueuedNearTail = false
    /// Coalesced delayed drain after fling-queued load-more (cells may not re-fire onAppear).
    private var pendingDrainTask: Task<Void, Never>?
    /// Empty thin/top-up pages (filtered viewed) — forceNetwork follow-ups per generation.
    private var emptyAppendRetriesThisGeneration = 0
    /// Endless Home: never stop retrying empty pages — only back off between attempts.
    private let maxEmptyAppendRetries = 10_000
    /// Bumps on every load-more finish (including empty) so FeedView's sentinel `.task` re-fires
    /// when `windowLimit` did not grow — otherwise the absolute bottom goes quiet forever.
    private(set) var endlessLoadEpoch = 0
    /// Architecture §5 — retry the same key after timeout; clear only on success.
    private var pendingFeedIdempotencyKey: String?
    /// Consecutive `/v1/feed` timeouts/500s on the same thin cursor.
    private var thinFeedFailStreak = 0
    /// After repeated thin failures, skip `/v1/feed` briefly and top up from Sparks/Hubs.
    private var thinFeedCoolUntil: Date?
    /// Soft recycle pass when unique network + catalog slices run dry — feed never ends.
    private var recyclePass = 0
    /// Retains block observer for `.scrollBudgetDidSettle`.
    private var scrollSettleObserver: NSObjectProtocol?
    /// New every app open / pull-to-refresh → different share mix.
    private var sessionRankSeed: UInt64 = UInt64.random(in: 1...UInt64.max)
    private var sessionFollowingIDs: Set<String> = []
    private var sessionMyUserID: String?
    /// True once the user has seen/scrolled a row this session — blocks head-replacing network merges.
    private var userEngagedThisSession = false
    /// Most recent on-screen row — soft-merge must pin through here so the watched card never vanishes.
    private var lastVisiblePostID: String?
    private var lastVisibleIndex: Int = 0
    /// EWMA card height — maps UIScrollView contentOffset → feed index (Instagram-style).
    private var estimatedRowHeight: CGFloat = 520
    private var lastScrollWarmAt: Date = .distantPast
    /// Last open's head IDs — demoted on the next fresh session so Feed isn't identical every launch.
    /// v3: only last open's head (≤36). v2 merged up to 120 and starved video density.
    private static let lastHeadDefaultsKey = "home.feed.lastHeadIDs.v3"
    /// Canonical @matterya welcome post — pin once at top until the user has seen it.
    private static let officialWelcomePostID = "afb52c5b-2218-4b78-afdf-b2b6f4327602"
    private static let officialWelcomeSeenKey = "matterya.home.officialWelcomeSeen.v1"
    private var cachedOfficialWelcome: CountryPost?

    /// Network page size — max the client allows (`SurfacePageClient` clamps at 64).
    private let pageSize = 64
    private let windowPageSize = 64
    /// First paint window — then unlock full pool (LazyVStack virtualizes).
    private let firstWindow = 24
    /// Prefetch once the finger is past ~20% of the pool (never wait near the end).
    private let prefetchRatio = 0.20
    /// Request next batch when ~60 cards remain (never wait at the absolute end).
    private let nearTailRemaining = 60
    /// Keep a deep pool so scroll rarely hits network — fill further in background.
    private let minBufferedPool = 200
    /// Minimum unconsumed pool rows ahead of `lastVisibleIndex` before we stop topping up.
    private let minAheadOfFinger = 80
    /// Background fill target after first paint (walk cursor as far as inventory allows).
    private let backgroundFillTarget = 2_000
    private let backgroundFillMaxPasses = 40

    private init() {
        scrollSettleObserver = NotificationCenter.default.addObserver(
            forName: .scrollBudgetDidSettle,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.drainQueuedLoadMoreIfNeeded()
            }
        }
        // Bunny-only: unsynced LongForm 404 → drop card so Feed never sits white.
        NotificationCenter.default.addObserver(
            forName: .bunnyHotPathUnavailable,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let postID = note.userInfo?["postID"] as? String
            Task { @MainActor in
                self?.dropBunnyHotPathMiss(postID: postID)
            }
        }
        // LongForm confirmed on Bunny → admit into pool (was held out until probe OK).
        NotificationCenter.default.addObserver(
            forName: .bunnyHotPathAvailable,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let postID = note.userInfo?["postID"] as? String
            Task { @MainActor in
                self?.admitBunnyHotPathHit(postID: postID)
            }
        }
    }

    /// LongForm held out of the pool until Bunny probe returns 2xx (no black wait).
    private var pendingBunnyAdmit: [String: CountryPost] = [:]

    /// Remove a known Bunny CDN miss from the Home pool (session-only; not DeletedPosts).
    /// Always refill — LongForm 404 storms used to shrink the pool until Feed felt finite.
    func dropBunnyHotPathMiss(postID: String?) {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return }
        let before = posts.count
        if let postID, !postID.isEmpty {
            posts.removeAll { $0.id == postID || $0.sharedPostID == postID }
            pendingBunnyAdmit.removeValue(forKey: postID)
        }
        posts = applyBunnyOnlyFilter(posts)
        if posts.count != before {
            #if DEBUG
            print("[HomeFeed] bunnyMissDrop pool=\(posts.count) was=\(before)")
            #endif
            // Keep LazyVStack window on the live pool (do not leave window past end).
            if windowLimit > posts.count {
                windowLimit = max(firstWindow, posts.count)
            }
            hasMore = true
            loadMoreQueuedNearTail = true
            // Immediate Sparks/network top-up so endless Feed never dies mid-scroll.
            requestLoadMore(forceNetwork: true)
        }
    }

    /// After LongForm Range probe succeeds, put the held card back into the live pool.
    func admitBunnyHotPathHit(postID: String?) {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return }
        guard let postID, !postID.isEmpty,
              let post = pendingBunnyAdmit.removeValue(forKey: postID)
        else { return }
        guard !BunnyHotPathGate.shared.shouldHideFromFeed(post) else { return }
        guard !posts.contains(where: { $0.id == postID }) else { return }
        posts.append(post)
        #if DEBUG
        print("[HomeFeed] bunnyAdmit=\(postID.prefix(8)) pool=\(posts.count)")
        #endif
        hasMore = true
    }

    /// Bunny-only pool: stash unconfirmed LongForm for later admit; drop R2-only / misses.
    private func applyBunnyOnlyFilter(_ input: [CountryPost]) -> [CountryPost] {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return input }
        var kept: [CountryPost] = []
        kept.reserveCapacity(input.count)
        for post in input {
            if BunnyHotPathGate.shared.shouldHideFromFeed(post) {
                if let raw = MediaURLResolver.videoURL(for: post, applyHotPathGate: false) {
                    let play = MediaURLResolver.bunnyCDNURL(rewriting: raw) ?? raw
                    if MediaURLResolver.looksLikeBunnyCDNURL(play),
                       MediaURLResolver.isLongFormPlaybackURL(play),
                       !BunnyHotPathGate.shared.isMissing(postID: post.id),
                       !BunnyHotPathGate.shared.isMissing(url: play) {
                        pendingBunnyAdmit[post.id] = post
                    }
                }
                continue
            }
            kept.append(post)
        }
        return kept
    }

    private func refreshSessionRankingContext() async {
        sessionRankSeed = UInt64.random(in: 1...UInt64.max)
            ^ UInt64(Date().timeIntervalSince1970 * 1_000_000)
        sessionFollowingIDs = await FollowService.shared.followingIDs()
        sessionMyUserID = ContentCache.shared.cachedProfile()?.userID
            ?? AuthService.shared.currentUser?.id
    }

    /// Refresh follow/me ids without reshuffling session seed (stable head while watching).
    private func refreshFollowingContextOnly() async {
        sessionFollowingIDs = await FollowService.shared.followingIDs()
        sessionMyUserID = ContentCache.shared.cachedProfile()?.userID
            ?? AuthService.shared.currentUser?.id
    }

    /// Hide / not interested — remove from list + persist feedback.
    func applyNegativeFeedback(postID: String, kind: FeedNegativeKind) {
        guard let post = posts.first(where: { $0.id == postID }) else {
            // Still remove if already gone from pool but UI holds id.
            posts.removeAll { $0.id == postID }
            return
        }
        switch kind {
        case .hide:
            FeedFeedbackStore.shared.hide(post: post)
        case .notInterested:
            FeedFeedbackStore.shared.notInterested(post: post)
        }
        withAnimation(MatteryaMotion.insert) {
            posts.removeAll { $0.id == postID }
        }
    }

    enum FeedNegativeKind {
        case hide
        case notInterested
    }

    /// Session order + hard hide of already-viewed posts (open / reload / app open / load-more).
    /// Phase-0 recsys: unviewed → following first → discovery, then constrained re-rank.
    /// Heavy compose runs **off MainActor** when the pool is large (IG-class: never block scroll).
    private func rankForSession(_ posts: [CountryPost]) -> [CountryPost] {
        // Tiny pools stay sync (first paint / empty). Large pools should use `rankForSessionAsync`.
        if posts.count > 48 {
            // Fallback sync path if caller forgot async — still correct, just heavier.
            // Prefer `rankForSessionAsync` from load paths.
        }
        return rankForSessionSync(posts)
    }

    /// Off-main compose for network / load-more paths (never freezes UI on 80–200 candidates).
    private func rankForSessionAsync(_ posts: [CountryPost]) async -> [CountryPost] {
        let cleaned = FeedFeedbackStore.shared.filterOutFeedback(posts.dedupeHomeFeedContent())
        let surface = homeSurface
        let policy = surface.policy
        let following = sessionFollowingIDs
        let myUser = sessionMyUserID
        let seed = sessionRankSeed
        let blocked = Set(BlockService.shared.blocked.map(\.userID))
        let snap = FeedFeedbackStore.shared.affinitySnapshot()
        let penalizedAuthors = Set(snap.penalties.filter { $0.value >= 0.7 }.map(\.key))
        let blockedUnion = blocked.union(penalizedAuthors)
        let affinity = FeedCompositionEngine.AffinityContext(
            authorLikes: snap.likes,
            contentSkips: snap.skips,
            authorPenalties: snap.penalties
        )
        let sessionId = feedSessionId
        let pageSize = policy.pageSize
        let warmPool = posts

        let local: [CountryPost] = await Task.detached(priority: .userInitiated) {
            let baseline = SparkDiscoveryEngine.sessionHomeFeedOrder(
                cleaned,
                followingIDs: following,
                myUserID: myUser,
                sessionSeed: seed
            )
            let composed = FeedCompositionEngine.compose(
                candidates: baseline,
                policy: policy,
                blockedAuthorIDs: blockedUnion,
                alreadyServedIDs: [],
                followingIDs: following,
                limit: max(baseline.count, pageSize),
                sessionSeed: seed,
                affinity: affinity
            )
            let ranked = composed.isEmpty ? baseline : composed
            // sessionHomeFeedOrder drops viewed — restore depth + video from the warm pool.
            let dense = Self.ensureVideoDenseHead(
                ranked,
                warmPool: warmPool,
                headSize: max(24, pageSize),
                minVideos: 8
            )
            return Self.ensureMinimumFeedDepth(dense, warmPool: warmPool, minimum: max(24, pageSize))
        }.value

        if !local.isEmpty {
            RecommendationDecisionLog.shared.logServedPage(
                surface: surface,
                requestID: sessionId,
                items: local.prefix(pageSize).enumerated().map { i, post in
                    RecommendationDecisionLog.ServedItem(
                        postID: post.id,
                        authorID: post.authorID,
                        sources: following.contains(post.authorID) ? ["following"] : ["explore"],
                        position: i
                    )
                }
            )
        }
        return local
    }

    private func rankForSessionSync(_ posts: [CountryPost]) -> [CountryPost] {
        let cleaned = FeedFeedbackStore.shared.filterOutFeedback(posts.dedupeHomeFeedContent())
        let surface = homeSurface
        let policy = surface.policy

        let baseline = SparkDiscoveryEngine.sessionHomeFeedOrder(
            cleaned,
            followingIDs: sessionFollowingIDs,
            myUserID: sessionMyUserID,
            sessionSeed: sessionRankSeed
        )

        let blocked = Set(BlockService.shared.blocked.map(\.userID))
        let snap = FeedFeedbackStore.shared.affinitySnapshot()
        let penalizedAuthors = Set(snap.penalties.filter { $0.value >= 0.7 }.map(\.key))
        let affinity = FeedCompositionEngine.AffinityContext(
            authorLikes: snap.likes,
            contentSkips: snap.skips,
            authorPenalties: snap.penalties
        )
        let composed = FeedCompositionEngine.compose(
            candidates: baseline,
            policy: policy,
            blockedAuthorIDs: blocked.union(penalizedAuthors),
            alreadyServedIDs: [],
            followingIDs: sessionFollowingIDs,
            limit: max(baseline.count, policy.pageSize),
            sessionSeed: sessionRankSeed,
            affinity: affinity
        )
        let ranked = composed.isEmpty ? baseline : composed
        let dense = Self.ensureVideoDenseHead(
            ranked,
            warmPool: posts,
            headSize: max(24, policy.pageSize),
            minVideos: 8
        )
        let local = Self.ensureMinimumFeedDepth(
            dense,
            warmPool: posts,
            minimum: max(24, policy.pageSize)
        )
        if !local.isEmpty {
            RecommendationDecisionLog.shared.logServedPage(
                surface: surface,
                requestID: feedSessionId,
                items: local.prefix(policy.pageSize).enumerated().map { i, post in
                    RecommendationDecisionLog.ServedItem(
                        postID: post.id,
                        authorID: post.authorID,
                        sources: sessionFollowingIDs.contains(post.authorID) ? ["following"] : ["explore"],
                        position: i
                    )
                }
            )
        }
        return local
    }

    /// Id + content-key unique — share + original of the same clip must not both appear.
    nonisolated private static func uniqueFeedPosts(_ posts: [CountryPost]) -> [CountryPost] {
        var seenIDs = Set<String>()
        var seenKeys = Set<String>()
        var out: [CountryPost] = []
        out.reserveCapacity(posts.count)
        for post in posts {
            guard seenIDs.insert(post.id).inserted else { continue }
            let key = post.homeFeedContentKey
            if !key.isEmpty, !seenKeys.insert(key).inserted { continue }
            out.append(post)
        }
        return out
    }

    /// Never paint / rank down to a handful of cards — that stuck Home on 1 post + spinner.
    /// Pad from warm-pool with **unviewed** rows only — seen posts are never re-recommended.
    nonisolated private static func ensureMinimumFeedDepth(
        _ ranked: [CountryPost],
        warmPool: [CountryPost],
        minimum: Int
    ) -> [CountryPost] {
        var out = uniqueFeedPosts(ranked)
        guard out.count < minimum else { return out }
        var seenIDs = Set(out.map(\.id))
        var seenKeys = Set(out.map(\.homeFeedContentKey).filter { !$0.isEmpty })
        for post in warmPool {
            // Launch rule: once seen, never recommend again (images + video).
            if SparkDiscoveryEngine.isViewed(post) { continue }
            guard seenIDs.insert(post.id).inserted else { continue }
            let key = post.homeFeedContentKey
            if !key.isEmpty, !seenKeys.insert(key).inserted { continue }
            out.append(post)
            if out.count >= minimum { break }
        }
        return out
    }

    /// When unviewed video is thin, `sessionHomeFeedOrder` drops the LRV floor and Home
    /// collapses to photos. Interleave least-recently-viewed videos into the head.
    /// `nonisolated` so `rankForSessionAsync` can call it from `Task.detached`.
    nonisolated private static func ensureVideoDenseHead(
        _ ranked: [CountryPost],
        warmPool: [CountryPost],
        headSize: Int,
        minVideos: Int
    ) -> [CountryPost] {
        guard !ranked.isEmpty else { return ranked }
        let headN = min(headSize, ranked.count)
        let head = Array(ranked.prefix(headN))
        let videoInHead = head.reduce(into: 0) { n, p in
            if !isHomeImageCard(p) { n += 1 }
        }
        if videoInHead >= minVideos { return ranked }

        let headIDs = Set(head.map(\.id))
        let need = minVideos - videoInHead
        // Only unviewed video fillers — never re-recommend a watched clip to densify head.
        var fillers = SparkDiscoveryEngine.rankForDiscovery(
            warmPool.filter {
                !isHomeImageCard($0)
                    && !headIDs.contains($0.id)
                    && !SparkDiscoveryEngine.isViewed($0)
            }
        )
        if fillers.isEmpty {
            fillers = SparkDiscoveryEngine.rankForDiscovery(
                ranked.dropFirst(headN).filter {
                    !isHomeImageCard($0) && !SparkDiscoveryEngine.isViewed($0)
                }
            )
        }
        guard !fillers.isEmpty else { return ranked }

        var out = ranked
        var insertAt = 0
        var used = 0
        var fillerIdx = 0
        while used < need, fillerIdx < fillers.count, insertAt <= out.count {
            // Prefer odd slots so weave stays video-led (slot 0,2,4… stay open for cold).
            let slot = min(out.count, insertAt + (insertAt % 2 == 0 ? 1 : 0))
            let fill = fillers[fillerIdx]
            fillerIdx += 1
            if out.contains(where: { $0.id == fill.id }) { continue }
            out.insert(fill, at: min(slot, out.count))
            used += 1
            insertAt = slot + 2
        }
        return uniqueFeedPosts(out)
    }

    /// After a network page lands, ask the server ranker to personalize order (scale path).
    /// Never blocks first paint — call from load paths in the background.
    /// While the user is watching, only reorders **below** the on-screen window.
    func applyServerRankIfPossible() async {
        let snapshot = posts
        guard snapshot.count >= 4 else { return }
        // Four-lane /v1/feed (v3 cursor, base64 "v3|" → "djN8") already mixes
        // spark/hub/image/text — server recsys re-rank would clump kinds again.
        if let cur = nextCursor, cur.hasPrefix("djN8") || cur.hasPrefix("djJ8") {
            return
        }
        // Engaged: never reshuffle anything the user can see (or just watched).
        let pinCount: Int
        if userEngagedThisSession {
            pinCount = pinnedPrefixCount(poolCount: snapshot.count)
            // Nothing useful to re-rank below a deep pin — skip the round-trip.
            if pinCount >= snapshot.count - 2 { return }
        } else {
            pinCount = min(6, snapshot.count)
        }
        let surface = homeSurface
        let ranked = await RecommendationClient.rankPosts(
            snapshot,
            surface: surface,
            sessionId: feedSessionId,
            followingIDs: sessionFollowingIDs,
            limit: min(snapshot.count, 100)
        )
        guard ranked.map(\.id) != snapshot.map(\.id) else { return }
        let head = Array(snapshot.prefix(pinCount))
        let headIDs = Set(head.map(\.id))
        let tail = ranked.filter { !headIDs.contains($0.id) }
        // Keep any local-only ids (non-UUID seeds) that server dropped.
        var used = headIDs.union(tail.map(\.id))
        let orphans = snapshot.filter { used.insert($0.id).inserted }
        // Re-weave under the pin — server reorder alone re-clumps photos/kinds.
        let wovenTail = Self.weaveWrittenAmongMedia(tail + orphans)
        let merged = head + wovenTail
        guard merged.map(\.id) != snapshot.map(\.id) else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { posts = merged }
    }

    /// How many leading posts must stay frozen in place while the user is mid-watch.
    private func pinnedPrefixCount(poolCount: Int) -> Int {
        guard poolCount > 0 else { return 0 }
        // Freeze the full painted window + a couple ahead of the focused row.
        let byWindow = windowLimit
        let byFocus = lastVisibleIndex + 3
        return min(poolCount, max(byWindow, byFocus, firstWindow))
    }

    private func persistedLastHeadIDs() -> [String] {
        UserDefaults.standard.stringArray(forKey: Self.lastHeadDefaultsKey) ?? []
    }

    /// Remember what the user just saw at the top so the next cold open can demote it.
    /// Only the **latest** on-screen head (≤36) — never accumulate across opens.
    /// A 120-id merge demoted almost every video to the tail and left Home as a photo pile.
    private func rememberDisplayedHead() {
        let ids = Array(displayedPosts.prefix(36).map(\.id))
        guard !ids.isEmpty else { return }
        UserDefaults.standard.set(ids, forKey: Self.lastHeadDefaultsKey)
    }

    /// Put last-open head at the tail — API `/v1/feed` is newest-first and otherwise repeats.
    /// Image cards are hard-dropped (not demoted): they never get video `onViewed`, so without
    /// this the same Reddit photos resurface every refresh while videos rotate.
    private func demoteRecentHead(_ posts: [CountryPost]) -> [CountryPost] {
        // Cap demote set — stale oversized keys from older builds poisoned video density.
        let recent = Set(persistedLastHeadIDs().prefix(36))
        guard !recent.isEmpty else { return posts }
        var fresh: [CountryPost] = []
        var stale: [CountryPost] = []
        fresh.reserveCapacity(posts.count)
        for post in posts {
            if recent.contains(post.id) {
                if Self.isHomeImageCard(post) { continue }
                stale.append(post)
            } else {
                fresh.append(post)
            }
        }
        guard !fresh.isEmpty else { return posts }
        return fresh + stale
    }

    nonisolated private static func isHomeImageCard(_ post: CountryPost) -> Bool {
        PlayPlatformBridge.isHomeImageCard(post)
    }

    /// On reshape: if page-1 is mostly last session's head, walk the cursor for new IDs.
    private func expandFreshHead(
        initial: [CountryPost],
        startingCursor: String?
    ) async -> (items: [CountryPost], cursor: String?) {
        var pooled = initial
        var cursor = startingCursor
        let recent = Set(persistedLastHeadIDs())
        let freshCount = pooled.filter { !recent.contains($0.id) }.count
        // Already a deep fresh head — skip extra round-trips on the critical path.
        if freshCount >= 64 || cursor == nil { return (pooled, cursor) }

        var seen = Set(pooled.map(\.id))
        for _ in 0..<16 {
            guard let cur = cursor, !cur.isEmpty else { break }
            guard let page = await SurfacePageClient.fetchHomeFeed(
                limit: pageSize,
                cursor: cur,
                session: feedSessionId
            ) else { break }
            cursor = page.nextCursor
            // Delivery ledger can return items=0 with next=true — keep walking.
            if page.items.isEmpty {
                if page.nextCursor == nil { break }
                continue
            }
            for post in page.items where seen.insert(post.id).inserted {
                pooled.append(post)
            }
            let fresh = pooled.filter { !recent.contains($0.id) }.count
            if fresh >= 64 { break }
            if page.nextCursor == nil { break }
        }
        return (pooled, cursor)
    }

    /// After first paint: keep pulling `/v1/feed` in the background until the pool is deep
    /// or the cursor ends — user should not wait at the bottom for the next 50+.
    private func scheduleBackgroundInventoryFill(generation gen: Int) {
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            // Let first paint + lite warm settle before the network storm.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard gen == self.generation, !self.catalogForcedEmpty else { return }
            await self.ensureBufferedPool(
                targetOverride: self.backgroundFillTarget,
                maxPasses: self.backgroundFillMaxPasses
            )
        }
    }

    var displayedPosts: [CountryPost] {
        let window = Array(posts.prefix(windowLimit))
        return BunnyHotPathGate.shared.filterFeedPosts(window)
    }

    var showsSkeleton: Bool {
        isBootstrapping && posts.isEmpty
    }

    // MARK: - Lifecycle

    /// New browsing session (app open / 5+ min away / pull).
    /// - Parameter forceReplace: pull-to-refresh / explicit reshuffle — rebuilds the whole list.
    ///   Default **false**: after the first paint, network only soft-merges so a late
    ///   first-paint response never rips out the row the user is already watching.
    ///
    /// Runs **detached** so SwiftUI `.task(id:)` cancellation (launch generation bump)
    /// cannot abort `/v1/feed` mid-flight and leave an empty feed.
    func beginFreshSession(forceReplace: Bool = false) async {
        let work = Task.detached(priority: .userInitiated) { @MainActor in
            await HomeFeedStore.shared.runFreshSession(forceReplace: forceReplace)
        }
        // If the caller is cancelled, still let work finish applying posts.
        _ = await work.result
    }

    /// Butter-Smooth: `app_start_to_feed_visible` / `interactive` at first scrollable paint.
    /// Do not wait for thin-network reshape finish (that was the 4.3s Grafana lie).
    func noteLaunchPaintMilestonesIfNeeded(source: String) {
        guard !didEmitLaunchPaintMilestones else { return }
        guard didPaint, !posts.isEmpty else { return }
        didEmitLaunchPaintMilestones = true
        let meta = [
            "source": source,
            "posts": "\(posts.count)",
            "didPaint": "1",
        ]
        PerformanceTelemetry.milestoneFromLaunch(
            "app_start_to_feed_visible",
            surface: "feed",
            meta: meta
        )
        PerformanceTelemetry.milestoneFromLaunch(
            "app_start_to_feed_interactive",
            surface: "feed",
            meta: meta
        )
        PerformanceTelemetry.flushSoon()
    }

    /// App Store / Simulator capture seed — bypasses network wipe.
    func applyScreenshotSeed(_ seed: [CountryPost]) {
        guard ScreenshotMode.isActive, !seed.isEmpty else { return }
        feedSessionId = UUID().uuidString
        applyPosts(Array(seed.prefix(28)), replace: true, sessionId: feedSessionId, alreadyRanked: true)
        isBootstrapping = false
        didPaint = true
        isRefreshing = false
        hasMore = false
        errorMessage = nil
        noteLaunchPaintMilestonesIfNeeded(source: "screenshot_seed")
    }

    private func runFreshSession(forceReplace: Bool) async {
        generation += 1
        let gen = generation
        emptyAppendRetriesThisGeneration = 0
        endlessLoadEpoch = 0
        errorMessage = nil
        nextCursor = nil
        thinFeedFailStreak = 0
        thinFeedCoolUntil = nil
        hasMore = true
        let paintedBefore = didPaint && !posts.isEmpty
        // Only show refresh chrome when the list was already on screen (pull / reshape).
        isRefreshing = forceReplace && paintedBefore

        // Screenshot Mode: keep seeded posts; never replace with empty /v1/feed.
        if ScreenshotMode.isActive {
            if posts.isEmpty, let cached = ContentCache.shared.posts(for: .homeFeed), !cached.isEmpty {
                applyScreenshotSeed(cached)
            }
            isBootstrapping = false
            isRefreshing = false
            return
        }

        // App Review account — empty Home before any ContentCache / Sparks / GraphQL refill.
        // Normal accounts must never stay stuck in a prior Review empty lock.
        ReviewThinCatalog.refreshFromSession()
        if ReviewThinCatalog.isActive {
            lockCatalogForcedEmpty()
            return
        }
        catalogForcedEmpty = false

        if forceReplace {
            // Snapshot on-screen head before wipe so Reddit image cards (no video
            // onViewed) are hard-excluded from the reshuffled pool.
            rememberDisplayedHead()
            // Drop poisoned multi-session demote lists from older builds.
            if persistedLastHeadIDs().count > 40 {
                UserDefaults.standard.set(
                    Array(persistedLastHeadIDs().prefix(36)),
                    forKey: Self.lastHeadDefaultsKey
                )
            }
            for post in displayedPosts where Self.isHomeImageCard(post) {
                SparkDiscoveryEngine.markWatched(post)
            }
            userEngagedThisSession = false
            lastVisiblePostID = nil
            lastVisibleIndex = 0
            feedSessionId = UUID().uuidString
            recyclePass = 0
            catalogForcedEmpty = false
            windowLimit = firstWindow
            PostsService.shared.resetHomeFeedSparkPager()
            // Keep disk cache for instant paint — overwrite after thin succeeds.
            SparkDiscoveryEngine.beginNewBrowseSession()
            sessionRankSeed = UInt64.random(in: 1...UInt64.max)
                ^ UInt64(Date().timeIntervalSince1970 * 1_000_000)
        } else if posts.isEmpty {
            feedSessionId = UUID().uuidString
            sessionRankSeed = UInt64.random(in: 1...UInt64.max)
                ^ UInt64(Date().timeIntervalSince1970 * 1_000_000)
        }

        // 1) Instant disk paint — never wait on GraphQL / Frame0 / strip discover.
        // Skip when a prior Review thin lock is still set (avoids flash-then-wipe).
        // CRITICAL: do NOT run greedyRerank/rankForSessionSync on this tick — that
        // ICU-parsed every media JSON on main and FRONTBOARD-killed launch (0x8BADF00D).
        if !catalogForcedEmpty, posts.isEmpty || forceReplace {
            if let cached = ContentCache.shared.posts(for: .homeFeed) {
                let pool = Self.liveOnlyPosts(
                    BlockService.shared.filterPosts(cached.excludingMoments().forHomeFeed())
                )
                if !pool.isEmpty {
                    // Cheap demote only — full compose ranks after first paint.
                    let fast = Self.weaveWrittenAmongMedia(demoteRecentHead(pool))
                    applyPosts(
                        Array(fast.prefix(24)),
                        replace: true,
                        sessionId: feedSessionId,
                        alreadyRanked: true
                    )
                    isBootstrapping = false
                    didPaint = true
                    isRefreshing = false
                    noteLaunchPaintMilestonesIfNeeded(source: "disk_cache")
                    Task { await warmHead(lite: true) }
                    // Soft rank after paint if the user has not scrolled yet.
                    let genCapture = gen
                    let seedPool = pool
                    Task(priority: .utility) { [weak self] in
                        guard let self else { return }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        guard genCapture == self.generation, !self.userEngagedThisSession else { return }
                        let ranked = Self.weaveWrittenAmongMedia(
                            self.demoteRecentHead(self.rankForSessionSync(seedPool))
                        )
                        guard genCapture == self.generation, !self.userEngagedThisSession else { return }
                        self.applyPosts(
                            Array(ranked.prefix(max(24, self.posts.count))),
                            replace: true,
                            sessionId: self.feedSessionId,
                            alreadyRanked: true
                        )
                    }
                } else if posts.isEmpty {
                    isBootstrapping = true
                }
            } else if posts.isEmpty {
                isBootstrapping = true
            }
        }

        // 2) Thin feed only on the critical path (following refresh off-path).
        Task(priority: .utility) { await self.refreshFollowingContextOnly() }
        // Fresh session: wider first page + session id so server rotates the mix.
        let thinLimit = forceReplace ? 48 : 24
        let thin = await SurfacePageClient.fetchHomeFeed(
            limit: thinLimit,
            cursor: nil,
            session: feedSessionId
        )
        guard gen == generation else {
            isRefreshing = false
            return
        }

        if let thin {
            nextCursor = thin.nextCursor
            var livePool = thin.items
            // items=0 + nextCursor = delivery-ledger exhausted window — walk before GraphQL.
            // ONLY lock empty for the App Review tester — never for a normal empty page.
            if thin.reviewThin, ReviewThinCatalog.isReviewAccount {
                lockCatalogForcedEmpty()
            } else if livePool.isEmpty, thin.nextCursor != nil {
                // Empty ledger window — must walk before we can paint anything.
                let expanded = await expandFreshHead(initial: [], startingCursor: thin.nextCursor)
                livePool = expanded.items
                if let cur = expanded.cursor { nextCursor = cur }
            }
            // Paint the first thin page immediately. Do NOT await expandFreshHead while
            // the skeleton is up — that walked up to 8×~/v1/feed (~20–50s) on cold open
            // after a ContentCache bump (v9) and looked like a forever "Loading feed…".
            if catalogForcedEmpty {
                // already locked empty above
            } else if !livePool.isEmpty {
                catalogForcedEmpty = false
                // CRITICAL PATH: live filter + demote + weave only. Full compose rank
                // after paint — ranking here made cold open / Hubs-on-Feed feel dead.
                var rankedFast = Self.liveOnlyPosts(livePool)
                if rankedFast.isEmpty { rankedFast = livePool }
                if forceReplace || !paintedBefore {
                    rankedFast = Self.weaveWrittenAmongMedia(demoteRecentHead(rankedFast))
                } else {
                    rankedFast = Self.weaveWrittenAmongMedia(rankedFast)
                }
                // Paint a thin head fast; background fill walks the cursor deep (≥50+).
                let head = Array(rankedFast.prefix(forceReplace ? 48 : 32))
                let shouldRankAfterPaint = forceReplace || !paintedBefore
                if !head.isEmpty {
                    // Never yank the list under a mid-scroll finger — cache may have
                    // painted, user scrolled, then thin network returned with forceReplace.
                    let scrolling =
                        userEngagedThisSession || ScrollBudget.isFlinging
                    if scrolling {
                        await softMergePreservingHead(head)
                    } else if forceReplace || !paintedBefore {
                        applyPosts(head, replace: true, sessionId: feedSessionId, alreadyRanked: true)
                        ContentCache.shared.setPosts(posts, for: .homeFeed)
                        rememberDisplayedHead()
                    } else {
                        await softMergePreservingHead(head)
                    }
                    isBootstrapping = false
                    didPaint = true
                    hasMore = thin.nextCursor != nil || head.count >= 8
                    noteLaunchPaintMilestonesIfNeeded(source: "thin_feed")
                    Task { await warmHead(lite: true) }
                    // Personalize off the finger — never block first frames.
                    if shouldRankAfterPaint {
                        let genCapture = gen
                        Task(priority: .utility) { [weak self] in
                            guard let self else { return }
                            try? await Task.sleep(nanoseconds: 120_000_000)
                            guard genCapture == self.generation else { return }
                            await self.applyServerRankIfPossible()
                            let reshaped = self.demoteRecentHead(self.rankForSessionSync(self.posts))
                            guard genCapture == self.generation, !reshaped.isEmpty else { return }
                            if self.userEngagedThisSession || ScrollBudget.isFlinging {
                                await self.softMergePreservingHead(reshaped)
                            } else {
                                self.applyPosts(reshaped, replace: true, sessionId: self.feedSessionId, alreadyRanked: true)
                            }
                        }
                    }

                    // Always fill inventory in the background after paint (not only pull-to-refresh).
                    scheduleBackgroundInventoryFill(generation: gen)

                    // Extra reshape walk when forcing a fresh head.
                    if forceReplace, let cur = thin.nextCursor, !cur.isEmpty {
                        let genCapture = gen
                        let seed = head
                        let sessionCapture = feedSessionId
                        Task(priority: .utility) { [weak self] in
                            guard let self else { return }
                            let expanded = await self.expandFreshHead(
                                initial: seed,
                                startingCursor: cur
                            )
                            guard genCapture == self.generation else { return }
                            if let c = expanded.cursor { self.nextCursor = c }
                            let more = Self.liveOnlyPosts(expanded.items)
                            guard more.count > seed.count else { return }
                            let ranked = self.demoteRecentHead(self.rankForSessionSync(more))
                            guard genCapture == self.generation else { return }
                            if self.userEngagedThisSession || ScrollBudget.isFlinging {
                                await self.softMergePreservingHead(ranked)
                            } else {
                                self.applyPosts(
                                    Array(ranked.prefix(max(64, self.posts.count))),
                                    replace: true,
                                    sessionId: sessionCapture,
                                    alreadyRanked: true
                                )
                                ContentCache.shared.setPosts(self.posts, for: .homeFeed)
                            }
                            await self.ensureBufferedPool(
                                targetOverride: self.backgroundFillTarget,
                                maxPasses: self.backgroundFillMaxPasses
                            )
                        }
                    }
                }
            }
            // Normal accounts: empty thin head falls through to Sparks / GraphQL top-ups below.
        }
        if posts.isEmpty, !catalogForcedEmpty {
            // Surface Sparks only — never GraphQL discover stampede on cold open (-1001 storm).
            let sparkPage = await SurfacePageClient.fetchSparks(limit: 40)
            if sparkPage?.reviewThin == true, ReviewThinCatalog.isReviewAccount {
                lockCatalogForcedEmpty()
            } else {
                let liveRaw = sparkPage?.items ?? []
                if let cur = sparkPage?.nextCursor { nextCursor = cur }
                guard gen == generation else {
                    isRefreshing = false
                    return
                }
                let ranked = Self.weaveWrittenAmongMedia(
                    demoteRecentHead(rankForSessionSync(Self.liveOnlyPosts(liveRaw)))
                )
                if !ranked.isEmpty {
                    applyPosts(Array(ranked.prefix(36)), replace: true, sessionId: feedSessionId, alreadyRanked: true)
                    ContentCache.shared.setPosts(posts, for: .homeFeed)
                    rememberDisplayedHead()
                    didPaint = true
                    hasMore = sparkPage?.nextCursor != nil || ranked.count >= 8
                    noteLaunchPaintMilestonesIfNeeded(source: "sparks_fallback")
                    Task { await warmHead(lite: true) }
                }
            }
        }

        isBootstrapping = false
        isRefreshing = false
        recyclePass = 0

        if catalogForcedEmpty {
            return
        }

        // 3) Heavy work AFTER first paint + autoplay unlock — never AV under splash.
        // Keep post/thumb refill hot (653 cold-open starved this). Only AV concurrency
        // stays soft via ColdOpenGate / MediaBudget.
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            // Wait until cold-open gate opens (or give up after ~4s).
            for _ in 0..<40 {
                if FeedVideoFocus.shared.allowsFeedAVWarm { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard FeedVideoFocus.shared.allowsFeedAVWarm else { return }
            guard gen == self.generation, !self.catalogForcedEmpty else { return }
            let exclude = Set(self.posts.map(\.id))
            async let sparkTop = PostsService.shared.homeFeedSparkTopUp(
                excluding: exclude,
                limit: 16,
                forceRefresh: false
            )
            async let hubTop = PostsService.shared.homeFeedHubTopUp(
                excluding: exclude,
                limit: 6,
                forceRefresh: false
            )
            // No text top-up on the hot path — Home stays Sparks/Hubs-smooth; rare text comes from thin feed.
            let extra = (await sparkTop) + (await hubTop)
            guard gen == self.generation, !self.catalogForcedEmpty else { return }
            if !extra.isEmpty {
                await self.softMergePreservingHead(extra)
            }
            if self.posts.count < 16 {
                self.requestLoadMore()
            }
            await self.ensureBufferedPool()
        }
    }

    /// Wipe Home to intentional empty and stop every refill path.
    /// Only for the App Review tester — never call for a normal empty page.
    private func lockCatalogForcedEmpty() {
        guard ReviewThinCatalog.isReviewAccount else {
            catalogForcedEmpty = false
            return
        }
        catalogForcedEmpty = true
        applyPosts([], replace: true, sessionId: feedSessionId, alreadyRanked: true)
        ContentCache.shared.invalidate(.homeFeed)
        nextCursor = nil
        hasMore = false
        isBootstrapping = false
        didPaint = true
        isRefreshing = false
        #if DEBUG
        print("[HomeFeed] catalogForcedEmpty locked — skip cache/sparks/hub top-ups")
        #endif
    }

    /// Keep a deep post pool so scroll rarely hits "loading more".
    /// - Parameters:
    ///   - targetOverride: softer launch target (default `minBufferedPool`).
    ///   - maxPasses: cap network storms (default 12).
    func ensureBufferedPool(targetOverride: Int? = nil, maxPasses: Int = 16) async {
        if catalogForcedEmpty {
            hasMore = false
            return
        }
        let target = max(firstWindow, targetOverride ?? minBufferedPool)
        let passesCap = max(1, maxPasses)
        var guardPasses = 0
        var stagnant = 0
        var lastCount = posts.count
        // Endless Home: keep walking until the buffer is deep or generation changes.
        while posts.count < target, hasMore, !catalogForcedEmpty, guardPasses < passesCap {
            guardPasses += 1
            let gen = generation
            // Force network — don't only expand the local window.
            await loadMore(generation: gen, forceNetwork: true)
            guard gen == generation else { return }
            if posts.count <= lastCount {
                stagnant += 1
                // Brief pause then keep going — empty thin/viewed pages are transient.
                if stagnant >= 2 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                if stagnant >= 8 { break }
            } else {
                stagnant = 0
                lastCount = posts.count
            }
        }
    }

    /// Weave network rows under the live on-screen window.
    /// Mid-watch: never reorder or drop pinned posts (marking watched used to send the
    /// focused card to the viewed tail and replace it with strangers).
    private func softMergePreservingHead(_ incoming: [CountryPost]) async {
        let clean = Self.liveOnlyPosts(
            BlockService.shared.filterPosts(incoming.excludingMoments().forHomeFeed())
        )
        guard !clean.isEmpty else { return }

        // Already painted: never full-replace under the finger.
        // Engaged → pin the on-screen window. Pre-engage → pin a short head only so a
        // photo-heavy disk paint can still be reshaped by the network weave.
        if !posts.isEmpty {
            var pinCount = userEngagedThisSession
                ? pinnedPrefixCount(poolCount: posts.count)
                : min(6, posts.count)
            var head = Array(posts.prefix(pinCount))
            // Pre-engage photo-head reshape deferred to background rank — doing it
            // inline on every soft-merge stalled Feed scroll under the finger.
            // Rebuild-aware: anything not in the (possibly reshaped) head is "below".
            var seen = Set(head.map(\.id))
            var contentKeys = Set(head.map(\.homeFeedContentKey))

            var preservedBelow: [CountryPost] = []
            for post in posts where seen.insert(post.id).inserted {
                let key = post.homeFeedContentKey
                if !key.isEmpty { contentKeys.insert(key) }
                preservedBelow.append(post)
            }

            var newcomers: [CountryPost] = []
            for post in clean {
                guard seen.insert(post.id).inserted else { continue }
                let key = post.homeFeedContentKey
                if !key.isEmpty, !contentKeys.insert(key).inserted { continue }
                newcomers.append(post)
            }
            // Prefer unviewed below the pin; keep LRV videos so the tail stays video-dense.
            let cleanedBelow = Self.liveOnlyPosts(preservedBelow)
            let rankedNew = newcomers.isEmpty
                ? []
                : await rankForSessionAsync(newcomers)
            // Re-weave everything under the pin — newcomers alone used to append an image
            // block under a photo-heavy cache head.
            var wovenTail = Self.weaveWrittenAmongMedia(cleanedBelow + rankedNew)
            // Never soft-merge down to a stub feed — pad from newcomers/clean if thin.
            if head.count + wovenTail.count < firstWindow {
                wovenTail = Self.ensureMinimumFeedDepth(
                    wovenTail,
                    warmPool: clean + preservedBelow,
                    minimum: max(0, firstWindow - head.count)
                )
            }

            let merged = applyBunnyOnlyFilter(Self.uniqueFeedPosts(head + wovenTail))
            guard merged.map(\.id) != posts.map(\.id) else { return }
            // Never shrink the on-screen pool under the finger.
            guard merged.count >= min(posts.count, 8) || !userEngagedThisSession else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { posts = merged }
            hasMore = true
            ContentCache.shared.setPosts(
                Array(posts.prefix(ContentCache.maxCachedPosts)),
                for: .homeFeed
            )
            return
        }

        // Truly empty: first paint from this merge — weave, don't score-stack written.
        let ranked = await rankForSessionAsync(clean)
        let woven = applyBunnyOnlyFilter(Self.weaveWrittenAmongMedia(ranked.filter {
            (PlayPlatformBridge.isWrittenHomePost($0) && !Self.isHomeImageCard($0))
                || !SparkDiscoveryEngine.isViewed($0)
        }))
        guard !woven.isEmpty else { return }

        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            posts = woven
            windowLimit = min(windowLimit, max(firstWindow, min(posts.count, firstWindow)))
        }
        hasMore = true
        ContentCache.shared.setPosts(
            Array(posts.prefix(ContentCache.maxCachedPosts)),
            for: .homeFeed
        )
    }

    /// Home mix family — ShortForm Sparks vs TikTok vs Hubs vs image (variety weave).
    private enum HomeFeedKind: Equatable {
        case shortform, tiktok, hub, image, text

        static func classify(_ post: CountryPost) -> HomeFeedKind {
            if PlayPlatformBridge.isWrittenHomePost(post) {
                let mt = (post.mediaType ?? "").lowercased()
                if mt == "image" || mt == "photo" || mt == "gif" || post.feedImageURL != nil {
                    return .image
                }
                return .text
            }
            if PlayPlatformBridge.isHubFeedCardVideo(post)
                || PlayPlatformBridge.isHubCatalogContent(post)
                || post.externalRefType?.lowercased() == "hub" {
                return .hub
            }
            let mt = (post.mediaType ?? "").lowercased()
            if mt == "image" || mt == "photo" || mt == "gif" || (post.hasImage && !post.hasVideo) {
                return .image
            }
            let blob = [
                post.mediaURL ?? "",
                post.mediaPayload?.r2Key ?? "",
                post.thumbURL ?? "",
            ]
            .joined(separator: " ")
            .lowercased()
            if blob.contains("/shortform/") { return .shortform }
            if blob.contains("/longform/") { return .hub }
            if blob.contains("/posts/") { return .image }
            // TikTok country-root packs: Country/<digits>/…
            if blob.range(of: #"(united_states|germany|albania|egypt|kosovo)/\d{8,}"#, options: .regularExpression) != nil {
                return .tiktok
            }
            return .tiktok
        }
    }

    /// Soft-break media/author streaks where the existing pool meets a loadMore append.
    /// Keeps the engaged visible prefix untouched; weaves only a local junction window.
    private static func weaveLoadMoreJunction(
        existing: [CountryPost],
        append: [CountryPost]
    ) -> [CountryPost] {
        guard !append.isEmpty else { return existing }
        guard !existing.isEmpty else { return weaveWrittenAmongMedia(append) }
        let keepPrefix = max(0, existing.count - 12)
        let prefix = Array(existing.prefix(keepPrefix))
        let junction = Array(existing.suffix(existing.count - keepPrefix)) + append
        let woven = weaveWrittenAmongMedia(junction)
        return uniqueFeedPosts(prefix + woven)
    }

    /// Variety weave: ShortForm / Hubs / TikTok / image / text —
    /// never stack the same family back-to-back when alternatives exist.
    /// Images are spaced hard at the head so login/cache paint never opens on a photo pile.
    private static func weaveWrittenAmongMedia(_ posts: [CountryPost]) -> [CountryPost] {
        guard posts.count > 1 else { return posts }
        var shortform: [CountryPost] = []
        var tiktok: [CountryPost] = []
        var hub: [CountryPost] = []
        var image: [CountryPost] = []
        var text: [CountryPost] = []
        for p in posts {
            switch HomeFeedKind.classify(p) {
            case .shortform: shortform.append(p)
            case .tiktok: tiktok.append(p)
            case .hub: hub.append(p)
            case .image: image.append(p)
            case .text: text.append(p)
            }
        }

        let hasNonImage =
            !shortform.isEmpty || !tiktok.isEmpty || !hub.isEmpty || !text.isEmpty
        // Video-first rotation; image at most every 4th slot when other kinds exist.
        let rotation: [HomeFeedKind] = hasNonImage
            ? [.shortform, .hub, .tiktok, .image, .shortform, .hub, .tiktok, .text]
            : [.image, .text]

        var queues: [HomeFeedKind: [CountryPost]] = [
            .shortform: shortform,
            .tiktok: tiktok,
            .hub: hub,
            .image: image,
            .text: text,
        ]
        var out: [CountryPost] = []
        out.reserveCapacity(posts.count)
        var rot = 0
        var guardCount = 0
        var prev: HomeFeedKind?
        var imagesInHead = 0
        let headCap = 12
        /// At most 2 photos in the first 12 cards when video/hub inventory exists.
        let maxImagesInHead = hasNonImage ? 2 : headCap

        func take(_ kind: HomeFeedKind) -> CountryPost? {
            guard var q = queues[kind], !q.isEmpty else { return nil }
            let post = q.removeFirst()
            queues[kind] = q
            return post
        }

        func canTakeImage() -> Bool {
            if out.count < headCap, imagesInHead >= maxImagesInHead { return false }
            if prev == .image, hasNonImage { return false }
            return true
        }

        while out.count < posts.count, guardCount < posts.count * 10 {
            guardCount += 1
            let prefer = rotation[rot % rotation.count]
            rot += 1
            var picked: CountryPost?
            if prefer != prev, prefer != .image || canTakeImage() {
                picked = take(prefer)
            }
            if picked == nil {
                let order: [HomeFeedKind] = [.shortform, .hub, .tiktok, .text, .image]
                for kind in order where kind != prev {
                    if kind == .image, !canTakeImage() { continue }
                    if let p = take(kind) {
                        picked = p
                        break
                    }
                }
            }
            if picked == nil {
                // Exhaustion: allow same-kind / image overflow only when nothing else left.
                for kind in [HomeFeedKind.shortform, .hub, .tiktok, .text, .image] {
                    if let p = take(kind) {
                        picked = p
                        break
                    }
                }
            }
            guard let post = picked else { break }
            let kind = HomeFeedKind.classify(post)
            if kind == .image, out.count < headCap {
                imagesInHead += 1
            }
            prev = kind
            out.append(post)
        }
        return out.isEmpty ? posts : out
    }

    /// Smooth open: cache → tiny first-paint network → done.
    /// Never multi-page GraphQL or hubs catalog on this path.
    /// Prefer `beginFreshSession()` when the user should see a **new** mix.
    func bootstrap(forceRefresh: Bool = false) async {
        generation += 1
        let gen = generation
        emptyAppendRetriesThisGeneration = 0
        errorMessage = nil

        ReviewThinCatalog.refreshFromSession()
        if ReviewThinCatalog.isActive {
            lockCatalogForcedEmpty()
            return
        }
        catalogForcedEmpty = false

        if forceRefresh {
            isRefreshing = true
            defer { isRefreshing = false }
            await hardRefresh(generation: gen)
            return
        }

        await refreshSessionRankingContext()

        // 1) Instant paint from cache (sign-in / relaunch must not wait on network).
        if !catalogForcedEmpty,
           posts.isEmpty,
           let cached = ContentCache.shared.posts(for: .homeFeed),
           !cached.isEmpty
        {
            let clean = Self.liveOnlyPosts(cached)
            if clean.isEmpty {
                ContentCache.shared.invalidate(.homeFeed)
            } else {
                // Off-main rank — sync compose on MainActor was first-paint hitch.
                let filtered = BlockService.shared.filterPosts(
                    clean.excludingMoments().forHomeFeed()
                )
                let ranked = await rankForSessionAsync(filtered)
                // Always variety-weave — raw cache/rank stacks image posts at the head after login.
                let woven = Self.weaveWrittenAmongMedia(ranked)
                applyPosts(woven, replace: true, sessionId: feedSessionId, alreadyRanked: true)
                isBootstrapping = false
                didPaint = true
                noteLaunchPaintMilestonesIfNeeded(source: "hydrate_cache")
                // Thumbs only until autoplay unlock — AV/Frame0 under splash freezes + ghost audio.
                Task { await warmHead(lite: true) }
            }
        }

        // 2) Thin surface page first — walk empty ledger pages; Sparks surface if still empty.
        // Never GraphQL discover on this path (cold-open -1001 stampede).
        let live: [CountryPost]
        let fromThin: Bool
        if let thin = await SurfacePageClient.fetchHomeFeed(limit: 28, cursor: nil, session: feedSessionId) {
            nextCursor = thin.nextCursor
            if thin.reviewThin, ReviewThinCatalog.isReviewAccount {
                lockCatalogForcedEmpty()
                live = []
                fromThin = true
                #if DEBUG
                print("[HomeFeed] thin /v1/feed reviewThin empty — lock catalogForcedEmpty")
                #endif
            } else {
                var pool = thin.items
                if pool.isEmpty, let cur = thin.nextCursor {
                    let expanded = await expandFreshHead(initial: [], startingCursor: cur)
                    pool = expanded.items
                    if let c = expanded.cursor { nextCursor = c }
                }
                if !pool.isEmpty {
                    catalogForcedEmpty = false
                    live = Self.liveOnlyPosts(pool)
                    fromThin = true
                    #if DEBUG
                    print("[HomeFeed] thin /v1/feed firstPaint=\(live.count)")
                    #endif
                } else {
                    let sparks = await SurfacePageClient.fetchSparks(limit: 40)
                    if sparks?.reviewThin == true, ReviewThinCatalog.isReviewAccount {
                        lockCatalogForcedEmpty()
                        live = []
                        fromThin = true
                    } else {
                        live = Self.liveOnlyPosts(sparks?.items ?? [])
                        if let c = sparks?.nextCursor { nextCursor = c }
                        fromThin = false
                        #if DEBUG
                        print("[HomeFeed] sparks surface fallback firstPaint=\(live.count)")
                        #endif
                    }
                }
            }
        } else {
            let sparks = await SurfacePageClient.fetchSparks(limit: 40)
            if sparks?.reviewThin == true, ReviewThinCatalog.isReviewAccount {
                lockCatalogForcedEmpty()
                live = []
                fromThin = false
            } else {
                live = Self.liveOnlyPosts(sparks?.items ?? [])
                if let c = sparks?.nextCursor { nextCursor = c }
                fromThin = false
            }
        }
        guard gen == generation else { return }

        if catalogForcedEmpty {
            isBootstrapping = false
            return
        }

        // If cache already painted (or user started watching), soft-merge only.
        if didPaint && !posts.isEmpty {
            await softMergePreservingHead(live)
            isBootstrapping = false
            hasMore = true
            recyclePass = 0
            #if DEBUG
            print("[HomeFeed] bootstrap soft-merge live=\(live.count) pool=\(posts.count)")
            #endif
        } else {
            let existingLive = posts.filter { !$0.isStory }
            let realBatch = Self.liveOnlyPosts(live + existingLive)
            // FAST first paint — demote + weave only. Full session rank after enter.
            let mixed = Self.weaveWrittenAmongMedia(demoteRecentHead(realBatch))
            let capped = Array(mixed.prefix(min(mixed.count, 90)))

            if !capped.isEmpty {
                applyPosts(capped, replace: true, sessionId: feedSessionId, alreadyRanked: true)
                ContentCache.shared.setPosts(posts, for: .homeFeed)
                didPaint = true
                noteLaunchPaintMilestonesIfNeeded(source: fromThin ? "first_paint_thin" : "first_paint_network")
                Task { await warmHead(lite: true) }
                hasMore = true
                recyclePass = 0
                #if DEBUG
                print("[HomeFeed] firstPaint total=\(capped.count) network=\(live.count) thin=\(fromThin)")
                #endif
                let genCapture = generation
                Task(priority: .utility) { [weak self] in
                    guard let self else { return }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard genCapture == self.generation else { return }
                    let ranked = await self.rankForSessionAsync(self.posts)
                    guard genCapture == self.generation, !ranked.isEmpty else { return }
                    if self.userEngagedThisSession || ScrollBudget.isFlinging {
                        await self.softMergePreservingHead(ranked)
                    } else {
                        self.applyPosts(ranked, replace: true, sessionId: self.feedSessionId, alreadyRanked: true)
                    }
                }
            } else if posts.isEmpty {
                applyPosts([], replace: true, sessionId: feedSessionId)
                ContentCache.shared.invalidate(.homeFeed)
                hasMore = true
            }
        }

        isBootstrapping = false

        // Server recsys rank (personalization) after first paint — never blocks open.
        Task { await applyServerRankIfPossible() }

        // 3) Warm a light Sparks catalog off the critical path so scroll has R2 fuel.
        // Deep (thousands) expands on demand in load-more — never block first paint.
        Task(priority: .utility) {
            _ = await PostsService.shared.loadSparksDiscoveryCatalog(forceRefresh: false, deep: false)
        }
    }

    /// Drop offline Reddit / catalog fakes; keep real UUID-backed posts only
    /// (includes DE Million Post Corpus seeds + their comments).
    /// **Keeps R2 Sparks** — they render as SparkFeedCard on the main feed.
    /// Prefer unviewed media only. Launch rule: once a user sees a post it is
    /// never recommended again (images + video). Thin cold → network load-more,
    /// not silent reshuffle of the watched ledger.
    private static func liveOnlyPosts(_ posts: [CountryPost]) -> [CountryPost] {
        // NSFW never on Home — R2 adult packs route to Masquerade secrets.
        let base = posts
            .excludingDeletedPosts()
            .forHomeFeed()
            .filter { !$0.isAdultContent }
            // Home: drop pure text/written cards (forum corpus freezes scroll). Keep images + video.
            .filter { post in
                let mt = (post.mediaType ?? "").lowercased()
                if mt == "none" || mt == "text" { return false }
                let hasMedia =
                    post.hasVideo
                    || post.hasImage
                    || post.feedImageURL != nil
                    || post.playableVideoURL != nil
                    || mt == "image" || mt == "photo" || mt == "gif"
                    || mt == "video" || mt == "reel" || mt == "spark"
                if hasMedia { return true }
                // Body-only written post with no attachment.
                return !PlayPlatformBridge.isWrittenHomePost(post)
            }
        guard !base.isEmpty else { return [] }

        var cold: [CountryPost] = []
        cold.reserveCapacity(base.count)
        for post in base {
            // Pure text/written can resurface.
            if PlayPlatformBridge.isWrittenHomePost(post), !isHomeImageCard(post) {
                cold.append(post)
                continue
            }
            // Seen once → never again (images and video).
            if SparkDiscoveryEngine.isViewed(post) { continue }
            cold.append(post)
        }
        return cold
    }

    /// After a meaningful watch: drop this clip from upcoming Home rows (keep on-screen pin).
    func noteClipWatched(_ post: CountryPost) {
        let keys = Set(SparkDiscoveryEngine.discoveryKeys(for: post))
        let contentKey = post.homeFeedContentKey
        guard !keys.isEmpty, !posts.isEmpty else { return }
        let pin = pinnedPrefixCount(poolCount: posts.count)
        let head = Array(posts.prefix(pin))
        var seen = Set(head.map(\.id))
        var rest: [CountryPost] = []
        for p in posts.dropFirst(pin) {
            guard seen.insert(p.id).inserted else { continue }
            // Drop only this clip's keys / content key — keep other viewed videos as depth pad.
            let pKeys = SparkDiscoveryEngine.discoveryKeys(for: p)
            if pKeys.contains(where: { keys.contains($0) }) { continue }
            if !contentKey.isEmpty, p.homeFeedContentKey == contentKey { continue }
            rest.append(p)
        }
        let next = Self.ensureMinimumFeedDepth(head + rest, warmPool: posts, minimum: max(24, pageSize))
        guard next.map(\.id) != posts.map(\.id) else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { posts = next }
        if next.count < minBufferedPool {
            requestLoadMore(forceNetwork: true)
        }
    }

    // MARK: - Scroll / prefetch

    /// Call from row `onAppear`. Prefetches media and next page at 65%.
    /// Fast fling: grow the local window aggressively, skip heavy network work until scroll settles.
    /// Call when leaving the Feed tab / backgrounding — locks this open's head for next demote.
    func noteSessionPaused() {
        rememberDisplayedHead()
    }

    /// Settled scroll refill — Sparks DidEndDecelerating equivalent for SwiftUI Feed.
    func refillMediaWindowAfterSettle() {
        let feed = displayedPosts
        guard !feed.isEmpty else { return }
        let tip = min(max(0, lastVisibleIndex), feed.count - 1)
        FeedMediaPlane.shared.noteVisible(
            post: feed[tip],
            index: tip,
            feed: feed,
            fling: false
        )
    }

    /// Post ids to keep buffered when Sparks closes back onto Home Feed (tip + ahead).
    func feedReturnWarmPostIDs() -> Set<String> {
        let feed = displayedPosts
        guard !feed.isEmpty else { return [] }
        let tip = min(max(0, lastVisibleIndex), feed.count - 1)
        let ahead = SparkWarmPool.MediaBudget.playerAheadFeed
        let lo = max(0, tip - 1)
        let hi = min(feed.count - 1, tip + ahead)
        var ids = Set<String>()
        for i in lo...hi {
            let p = feed[i]
            ids.insert(p.id)
            if let shared = p.sharedPostID, !shared.isEmpty { ids.insert(shared) }
            if let origin = SparkShareMarker.originID(from: p.body), !origin.isEmpty {
                ids.insert(origin)
            }
        }
        return ids
    }

    /// UIScrollView-driven warm (real Instagram path) — independent of LazyVStack onAppear.
    /// - Parameters:
    ///   - offsetY: current contentOffset.y
    ///   - velocityY: pan velocity (points/sec); negative = scrolling down/forward
    ///   - targetY: projected end offset from willEndDragging (nil while dragging)
    func noteScrollWarm(offsetY: CGFloat, velocityY: CGFloat, targetY: CGFloat?) {
        let feed = displayedPosts
        guard !feed.isEmpty else { return }
        let rowH = max(220, estimatedRowHeight)
        let tipFromOffset = min(feed.count - 1, max(0, Int(offsetY / rowH)))
        // Prefer live tip from offset during fling — onAppear lags far behind.
        if abs(tipFromOffset - lastVisibleIndex) >= 1 {
            lastVisibleIndex = tipFromOffset
            lastVisiblePostID = feed[tipFromOffset].id
        }
        let fling = abs(velocityY) > 250 || ScrollBudget.isFlinging
        if velocityY < -80 {
            // Finger flinging toward later posts.
            FeedMediaPlane.shared.setScrollDirectionForward(true)
        } else if velocityY > 80 {
            FeedMediaPlane.shared.setScrollDirectionForward(false)
        }

        var destIndex: Int? = nil
        if let targetY {
            destIndex = min(feed.count - 1, max(0, Int(targetY / rowH)))
        } else if fling {
            // Project ~0.35s of travel while decelerating.
            let projected = offsetY - velocityY * 0.35
            destIndex = min(feed.count - 1, max(0, Int(projected / rowH)))
        }

        // Coalesce scroll-driven storms — still fire on big index jumps.
        let now = Date()
        let jumped = destIndex.map { abs($0 - lastVisibleIndex) >= 2 } ?? false
        if !jumped, now.timeIntervalSince(lastScrollWarmAt) < 0.08 { return }
        lastScrollWarmAt = now

        FeedMediaPlane.shared.warmVideoBand(
            feed: feed,
            tipIndex: lastVisibleIndex,
            fling: fling,
            destinationFeedIndex: destIndex
        )
        if fling || (destIndex ?? 0) + 4 >= feed.count - 1 {
            let tip = min(feed.count - 1, (destIndex ?? lastVisibleIndex) + 1)
            FeedMediaPlane.shared.prepareNearTail(feed: feed, fromIndex: tip)
        }
    }

    func onRowAppear(post: CountryPost) {
        ScrollBudget.noteCellAppear()
        // Any row appear counts as engagement — late network must not remount the head.
        userEngagedThisSession = true
        guard let index = displayedPosts.firstIndex(where: { $0.id == post.id }) else { return }
        lastVisiblePostID = post.id
        lastVisibleIndex = index
        // Keep row-height estimate fresh so scroll→index mapping stays accurate.
        let sparkLike = post.isReel || post.isSpark || PlayPlatformBridge.isSparkFeedCard(post)
        let sampleH: CGFloat = sparkLike
            ? FacebookMediaLayout.sparkFeedCardHeight()
            : (PlayPlatformBridge.isHubFeedCardVideo(post)
                ? FacebookMediaLayout.hubFeedVideoHeight()
                : FacebookMediaLayout.dominantFeedVideoHeight())
        estimatedRowHeight = estimatedRowHeight * 0.85 + (sampleH + 120) * 0.15
        // Once they scroll past the @matterya welcome, stop pinning it on later opens.
        if index > 0 {
            markOfficialWelcomeSeenIfNeeded(visiblePostID: post.id)
        }

        let fling = ScrollBudget.isFlinging
        // Unlock the entire in-memory pool immediately — artificial windowing caused
        // "stop after a few scrolls" while network was still sitting unused in `posts`.
        if windowLimit < posts.count {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                windowLimit = posts.count
            }
            hasMore = true
        }

        let remainingInPool = max(0, posts.count - index - 1)
        let nearTail = remainingInPool <= nearTailRemaining
        let aheadThin = remainingInPool < minAheadOfFinger

        // Feed Media Plane — decode-ahead photos + AV sliding window.
        // Mid-fling still warms (Instagram background pool) — never skip AV on fling.
        FeedMediaPlane.shared.noteVisible(
            post: post,
            index: index,
            feed: displayedPosts,
            fling: fling
        )

        // Near tail: warm media for the next page *before* loadMore returns.
        if nearTail || aheadThin || fling {
            let tip = min(posts.count - 1, index + 1)
            FeedMediaPlane.shared.prepareNearTail(feed: displayedPosts, fromIndex: tip)
        }

        if fling {
            if nearTail || aheadThin {
                loadMoreQueuedNearTail = true
                scheduleDrainQueuedLoadMore(afterMs: 120, forceNearTailRetry: true)
            }
            return
        }

        RecommendationDecisionLog.shared.logViewportVisible(
            post: post,
            surface: .homeForYou,
            position: index
        )

        let ratioThreshold = max(0, Int(Double(max(posts.count, 1)) * prefetchRatio) - 1)
        let needsTopUp =
            nearTail
            || aheadThin
            || index >= ratioThreshold
            || posts.count < minBufferedPool
        guard needsTopUp else { return }

        requestLoadMore(forceNetwork: true)
        if loadMoreInFlight {
            loadMoreQueuedNearTail = true
            scheduleDrainQueuedLoadMore(afterMs: 120, forceNearTailRetry: true)
        }
    }

    /// Drain load-more that was queued mid-fling / mid-flight after settle.
    /// Without this, LazyVStack may not re-fire onAppear at the stuck tail.
    func drainQueuedLoadMoreIfNeeded() {
        guard loadMoreQueuedNearTail, !loadMoreInFlight, !isBootstrapping else { return }
        loadMoreQueuedNearTail = false
        requestLoadMore()
    }

    /// Coalesced delayed drain — fling settle + empty sentinel don't always re-fire onAppear.
    private func scheduleDrainQueuedLoadMore(afterMs: UInt64, forceNearTailRetry: Bool = false) {
        pendingDrainTask?.cancel()
        let gen = generation
        let force = forceNearTailRetry
        pendingDrainTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: afterMs * 1_000_000)
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            self.drainQueuedLoadMoreIfNeeded()
            // Absolute pool tail after fling/in-flight queue — one forced network retry.
            if force, self.hasMore, !self.loadMoreInFlight, !self.isBootstrapping,
               self.windowLimit >= self.posts.count {
                let followGen = self.generation
                await self.loadMore(generation: followGen, forceNetwork: true)
            }
        }
    }

    func requestLoadMore(forceNetwork: Bool = false) {
        // Always expose the full in-memory pool — LazyVStack virtualizes cells.
        if windowLimit < posts.count {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                windowLimit = posts.count
            }
            hasMore = true
        }
        let ahead = max(0, posts.count - lastVisibleIndex - 1)
        // Deep enough ahead of the finger and pool floor met — skip network this tick.
        if !forceNetwork, ahead >= minAheadOfFinger, posts.count >= minBufferedPool {
            return
        }
        // Single-flight: UncancellableHTTP ignores Task.cancel, so parallel loadMores
        // storm the same /v1/feed cursor until -1001.
        if loadMoreInFlight || isLoadingMore || isBootstrapping {
            loadMoreQueuedNearTail = true
            scheduleDrainQueuedLoadMore(afterMs: 120, forceNearTailRetry: true)
            return
        }
        hasMore = true
        let gen = generation
        pendingLoadMoreTask?.cancel()
        pendingLoadMoreTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.loadMore(generation: gen, forceNetwork: true)
        }
        scheduleDrainQueuedLoadMore(afterMs: 120, forceNearTailRetry: false)
    }

    // MARK: - Mutations from UI

    func applyLocalUpdate(_ post: CountryPost) {
        if let index = posts.firstIndex(where: { $0.id == post.id }) {
            posts[index] = post
        }
    }

    func insertNewPost(_ post: CountryPost) {
        // Sparks allowed (shared sparks show as SparkFeedCard). Moments stay off the main feed.
        guard !post.isStory else { return }
        if let index = posts.firstIndex(where: { $0.id == post.id }) {
            posts.remove(at: index)
        }
        // Brand-new posts always pin to top; do not re-chronological-sort the whole feed.
        posts.insert(post, at: 0)
        windowLimit = max(windowLimit, firstWindow)
        ContentCache.shared.setPosts(posts, for: .homeFeed)
    }

    // MARK: - Upload shadow cards

    @discardableResult
    func beginVideoUpload(
        caption: String,
        previewImage: UIImage?,
        isHub: Bool
    ) -> String {
        let id = "upload-\(UUID().uuidString)"
        let placeholder = FeedUploadPlaceholder(
            id: id,
            caption: caption,
            previewImage: previewImage,
            progress: 0.02,
            phaseLabel: "Preparing",
            isHub: isHub,
            failedMessage: nil
        )
        pendingUploads.insert(placeholder, at: 0)
        windowLimit = max(windowLimit, firstWindow)
        return id
    }

    func updateVideoUpload(id: String, progress: Double, phaseLabel: String) {
        guard let index = pendingUploads.firstIndex(where: { $0.id == id }) else { return }
        pendingUploads[index].progress = min(1, max(0, progress))
        pendingUploads[index].phaseLabel = phaseLabel
        pendingUploads[index].failedMessage = nil
    }

    func completeVideoUpload(id: String, post: CountryPost) {
        pendingUploads.removeAll { $0.id == id }
        insertNewPost(post)
    }

    func failVideoUpload(id: String, message: String) {
        guard let index = pendingUploads.firstIndex(where: { $0.id == id }) else { return }
        pendingUploads[index].failedMessage = message
        pendingUploads[index].phaseLabel = "Failed"
        // Auto-dismiss failed shadow after a moment.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            pendingUploads.removeAll { $0.id == id }
        }
    }

    func dismissUpload(id: String) {
        pendingUploads.removeAll { $0.id == id }
    }

    func removePost(id: String, post: CountryPost? = nil) {
        if let post {
            DeletedPostsStore.shared.markDeleted(post: post)
        } else {
            DeletedPostsStore.shared.markDeleted(id)
        }
        let store = DeletedPostsStore.shared
        posts.removeAll {
            store.isDeleted(post: $0) || $0.id == id || $0.sharedPostID == id
        }
        // Keep disk cache in sync so relaunch does not resurrect the card.
        if var cached = ContentCache.shared.posts(for: .homeFeed) {
            cached.removeAll {
                store.isDeleted(post: $0) || $0.id == id || $0.sharedPostID == id
            }
            ContentCache.shared.setPosts(cached, for: .homeFeed)
        }
    }

    // MARK: - Private

    private func hardRefresh(generation gen: Int) async {
        feedSessionId = UUID().uuidString
        nextCursor = nil
        thinFeedFailStreak = 0
        thinFeedCoolUntil = nil
        hasMore = true
        recyclePass = 0
        catalogForcedEmpty = false
        PostsService.shared.resetHomeFeedSparkPager()
        await refreshSessionRankingContext()

        // Same fast path as fresh session — thin first, discovery in background.
        ContentCache.shared.invalidate(.homeFeed)
        SparkDiscoveryEngine.beginNewBrowseSession()
        let thin = await SurfacePageClient.fetchHomeFeed(limit: 48, cursor: nil)
        guard gen == generation else { return }
        if let thin, thin.reviewThin, ReviewThinCatalog.isReviewAccount {
            lockCatalogForcedEmpty()
            #if DEBUG
            print("[HomeFeed] hardRefresh catalogForcedEmpty")
            #endif
            return
        }
        var liveRaw = thin?.items ?? []
        if let thin { nextCursor = thin.nextCursor }
        if liveRaw.isEmpty {
            liveRaw = await PostsService.shared.fetchFirstPaintHomePosts(limit: 48)
        }
        let live = Self.liveOnlyPosts(liveRaw)
        let filtered = rankForSessionSync(live.isEmpty ? liveRaw : live)
        applyPosts(Array(filtered.prefix(36)), replace: true, sessionId: feedSessionId, alreadyRanked: true)
        hasMore = true
        didPaint = !posts.isEmpty
        Task { await warmHead(lite: true) }
        if !filtered.isEmpty {
            ContentCache.shared.setPosts(posts, for: .homeFeed)
        } else {
            ContentCache.shared.invalidate(.homeFeed)
        }
        Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            guard !self.catalogForcedEmpty else { return }
            let exclude = Set(self.posts.map(\.id))
            async let sparkTop = PostsService.shared.homeFeedSparkTopUp(
                excluding: exclude, limit: 28, forceRefresh: false
            )
            async let hubTop = PostsService.shared.homeFeedHubTopUp(
                excluding: exclude, limit: 10, forceRefresh: false
            )
            let extra = (await sparkTop) + (await hubTop)
            guard gen == self.generation, !self.catalogForcedEmpty, !extra.isEmpty else {
                await self.ensureBufferedPool()
                return
            }
            await self.softMergePreservingHead(extra)
            await self.ensureBufferedPool()
        }
        #if DEBUG
        print("[HomeFeed] hardRefresh live=\(live.count) total=\(filtered.count)")
        #endif
    }

    private func loadMore(generation gen: Int, forceNetwork: Bool = false) async {
        if catalogForcedEmpty {
            hasMore = false
            nextCursor = nil
            return
        }
        // Unlock any already-loaded pool rows immediately (never hide them behind windowLimit).
        if windowLimit < posts.count {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                windowLimit = posts.count
            }
            hasMore = true
            // Without forceNetwork, only expand when the pool ahead of the finger is still deep.
            let ahead = max(0, posts.count - lastVisibleIndex - 1)
            if !forceNetwork, ahead >= minAheadOfFinger, posts.count >= minBufferedPool {
                return
            }
        }

        if loadMoreInFlight {
            loadMoreQueuedNearTail = true
            return
        }
        loadMoreInFlight = true
        defer {
            loadMoreInFlight = false
            // Near-tail requests during flight must not die — one queued follow-up.
            if loadMoreQueuedNearTail, gen == generation {
                loadMoreQueuedNearTail = false
                let followGen = generation
                Task(priority: .utility) { [weak self] in
                    await self?.loadMore(generation: followGen, forceNetwork: true)
                }
            }
        }

        // Background buffer top-ups stay silent when the list already has rows.
        let showSpinner = displayedPosts.count < 8
        if showSpinner { isLoadingMore = true }
        defer { if showSpinner { isLoadingMore = false } }

        let cursor = nextCursor
        let existingIDs = Set(posts.map(\.id))
        let seenContent = Set(posts.map(\.homeFeedContentKey))
        let thinCooling = thinFeedCoolUntil.map { Date() < $0 } ?? false

        // Prefer thin /v1/feed. On timeout/500: do NOT GraphQL with a v2 cursor (that
        // storms /graphql too) — clear stuck cursor and fall through to Sparks/Hubs.
        var pageItems: [CountryPost] = []
        var pageNextCursor: String? = cursor
        if !thinCooling {
            let idem = pendingFeedIdempotencyKey ?? UUID().uuidString
            pendingFeedIdempotencyKey = idem
            if let thin = await SurfacePageClient.fetchHomeFeed(
                limit: pageSize,
                cursor: cursor,
                idempotencyKey: idem,
                session: feedSessionId,
                excludeIds: Array(existingIDs.prefix(12))
            ) {
                thinFeedFailStreak = 0
                thinFeedCoolUntil = nil
                pendingFeedIdempotencyKey = nil
                if thin.reviewThin, ReviewThinCatalog.isReviewAccount {
                    lockCatalogForcedEmpty()
                    return
                }
                if !thin.items.isEmpty {
                    pageItems = thin.items
                    pageNextCursor = thin.nextCursor
                    nextCursor = thin.nextCursor
                    hasMore = true
                } else if let next = thin.nextCursor, next != cursor {
                    pageNextCursor = next
                    nextCursor = next
                } else {
                    // Thin exhausted — Sparks/Hubs keep the feed endless for normal accounts.
                    pageNextCursor = nil
                    nextCursor = nil
                }
            } else {
                // Keep idem key so the next attempt replays the same reserved batch.
                thinFeedFailStreak += 1
                #if DEBUG
                print("[HomeFeed] thin /v1/feed fail streak=\(thinFeedFailStreak) cursor=\(cursor?.prefix(24) ?? "nil")")
                #endif
                if thinFeedFailStreak >= 2 {
                    // Drop the stuck cursor so the next thin attempt starts fresh.
                    nextCursor = nil
                    pageNextCursor = nil
                    thinFeedCoolUntil = Date().addingTimeInterval(20)
                    thinFeedFailStreak = 0
                    pendingFeedIdempotencyKey = nil
                }
            }
        }
        guard gen == generation else { return }

        var appended: [CountryPost] = []
        var seen = existingIDs
        var contentKeys = seenContent
        if !pageItems.isEmpty {
            // Preserve API four-lane weave order — do not re-rank thin pages.
            let pageDeduped = pageItems.dedupeHomeFeedContent()
            for post in pageDeduped {
                guard seen.insert(post.id).inserted else { continue }
                let key = post.homeFeedContentKey
                // Empty content key must not collapse every unknown row into one slot.
                if !key.isEmpty, !contentKeys.insert(key).inserted { continue }
                if SparkDiscoveryEngine.isViewed(post),
                   !(PlayPlatformBridge.isWrittenHomePost(post) && !Self.isHomeImageCard(post)) {
                    continue
                }
                appended.append(post)
                if appended.count >= pageSize { break }
            }
        }

        // Empty / failed thin → Sparks + Hubs top-up only (video-smooth). Rare text stays on thin feed.
        // App Review thin lock: never refill from Sparks/Hubs (seed_catalog_public stays true globally).
        if appended.isEmpty, !catalogForcedEmpty {
            recyclePass += 1
            let exclude = seen
            let hubLimit = max(2, pageSize / 3)
            let sparkLimit = max(1, pageSize - hubLimit)
            // Never forceRefresh mid-scroll — that reset the Sparks cursor and stalled the tail.
            async let sparkTop = PostsService.shared.homeFeedSparkTopUp(
                excluding: exclude,
                limit: sparkLimit,
                forceRefresh: false
            )
            async let hubTop = PostsService.shared.homeFeedHubTopUp(
                excluding: exclude,
                limit: hubLimit,
                forceRefresh: false
            )
            let sparks = await sparkTop
            let hubs = await hubTop
            var mixed: [CountryPost] = []
            var si = 0
            var hi = 0
            while mixed.count < pageSize, si < sparks.count || hi < hubs.count {
                if hi < hubs.count, mixed.count % 3 == 2 || si >= sparks.count {
                    mixed.append(hubs[hi]); hi += 1
                } else if si < sparks.count {
                    mixed.append(sparks[si]); si += 1
                } else if hi < hubs.count {
                    mixed.append(hubs[hi]); hi += 1
                } else {
                    break
                }
            }
            for post in mixed {
                guard seen.insert(post.id).inserted else { continue }
                let key = post.homeFeedContentKey
                if !key.isEmpty, !contentKeys.insert(key).inserted { continue }
                // Prefer unviewed; if every top-up is viewed, still append video so Feed never dies.
                if SparkDiscoveryEngine.isViewed(post),
                   !(PlayPlatformBridge.isWrittenHomePost(post) && !Self.isHomeImageCard(post)) {
                    continue
                }
                appended.append(post)
            }
            // Last resort — viewed LongForm/Sparks LRV so endless Home never hard-stops.
            if appended.isEmpty {
                for post in mixed {
                    guard seen.insert(post.id).inserted else { continue }
                    let key = post.homeFeedContentKey
                    if !key.isEmpty, !contentKeys.insert(key).inserted { continue }
                    guard Self.isFeedWarmVideo(post) else { continue }
                    appended.append(post)
                    if appended.count >= min(8, pageSize) { break }
                }
            }
        }

        if appended.isEmpty {
            if catalogForcedEmpty {
                hasMore = false
                nextCursor = nil
                return
            }
            if let next = pageNextCursor, next != cursor {
                nextCursor = next
            }
            emptyAppendRetriesThisGeneration += 1
            // Pulse sentinel even when windowLimit did not grow.
            endlessLoadEpoch &+= 1
            let attempt = emptyAppendRetriesThisGeneration
            // App Review / thin real catalog: stop the bottom spinner after a few empty walks.
            // Full seed catalog (remote flag on) keeps the endless R2 walk.
            let seedPublic = RemoteConfigClient.bool("seed_catalog_public", default: true)
            let thinExhausted =
                (!seedPublic || catalogForcedEmpty)
                && posts.count > 0
                && (pageNextCursor == nil || attempt >= 3)
            if thinExhausted {
                hasMore = false
                nextCursor = nil
                #if DEBUG
                print("[HomeFeed] loadMore stop thin catalog pool=\(posts.count) attempt=\(attempt)")
                #endif
                return
            }
            // Endless Home: never set hasMore false on a transient empty page.
            hasMore = true
            loadMoreQueuedNearTail = true
            scheduleDrainQueuedLoadMore(afterMs: 180, forceNearTailRetry: true)
            // After several empty top-ups, nudge Sparks pager so the next pass walks fresh R2.
            if emptyAppendRetriesThisGeneration % 3 == 0 {
                PostsService.shared.nudgeHomeFeedSparkPagerForEndless()
            }
            // Tight retry — multi-second backoff is what felt like "stop and wait".
            let delayMs: UInt64 = min(900, 60 + UInt64(attempt) * 40)
            if attempt <= maxEmptyAppendRetries {
                let followGen = gen
                Task(priority: .utility) { [weak self] in
                    try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
                    guard let self, followGen == self.generation else { return }
                    await self.loadMore(generation: followGen, forceNetwork: true)
                }
            }
            #if DEBUG
            print("[HomeFeed] loadMore empty retry=\(attempt) pool=\(posts.count) window=\(windowLimit) epoch=\(endlessLoadEpoch)")
            #endif
            return
        }

        emptyAppendRetriesThisGeneration = 0

        // Thin pages keep server weave order; spark/hub top-up still session-ranks.
        let orderedAppend = pageItems.isEmpty ? await rankForSessionAsync(appended) : appended
        var poolIDs = Set(posts.map(\.id))
        let dedupedAppend = orderedAppend.filter { poolIDs.insert($0.id).inserted }
        // Junction weave: break media/author streaks where the old pool meets the append.
        let junction = applyBunnyOnlyFilter(
            Self.weaveLoadMoreJunction(existing: posts, append: dedupedAppend)
        )
        posts = junction
        // New rows are visible immediately — no second appear cycle / window drip.
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            windowLimit = posts.count
        }
        // Prefer thin network cursor only when we actually used thin items.
        if !pageItems.isEmpty, let pageNextCursor {
            nextCursor = pageNextCursor
        }
        hasMore = true
        endlessLoadEpoch &+= 1
        ContentCache.shared.setPosts(Array(posts.prefix(ContentCache.maxCachedPosts)), for: .homeFeed)
        // Prefetch stills for the whole appended page — missing posters = black enter-frame.
        // Do not gate on ColdOpenGate (653 starved thumbs/Frame0 for ~12s).
        ImageCache.shared.prefetchFeedMedia(
            Array(appended.prefix(min(appended.count, 24))),
            maxPixelSize: 480
        )
        // No Frame0 on Feed loadMore — /v1/poster competed with Bunny under the finger.
        #if DEBUG
        print("[HomeFeed] loadMore +\(appended.count) pool=\(posts.count) window=\(windowLimit) recycle=\(recyclePass)")
        #endif
        // Re-personalize after pool growth (head stays stable if user engaged).
        Task { await applyServerRankIfPossible() }
        // Keep pool deep so the next scroll never waits on network.
        let aheadNow = max(0, posts.count - lastVisibleIndex - 1)
        if posts.count < minBufferedPool || aheadNow < minAheadOfFinger {
            let followGen = gen
            Task(priority: .userInitiated) { [weak self] in
                guard let self, followGen == self.generation else { return }
                await self.loadMore(generation: followGen, forceNetwork: true)
            }
        }
    }

    private func applyPosts(_ next: [CountryPost], replace: Bool, sessionId: String, alreadyRanked: Bool = false) {
        feedSessionId = sessionId
        // Prefer caller-provided rank (off-main). Sync re-rank only for small/legacy paths.
        let ranked = alreadyRanked ? next : rankForSessionSync(next)
        // Stable unique by id — duplicate keys crash Dictionary(uniqueKeysWithValues) on rank/open.
        let unique = alreadyRanked ? Self.uniqueFeedPosts(ranked) : ranked.dedupeHomeFeedContent()
        // Always interleave media kinds — never leave a scored image pile at the head.
        let ordered = Self.weaveWrittenAmongMedia(unique)
        let pinned = withOfficialWelcomePinned(ordered)
        // Bunny-only: no R2-only / unconfirmed LongForm cards (black wait).
        let bunnyOnly = applyBunnyOnlyFilter(pinned)
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            posts = bunnyOnly
            if replace {
                // Never leave the window at 1–2 cards — that stuck Home on a spinner.
                let floor = min(firstWindow, max(bunnyOnly.count, 0))
                if !userEngagedThisSession {
                    windowLimit = max(floor, min(firstWindow, bunnyOnly.count))
                } else {
                    windowLimit = max(windowLimit, floor, min(firstWindow, bunnyOnly.count))
                }
                // If the ranked pool is still thin, open the whole pool immediately.
                if bunnyOnly.count < firstWindow {
                    windowLimit = bunnyOnly.count
                }
            }
        }
        // Preserve existing nextCursor from Surface/GraphQL — don't clobber with ISO.
        hasMore = true
        // Thin paint → refill NOW. Never sit on one card waiting for scroll.
        if bunnyOnly.count < firstWindow {
            let gen = generation
            Task(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.ensureBufferedPool(targetOverride: self.minBufferedPool, maxPasses: 8)
                guard gen == self.generation else { return }
                self.requestLoadMore(forceNetwork: true)
            }
        }
        Task { await ensureOfficialWelcomeCached() }
    }

    private var hasSeenOfficialWelcome: Bool {
        UserDefaults.standard.bool(forKey: Self.officialWelcomeSeenKey)
    }

    /// Pin the Matterya welcome post at index 0 until the user has scrolled past it once.
    private func withOfficialWelcomePinned(_ posts: [CountryPost]) -> [CountryPost] {
        guard !hasSeenOfficialWelcome else { return posts }
        let welcome =
            posts.first(where: { $0.id == Self.officialWelcomePostID })
            ?? cachedOfficialWelcome
            ?? posts.first(where: {
                let handle = $0.author?.username?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let body = ($0.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return handle == "matterya" && body.hasPrefix("**Well, hello there. Welcome to Matterya!**")
            })
        guard let welcome else { return posts }
        cachedOfficialWelcome = welcome
        var rest = posts.filter { $0.id != welcome.id }
        return [welcome] + rest
    }

    private func ensureOfficialWelcomeCached() async {
        guard !hasSeenOfficialWelcome else { return }
        if cachedOfficialWelcome != nil { return }
        if let hit = posts.first(where: { $0.id == Self.officialWelcomePostID }) {
            cachedOfficialWelcome = hit
            return
        }
        if let remote = try? await PostsService.shared.getPostByID(Self.officialWelcomePostID) {
            cachedOfficialWelcome = remote
            // Re-pin without a full network reload if the pool already painted.
            if !posts.isEmpty, posts.first?.id != remote.id {
                let rest = posts.filter { $0.id != remote.id }
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { posts = [remote] + rest }
            }
        }
    }

    /// Call when the welcome card leaves the first visible slot (scrolled past / opened elsewhere).
    func markOfficialWelcomeSeenIfNeeded(visiblePostID: String?) {
        guard !hasSeenOfficialWelcome else { return }
        guard let visiblePostID, !visiblePostID.isEmpty else { return }
        if visiblePostID == Self.officialWelcomePostID { return }
        // Any other card in focus means the welcome is no longer the first thing they see.
        if posts.contains(where: { $0.id == Self.officialWelcomePostID })
            || cachedOfficialWelcome != nil
            || posts.first?.author?.username?.lowercased() == "matterya"
        {
            UserDefaults.standard.set(true, forKey: Self.officialWelcomeSeenKey)
        }
    }

    /// Called the instant autoplay unlocks — seed sliding preload window at head.
    func warmVideosAfterAutoplayUnlock() {
        guard FeedVideoFocus.shared.allowsFeedAVWarm else { return }
        FeedMediaPlane.shared.seedHead(feed: displayedPosts)
    }

    /// Open / after-paint: thumbs + inventory always; AV only after splash unlock.
    private func warmHead(lite: Bool = false) async {
        let n = lite ? min(12, posts.count) : min(posts.count, 24)
        FeedMediaPlane.shared.inventoryDidUpdate(
            feed: displayedPosts,
            paintedCount: max(n, 1)
        )
        // Splash preload + post-enter: seed AV when Feed AV gate is open.
        guard FeedVideoFocus.shared.allowsFeedAVWarm else { return }
        let feed = displayedPosts
        FeedMediaPlane.shared.seedHead(feed: feed)
        // Tip-first deep warm so autoplay claims a ready first frame (no void black).
        guard !feed.isEmpty else { return }
        let tip = min(max(0, lastVisibleIndex), feed.count - 1)
        FeedMediaPreloadManager.shared.warmVideoBand(
            feed: feed,
            tipIndex: tip,
            fling: false,
            tight: lite
        )
    }

    /// Shared Sparks / Hubs (and any playable video) cards — feed warm queue skips text/image rows.
    static func isFeedWarmVideo(_ post: CountryPost) -> Bool {
        guard post.playableVideoURL != nil || post.hasVideo else { return false }
        if post.isSpark || post.isReel || PlayPlatformBridge.isSparkFeedCard(post) { return true }
        if PlayPlatformBridge.isHubFeedCardVideo(post) || PlayPlatformBridge.isHubOriginShare(post) {
            return true
        }
        return post.hasVideo && post.playableVideoURL != nil
    }

    /// Preserve Feed visual order. Sparks-first / round-robin pulled LongForm into the
    /// warm tip during Sparks scroll and lagged the finger. Ahead-of-tip warms whatever
    /// is next on screen — including the next Hub when you approach it.
    static func feedWarmVideoQueue(from posts: [CountryPost]) -> [CountryPost] {
        posts.filter { post in
            guard isFeedWarmVideo(post) else { return false }
            // Bunny-only warm — never queue R2 / unconfirmed LongForm.
            if BunnyHotPathGate.shared.shouldHideFromFeed(post) { return false }
            let raw = post.playableVideoURL ?? MediaURLResolver.videoURL(for: post)
            let url = raw.flatMap { MediaURLResolver.bunnyCDNURL(rewriting: $0) ?? $0 }
            guard let url, MediaURLResolver.looksLikeBunnyCDNURL(url) else { return false }
            if BunnyHotPathGate.shared.isMissing(url: url) { return false }
            if BunnyHotPathGate.shared.isMissing(postID: post.id) { return false }
            return true
        }
    }

    /// Index in the video-only queue for sliding-window warm. If the visible row is not a
    /// video, warm from the next upcoming shared Sparks/Hubs card.
    static func feedWarmIndex(
        for post: CountryPost,
        in videos: [CountryPost],
        feedIndex: Int,
        feed: [CountryPost]
    ) -> Int? {
        guard !videos.isEmpty else { return nil }
        if let hit = videos.firstIndex(where: { $0.id == post.id }) {
            return hit
        }
        guard feedIndex < feed.count else { return 0 }
        for row in feed[feedIndex...] {
            if let hit = videos.firstIndex(where: { $0.id == row.id }) {
                return hit
            }
        }
        return videos.indices.last
    }

    /// Opaque cursor for GraphQL `before` (created_at timestamptz).
    /// Always ISO-8601 — never epoch ms (PG rejects `1786664811920` as timestamptz).
    static func cursor(from post: CountryPost?) -> String? {
        guard let post else { return nil }
        if let date = post.createdDate {
            return ISO8601DateFormatter().string(from: date)
        }
        let raw = post.createdAt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        // Already ISO-ish
        if raw.contains("-") || raw.contains("T") { return raw }
        // Epoch ms / s → ISO
        if let n = Double(raw) {
            let seconds = n > 1_000_000_000_000 ? n / 1000.0 : n
            return ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: seconds))
        }
        return raw
    }
}
