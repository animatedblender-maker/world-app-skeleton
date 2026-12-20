import Foundation
import UIKit

@MainActor
final class PostsService {
    static let shared = PostsService()

    private let gql = GraphQLService.shared
    private let demo = DemoDatasetService.shared
    private let follow = FollowService.shared

    private init() {}

    private let postFields = """
    id title body media_type media_url thumb_url shared_post_id hub_slug
    shared_post {
      id title body media_type media_url thumb_url author_id
      like_count comment_count
      author { user_id display_name username avatar_url country_name country_code is_verified }
    }
    visibility like_count comment_count liked_by_me
    created_at updated_at author_id country_name country_code city_name
    author { user_id display_name username avatar_url country_name country_code is_verified }
    """

    private let postFieldsWithBookmarks = """
    id title body media_type media_url thumb_url shared_post_id hub_slug
    shared_post {
      id title body media_type media_url thumb_url author_id
      like_count comment_count
      author { user_id display_name username avatar_url country_name country_code is_verified }
    }
    visibility like_count comment_count liked_by_me saved_by_me
    created_at updated_at author_id country_name country_code city_name
    author { user_id display_name username avatar_url country_name country_code is_verified }
    """

    func listByCountry(_ countryCode: String, limit: Int = 25) async throws -> [CountryPost] {
        let code = countryCode.uppercased()
        if AppConfig.useDemoDataset {
            async let realTask = fetchRealPostsByCountry(code, limit: max(limit, 40))
            async let demoTask = demo.listByCountry(code, limit: max(limit, 40))
            let real = (try? await realTask) ?? []
            let demoPosts = await demoTask
            return mergePosts(real: real, demo: demoPosts, limit: limit)
        }
        return try await fetchRealPostsByCountry(code, limit: limit)
    }

    func listForAuthor(_ authorID: String, limit: Int = 25) async throws -> [CountryPost] {
        if ScreenshotMode.isActive, authorID == ScreenshotMode.demoProfile.userID {
            if let cached = ContentCache.shared.posts(for: .profilePosts) {
                return Array(cached.prefix(limit))
            }
            return Array(await demo.sampleGlobalPosts(limit: limit).prefix(limit))
        }
        if AppConfig.useDemoDataset, authorID.hasPrefix("user_") {
            return await demo.listForAuthor(authorID, limit: limit)
        }
        struct Response: Decodable { let postsByAuthor: [GraphQLPost] }
        let query = """
        query PostsByAuthor($authorId: ID!, $limit: Int) {
          postsByAuthor(user_id: $authorId, limit: $limit) { \(postFields) }
        }
        """
        let result: Response = try await gql.authenticatedRequest(query: query, variables: ["authorId": authorID, "limit": limit])
        return result.postsByAuthor.map(\.toModel).excludingDeletedPosts()
    }

    func loadFollowingFeed(limitPerAuthor: Int = 4, maxAuthors: Int = 12) async -> [CountryPost] {
        let followingIDs = Array(await follow.followingIDs().prefix(maxAuthors))
        guard !followingIDs.isEmpty else { return [] }

        var merged: [CountryPost] = []
        await withTaskGroup(of: [CountryPost].self) { group in
            for authorID in followingIDs {
                group.addTask {
                    (try? await self.listForAuthor(authorID, limit: limitPerAuthor)) ?? []
                }
            }
            for await batch in group { merged.append(contentsOf: batch) }
        }
        return merged.sorted { ($0.createdDate ?? .distantPast) > ($1.createdDate ?? .distantPast) }
    }

    /// Country feed posts: local country posts plus followed creators posting from abroad.
    func loadCountryFeedPosts(
        countryISO: String,
        localLimit: Int = 30,
        followingLimitPerAuthor: Int = 5,
        maxAuthors: Int = 24
    ) async throws -> [CountryPost] {
        let iso = countryISO.uppercased()
        async let localTask = listByCountry(iso, limit: localLimit)
        async let followingTask = loadFollowingFeed(
            limitPerAuthor: followingLimitPerAuthor,
            maxAuthors: maxAuthors
        )

        let local = try await localTask
        let following = await followingTask
        let localIDs = Set(local.map(\.id))
        let abroadFollowing = following.filter { post in
            guard !localIDs.contains(post.id) else { return false }
            let postISO = post.countryCode?.uppercased() ?? ""
            return !postISO.isEmpty && postISO != iso
        }

        return mergeFeedSources([local, abroadFollowing], limit: localLimit + abroadFollowing.count)
            .excludingMoments()
            .excludingSparks()
    }

    func loadHomeFeed(
        followingLimitPerAuthor: Int = 4,
        globalLimit: Int = 40,
        maxPosts: Int = 50,
        forceRefresh: Bool = false
    ) async -> [CountryPost] {
        if !forceRefresh,
           ContentCache.shared.isFresh(.homeFeed),
           let cached = ContentCache.shared.posts(for: .homeFeed) {
            return cached
        }

        let live = await fetchNetworkHomePosts(limit: max(globalLimit, maxPosts))
        var demo: [CountryPost] = []
        if AppConfig.useDemoDataset {
            demo = await sampleGlobalPosts(limit: min(AppConfig.demoDatasetMaxPosts, max(maxPosts * 4, 80)))
        }
        var merged = mergePosts(real: live, demo: demo, limit: max(maxPosts, live.count + min(demo.count, 40)))
            .excludingMoments()
            .forHomeFeed()
        if merged.isEmpty {
            merged = await fallbackFeedPosts(limit: maxPosts).forHomeFeed()
        }
        if !merged.isEmpty {
            ContentCache.shared.setPosts(merged, for: .homeFeed)
        } else {
            ContentCache.shared.invalidate(.homeFeed)
        }
        return merged
    }

    /// Launch markets — feed must surface all four, not only the viewer's home country.
    private static let focusMarketCodes = ["US", "DE", "EG", "AL"]

    /// **Smooth first paint** after sign-in / cold open.
    /// Pulls **following** heavily + recent shares, then session-ranks (unviewed follows first).
    func fetchFirstPaintHomePosts(limit: Int = 40) async -> [CountryPost] {
        if ReviewThinCatalog.isActive { return [] }
        await prepareFeedContext()
        let pageLimit = min(max(limit, 24), 80)
        async let recentTask = fetchRecentFeedPosts(limit: pageLimit, preferSparkShares: true)
        async let ownTask = fetchOwnPosts(limit: 10)
        // Following is first-class fuel — not an afterthought.
        async let followingTask = loadFollowingFeed(limitPerAuthor: 10, maxAuthors: 48)
        async let sparkTasteTask = fetchFocusMarketHubSparks(limitPerAuthor: 40)
        async let discoverTask = fetchDiscoverSparks(limit: 24)

        let recent = await recentTask
        let own = await ownTask
        let following = await followingTask
        let sparkTaste = Array((await sparkTasteTask).shuffled().prefix(12))
        let discover = await discoverTask

        var combined = own + following + recent + sparkTaste + discover
        combined = combined.forHomeFeed().excludingArchiveContent().dedupeHomeFeedContent()

        let followingIDs = await follow.followingIDs()
        let me = currentAuthorID()
        let seed = UInt64.random(in: 1...UInt64.max)
            ^ UInt64(Date().timeIntervalSince1970 * 1_000)
        var merged = SparkDiscoveryEngine.sessionHomeFeedOrder(
            combined,
            followingIDs: followingIDs,
            myUserID: me,
            sessionSeed: seed
        )
        if merged.count > pageLimit {
            merged = Array(merged.prefix(pageLimit))
        }
        Task(priority: .utility) { [weak self] in
            _ = await self?.loadSparksDiscoveryCatalog(forceRefresh: false, deep: false)
        }
        return merged
    }

    /// Live network posts for pull-to-refresh / deeper revalidate.
    func fetchNetworkHomePosts(limit: Int = 80) async -> [CountryPost] {
        await prepareFeedContext()
        let cap = min(max(limit, 40), 140)
        async let ownTask = fetchOwnPosts(limit: 12)
        async let followingTask = loadFollowingFeed(limitPerAuthor: 12, maxAuthors: 60)
        async let recentTask = fetchRecentPosts(limit: min(cap, 80))
        async let focusTask = fetchFocusMarketPosts(limit: min(48, cap))
        async let sparksTask = fetchFocusMarketHubSparks(limitPerAuthor: 60)
        async let discoverTask = fetchDiscoverSparks(limit: 40)

        let own = await ownTask
        let following = await followingTask
        let recent = await recentTask
        let focus = await focusTask
        let sparks = await sparksTask
        let discover = await discoverTask

        var combined: [CountryPost] = []
        combined.append(contentsOf: own)
        combined.append(contentsOf: following)
        combined.append(contentsOf: recent)
        combined.append(contentsOf: focus)
        combined.append(contentsOf: sparks)
        combined.append(contentsOf: discover)

        let followingIDs = await follow.followingIDs()
        let me = currentAuthorID()
        let seed = UInt64.random(in: 1...UInt64.max)
            ^ UInt64(Date().timeIntervalSince1970 * 1_000)
        var merged = SparkDiscoveryEngine.sessionHomeFeedOrder(
            combined.forHomeFeed().excludingArchiveContent().dedupeHomeFeedContent(),
            followingIDs: followingIDs,
            myUserID: me,
            sessionSeed: seed
        )
        if merged.count > cap {
            merged = Array(merged.prefix(cap))
        }
        if merged.isEmpty {
            merged = SparkDiscoveryEngine.sessionHomeFeedOrder(
                await fallbackFeedPosts(limit: cap).forHomeFeed().dedupeHomeFeedContent(),
                followingIDs: followingIDs,
                myUserID: me,
                sessionSeed: seed
            )
        }
        return merged
    }

    /// Prefer Spark shares and video rows near the head without fully breaking recency.
    private func rankFeedForSparkDensity(_ posts: [CountryPost]) -> [CountryPost] {
        guard posts.count > 8 else { return posts }
        // Soft interleave: take windows of ~12 newest, put spark shares / video first inside each window.
        var out: [CountryPost] = []
        out.reserveCapacity(posts.count)
        let window = 12
        var i = 0
        while i < posts.count {
            let end = min(posts.count, i + window)
            var slice = Array(posts[i..<end])
            slice.sort { a, b in
                let aspark = a.isSparkFeedShare || a.isHubOriginFeedShare || (a.hasVideo && !a.isSpark)
                let bspark = b.isSparkFeedShare || b.isHubOriginFeedShare || (b.hasVideo && !b.isSpark)
                if aspark != bspark { return aspark && !bspark }
                return a.createdAt > b.createdAt
            }
            out.append(contentsOf: slice)
            i = end
        }
        return out
    }

    /// Round-robin US / DE / EG / AL so the home feed isn't one-country heavy.
    private func balanceFocusMarkets(_ posts: [CountryPost], limit: Int) -> [CountryPost] {
        guard posts.count > 12 else { return posts }
        var buckets: [String: [CountryPost]] = Dictionary(
            uniqueKeysWithValues: Self.focusMarketCodes.map { ($0, []) }
        )
        var other: [CountryPost] = []
        for post in posts {
            let code = (post.countryCode ?? "").uppercased()
            if buckets[code] != nil {
                buckets[code, default: []].append(post)
            } else {
                other.append(post)
            }
        }
        var out: [CountryPost] = []
        out.reserveCapacity(min(limit, posts.count))
        var indices = Dictionary(uniqueKeysWithValues: Self.focusMarketCodes.map { ($0, 0) })
        while out.count < limit {
            var added = false
            for code in Self.focusMarketCodes {
                let list = buckets[code] ?? []
                let i = indices[code] ?? 0
                guard i < list.count else { continue }
                out.append(list[i])
                indices[code] = i + 1
                added = true
                if out.count >= limit { break }
            }
            if !added { break }
        }
        // Append remaining non-focus after a balanced core.
        if out.count < limit {
            var seen = Set(out.map(\.id))
            for post in other where seen.insert(post.id).inserted {
                out.append(post)
                if out.count >= limit { break }
            }
        }
        // Fill any leftover slots from unused focus items.
        if out.count < limit {
            var seen = Set(out.map(\.id))
            for code in Self.focusMarketCodes {
                for post in buckets[code] ?? [] where seen.insert(post.id).inserted {
                    out.append(post)
                    if out.count >= limit { break }
                }
                if out.count >= limit { break }
            }
        }
        return out
    }

    /// Explicit pull from each launch market (GraphQL postsByCountry).
    private func fetchFocusMarketPosts(limit: Int) async -> [CountryPost] {
        let per = max(10, min(20, limit / max(Self.focusMarketCodes.count, 1)))
        var combined: [CountryPost] = []
        await withTaskGroup(of: [CountryPost].self) { group in
            for code in Self.focusMarketCodes {
                group.addTask {
                    ((try? await self.listByCountry(code, limit: per)) ?? [])
                        .excludingMoments()
                        .excludingSparks()
                }
            }
            for await batch in group {
                combined.append(contentsOf: batch)
            }
        }
        return chronologicalNewestFirst(combined)
    }

    /// Deep pull of R2 Spark *originals* from all four focus countries for the Sparks player.
    private func fetchFocusMarketSparks(limitPerCountry: Int = 100) async -> [CountryPost] {
        let per = min(max(limitPerCountry, 40), 500)
        var combined: [CountryPost] = []
        await withTaskGroup(of: [CountryPost].self) { group in
            for code in Self.focusMarketCodes {
                group.addTask {
                    let batch = (try? await self.listByCountry(code, limit: per)) ?? []
                    return batch.filter { ReelsRankingEngine.isSparkEligible($0) }
                }
            }
            for await batch in group {
                combined.append(contentsOf: batch)
            }
        }
        return combined
    }

    /// Whether a usable Sparks pool is already in memory (no network).
    var sparksCatalogIsWarm: Bool {
        sparksSessionCatalog.count >= 40
    }

    /// Snapshot of the in-memory Sparks pool (may be empty).
    func sparksCatalogSnapshot() -> [CountryPost] {
        sparksSessionCatalog
    }

    /// Session Sparks pool.
    /// - `deep: false`: medium fill for feed rails / first swipe (safe on feed open).
    /// - `deep: true`: large R2 channel + country sample for the Sparks player.
    /// Always re-ranks on return so order is never frozen for 20 minutes.
    func loadSparksDiscoveryCatalog(forceRefresh: Bool = false, deep: Bool = false) async -> [CountryPost] {
        if ReviewThinCatalog.isActive {
            clearDiscoveryCatalogForReviewThin()
            return []
        }
        let minWarm = deep ? 120 : 40
        let cacheTTL: TimeInterval = deep ? 8 * 60 : 3 * 60
        let cacheOK = !forceRefresh
            && sparksSessionCatalog.count >= minWarm
            && !(deep && sparksSessionCatalog.count < 120)
            && sparksSessionLoadedAt.map { Date().timeIntervalSince($0) < cacheTTL } == true

        if cacheOK {
            // Same pool, **pure shuffle** every call — discovery rank was sticky across opens.
            let snapshot = sparksSessionCatalog
            return await Task.detached(priority: .utility) {
                snapshot.shuffled()
            }.value
        }

        await prepareFeedContext()
        await Task.yield()

        if !deep {
            // Wider light pull so rails aren't stuck on ~8–16 IDs.
            async let country = fetchFocusMarketSparks(limitPerCountry: 100)
            async let hubSparks = fetchFocusMarketHubSparks(limitPerAuthor: 200)
            async let recent = fetchRecentPosts(limit: 80)
            let countryBatch = await country
            let hubBatch = await hubSparks
            let recentBatch = await recent
            await Task.yield()

            var merged: [CountryPost] = []
            var seen = Set<String>()
            // Prefer existing catalog so we grow, not thrash.
            for post in sparksSessionCatalog + hubBatch + countryBatch + recentBatch {
                guard seen.insert(post.id).inserted else { continue }
                guard ReelsRankingEngine.isSparkEligible(post) else { continue }
                merged.append(post)
            }
            let shuffled = await Task.detached(priority: .utility) {
                merged.shuffled()
            }.value
            if shuffled.count >= sparksSessionCatalog.count || sparksSessionCatalog.isEmpty {
                sparksSessionCatalog = shuffled
                sparksSessionLoadedAt = Date()
            }
            #if DEBUG
            print("[Sparks] light catalog size=\(sparksSessionCatalog.count)")
            #endif
            if sparksSessionCatalog.isEmpty { return shuffled }
            let snapshot = sparksSessionCatalog
            return await Task.detached(priority: .utility) {
                snapshot.shuffled()
            }.value
        }

        // Deep: newest R2 head via /v1/sparks (feed_at) + focus samples.
        // Full 306k library is walked by Surface cursor on scroll — never load all into RAM.
        async let surfaceHead = SurfacePageClient.fetchSparksPages(
            want: 240,
            startingCursor: nil,
            maxPages: 6,
            excluding: [],
            skipViewed: false
        )
        async let hubSparks = fetchFocusMarketHubSparks(limitPerAuthor: 500)
        async let countrySparks = fetchFocusMarketSparks(limitPerCountry: 500)
        async let recent = fetchRecentPosts(limit: 120)
        let surfaceBatch = await surfaceHead
        await Task.yield()
        let hubBatch = await hubSparks
        await Task.yield()
        let countryBatch = await countrySparks
        await Task.yield()
        let recentBatch = await recent
        await Task.yield()

        var merged: [CountryPost] = []
        var seen = Set<String>()
        // Surface newest-first head first so fresh R2 uploads lead the session pool.
        for post in surfaceBatch.items + hubBatch + countryBatch + recentBatch + sparksSessionCatalog {
            guard seen.insert(post.id).inserted else { continue }
            guard ReelsRankingEngine.isSparkEligible(post) else { continue }
            merged.append(post)
        }

        // Page further recent posts for more Sparks (new R2 uploads land here first).
        var before: String? = recentBatch.last?.createdAt
        for _ in 0..<4 {
            let page = await fetchRecentPosts(limit: 100, before: before)
            if page.isEmpty { break }
            var added = 0
            for post in page {
                guard seen.insert(post.id).inserted else { continue }
                guard ReelsRankingEngine.isSparkEligible(post) else { continue }
                merged.append(post)
                added += 1
            }
            before = page.last?.createdAt
            if page.count < 40 || added == 0 { break }
            await Task.yield()
        }

        // Optional Archive seed top-up (when enabled).
        if AppConfig.archiveContentEnabled {
            let seed = UInt64.random(in: 1...UInt64.max) ^ UInt64(Date().timeIntervalSince1970 * 1_000)
            let archive = await HubVideoSeedService.shared.sparkSeedVideos(limit: nil, shuffleSeed: seed)
            for post in archive {
                guard seen.insert(post.id).inserted else { continue }
                guard ReelsRankingEngine.isSparkEligible(post) else { continue }
                merged.append(post)
            }
        }

        // Store unsorted pool; callers that need a fresh order use beginFreshSparksSession / shuffle.
        // Cap session RAM — endless scroll pages /v1/sparks further via feedCursor.
        if merged.count > 800 {
            merged = Array(merged.prefix(800))
        }
        sparksSessionCatalog = merged
        sparksSessionLoadedAt = Date()
        #if DEBUG
        print("[Sparks] deep catalog size=\(merged.count) surface=\(surfaceBatch.items.count)")
        #endif
        // Return a shuffled view so even cache-less deep loads feel random.
        let seed = UInt64.random(in: 1...UInt64.max) ^ UInt64(merged.count)
        var rng = SeededRNG(seed: seed)
        var shuffled = merged
        shuffled.shuffle(using: &rng)
        return shuffled
    }

    /// Thread-safe snapshot for detached ranking (avoid capturing mutable actor state oddly).
    private func sparksSessionCatalogSnapshot() -> [CountryPost] {
        sparksSessionCatalog
    }

    /// Drop session pool so next open must re-fetch + re-rank (call when leaving Sparks / feed long enough).
    func invalidateSparksDiscoveryCatalog() {
        sparksSessionLoadedAt = nil
    }

    /// **Every Sparks player open**: build a queue of **unviewed** Sparks first.
    func beginFreshSparksSession(preferStart: CountryPost? = nil) async -> [CountryPost] {
        SparkDiscoveryEngine.beginNewBrowseSession()
        invalidateSparksDiscoveryCatalog()

        var catalog = await loadSparksDiscoveryCatalog(forceRefresh: true, deep: true)
        var seen = Set(catalog.map(\.id))

        // Newest R2 head via thin /v1/sparks (feed_at) — walk deep; filter viewed on device.
        // Do not pass the viewed ledger as exclude (tiny-pool regression).
        var surfaceFresh = await SurfacePageClient.fetchSparksPages(
            want: 120,
            startingCursor: nil,
            maxPages: 8,
            excluding: seen,
            skipViewed: true
        )
        if surfaceFresh.items.count < 40 {
            surfaceFresh = await SurfacePageClient.fetchSparksPages(
                want: 120,
                startingCursor: nil,
                maxPages: 6,
                excluding: seen,
                skipViewed: false
            )
        }
        for post in surfaceFresh.items where seen.insert(post.id).inserted {
            guard ReelsRankingEngine.isSparkEligible(post) else { continue }
            catalog.insert(post, at: 0)
        }

        // A few random DB windows (not 14 — that stormed the API when DB was slow).
        for _ in 0..<4 {
            let exclude = Array(seen.prefix(48))
            let sample = await fetchDiscoverSparks(limit: 60, excluding: exclude)
            if sample.isEmpty { break }
            var added = 0
            for post in sample where seen.insert(post.id).inserted {
                guard ReelsRankingEngine.isSparkEligible(post) else { continue }
                catalog.append(post)
                added += 1
            }
            if added == 0 { break }
        }

        var before: String? = nil
        for _ in 0..<8 {
            let page = await fetchRecentPosts(limit: 100, before: before)
            if page.isEmpty { break }
            for post in page where seen.insert(post.id).inserted {
                guard ReelsRankingEngine.isSparkEligible(post) else { continue }
                guard !SparkDiscoveryEngine.isViewed(post) else { continue }
                catalog.append(post)
            }
            if let raw = page.last?.createdAt, !raw.isEmpty {
                let cursor = Self.graphqlTimestamptzCursor(raw)
                before = cursor.isEmpty ? raw : cursor
            }
            if page.count < 40 { break }
        }

        catalog = catalog.filter {
            ReelsRankingEngine.isSparkEligible($0) && $0.playableVideoURL != nil
        }

        // Sparks player: unviewed only — never park watched at the tail for recycle.
        let start = preferStart.map { ReelsRankingEngine.resolvePlayerStart($0) }
        let startID = start?.id
        catalog = SparkDiscoveryEngine.rankForDiscovery(catalog)
            .filter { post in
                if let startID, post.id == startID { return true }
                return !SparkDiscoveryEngine.isViewed(post)
            }

        if let start, start.playableVideoURL != nil {
            catalog.removeAll { $0.id == start.id }
            catalog.insert(start, at: 0)
        }

        sparksSessionCatalog = catalog
        sparksSessionLoadedAt = Date()
        #if DEBUG
        let unviewed = catalog.filter { !SparkDiscoveryEngine.isViewed($0) }.count
        print("[Sparks] fresh session size=\(catalog.count) unviewed=\(unviewed)")
        #endif
        return catalog
    }

    /// Random sample from API `discoverSparks` — full library, not just recent head.
    func fetchDiscoverSparks(limit: Int = 48, excluding: [String] = []) async -> [CountryPost] {
        if ReviewThinCatalog.isActive { return [] }
        struct Response: Decodable { let discoverSparks: [GraphQLPost] }
        let query = """
        query($limit: Int, $exclude_ids: [ID!]) {
          discoverSparks(limit: $limit, exclude_ids: $exclude_ids) { \(postFields) }
        }
        """
        var variables: [String: Any] = ["limit": min(max(limit, 1), 120)]
        // Caller excludes only — never inject viewed ledger (tiny recycle pool).
        var exclude = excluding
        var seenEx = Set<String>()
        exclude = exclude.filter { seenEx.insert($0).inserted }
        if !exclude.isEmpty {
            variables["exclude_ids"] = Array(exclude.prefix(48))
        }
        do {
            let result: Response = try await gql.authenticatedRequest(
                query: query,
                variables: variables
            )
            return result.discoverSparks.map(\.toModel).filter {
                ReelsRankingEngine.isSparkEligible($0)
            }
        } catch {
            #if DEBUG
            print("[Sparks] discoverSparks failed: \(error.localizedDescription)")
            #endif
            return []
        }
    }

    /// Deterministic PRNG for session shuffles (Swift RandomNumberGenerator).
    private struct SeededRNG: RandomNumberGenerator {
        private var state: UInt64
        init(seed: UInt64) { state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    /// Walk `recentPosts` pages until we have enough feed items (Sparks + text + long video).
    /// Always returns **newest upload first** so R2/backend posts land at the top of the feed.
    private func fetchRecentFeedPosts(limit: Int, preferSparkShares: Bool) async -> [CountryPost] {
        _ = preferSparkShares // density is product preference; recency is the hard rule
        var collected: [CountryPost] = []
        var seen = Set<String>()
        var before: String? = nil
        // Walk deeper — R2 Sparks are mixed into recentPosts; stripping them starved the feed.
        let maxPages = 6
        let stopAt = max(limit, 100)
        for _ in 0..<maxPages {
            let batch = await fetchRecentPosts(limit: min(80, stopAt), before: before)
                .forHomeFeed()
            if batch.isEmpty { break }
            for post in batch {
                guard seen.insert(post.id).inserted else { continue }
                collected.append(post)
            }
            before = batch.last?.createdAt
            if batch.count < 20 { break }
            if collected.count >= stopAt { break }
        }
        var merged = chronologicalNewestFirst(collected)
        if merged.count > limit { merged = Array(merged.prefix(limit)) }
        return merged
    }

    /// Walk `recentPosts` pages until we have enough written/image Home cards.
    /// R2 video floods newest-first; keep paging until the written quota fills.
    private func fetchRecentTextPosts(limit: Int) async -> [CountryPost] {
        var collected: [CountryPost] = []
        var seen = Set<String>()
        var before: String? = nil
        let maxPages = 12
        let stopAt = max(limit, 24)
        for _ in 0..<maxPages {
            let batch = await fetchRecentPosts(limit: 80, before: before)
            if batch.isEmpty { break }
            for post in batch.forHomeFeed() {
                guard PlayPlatformBridge.isWrittenHomePost(post) else { continue }
                guard seen.insert(post.id).inserted else { continue }
                if SparkDiscoveryEngine.isViewed(post) { continue }
                collected.append(post)
                if collected.count >= stopAt { break }
            }
            before = batch.last?.createdAt
            if batch.count < 20 { break }
            if collected.count >= stopAt { break }
        }
        if collected.count > limit { return Array(collected.prefix(limit)) }
        return collected
    }

    /// Draw written/text (+ photo) posts for Home so R2 video storms cannot empty the mix.
    func homeFeedTextTopUp(excluding: Set<String>, limit: Int, forceRefresh: Bool = false) async -> [CountryPost] {
        guard limit > 0 else { return [] }
        _ = forceRefresh
        var seen = excluding
        var out: [CountryPost] = []
        let ranked = await fetchRecentTextPosts(limit: max(limit * 2, 24))
        for post in SparkDiscoveryEngine.rankForDiscovery(ranked, excluding: seen) {
            guard PlayPlatformBridge.isWrittenHomePost(post) else { continue }
            guard !SparkDiscoveryEngine.isViewed(post) else { continue }
            guard seen.insert(post.id).inserted else { continue }
            out.append(post)
            if out.count >= limit { break }
        }
        return out
    }

    /// Cursor into the in-memory Sparks pool for endless home-feed top-ups.
    private var homeFeedSparkOffset: Int = 0
    private var homeFeedSparkOrder: [CountryPost] = []
    /// Thin `/v1/sparks` cursor — advances across Home load-mores (never reset mid-scroll).
    private var homeSparksSurfaceCursor: String?

    /// Reset Home Sparks paging (fresh session / pull-to-refresh only).
    func resetHomeFeedSparkPager() {
        homeFeedSparkOffset = 0
        homeFeedSparkOrder = []
        homeSparksSurfaceCursor = nil
    }

    /// Endless Home: after empty top-ups, drop a stuck Sparks cursor so the next pass
    /// walks fresh R2 pages instead of sitting on a filtered-viewed dead end.
    func nudgeHomeFeedSparkPagerForEndless() {
        homeFeedSparkOffset = 0
        homeFeedSparkOrder = []
        homeSparksSurfaceCursor = nil
    }

    /// Draw Hubs-badge long-form / `__hub_origin__|` shares for Home (not Sparks).
    /// Suggests **unviewed** first (same discovery rule as Sparks); LRV fill only if starved.
    func homeFeedHubTopUp(excluding: Set<String>, limit: Int, forceRefresh: Bool = false) async -> [CountryPost] {
        guard limit > 0 else { return [] }
        if ReviewThinCatalog.isActive { return [] }
        // App Review: LongForm hub catalog is hidden — don't refill Feed from local/R2 hubs.
        // seed_catalog_public stays true globally; Review empty is enforced by HomeFeedStore.catalogForcedEmpty
        // (which skips calling this) plus empty /v1/hubs for the Review JWT.
        if !RemoteConfigClient.bool("seed_catalog_public", default: true) {
            return []
        }
        // In-feed IDs only — do not poison `seen` with the full viewed ledger
        // (that blocked hub top-up into the same tiny pool).
        var seen = excluding
        var out: [CountryPost] = []

        func absorb(_ ranked: [CountryPost], allowViewed: Bool) {
            for post in ranked {
                guard PlayPlatformBridge.isHubFeedCardVideo(post)
                    || PlayPlatformBridge.isHubOriginShare(post)
                    || post.isHubOriginFeedShare
                else { continue }
                guard post.playableVideoURL != nil || post.hasVideo else { continue }
                if !allowViewed, SparkDiscoveryEngine.isViewed(post) { continue }
                guard seen.insert(post.id).inserted else { continue }
                out.append(post)
                if out.count >= limit { return }
            }
        }

        let longform = await fetchFocusMarketHubLongform(
            limitPerCountry: forceRefresh ? 120 : 60,
            topUpRecent: true
        )
        absorb(SparkDiscoveryEngine.rankForDiscovery(longform, excluding: seen), allowViewed: false)

        if out.count < limit {
            let recent = await fetchRecentFeedPosts(limit: 120, preferSparkShares: false)
            absorb(SparkDiscoveryEngine.rankForDiscovery(recent, excluding: seen), allowViewed: false)
        }
        // Only recycle when zero unviewed hubs were found for this request.
        if out.isEmpty {
            seen = excluding
            absorb(SparkDiscoveryEngine.rankForDiscovery(longform, excluding: seen), allowViewed: true)
        }
        return out
    }

    /// Draw the next slice of R2 Sparks for the main feed (SparkFeedCard).
    /// Fast path: `/v1/sparks` cursor pages, then GraphQL discover — soft-recycle only when
    /// unviewed inventory for this request is exhausted (endless Home never dies).
    func homeFeedSparkTopUp(excluding: Set<String>, limit: Int, forceRefresh: Bool = false) async -> [CountryPost] {
        guard limit > 0 else { return [] }
        if ReviewThinCatalog.isActive { return [] }
        if forceRefresh {
            resetHomeFeedSparkPager()
        }

        var out: [CountryPost] = []
        // In-feed IDs only — never union the full viewed ledger into the server exclude
        // (that collapsed Home/Sparks to the same tiny recycle pool as web).
        var seen = excluding

        // Walk more surface pages so Home stays ahead of a fast scroll (~300k R2).
        let surface = await SurfacePageClient.fetchSparksPages(
            want: max(limit, 24),
            startingCursor: homeSparksSurfaceCursor,
            maxPages: 6,
            excluding: seen,
            skipViewed: true
        )
        // App Review thin catalog — never GraphQL-discover refill for the Review JWT.
        if surface.reviewThin {
            homeSparksSurfaceCursor = nil
            return []
        }
        if let next = surface.nextCursor {
            homeSparksSurfaceCursor = next
        } else if surface.items.isEmpty {
            // Cursor exhausted — restart from newest for the next endless pass.
            homeSparksSurfaceCursor = nil
        }
        for post in surface.items {
            guard seen.insert(post.id).inserted else { continue }
            guard !SparkDiscoveryEngine.isViewed(post) else { continue }
            guard post.playableVideoURL != nil || post.hasVideo || !(post.mediaURL ?? "").isEmpty else { continue }
            out.append(post)
            if out.count >= limit { return out }
        }

        // Viewed history ate the unviewed window — walk again without skipViewed so
        // Home still gets the big Sparks library (same fix as web allowViewedFallback).
        if out.count < max(limit / 2, 8) {
            let fallback = await SurfacePageClient.fetchSparksPages(
                want: max(limit, 24),
                startingCursor: homeSparksSurfaceCursor,
                maxPages: 4,
                excluding: excluding,
                skipViewed: false
            )
            if let next = fallback.nextCursor {
                homeSparksSurfaceCursor = next
            }
            for post in fallback.items {
                guard seen.insert(post.id).inserted else { continue }
                guard post.playableVideoURL != nil || post.hasVideo || !(post.mediaURL ?? "").isEmpty else { continue }
                out.append(post)
                if out.count >= limit { return out }
            }
        }

        // Cold open / splash: surface page is enough — GraphQL discover stampeded -1001.
        guard FeedVideoFocus.shared.allowsFeedAVWarm, out.count < max(limit / 2, 8) else {
            return out
        }

        let remote = await fetchDiscoverSparks(
            limit: max(limit * 2, 40),
            excluding: Array(seen.prefix(800))
        )
        for post in SparkDiscoveryEngine.rankForDiscovery(remote, excluding: seen) {
            guard !SparkDiscoveryEngine.isViewed(post) else { continue }
            guard seen.insert(post.id).inserted else { continue }
            guard post.playableVideoURL != nil || post.hasVideo || !(post.mediaURL ?? "").isEmpty else { continue }
            out.append(post)
            if out.count >= limit { return out }
        }

        if homeFeedSparkOrder.isEmpty || homeFeedSparkOffset >= homeFeedSparkOrder.count {
            let rankedRemote = SparkDiscoveryEngine.rankForDiscovery(remote, excluding: seen)
                .filter { !SparkDiscoveryEngine.isViewed($0) }
            if !rankedRemote.isEmpty {
                homeFeedSparkOrder = rankedRemote
                homeFeedSparkOffset = 0
            } else if !sparksSessionCatalog.isEmpty {
                homeFeedSparkOrder = SparkDiscoveryEngine.rankForDiscovery(sparksSessionCatalog)
                    .filter { !SparkDiscoveryEngine.isViewed($0) }
                homeFeedSparkOffset = 0
            }
        }

        var attempts = 0
        let maxAttempts = max(homeFeedSparkOrder.count * 2, limit * 4)
        while out.count < limit, attempts < maxAttempts, !homeFeedSparkOrder.isEmpty {
            attempts += 1
            if homeFeedSparkOffset >= homeFeedSparkOrder.count {
                let more = await fetchDiscoverSparks(limit: 60, excluding: Array(seen.prefix(800)))
                if !more.isEmpty {
                    homeFeedSparkOrder = SparkDiscoveryEngine.rankForDiscovery(more, excluding: seen)
                        .filter { !SparkDiscoveryEngine.isViewed($0) }
                    homeFeedSparkOffset = 0
                    if homeFeedSparkOrder.isEmpty { break }
                } else {
                    break
                }
            }
            guard homeFeedSparkOrder.indices.contains(homeFeedSparkOffset) else { break }
            let post = homeFeedSparkOrder[homeFeedSparkOffset]
            homeFeedSparkOffset += 1
            if seen.contains(post.id) { continue }
            if SparkDiscoveryEngine.isViewed(post) {
                seen.insert(post.id)
                continue
            }
            seen.insert(post.id)
            guard post.playableVideoURL != nil || post.hasVideo || !(post.mediaURL ?? "").isEmpty else { continue }
            out.append(post)
        }

        // Home allowRecycleWhenExhausted = false — never soft-recycle watched onto Feed.
        // Caller walks more /v1/feed + Sparks pages; returning viewed here re-recommended them.
        #if DEBUG
        if out.isEmpty {
            print("[HomeFeed] spark top-up exhausted unviewed (no recycle)")
        }
        #endif
        return out
    }

    /// Paginated home page for infinite scroll (cursor = createdAt of last item).
    /// Walks multiple GraphQL pages **and** tops up from the R2 Sparks library so the feed never ends.
    func loadHomeFeedPage(
        after cursor: String?,
        limit: Int,
        feedSessionId: String,
        preferCache: Bool,
        excludingIDs: Set<String> = []
    ) async -> HomeFeedPage {
        _ = feedSessionId
        if preferCache,
           cursor == nil,
           let cached = ContentCache.shared.posts(for: .homeFeed),
           !cached.isEmpty {
            let slice = Array(cached.prefix(limit))
            return HomeFeedPage(
                items: slice,
                nextCursor: HomeFeedStore.cursor(from: slice.last),
                hasMore: true, // local cache is only the head — network + R2 continue
                feedSessionId: feedSessionId
            )
        }

        await prepareFeedContext()
        var collected: [CountryPost] = []
        var seen = excludingIDs
        var seenContent = Set<String>()
        var before = cursor
        var lastNetworkCursor = cursor
        var networkStillHasPages = true

        // Multi-page walk — single 12-item page was starving a 28k+ library.
        let pageWalks = 8
        let fetchSize = max(limit * 2, 40)
        for _ in 0..<pageWalks {
            let batch = await fetchRecentPosts(limit: fetchSize, before: before)
            if batch.isEmpty {
                networkStillHasPages = false
                break
            }
            for post in batch.forHomeFeed() {
                // Skip already-watched — open/reload/load-more must not re-show them.
                guard !SparkDiscoveryEngine.isViewed(post) else {
                    _ = seen.insert(post.id)
                    continue
                }
                guard seen.insert(post.id).inserted else { continue }
                // Drop original when we already have its feed share (and vice versa).
                guard seenContent.insert(post.homeFeedContentKey).inserted else { continue }
                collected.append(post)
                if collected.count >= limit { break }
            }
            lastNetworkCursor = batch.last?.createdAt ?? lastNetworkCursor
            before = batch.last?.createdAt
            if batch.count < max(12, fetchSize / 3) {
                networkStillHasPages = false
                break
            }
            if collected.count >= limit { break }
        }

        // R2 Sparks top-up whenever the network page is thin (or empty).
        if collected.count < limit {
            let need = limit - collected.count
            let topUp = await homeFeedSparkTopUp(excluding: seen, limit: max(need, limit))
            for post in topUp {
                guard seen.insert(post.id).inserted else { continue }
                guard seenContent.insert(post.homeFeedContentKey).inserted else { continue }
                collected.append(post)
                if collected.count >= limit { break }
            }
        }

        // Never soft-recycle the full catalog here — that re-injected already-shown clips.
        let items = Array(collected.dedupeHomeFeedContent().prefix(limit))
        // Cursor must follow **network** recency, not spark top-up dates.
        let next = lastNetworkCursor
        let hasMore = networkStillHasPages
            || sparksSessionCatalog.count > 0
            || !homeFeedSparkOrder.isEmpty
            || !items.isEmpty
        #if DEBUG
        print("[HomeFeed] page items=\(items.count) cursor=\(cursor?.prefix(16) ?? "nil") next=\(next?.prefix(16) ?? "nil") netMore=\(networkStillHasPages) catalog=\(sparksSessionCatalog.count)")
        #endif
        return HomeFeedPage(
            items: items,
            nextCursor: next ?? cursor,
            hasMore: hasMore,
            feedSessionId: feedSessionId
        )
    }

    func loadReelsFeed(
        followingLimitPerAuthor: Int = 10,
        globalLimit: Int = 40,
        viewerCountry: String? = nil,
        followingIDs: Set<String> = []
    ) async -> [CountryPost] {
        let page = await loadReelsFeedPage(
            excludingIDs: [],
            cursor: nil,
            batchSize: globalLimit,
            fetchLimit: max(globalLimit, 40),
            followingLimitPerAuthor: followingLimitPerAuthor,
            viewerCountry: viewerCountry,
            followingIDs: followingIDs,
            tail: [],
            allowRecycle: false
        )
        return page.posts
    }

    /// Paginated endless spark feed — discovery ranking; never blocks UI on a full-catalog pull.
    func loadReelsFeedPage(
        excludingIDs: Set<String>,
        cursor: String? = nil,
        batchSize: Int = 12,
        fetchLimit: Int = 48,
        followingLimitPerAuthor: Int = 10,
        viewerCountry: String? = nil,
        followingIDs: Set<String> = [],
        tail: [CountryPost] = [],
        allowRecycle: Bool = false
    ) async -> ReelsFeedPage {
        await prepareFeedContext()

        // Prefer in-memory catalog; otherwise light fill (deep catalog warms in background).
        var candidates: [CountryPost]
        if sparksCatalogIsWarm {
            candidates = sparksSessionCatalog
        } else {
            candidates = await loadSparksDiscoveryCatalog(forceRefresh: false, deep: false)
        }

        // Top up with a cursor page of recent so brand-new uploads appear quickly.
        let recent = await fetchRecentPosts(limit: min(max(fetchLimit, 24), 60), before: cursor)
        candidates.append(contentsOf: recent.filter { ReelsRankingEngine.isSparkEligible($0) })

        if cursor == nil, followingLimitPerAuthor > 0 {
            // Light own/following only — do not re-run full country walks.
            let own = await fetchOwnPosts(limit: 12)
            candidates.append(contentsOf: own.filter { ReelsRankingEngine.isSparkEligible($0) })
        }

        var seenCandidateIDs = Set<String>()
        candidates = candidates.filter { post in
            guard seenCandidateIDs.insert(post.id).inserted else { return false }
            return ReelsRankingEngine.isSparkEligible(post)
        }

        let batch = ReelsRankingEngine.nextBatch(
            from: candidates,
            excluding: excludingIDs,
            limit: batchSize,
            viewerCountry: viewerCountry,
            followingIDs: followingIDs,
            tail: tail,
            allowRecycle: allowRecycle
        )

        let remainingUnseen = candidates.contains {
            !excludingIDs.contains($0.id)
                && !batch.map(\.id).contains($0.id)
                && ReelsRankingEngine.isSparkEligible($0)
        }
        let nextCursor = recent.last?.createdAt
        let hasMore = remainingUnseen || recent.count >= max(8, fetchLimit / 4) || !batch.isEmpty

        return ReelsFeedPage(posts: batch, nextCursor: nextCursor, hasMore: hasMore)
    }

    /// Fresher sparks to prepend when scrolling back up.
    func loadReelsNewerBatch(
        than createdAfter: String,
        excludingIDs: Set<String>,
        batchSize: Int = 8,
        viewerCountry: String? = nil,
        followingIDs: Set<String> = [],
        head: [CountryPost] = []
    ) async -> [CountryPost] {
        let recent = await fetchRecentPosts(limit: 60)
        let newer = recent.filter { $0.createdAt > createdAfter }
        let pool = await loadReelsPool(followingLimitPerAuthor: 8, globalLimit: 40)
        var candidates = newer + pool
        var seen = Set<String>()
        candidates = candidates.filter { seen.insert($0.id).inserted }

        return ReelsRankingEngine.nextBatch(
            from: candidates,
            excluding: excludingIDs,
            limit: batchSize,
            viewerCountry: viewerCountry,
            followingIDs: followingIDs,
            tail: head,
            allowRecycle: false
        )
    }

    func loadReelsPool(followingLimitPerAuthor: Int = 10, globalLimit: Int = 40) async -> [CountryPost] {
        await prepareFeedContext()

        let followingIDs = await follow.followingIDs()
        let currentUserID = currentAuthorID()

        var videos: [CountryPost] = []
        var seen = Set<String>()

        func appendVideos(_ batch: [CountryPost]) {
            for post in batch where post.hasVideo && !post.isStory && !seen.contains(post.id) {
                videos.append(post)
                seen.insert(post.id)
            }
        }

        // Prefer the big discovery catalog when warm.
        appendVideos(sparksSessionCatalog)
        appendVideos(await fetchOwnPosts(limit: min(globalLimit, 16)))
        appendVideos(await fetchRecentPosts(limit: min(max(globalLimit, 40), 80)))
        // Deep multi-country sample so we never recycle ~12 IDs.
        appendVideos(await fetchFocusMarketSparks(limitPerCountry: min(200, max(80, globalLimit * 4))))

        if !followingIDs.isEmpty {
            await withTaskGroup(of: [CountryPost].self) { group in
                for authorID in followingIDs where authorID != currentUserID {
                    group.addTask {
                        (try? await self.listForAuthor(authorID, limit: followingLimitPerAuthor)) ?? []
                    }
                }
                for await batch in group {
                    appendVideos(batch)
                }
            }
        }

        if AppConfig.useDemoDataset {
            appendVideos(await sampleGlobalPosts(limit: globalLimit))
        }
        return videos.filter { ReelsRankingEngine.isSparkEligible($0) || $0.hasVideo }
    }

    /// Country longform channel handles (R2 LongForm seed). Prefer *1 variants.
    private static let focusLongformChannelHandles: [(code: String, handles: [String])] = [
        ("US", ["stateside_stories1", "stateside_stories"]),
        ("DE", ["doku_deutschland1", "doku_deutschland"]),
        ("EG", ["egypt_docs1", "egypt_docs"]),
        ("AL", ["dokumentar_al1", "dokumentar_al"]),
    ]

    /// Cached channel owner UUIDs (handle → userID) so Hubs never re-resolves usernames every open.
    private var hubOwnerIDByHandle: [String: String] = [:]

    /// In-process Hubs catalog — survives tab switches without disk/network.
    private(set) var hubsSessionCatalog: [CountryPost] = []

    /// Drop cached LongForm (App Review seed/hubs kill switch / empty API).
    func clearHubsSessionCatalog() {
        hubsSessionCatalog = []
    }
    private var hubsSessionLoadedAt: Date?

    /// Large Sparks catalog for the four focus countries (session cache).
    /// Avoids re-fetching thousands of rows every swipe while still rotating novelty.
    private var sparksSessionCatalog: [CountryPost] = []
    private var sparksSessionLoadedAt: Date?

    /// App Review thin lock — wipe Sparks/Hubs discovery so GraphQL cannot refill Home/Sparks.
    func clearDiscoveryCatalogForReviewThin() {
        sparksSessionCatalog = []
        sparksSessionLoadedAt = nil
        hubsSessionCatalog = []
        hubsSessionLoadedAt = nil
        homeFeedSparkOrder = []
        homeFeedSparkOffset = 0
        homeSparksSurfaceCursor = nil
        resetHomeFeedSparkPager()
    }

    func rememberHubsSessionCatalog(_ posts: [CountryPost]) {
        guard !posts.isEmpty else { return }
        hubsSessionCatalog = posts
        hubsSessionLoadedAt = Date()
    }

    /// True when session memory is good enough for an instant Hubs re-open.
    func hubsSessionIsWarm(minLongForm: Int = 8) -> Bool {
        hubsSessionCatalog.filter { !$0.isReel }.count >= minLongForm
    }

    private func resolveHubOwnerID(handles: [String]) async -> String? {
        for handle in handles {
            let key = handle.lowercased()
            if let cached = hubOwnerIDByHandle[key], !cached.isEmpty {
                return cached
            }
        }
        for handle in handles {
            let key = handle.lowercased()
            if let profile = try? await ProfileService.shared.profileByUsername(handle),
               !profile.userID.isEmpty {
                hubOwnerIDByHandle[key] = profile.userID
                // Alias sibling handles to the same owner so next open is free.
                for h in handles {
                    hubOwnerIDByHandle[h.lowercased()] = profile.userID
                }
                return profile.userID
            }
        }
        return nil
    }

    /// Resolve all focus longform channel owner UUIDs (cached).
    func focusHubOwnerIDs() async -> [String] {
        var ids: [String] = []
        var seen = Set<String>()
        for entry in Self.focusLongformChannelHandles {
            if let ownerID = await resolveHubOwnerID(handles: entry.handles),
               seen.insert(ownerID).inserted {
                ids.append(ownerID)
            }
        }
        return ids
    }

    /// True for R2 longform media paths (matterya-sparks / longform/).
    private static func isR2LongformMedia(_ post: CountryPost) -> Bool {
        let media = (post.mediaURL ?? post.playableVideoURL?.absoluteString ?? "").lowercased()
        guard !media.isEmpty else { return false }
        return media.contains("longform/")
            || media.contains("/longform")
            || media.contains("r2:matterya-sparks")
            || media.contains("matterya-sparks")
    }

    /// R2 long-form **and** Sparks from the official country channels — **every** upload.
    /// - Parameters:
    ///   - limitPerAuthor: posts per channel owner (server allows up to 500).
    ///   - includeSparks: when true, keep reels for the Hubs Sparks rail.
    ///   - topUpRecent: multi-page recent scan for extra hub / R2 longform.
    func fetchFocusMarketHubCatalog(
        limitPerAuthor: Int = 500,
        includeSparks: Bool = true,
        topUpRecent: Bool = true
    ) async -> [CountryPost] {
        if topUpRecent {
            await prepareFeedContext()
        }
        // Pull the full channel catalog (API cap ~500 per author).
        let per = min(max(limitPerAuthor, 100), 500)
        var combined: [CountryPost] = []

        await withTaskGroup(of: [CountryPost].self) { group in
            for entry in Self.focusLongformChannelHandles {
                group.addTask {
                    guard let ownerID = await self.resolveHubOwnerID(handles: entry.handles) else {
                        return []
                    }
                    // Entire channel upload list for this R2 owner.
                    let batch = (try? await self.listForAuthor(ownerID, limit: per)) ?? []
                    return batch.filter { post in
                        guard post.hasVideo, !post.isStory else { return false }
                        if post.isReel {
                            return includeSparks
                        }
                        // Keep every long-form video from these channels (all R2 longform).
                        return true
                    }
                }
            }
            for await batch in group {
                combined.append(contentsOf: batch)
            }
        }

        if topUpRecent {
            var before: String? = nil
            var seen = Set(combined.map(\.id))
            // Bounded scan — 12×100 recent pages froze Hubs open on MainActor.
            for _ in 0..<3 {
                let recent = await fetchRecentPosts(limit: 60, before: before)
                if recent.isEmpty { break }
                for post in recent {
                    guard seen.insert(post.id).inserted else { continue }
                    guard post.hasVideo, !post.isStory else { continue }
                    if post.isReel {
                        guard includeSparks else { continue }
                        if PlayPlatformBridge.belongsInHubsCatalog(post)
                            || PlayPlatformBridge.isHubChannelUpload(post) {
                            combined.append(post)
                        }
                        continue
                    }
                    // Long-form: channel upload, hub catalog, or R2 longform path.
                    if PlayPlatformBridge.isHubOriginShare(post)
                        || PlayPlatformBridge.isHubChannelUpload(post)
                        || PlayPlatformBridge.belongsInHubsCatalog(post)
                        || Self.isR2LongformMedia(post) {
                        combined.append(post)
                    }
                }
                before = recent.last?.createdAt
                if recent.count < 40 { break }
            }
        }

        var dedup = Set<String>()
        return combined.filter { dedup.insert($0.id).inserted }
    }

    /// Long-form only (For you list) — every R2 longform we can reach.
    func fetchFocusMarketHubLongform(
        limitPerCountry: Int = 500,
        topUpRecent: Bool = true
    ) async -> [CountryPost] {
        let all = await fetchFocusMarketHubCatalog(
            limitPerAuthor: limitPerCountry,
            includeSparks: false,
            topUpRecent: topUpRecent
        )
        return all.filter { !$0.isReel }
    }

    /// Sparks from the same R2 country channels (not feed re-shares).
    func fetchFocusMarketHubSparks(limitPerAuthor: Int = 500) async -> [CountryPost] {
        let all = await fetchFocusMarketHubCatalog(
            limitPerAuthor: limitPerAuthor,
            includeSparks: true,
            topUpRecent: false
        )
        return all.filter { $0.isReel && ReelsRankingEngine.isSparkEligible($0) }
    }

    func loadLivingVideos(
        followingLimitPerAuthor: Int = 10,
        globalLimit: Int = 40,
        forceRefresh: Bool = false,
        /// Fast first paint: smaller per-channel pull, no recent top-up.
        fast: Bool = false
    ) async -> [CountryPost] {
        if !forceRefresh {
            let sessionLong = hubsSessionCatalog.filter { !$0.isReel }
            // Fast path may reuse a warm session; full path only if already large.
            // Full path only reuses session when it already looks complete (hundreds of longform).
            let enough = fast ? sessionLong.count >= 8 : sessionLong.count >= 200
            if enough {
                return sessionLong.filter { !$0.isReel && $0.hasVideo }
            }
            if fast, let cached = ContentCache.shared.posts(for: .livingVideos) {
                let filtered = cached.filter { !$0.isReel && $0.hasVideo }
                if filtered.count >= 6 { return filtered }
            }
        }

        var videos = await fetchFocusMarketHubLongform(
            // Fast: first screen only. Full: every longform per channel (up to API 500).
            limitPerCountry: fast ? min(32, max(20, globalLimit)) : 500,
            topUpRecent: !fast
        )
        if !fast {
            let own = await fetchOwnPosts(limit: max(globalLimit, 40))
            for post in own where post.hasVideo && !post.isReel && !post.isStory
                && PlayPlatformBridge.isHubChannelUpload(post) {
                if !videos.contains(where: { $0.id == post.id }) {
                    videos.append(post)
                }
            }
        }
        videos = videos.filter { !$0.isReel && !$0.isStory }
            .excludingArchiveContent()

        if !videos.isEmpty {
            ContentCache.shared.setPosts(Array(videos.prefix(ContentCache.maxCachedPosts)), for: .livingVideos)
            // Merge into session without dropping existing sparks.
            var merged = hubsSessionCatalog.filter(\.isReel) + videos
            var seen = Set<String>()
            merged = merged.filter { seen.insert($0.id).inserted }
            rememberHubsSessionCatalog(merged)
        } else if forceRefresh {
            ContentCache.shared.invalidate(.livingVideos)
        }
        #if DEBUG
        print("[Hubs] loadLivingVideos longForm=\(videos.count) fast=\(fast) force=\(forceRefresh)")
        #endif
        return videos
    }

    /// Unified Matterya Hubs catalog: R2 channel longform + channel Sparks (+ Archive if enabled).
    /// - Parameter fast: first paint — longform only; full loads **all** channel sparks + videos.
    func loadPlayCatalog(
        followingLimitPerAuthor: Int = 10,
        globalLimit: Int = 40,
        forceRefresh: Bool = false,
        viewerCountry: String? = nil,
        followingIDs: Set<String> = [],
        fast: Bool = false
    ) async -> [CountryPost] {
        let sessionLong = hubsSessionCatalog.filter { !$0.isReel }.count
        let sessionSparks = hubsSessionCatalog.filter(\.isReel).count

        // Session only short-circuits FAST paint or a useful FULL catalog.
        if !forceRefresh {
            if fast, sessionLong >= 8 {
                #if DEBUG
                print("[Hubs] loadPlayCatalog SESSION fast hit long=\(sessionLong)")
                #endif
                return hubsSessionCatalog
            }
            // Only short-circuit full load when session is already deep (endless For you).
            if !fast, sessionLong >= 400 {
                #if DEBUG
                print("[Hubs] loadPlayCatalog SESSION full hit long=\(sessionLong) sparks=\(sessionSparks)")
                #endif
                return hubsSessionCatalog
            }
        }

        if fast {
            let longForm = await loadLivingVideos(
                followingLimitPerAuthor: followingLimitPerAuthor,
                globalLimit: min(globalLimit, 36),
                forceRefresh: forceRefresh,
                fast: true
            )
            var merged = longForm
            var seen = Set(merged.map(\.id))
            for post in hubsSessionCatalog.filter(\.isReel).prefix(12) where seen.insert(post.id).inserted {
                merged.append(post)
            }
            if !merged.isEmpty {
                ContentCache.shared.setPosts(Array(merged.prefix(ContentCache.maxCachedPosts)), for: .livingVideos)
                rememberHubsSessionCatalog(merged)
            }
            #if DEBUG
            print("[Hubs] loadPlayCatalog FAST longForm=\(longForm.count)")
            #endif
            return merged
        }

        // FULL: modest per-channel sample for slug shelves (YouTube-light, not a dump).
        // Pull-to-refresh goes a bit deeper; idle warm stays small.
        let perAuthor = forceRefresh ? 80 : 40
        async let channelCatalogTask = fetchFocusMarketHubCatalog(
            limitPerAuthor: perAuthor,
            includeSparks: true,
            topUpRecent: forceRefresh
        )
        async let feedSparksTask = loadReelsFeed(
            followingLimitPerAuthor: followingLimitPerAuthor,
            globalLimit: min(max(globalLimit, 24), 48),
            viewerCountry: viewerCountry,
            followingIDs: followingIDs
        )
        async let ownTask = fetchOwnPosts(limit: forceRefresh ? 40 : 16)

        let channelCatalog = await channelCatalogTask
        let feedSparks = (await feedSparksTask).filter {
            $0.isReel
                && (PlayPlatformBridge.belongsInHubsCatalog($0)
                    || PlayPlatformBridge.isHubChannelUpload($0)
                    || ReelsRankingEngine.isSparkEligible($0))
        }
        let own = await ownTask

        // Archive / seed catalog — full long-form corpus for endless For you (not 10/slug).
        let seedAll: [CountryPost]
        if AppConfig.archiveContentEnabled {
            let all = await HubVideoSeedService.shared.allVideos()
            // Keep a modest spark sample; every long-form goes into the pool.
            let sparks = all.filter(\.isReel).prefix(80)
            let longForm = all.filter { !$0.isReel }
            seedAll = longForm + sparks
        } else {
            seedAll = []
        }

        var merged: [CountryPost] = []
        var seen = Set<String>()
        for post in channelCatalog + feedSparks + own + seedAll where seen.insert(post.id).inserted {
            guard post.hasVideo || post.playableVideoURL != nil else { continue }
            if post.isStory { continue }
            if post.isReel {
                guard ReelsRankingEngine.isSparkEligible(post)
                    || PlayPlatformBridge.belongsInHubsCatalog(post)
                    || PlayPlatformBridge.isHubChannelUpload(post) else { continue }
            }
            merged.append(post)
        }
        if !AppConfig.archiveContentEnabled {
            merged = merged.excludingArchiveContent()
        }

        #if DEBUG
        let lf = merged.filter { !$0.isReel }.count
        let sp = merged.filter(\.isReel).count
        print("[Hubs] loadPlayCatalog FULL longForm=\(lf) sparks=\(sp) total=\(merged.count) channel=\(channelCatalog.count)")
        #endif
        if !merged.isEmpty {
            // Disk stays capped; session holds the full catalog for this launch.
            ContentCache.shared.setPosts(Array(merged.prefix(ContentCache.maxCachedPosts)), for: .livingVideos)
            rememberHubsSessionCatalog(merged)
        } else if forceRefresh {
            ContentCache.shared.invalidate(.livingVideos)
        }
        return merged
    }

    /// Lighter field set for typeahead — no nested shared_post tree.
    private let searchPostFields = """
    id title body media_type media_url thumb_url shared_post_id hub_slug
    visibility like_count comment_count liked_by_me
    created_at updated_at author_id country_name country_code city_name
    author { user_id display_name username avatar_url country_name country_code is_verified }
    """

    func searchPosts(_ query: String, limit: Int = 60, offset: Int = 0) async throws -> [CountryPost] {
        struct Response: Decodable { let searchPosts: [GraphQLPost] }
        let capped = min(max(limit, 1), 100)
        let start = max(0, min(offset, 400))
        let gqlQuery = """
        query SearchPosts($query: String!, $limit: Int, $offset: Int) {
          searchPosts(query: $query, limit: $limit, offset: $offset) { \(searchPostFields) }
        }
        """
        let real: [CountryPost]
        do {
            let result: Response = try await gql.authenticatedRequest(
                query: gqlQuery,
                variables: ["query": query, "limit": capped, "offset": start]
            )
            real = result.searchPosts.map(\.toModel)
        } catch { real = [] }

        if AppConfig.useDemoDataset {
            let demoPosts = await demo.searchPosts(query, limit: capped + start)
            let merged = mergePosts(real: real, demo: demoPosts, limit: capped + start)
            // Search includes Sparks + posts + videos (Home feed still uses excludingSparks elsewhere).
            return Array(
                MatteryaSearchEngine.rankContent(merged, query: query, limit: capped + start)
                    .excludingMoments()
                    .dropFirst(start)
                    .prefix(capped)
            )
        }
        // Server hybrid/lexical order is the source of truth — do not re-rank (breaks Load more).
        return real.excludingMoments()
    }

    func getPostByID(_ postID: String) async throws -> CountryPost? {
        if AppConfig.useDemoDataset, let demoPost = await demo.getPostByID(postID) { return demoPost }
        struct Response: Decodable { let postById: GraphQLPost? }
        let query = "query($postId: ID!) { postById(post_id: $postId) { \(postFields) } }"
        let result: Response = try await gql.authenticatedRequest(query: query, variables: ["postId": postID])
        return result.postById?.toModel
    }

    /// Whether likes/comments must stay on-device (seed/hub/missing server rows).
    func shouldEngageLocally(postID: String) async -> Bool {
        if HubEngagementStore.usesLocalEngagement(postID: postID) { return true }
        if let cached = cachedPost(id: postID) {
            if cached.isHubSeedVideo { return true }
            let author = cached.authorID.lowercased()
            if author.hasPrefix("hub_") || author.hasPrefix("hub_spark_") { return true }
            if let url = cached.mediaURL?.lowercased(), url.contains("archive.org") { return true }
            if let url = cached.thumbURL?.lowercased(), url.contains("archive.org") { return true }
        }
        return false
    }

    /// Short-lived seeds from Search / deep links so PostDetail paints before network.
    private var detailSeedByID: [String: CountryPost] = [:]

    func seedDetailPost(_ post: CountryPost) {
        let id = post.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        detailSeedByID[id] = post
        if detailSeedByID.count > 64 {
            let drop = detailSeedByID.count - 48
            for key in detailSeedByID.keys.prefix(drop) {
                detailSeedByID.removeValue(forKey: key)
            }
        }
    }

    private func cachedPost(id: String) -> CountryPost? {
        let needle = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        if let seeded = detailSeedByID[needle] {
            return seeded
        }
        // Live feed / hubs / sparks first — ContentCache alone misses deep rows + thin poison.
        if let hit = HomeFeedStore.shared.posts.first(where: {
            $0.id == needle || $0.sharedPostID == needle
        }) {
            return hit
        }
        if let hit = hubsSessionCatalog.first(where: {
            $0.id == needle || $0.sharedPostID == needle
        }) {
            return hit
        }
        if let hit = sparksCatalogSnapshot().first(where: {
            $0.id == needle || $0.sharedPostID == needle
        }) {
            return hit
        }
        for key in [ContentCacheKey.livingVideos, .homeFeed, .savedPosts, .profilePosts] {
            if let match = ContentCache.shared.posts(for: key)?.first(where: {
                $0.id == needle || $0.sharedPostID == needle
            }) {
                return match
            }
        }
        return nil
    }

    /// Synchronous cache lookup for deep-links / Hubs open-by-id (no network).
    @MainActor
    func cachedPostForDetail(id: String) -> CountryPost? {
        cachedPost(id: id)
    }

    /// First paint for watch / feed expand — small page, no blocking origin resolve.
    /// `nonisolated` so default params / non-MainActor call sites can read the constant.
    nonisolated static let commentsFirstPageLimit = 48
    /// Background top-up after first paint (full threads still available via View all).
    nonisolated static let commentsBackgroundLimit = 400

    func listComments(_ postID: String, limit: Int = 2000) async throws -> [PostComment] {
        try await listComments(postID, limit: limit, resolveOrigin: true)
    }

    /// - Parameter resolveOrigin: when false, skip share→origin merge (fast first paint).
    func listComments(
        _ postID: String,
        limit: Int,
        resolveOrigin: Bool
    ) async throws -> [PostComment] {
        if AppConfig.useDemoDataset {
            if await demo.isDemoPostID(postID) {
                return await demo.listComments(postID, limit: limit)
            }
        }

        // Seed / Archive / hub local IDs — GraphQL has no rows; use on-device thread.
        // PostsService is @MainActor — call Hub store directly (no MainActor.run).
        if HubEngagementStore.usesLocalEngagement(postID: postID) {
            return HubEngagementStore.shared.listComments(postID, limit: limit)
        }

        // Resolve origin from cache / body markers first.
        var originID: String? = resolveOrigin ? Self.commentThreadOriginID(for: postID) : nil
        // Thin feed often strips stamps — one soft hydrate when origin still unknown.
        if resolveOrigin, originID == nil, !Self.isLocalOnlyPostID(postID) {
            if let rich = try? await getPostByID(postID) {
                HomeFeedStore.shared.applyLocalUpdate(rich)
                originID = Self.commentThreadOriginID(for: postID, post: rich)
            }
        }

        if let originID, originID != postID {
            // Local origin (ia_*) + remote share, or both remote.
            if HubEngagementStore.usesLocalEngagement(postID: originID) {
                let local = HubEngagementStore.shared.listComments(originID, limit: limit)
                let shareComments = (try? await fetchCommentsByPost(postID, limit: limit)) ?? []
                if local.isEmpty { return shareComments }
                if shareComments.isEmpty { return local }
                var seen = Set(local.map(\.id))
                var merged = local
                for c in shareComments where seen.insert(c.id).inserted {
                    merged.append(c)
                }
                return Array(merged.prefix(limit))
            }
            // Parallel: share thread + origin (R2) thread — was 2–3 sequential GraphQL calls.
            async let shareTask = fetchCommentsByPost(postID, limit: limit)
            async let originTask = fetchCommentsByPost(originID, limit: limit)
            let shareComments = (try? await shareTask) ?? []
            let originComments = (try? await originTask) ?? []
            if originComments.isEmpty { return shareComments }
            if shareComments.isEmpty { return originComments }
            if originComments.count >= shareComments.count {
                var seen = Set(originComments.map(\.id))
                var merged = originComments
                for c in shareComments where seen.insert(c.id).inserted {
                    merged.append(c)
                }
                return Array(merged.prefix(limit))
            }
            return shareComments
        }

        let remote = try await fetchCommentsByPost(postID, limit: limit)
        // Empty remote on borderline IDs: still surface local hub thread if any.
        if remote.isEmpty {
            let local = HubEngagementStore.shared.listComments(postID, limit: limit)
            if !local.isEmpty { return local }
        }
        return remote
    }

    /// Origin post id for comment threads (hub origin / spark share / shared_post_id) — cache only.
    static func commentThreadOriginID(for postID: String, post: CountryPost? = nil) -> String? {
        let resolved = post ?? PostsService.shared.cachedPost(id: postID)
        guard let resolved else { return nil }
        if let sid = HubOriginShareMarker.parseFields(from: resolved.body)?["sid"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !sid.isEmpty, sid != postID {
            return sid
        }
        if let sid = SparkShareMarker.originID(from: resolved.body),
           !sid.isEmpty, sid != postID {
            return sid
        }
        if let shared = resolved.sharedPostID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !shared.isEmpty, shared != postID {
            return shared
        }
        if let embedID = resolved.sharedPost?.id, embedID != postID {
            return embedID
        }
        return nil
    }

    private func fetchCommentsByPost(_ postID: String, limit: Int) async throws -> [PostComment] {
        struct Response: Decodable { let commentsByPost: [GraphQLComment] }
        let query = """
        query($post_id: ID!, $limit: Int) {
          commentsByPost(post_id: $post_id, limit: $limit) {
            id post_id parent_id author_id body like_count liked_by_me created_at updated_at
            author { user_id display_name username avatar_url country_name country_code is_verified }
          }
        }
        """
        let result: Response = try await gql.authenticatedRequest(
            query: query,
            variables: ["post_id": postID, "limit": limit]
        )
        return result.commentsByPost.map(\.toModel)
    }

    func addComment(_ postID: String, body: String, parentID: String? = nil) async throws -> PostComment {
        // Never `await` inside `||` / comma if — Swift treats RHS as non-async autoclosure.
        if AppConfig.useDemoDataset {
            if await demo.isDemoPostID(postID) {
                return await demo.addComment(postID, body: body, parentID: parentID)
            }
        }
        // Seed / hub / archive — persist on-device (GraphQL has no post row).
        var useLocal = HubEngagementStore.usesLocalEngagement(postID: postID)
        if !useLocal {
            useLocal = await shouldEngageLocally(postID: postID)
        }
        if useLocal {
            return localHubComment(postID: postID, body: body, parentID: parentID)
        }
        struct Response: Decodable { let addComment: GraphQLComment }
        let mutation = """
        mutation($post_id: ID!, $body: String!, $parent_id: ID) {
          addComment(post_id: $post_id, body: $body, parent_id: $parent_id) {
            id post_id parent_id author_id body like_count liked_by_me created_at updated_at
            author { user_id display_name username avatar_url country_name country_code is_verified }
          }
        }
        """
        var vars: [String: Any] = [
            "post_id": postID,
            "body": body,
        ]
        if let parentID, !parentID.isEmpty {
            vars["parent_id"] = parentID
        }
        do {
            let result: Response = try await gql.authenticatedRequest(query: mutation, variables: vars)
            return result.addComment.toModel
        } catch {
            // Missing server row → local thread so Hubs comments never fail silently.
            if await shouldEngageLocally(postID: postID) {
                return localHubComment(postID: postID, body: body, parentID: parentID)
            }
            throw error
        }
    }

    /// On-device comment for seed/hub posts (GraphQL has no row).
    private func localHubComment(postID: String, body: String, parentID: String?) -> PostComment {
        let profile = ContentCache.shared.cachedProfile()
        let author = profile.map {
            PostAuthor(
                userID: $0.userID,
                displayName: $0.displayName ?? "You",
                username: $0.username,
                avatarURL: $0.avatarURL,
                countryName: $0.countryName,
                countryCode: $0.countryCode,
                lastReadAt: nil
            )
        }
        return HubEngagementStore.shared.addComment(
            postID: postID,
            body: body,
            parentID: parentID,
            author: author
        )
    }

    func createReel(
        authorID: String,
        body: String,
        countryName: String,
        countryCode: String,
        cityName: String? = nil,
        videoFileURL: URL,
        mimeType: String = "video/mp4",
        fileExtension: String = "mp4",
        thumbnailImage: UIImage? = nil,
        hubSlug: String? = nil,
        madeForKids: Bool? = nil,
        hasPaidPromotion: Bool = false,
        alteredContent: Bool = false,
        durationSeconds: Double? = nil,
        onUploadProgress: (@Sendable (UploadProgress) -> Void)? = nil,
        onPublishing: (@Sendable () -> Void)? = nil
    ) async throws -> CountryPost {
        let upload = try await MediaService.shared.uploadPostMedia(
            fileURL: videoFileURL,
            fileExtension: fileExtension,
            mimeType: mimeType,
            onProgress: onUploadProgress
        )
        let thumbURL = try await uploadVideoThumbnail(
            from: videoFileURL,
            prefetchedImage: thumbnailImage
        )
        onPublishing?()
        let mediaURL = PostMediaPayload.encode(
            urls: [upload.publicURL],
            types: ["video"],
            reel: true,
            durationSeconds: durationSeconds
        )
        // Explicit spark marker so isReel stays true even if media JSON is stripped.
        // Keep any HubChannelPostMarker already stamped by the caller (channel Sparks).
        let hasChannel = HubChannelPostMarker.isMarked(body)
        let strippedChannel = HubChannelPostMarker.strip(body)
        let cleaned = strippedChannel
            .replacingOccurrences(of: "__spark__|", with: "")
            .replacingOccurrences(of: "__reel__|", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var bodyOut = "__spark__|\(cleaned.isEmpty ? "Spark" : cleaned)"
        if hasChannel {
            bodyOut = HubChannelPostMarker.markBody(bodyOut)
        }
        let created = try await createPost(
            authorID: authorID,
            body: bodyOut,
            countryName: countryName,
            countryCode: countryCode,
            cityName: cityName,
            // Prefer reel type so profile/API filters never drop Sparks as plain video.
            mediaType: "reel",
            mediaURL: mediaURL,
            thumbURL: thumbURL,
            hubSlug: hubSlug,
            madeForKids: madeForKids,
            hasPaidPromotion: hasPaidPromotion,
            alteredContent: alteredContent
        )
        // Profile grid + home feed must see the new Spark immediately.
        ContentCache.shared.invalidate(.profilePosts)
        if var cached = ContentCache.shared.posts(for: .homeFeed) {
            cached.removeAll { $0.id == created.id }
            cached.insert(created, at: 0)
            ContentCache.shared.setPosts(Array(cached.prefix(ContentCache.maxCachedPosts)), for: .homeFeed)
        }
        NotificationCenter.default.post(
            name: .userPostsDidChange,
            object: nil,
            userInfo: ["post": created]
        )
        return created
    }

    /// Long-form video for the **home feed** (default). Not shown as a Hubs channel item.
    func createFeedVideo(
        authorID: String,
        body: String,
        countryName: String,
        countryCode: String,
        cityName: String? = nil,
        title: String? = nil,
        videoFileURL: URL,
        mimeType: String = "video/mp4",
        fileExtension: String = "mp4",
        thumbnailImage: UIImage? = nil,
        madeForKids: Bool? = nil,
        hasPaidPromotion: Bool = false,
        alteredContent: Bool = false,
        onUploadProgress: (@Sendable (UploadProgress) -> Void)? = nil,
        onPublishing: (@Sendable () -> Void)? = nil
    ) async throws -> CountryPost {
        try await createLongFormVideo(
            authorID: authorID,
            body: body,
            countryName: countryName,
            countryCode: countryCode,
            cityName: cityName,
            title: title,
            videoFileURL: videoFileURL,
            mimeType: mimeType,
            fileExtension: fileExtension,
            thumbnailImage: thumbnailImage,
            publishToHubChannel: false,
            madeForKids: madeForKids,
            hasPaidPromotion: hasPaidPromotion,
            alteredContent: alteredContent,
            onUploadProgress: onUploadProgress,
            onPublishing: onPublishing
        )
    }

    /// Long-form video for the user’s **Hubs channel** (marked for Hubs shelves + simple feed card).
    func createLivingVideo(
        authorID: String,
        body: String,
        countryName: String,
        countryCode: String,
        cityName: String? = nil,
        title: String? = nil,
        videoFileURL: URL,
        mimeType: String = "video/mp4",
        fileExtension: String = "mp4",
        thumbnailImage: UIImage? = nil,
        publishToHubChannel: Bool = true,
        hubSlug: String? = nil,
        madeForKids: Bool? = nil,
        hasPaidPromotion: Bool = false,
        alteredContent: Bool = false,
        onUploadProgress: (@Sendable (UploadProgress) -> Void)? = nil,
        onPublishing: (@Sendable () -> Void)? = nil
    ) async throws -> CountryPost {
        try await createLongFormVideo(
            authorID: authorID,
            body: body,
            countryName: countryName,
            countryCode: countryCode,
            cityName: cityName,
            title: title,
            videoFileURL: videoFileURL,
            mimeType: mimeType,
            fileExtension: fileExtension,
            thumbnailImage: thumbnailImage,
            publishToHubChannel: publishToHubChannel,
            hubSlug: hubSlug,
            madeForKids: madeForKids,
            hasPaidPromotion: hasPaidPromotion,
            alteredContent: alteredContent,
            onUploadProgress: onUploadProgress,
            onPublishing: onPublishing
        )
    }

    private func createLongFormVideo(
        authorID: String,
        body: String,
        countryName: String,
        countryCode: String,
        cityName: String?,
        title: String?,
        videoFileURL: URL,
        mimeType: String,
        fileExtension: String,
        thumbnailImage: UIImage?,
        publishToHubChannel: Bool,
        hubSlug: String? = nil,
        madeForKids: Bool? = nil,
        hasPaidPromotion: Bool = false,
        alteredContent: Bool = false,
        onUploadProgress: (@Sendable (UploadProgress) -> Void)?,
        onPublishing: (@Sendable () -> Void)?
    ) async throws -> CountryPost {
        let upload = try await MediaService.shared.uploadPostMedia(
            fileURL: videoFileURL,
            fileExtension: fileExtension,
            mimeType: mimeType,
            onProgress: onUploadProgress
        )
        let thumbURL = try await uploadVideoThumbnail(
            from: videoFileURL,
            prefetchedImage: thumbnailImage
        )
        onPublishing?()
        let mediaURL = PostMediaPayload.encode(
            urls: [upload.publicURL],
            types: ["video"],
            reel: false
        )
        let bodyOut = publishToHubChannel ? HubChannelPostMarker.markBody(body) : body
        return try await createPost(
            authorID: authorID,
            body: bodyOut,
            countryName: countryName,
            countryCode: countryCode,
            cityName: cityName,
            title: title,
            mediaType: "video",
            mediaURL: mediaURL,
            thumbURL: thumbURL,
            hubSlug: publishToHubChannel ? hubSlug : nil,
            madeForKids: madeForKids,
            hasPaidPromotion: hasPaidPromotion,
            alteredContent: alteredContent
        )
    }

    func createStory(
        authorID: String,
        body: String,
        countryName: String,
        countryCode: String,
        cityName: String? = nil,
        mediaData: Data? = nil,
        mediaFileURL: URL? = nil,
        mimeType: String,
        fileExtension: String,
        onUploadProgress: (@Sendable (UploadProgress) -> Void)? = nil,
        onPublishing: (@Sendable () -> Void)? = nil
    ) async throws -> CountryPost {
        let upload: (path: String, publicURL: String)
        if let mediaFileURL {
            upload = try await MediaService.shared.uploadPostMedia(
                fileURL: mediaFileURL,
                fileExtension: fileExtension,
                mimeType: mimeType,
                onProgress: onUploadProgress
            )
        } else if let mediaData {
            upload = try await MediaService.shared.uploadPostMedia(
                data: mediaData,
                fileExtension: fileExtension,
                mimeType: mimeType
            )
        } else {
            throw MediaError.uploadFailed("Missing story media.")
        }
        onPublishing?()
        let expiresAt = Date().addingTimeInterval(86_400)
        let storyBody = PostStoryMarker.buildBody(caption: body, expiresAt: expiresAt)
        return try await createPost(
            authorID: authorID,
            body: storyBody,
            countryName: countryName,
            countryCode: countryCode,
            cityName: cityName,
            visibility: .country,
            mediaType: "story",
            mediaURL: upload.publicURL
        )
    }

    func loadActiveStoryGroups(
        countryCode: String?,
        followingIDs: Set<String>,
        viewedStoryIDs: Set<String>,
        currentUserID: String?
    ) async -> [StoryGroup] {
        var pool: [CountryPost] = []
        var seen = Set<String>()

        func append(_ batch: [CountryPost]) {
            for post in batch where post.isStory && post.isStoryActive && !seen.contains(post.id) {
                pool.append(post)
                seen.insert(post.id)
            }
        }

        if let countryCode {
            append((try? await listByCountry(countryCode, limit: 80)) ?? [])
        }

        if !followingIDs.isEmpty {
            await withTaskGroup(of: [CountryPost].self) { group in
                for authorID in followingIDs {
                    group.addTask { (try? await self.listForAuthor(authorID, limit: 20)) ?? [] }
                }
                for await batch in group { append(batch) }
            }
        }

        if let currentUserID {
            append((try? await listForAuthor(currentUserID, limit: 20)) ?? [])
        }

        let grouped = Dictionary(grouping: pool, by: \.authorID)
        return grouped.map { authorID, stories in
            let sorted = stories.sorted { ($0.createdDate ?? .distantPast) > ($1.createdDate ?? .distantPast) }
            let author = sorted.first?.author
            let hasUnviewed = sorted.contains { !viewedStoryIDs.contains($0.id) }
            return StoryGroup(authorID: authorID, author: author, stories: sorted, hasUnviewed: hasUnviewed)
        }
        .sorted { lhs, rhs in
            if lhs.authorID == currentUserID { return true }
            if rhs.authorID == currentUserID { return false }
            if lhs.hasUnviewed != rhs.hasUnviewed { return lhs.hasUnviewed }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    func sharePostToCountryFeed(
        post: CountryPost,
        countryName: String,
        countryCode: String,
        cityName: String? = nil,
        caption: String? = nil
    ) async throws -> CountryPost {
        guard !post.isStory else {
            throw PostsServiceError.momentCannotBeSharedAsPost
        }
        if let shared = post.sharedPost, shared.asCountryPost.isStory {
            throw PostsServiceError.momentCannotBeSharedAsPost
        }
        let originalID = post.sharedPostID ?? post.id
        let captionBody = (caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        struct Response: Decodable { let createPost: GraphQLPost }

        // Server posts (UUID) → normal share pointer (except Sparks — always self-contained card).
        // Hubs catalog / Archive seeds are client-only ids (ia_*, hub_*, …) → stamp media.
        let isServerPost = UUID(uuidString: originalID) != nil
        let isHubCatalog = PlayPlatformBridge.isHubCatalogContent(post) || post.isHubSeedVideo
        // Sparks: original reel, spark-share re-post, or embedded spark — never hub long-form.
        let isSpark = post.isReel
            || PlayPlatformBridge.isReelVideo(post)
            || post.isSparkFeedShare
            || SparkShareMarker.isMarked(post.body)
            || (post.sharedPost?.asCountryPost.isReel == true)
            || (post.sharedPost.map { PlayPlatformBridge.isReelVideo($0.asCountryPost) } == true)
        // Hub long-form only when this is clearly not a Spark.
        let isHubLongFormShare = isHubCatalog && !isSpark

        // Stamp media when: non-UUID id, hub catalog, or any Spark share.
        // Sparks always get media + SparkShareMarker so the feed shows SparkFeedCard.
        // NEVER stamp __spark__ on a share (that put re-shares into Sparks-for-you rail).
        let shouldStampMedia = !isServerPost || isHubCatalog || isSpark

        var input: [String: Any] = [
            "country_name": countryName,
            "country_code": countryCode.uppercased(),
            // Everything posts to the main feed only (not country-scoped feeds).
            "visibility": "public",
        ]
        if let cityName { input["city_name"] = cityName }

        if shouldStampMedia {
            // Self-contained Hubs / Sparks share (media lives on this post).
            var mediaURL = post.mediaURL
                ?? post.playableVideoURL?.absoluteString
            var thumb = post.thumbURL
                ?? post.posterImageURL?.absoluteString

            // Order matters: Sparks before hub long-form so Archive Sparks stay Spark cards.
            if isSpark {
                // Feed re-share of a Spark: media + spark-share marker (NOT __spark__).
                // Feed shows SparkFeedCard; tap → infinite Sparks player.
                // Share post itself is NOT isReel (stays out of Sparks-for-you rail).
                let originForStamp: CountryPost = {
                    if let embed = post.sharedPost?.asCountryPost,
                       embed.isReel || embed.playableVideoURL != nil {
                        return embed
                    }
                    return post
                }()
                input["body"] = SparkShareMarker.markBody(caption: captionBody, origin: originForStamp)
                input["media_type"] = "video"
                mediaURL = originForStamp.mediaURL
                    ?? originForStamp.playableVideoURL?.absoluteString
                    ?? mediaURL
                thumb = originForStamp.thumbURL
                    ?? originForStamp.posterImageURL?.absoluteString
                    ?? thumb
            } else if isHubLongFormShare || isHubCatalog {
                // Feed share of a Hubs video — stamp catalog/original channel (never the sharer).
                // NEVER use HubChannelPostMarker (that would pretend the sharer owns a Hubs channel).
                let origin = await PlayPlatformBridge.resolveHubWatchPresentation(for: post)
                input["body"] = HubOriginShareMarker.markBody(caption: captionBody, origin: origin)
                input["media_type"] = "video"
                if let title = origin.displayHeadline ?? origin.displayTitle ?? post.displayHeadline ?? post.displayTitle,
                   !title.isEmpty {
                    input["title"] = title
                }
                mediaURL = origin.mediaURL ?? origin.playableVideoURL?.absoluteString ?? mediaURL
                thumb = origin.thumbURL ?? origin.posterImageURL?.absoluteString ?? thumb
            } else {
                // Plain long-form video share (not Hubs) — self-contained media, no channel claim.
                input["body"] = captionBody
                input["media_type"] = "video"
                if let title = post.displayHeadline ?? post.displayTitle, !title.isEmpty {
                    input["title"] = title
                }
            }
            if let mediaURL, !mediaURL.isEmpty {
                input["media_url"] = mediaURL
            } else {
                // Cannot stamp without playable media — fall back to pointer if UUID.
                if isServerPost {
                    input["body"] = isSpark
                        ? SparkShareMarker.markBody(caption: captionBody, origin: post)
                        : captionBody
                    input["media_type"] = "none"
                    input["shared_post_id"] = originalID
                    input["visibility"] = "public"
                } else {
                    throw PostsServiceError.shareFailed("This video has no playable media to share.")
                }
            }
            if let thumb, !thumb.isEmpty {
                input["thumb_url"] = thumb
            }
        } else {
            // UUID pointer share (non-spark) — embed original on the feed card.
            input["body"] = captionBody
            input["media_type"] = "none"
            input["shared_post_id"] = originalID
            input["visibility"] = "public"
        }

        let mutation = "mutation($input: CreatePostInput!) { createPost(input: $input) { \(postFields) } }"
        do {
            let result: Response = try await gql.authenticatedRequest(
                query: mutation,
                variables: ["input": input]
            )
            let created = result.createPost.toModel
            ContentCache.shared.invalidateAllFeeds()
            return created
        } catch {
            // UUID pointer share failed (missing row) → retry as self-contained stamp.
            if isServerPost,
               !shouldStampMedia,
               let mediaURL = post.mediaURL ?? post.playableVideoURL?.absoluteString,
               !mediaURL.isEmpty
            {
                var retry = input
                retry.removeValue(forKey: "shared_post_id")
                retry["visibility"] = "public"
                retry["media_type"] = "video"
                retry["media_url"] = mediaURL
                if let thumb = post.thumbURL ?? post.posterImageURL?.absoluteString {
                    retry["thumb_url"] = thumb
                }
                // Same priority: spark card → hub origin → plain.
                if isSpark {
                    // NEVER __spark__ on a share — that flooded Sparks-for-you with re-posts.
                    retry["body"] = SparkShareMarker.markBody(caption: captionBody, origin: post)
                } else if isHubLongFormShare || isHubCatalog {
                    let origin = await PlayPlatformBridge.resolveHubWatchPresentation(for: post)
                    retry["body"] = HubOriginShareMarker.markBody(caption: captionBody, origin: origin)
                    if let title = origin.displayHeadline ?? origin.displayTitle ?? post.displayHeadline,
                       !title.isEmpty {
                        retry["title"] = title
                    }
                } else {
                    retry["body"] = captionBody
                    if let title = post.displayHeadline ?? post.displayTitle, !title.isEmpty {
                        retry["title"] = title
                    }
                }
                let result: Response = try await gql.authenticatedRequest(
                    query: mutation,
                    variables: ["input": retry]
                )
                let created = result.createPost.toModel
                ContentCache.shared.invalidateAllFeeds()
                return created
            }
            throw error
        }
    }

    func createPost(
        authorID: String,
        body: String,
        countryName: String,
        countryCode: String,
        cityName: String? = nil,
        title: String? = nil,
        visibility: PostVisibility = .public,
        mediaType: String? = nil,
        mediaURL: String? = nil,
        thumbURL: String? = nil,
        sharedPostID: String? = nil,
        hubSlug: String? = nil,
        madeForKids: Bool? = nil,
        hasPaidPromotion: Bool = false,
        alteredContent: Bool = false
    ) async throws -> CountryPost {
        struct Response: Decodable { let createPost: GraphQLPost }
        let normalizedMediaType = (mediaType ?? "").lowercased()
        // Main feed only: all non-story posts are public (never country-scoped feeds).
        let resolvedVisibility: PostVisibility
        if normalizedMediaType == "story" || body.contains("__story__|") {
            resolvedVisibility = .country
        } else {
            resolvedVisibility = .public
        }
        var input: [String: Any] = [
            "body": body,
            "country_name": countryName,
            "country_code": countryCode.uppercased(),
            "visibility": resolvedVisibility.rawValue
        ]
        if let title { input["title"] = title }
        if let cityName { input["city_name"] = cityName }
        if let mediaType { input["media_type"] = mediaType }
        if let mediaURL { input["media_url"] = mediaURL }
        if let thumbURL { input["thumb_url"] = thumbURL }
        if let sharedPostID { input["shared_post_id"] = sharedPostID }
        if let hubSlug {
            let slug = hubSlug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !slug.isEmpty { input["hub_slug"] = slug }
        }
        if let madeForKids { input["made_for_kids"] = madeForKids }
        if hasPaidPromotion { input["has_paid_promotion"] = true }
        if alteredContent { input["altered_content"] = true }

        // Prefer hub_slug in the selection set; older APIs without the field still create the post.
        let mutationWithSlug = "mutation($input: CreatePostInput!) { createPost(input: $input) { \(postFields) } }"
        let mutationPlain = "mutation($input: CreatePostInput!) { createPost(input: $input) { \(postFields.replacingOccurrences(of: " hub_slug", with: "")) } }"
        let created: CountryPost
        do {
            let result: Response = try await gql.authenticatedRequest(
                query: mutationWithSlug,
                variables: ["input": input]
            )
            created = result.createPost.toModel
        } catch {
            // API not redeployed yet — retry without newer CreatePostInput fields.
            input.removeValue(forKey: "hub_slug")
            input.removeValue(forKey: "made_for_kids")
            input.removeValue(forKey: "has_paid_promotion")
            input.removeValue(forKey: "altered_content")
            let result: Response = try await gql.authenticatedRequest(
                query: mutationPlain,
                variables: ["input": input]
            )
            created = result.createPost.toModel
        }
        if !created.isStory {
            ContentCache.shared.invalidateAllFeeds()
        }
        return created
    }

    /// Like a post. Never throws — seed/hub stay local; GraphQL failures fall back locally.
    func likePost(_ postID: String, baseLikeCount: Int = 0) async throws {
        if await shouldEngageLocally(postID: postID) {
            HubEngagementStore.shared.like(postID, baseLikeCount: baseLikeCount)
            return
        }
        do {
            let mutation = "mutation($postId: ID!) { likePost(post_id: $postId) { id } }"
            let _: EmptyMutation = try await gql.authenticatedRequest(query: mutation, variables: ["postId": postID])
        } catch {
            HubEngagementStore.shared.like(postID, baseLikeCount: baseLikeCount)
        }
    }

    /// Unlike a post. Never throws — same local-first policy as `likePost`.
    func unlikePost(_ postID: String, baseLikeCount: Int = 0) async throws {
        if await shouldEngageLocally(postID: postID) {
            HubEngagementStore.shared.unlike(postID, baseLikeCount: baseLikeCount)
            return
        }
        do {
            let mutation = "mutation($postId: ID!) { unlikePost(post_id: $postId) { id } }"
            let _: EmptyMutation = try await gql.authenticatedRequest(query: mutation, variables: ["postId": postID])
        } catch {
            HubEngagementStore.shared.unlike(postID, baseLikeCount: baseLikeCount)
        }
    }

    func publishPostChange(_ post: CountryPost) {
        if var cached = ContentCache.shared.posts(for: .homeFeed),
           let index = cached.firstIndex(where: { $0.id == post.id }) {
            cached[index] = post
            ContentCache.shared.setPosts(cached, for: .homeFeed)
        }
        NotificationCenter.default.post(
            name: .userPostsDidChange,
            object: nil,
            userInfo: ["post": post]
        )
    }

    /// Who liked a post (identity surfaces only — not Masquerade / Hubs theater).
    /// Server pads short lists from seed accounts that already have profile photos.
    func listLikes(postID: String, limit: Int = 40, preferSeedPad: Bool = false) async throws -> [PostLike] {
        _ = preferSeedPad // same GraphQL path — pad happens server-side once deployed.
        struct Response: Decodable {
            let postLikes: [GraphQLPostLike]
        }
        struct GraphQLPostLike: Decodable {
            let userID: String
            let createdAt: String?
            let user: PostAuthor?

            enum CodingKeys: String, CodingKey {
                case userID = "user_id"
                case createdAt = "created_at"
                case user
            }
        }
        let query = """
        query PostLikes($postId: ID!, $limit: Int) {
          postLikes(post_id: $postId, limit: $limit) {
            user_id
            created_at
            user {
              user_id display_name username avatar_url country_name country_code is_verified
            }
          }
        }
        """
        let safeLimit = max(1, min(100, limit))
        let response: Response = try await gql.authenticatedRequest(
            query: query,
            variables: ["postId": postID, "limit": safeLimit]
        )
        return response.postLikes.map {
            PostLike(userID: $0.userID, createdAt: $0.createdAt, user: $0.user)
        }
    }

    /// Local fallback when API has not padded yet — reuse feed authors who already
    /// have a real avatar URL (never invent DiceBear faces).
    func seedLikersFromLocalFeed(postID: String, count: Int) -> [PostLike] {
        guard count > 0 else { return [] }
        let pool = ContentCache.shared.posts(for: .homeFeed) ?? []
        var seen = Set<String>([postID])
        var out: [PostLike] = []
        out.reserveCapacity(count)

        func consider(_ author: PostAuthor?) {
            guard out.count < count, let author else { return }
            let id = author.userID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { return }
            let avatar = (author.avatarURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !avatar.isEmpty,
                  !avatar.localizedCaseInsensitiveContains("dicebear") else { return }
            out.append(PostLike(userID: id, createdAt: nil, user: author))
        }

        // Deterministic shuffle by post id so the same card always shows the same faces.
        var h: UInt64 = 0xcbf29ce484222325
        for b in postID.utf8 {
            h ^= UInt64(b)
            h &*= 0x100000001b3
        }
        let ordered = pool.enumerated().sorted { a, b in
            let ha = a.offset &+ Int(h % 997)
            let hb = b.offset &+ Int((h >> 8) % 991)
            return ha < hb
        }.map(\.element)

        for post in ordered {
            consider(post.author)
            if out.count >= count { break }
        }
        return out
    }

    private static let localBookmarksOnlyKey = "posts.bookmarks.local_only"

    static var usesLocalBookmarksOnly: Bool {
        get { UserDefaults.standard.bool(forKey: localBookmarksOnlyKey) }
        set { UserDefaults.standard.set(newValue, forKey: localBookmarksOnlyKey) }
    }

    static func isUnsupportedBookmarkError(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("savepost")
            || message.contains("unsavepost")
            || message.contains("savedposts")
            || message.contains("saved_by_me")
            || message.contains("post_bookmarks")
            || message.contains("internal server error")
            || message.contains("internal_server_error")
            || message.contains("cannot query field")
            || message.contains("graphql_validation_failed")
    }

    func savedPosts(limit: Int = 80) async throws -> [CountryPost] {
        struct Response: Decodable { let savedPosts: [GraphQLPost] }
        let query = """
        query SavedPosts($limit: Int) {
          savedPosts(limit: $limit) { \(postFieldsWithBookmarks) }
        }
        """
        let result: Response = try await gql.authenticatedRequest(query: query, variables: ["limit": limit])
        Self.usesLocalBookmarksOnly = false
        return result.savedPosts.map(\.toModel)
    }

    func savePost(_ postID: String) async throws -> CountryPost {
        struct Response: Decodable { let savePost: GraphQLPost }
        let mutation = """
        mutation($postId: ID!) {
          savePost(post_id: $postId) { \(postFieldsWithBookmarks) }
        }
        """
        let result: Response = try await gql.authenticatedRequest(query: mutation, variables: ["postId": postID])
        Self.usesLocalBookmarksOnly = false
        return result.savePost.toModel
    }

    func unsavePost(_ postID: String) async throws -> CountryPost {
        struct Response: Decodable { let unsavePost: GraphQLPost }
        let mutation = """
        mutation($postId: ID!) {
          unsavePost(post_id: $postId) { \(postFieldsWithBookmarks) }
        }
        """
        let result: Response = try await gql.authenticatedRequest(query: mutation, variables: ["postId": postID])
        Self.usesLocalBookmarksOnly = false
        return result.unsavePost.toModel
    }

    func loadBookmarkedPosts(localIDs: Set<String>, limit: Int = 100) async -> [CountryPost] {
        var server: [CountryPost] = []
        if !Self.usesLocalBookmarksOnly {
            do {
                server = try await savedPosts(limit: limit)
            } catch {
                if Self.isUnsupportedBookmarkError(error) {
                    Self.usesLocalBookmarksOnly = true
                } else if let cached = ContentCache.shared.posts(for: .savedPosts), !cached.isEmpty {
                    // Network blip — still resolve local-only Sparks below.
                    server = cached.filter { localIDs.contains($0.id) || localIDs.isEmpty }
                }
            }
        }

        // Always re-hydrate IDs the server never stores (ia_*, hub_*, seed Sparks).
        let serverIDs = Set(server.map(\.id))
        let missing = localIDs.subtracting(serverIDs)
        let localOnly = await resolveLocalBookmarks(ids: missing.isEmpty && server.isEmpty ? localIDs : missing, limit: limit)

        var byID: [String: CountryPost] = [:]
        for post in server {
            byID[post.id] = post.withSavedByMe(true)
        }
        for post in localOnly {
            // Prefer rich local Spark media over a thin server row if both exist.
            if let existing = byID[post.id] {
                let localPlayable = post.playableVideoURL != nil || !(post.mediaURL ?? "").isEmpty
                let serverPlayable = existing.playableVideoURL != nil || !(existing.mediaURL ?? "").isEmpty
                if localPlayable, !serverPlayable || post.isReel || post.isSparkFeedShare {
                    byID[post.id] = post.withSavedByMe(true)
                }
            } else {
                byID[post.id] = post.withSavedByMe(true)
            }
        }
        return byID.values.sorted { $0.createdAt > $1.createdAt }
    }

    /// Seed / Archive / non-UUID Sparks cannot hit `savePost` on the server — keep on device.
    static func mustBookmarkLocally(_ post: CountryPost) -> Bool {
        if UUID(uuidString: post.id) == nil { return true }
        if post.isHubSeedVideo || post.isSeededOrSynthetic { return true }
        if post.isArchiveSparkSource { return true }
        let id = post.id.lowercased()
        if id.hasPrefix("ia_") || id.hasPrefix("hub_") || id.hasPrefix("demo_") || id.hasPrefix("post_") {
            return true
        }
        let author = post.authorID.lowercased()
        if author.hasPrefix("hub_") || author.hasPrefix("hub_spark_") || author.hasPrefix("user_") {
            return true
        }
        return false
    }

    static func isMissingPostBookmarkError(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("not found")
            || message.contains("does not exist")
            || message.contains("foreign key")
            || message.contains("invalid input")
            || message.contains("invalid uuid")
            || message.contains("no rows")
            || message.contains("pgrst")
            || message.contains("22p02")
    }

    func toggleBookmark(for post: CountryPost, saved: Bool) async throws -> CountryPost {
        // Always succeed locally for catalog/seed Sparks — server has no row to bookmark.
        if Self.usesLocalBookmarksOnly || Self.mustBookmarkLocally(post) {
            return post.withSavedByMe(saved)
        }
        if await shouldEngageLocally(postID: post.id) {
            return post.withSavedByMe(saved)
        }
        do {
            if saved {
                return try await savePost(post.id)
            }
            return try await unsavePost(post.id)
        } catch {
            if Self.isUnsupportedBookmarkError(error) {
                Self.usesLocalBookmarksOnly = true
                return post.withSavedByMe(saved)
            }
            // Post missing on server (deleted / bad id) — still keep in Saved Sparks on device.
            if Self.isMissingPostBookmarkError(error) || Self.mustBookmarkLocally(post) {
                return post.withSavedByMe(saved)
            }
            throw error
        }
    }

    private func resolveLocalBookmarks(ids: Set<String>, limit: Int) async -> [CountryPost] {
        guard !ids.isEmpty else { return [] }

        var byID: [String: CountryPost] = [:]

        // 1) Disk/memory saved cache (full Spark rows with media).
        if let cached = ContentCache.shared.posts(for: .savedPosts) {
            for post in cached where ids.contains(post.id) {
                byID[post.id] = post.withSavedByMe(true)
            }
        }

        // 2) Resolve remaining IDs (network UUID, then seed/archive catalog).
        let remaining = ids.subtracting(byID.keys)
        for id in remaining.prefix(limit) {
            if let post = try? await getPostByID(id) {
                byID[id] = post.withSavedByMe(true)
                continue
            }
            // Catalog / R2 / Archive Sparks never exist as server posts.
            if let seed = await HubVideoSeedService.shared.post(id: id) {
                byID[id] = seed.withSavedByMe(true)
                continue
            }
            // Last resort: any feed/hubs cache that still holds the row.
            if let fromFeeds = Self.lookupPostInCaches(id: id) {
                byID[id] = fromFeeds.withSavedByMe(true)
            }
        }

        return byID.values.sorted { $0.createdAt > $1.createdAt }
    }

    /// Find a post by id across warm in-memory caches (seed Sparks after process restart).
    private static func lookupPostInCaches(id: String) -> CountryPost? {
        let keys: [ContentCacheKey] = [.savedPosts, .homeFeed, .livingVideos, .profilePosts]
        for key in keys {
            if let hit = ContentCache.shared.posts(for: key)?.first(where: { $0.id == id }) {
                return hit
            }
        }
        return nil
    }

    func updatePost(
        _ postID: String,
        title: String? = nil,
        body: String? = nil,
        visibility: PostVisibility? = nil,
        mediaType: String? = nil,
        mediaURL: String? = nil,
        thumbURL: String? = nil,
        clearMedia: Bool = false
    ) async throws -> CountryPost {
        struct Response: Decodable { let updatePost: GraphQLPost }
        var input: [String: Any] = [:]
        if let title { input["title"] = title }
        if let body { input["body"] = body }
        if let visibility { input["visibility"] = visibility.rawValue }
        if clearMedia {
            input["clear_media"] = true
        } else if let mediaURL {
            input["media_url"] = mediaURL
            if let mediaType { input["media_type"] = mediaType }
            if let thumbURL { input["thumb_url"] = thumbURL }
        }
        let mutation = """
        mutation($postId: ID!, $input: UpdatePostInput!) {
          updatePost(post_id: $postId, input: $input) { \(postFields) }
        }
        """
        let result: Response = try await gql.authenticatedRequest(
            query: mutation,
            variables: ["postId": postID, "input": input]
        )
        return result.updatePost.toModel
    }

    func deletePost(_ postID: String) async throws -> Bool {
        let id = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return false }

        // Resolve full post so we can tombstone media / share / origin keys (not only row id).
        let known = resolvePostForDelete(id)

        // Seed / Archive / non-UUID rows never live in public.posts — treat as local delete.
        let localOnly = Self.isLocalOnlyPostID(id)

        var serverDeleted = false
        if !localOnly {
            struct Response: Decodable { let deletePost: Bool }
            let mutation = "mutation($postId: ID!) { deletePost(post_id: $postId) }"
            do {
                let result: Response = try await gql.authenticatedRequest(
                    query: mutation,
                    variables: ["postId": id]
                )
                serverDeleted = result.deletePost
            } catch {
                #if DEBUG
                print("[Posts] deletePost server error: \(error.localizedDescription)")
                #endif
            }
        }

        // Hide when server deleted OR local-only seed.
        // Also hide optimistically when we know the current user authored it (server lag / race).
        // App Review account: always local-hide so seeded cards cannot bounce back after Delete.
        let isMine: Bool = {
            guard let known else { return false }
            let me = AuthService.shared.currentUser?.id
                ?? ContentCache.shared.cachedProfile()?.userID
            guard let me, !me.isEmpty else { return false }
            return known.authorID == me
        }()
        let shouldHide = localOnly || serverDeleted || isMine || ReviewThinCatalog.isActive
        guard shouldHide else { return false }

        if let known {
            DeletedPostsStore.shared.markDeleted(post: known)
        } else {
            DeletedPostsStore.shared.markDeleted(id)
        }
        purgePostFromLocalCaches(id, post: known)
        HomeFeedStore.shared.removePost(id: id, post: known)
        NotificationCenter.default.post(
            name: .userPostDidDelete,
            object: nil,
            userInfo: ["postID": id]
        )
        return true
    }

    /// Best-effort post lookup for delete tombstones (cache / feed / hubs / network).
    private func resolvePostForDelete(_ postID: String) -> CountryPost? {
        let id = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hit = HomeFeedStore.shared.posts.first(where: { $0.id == id || $0.sharedPostID == id }) {
            return hit
        }
        for key: ContentCacheKey in [.homeFeed, .profilePosts, .livingVideos, .savedPosts] {
            if let hit = ContentCache.shared.posts(for: key)?.first(where: {
                $0.id == id || $0.sharedPostID == id
            }) {
                return hit
            }
        }
        if let hit = hubsSessionCatalog.first(where: { $0.id == id || $0.sharedPostID == id }) {
            return hit
        }
        if let hit = sparksCatalogSnapshot().first(where: { $0.id == id || $0.sharedPostID == id }) {
            return hit
        }
        // Last resort: network (don't block delete on failure).
        return nil
    }

    /// Non-UUID / seed / hub catalog ids are not server rows.
    static func isLocalOnlyPostID(_ postID: String) -> Bool {
        let id = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty { return true }
        if UUID(uuidString: id) == nil { return true }
        let lower = id.lowercased()
        if lower.hasPrefix("ia_") || lower.hasPrefix("hub_") || lower.hasPrefix("demo_")
            || lower.hasPrefix("post_") || lower.hasPrefix("spark_") {
            return true
        }
        return false
    }

    /// Drop a deleted post from every in-memory / disk surface so it cannot reappear on relaunch.
    func purgePostFromLocalCaches(_ postID: String, post: CountryPost? = nil) {
        let id = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        let store = DeletedPostsStore.shared

        for key: ContentCacheKey in [.homeFeed, .profilePosts, .livingVideos, .savedPosts] {
            if let cached = ContentCache.shared.posts(for: key) {
                let next = cached.filter { !store.isDeleted(post: $0) && $0.id != id && $0.sharedPostID != id }
                ContentCache.shared.setPosts(next, for: key)
            }
        }

        hubsSessionCatalog.removeAll { store.isDeleted(post: $0) || $0.id == id || $0.sharedPostID == id }
        // Sparks session catalogs (if present as properties).
        sparksSessionCatalog.removeAll { store.isDeleted(post: $0) || $0.id == id || $0.sharedPostID == id }
        homeFeedSparkOrder.removeAll { store.isDeleted(post: $0) || $0.id == id || $0.sharedPostID == id }
    }

    func reportPost(_ postID: String, reason: String) async throws -> Bool {
        struct Response: Decodable { let reportPost: Bool }
        let mutation = "mutation($postId: ID!, $reason: String!) { reportPost(post_id: $postId, reason: $reason) }"
        let result: Response = try await gql.authenticatedRequest(
            query: mutation,
            variables: ["postId": postID, "reason": reason]
        )
        return result.reportPost
    }

    func reportComment(_ commentID: String, reason: String) async throws -> Bool {
        struct Response: Decodable { let reportComment: Bool }
        let mutation = "mutation($commentId: ID!, $reason: String!) { reportComment(comment_id: $commentId, reason: $reason) }"
        let result: Response = try await gql.authenticatedRequest(
            query: mutation,
            variables: ["commentId": commentID, "reason": reason]
        )
        return result.reportComment
    }

    func likeComment(_ commentID: String) async throws -> PostComment {
        if AppConfig.useDemoDataset, let comment = await demo.likeComment(commentID) {
            return comment
        }
        if HubEngagementStore.usesLocalEngagement(commentID: commentID),
           let local = HubEngagementStore.shared.likeComment(commentID) {
            return local
        }
        struct Response: Decodable { let likeComment: GraphQLComment }
        let mutation = """
        mutation($commentId: ID!) {
          likeComment(comment_id: $commentId) {
            id post_id parent_id author_id body like_count liked_by_me created_at updated_at
            author { user_id display_name username avatar_url country_name country_code is_verified }
          }
        }
        """
        do {
            let result: Response = try await gql.authenticatedRequest(query: mutation, variables: ["commentId": commentID])
            return result.likeComment.toModel
        } catch {
            if let local = HubEngagementStore.shared.likeComment(commentID) {
                return local
            }
            throw error
        }
    }

    func unlikeComment(_ commentID: String) async throws -> PostComment {
        if AppConfig.useDemoDataset, let comment = await demo.unlikeComment(commentID) {
            return comment
        }
        struct Response: Decodable { let unlikeComment: GraphQLComment }
        let mutation = """
        mutation($commentId: ID!) {
          unlikeComment(comment_id: $commentId) {
            id post_id parent_id author_id body like_count liked_by_me created_at updated_at
            author { user_id display_name username avatar_url country_name country_code is_verified }
          }
        }
        """
        let result: Response = try await gql.authenticatedRequest(query: mutation, variables: ["commentId": commentID])
        return result.unlikeComment.toModel
    }

    func videoPosts(for country: Country, limit: Int = 40) async throws -> [CountryPost] {
        let posts = try await listByCountry(country.iso, limit: limit)
        return posts.filter(\.hasVideo)
    }

    func sampleGlobalPosts(limit: Int = 12) async -> [CountryPost] {
        await demo.sampleGlobalPosts(limit: limit)
    }

    private var viewedPostIDs: Set<String> = []

    func recordView(_ post: CountryPost) async {
        guard !post.id.isEmpty, !viewedPostIDs.contains(post.id) else { return }
        viewedPostIDs.insert(post.id)
        // Origin + share ids — feed/Sparks must not re-surface this clip as unviewed.
        SparkDiscoveryEngine.markWatched(post)
        await MainActor.run {
            EngagementTracker.shared.videoProgress(post: post, progress: 0.05, durationMs: 0, surface: "view")
            // Strip from upcoming Home rows so the same video cannot scroll in again.
            HomeFeedStore.shared.noteClipWatched(post)
        }
    }

    private func fetchRealPostsByCountry(_ code: String, limit: Int) async throws -> [CountryPost] {
        struct Response: Decodable { let postsByCountry: [GraphQLPost] }
        let query = "query($code: String!, $limit: Int) { postsByCountry(country_code: $code, limit: $limit) { \(postFields) } }"
        let result: Response = try await gql.authenticatedRequest(query: query, variables: ["code": code, "limit": limit])
        return result.postsByCountry.map(\.toModel)
    }

    func fetchRecentPosts(limit: Int = 40, before: String? = nil) async -> [CountryPost] {
        struct Response: Decodable { let recentPosts: [GraphQLPost] }
        let query = """
        query($limit: Int, $before: String) {
          recentPosts(limit: $limit, before: $before) { \(postFields) }
        }
        """
        var variables: [String: Any] = ["limit": limit]
        if let before, !before.isEmpty {
            // Always ISO-8601 for GraphQL before: — never raw epoch ms.
            variables["before"] = Self.graphqlTimestamptzCursor(before)
        }
        var real: [CountryPost] = []
        for attempt in 0..<2 {
            do {
                let result: Response = try await gql.authenticatedRequest(
                    query: query,
                    variables: variables
                )
                real = result.recentPosts.map(\.toModel)
                break
            } catch {
                if attempt == 0 {
                    _ = try? await Task { @MainActor in
                        try await AuthService.shared.ensureValidToken()
                    }.value
                    continue
                }
                real = []
            }
        }

        if real.isEmpty {
            real = await fallbackGlobalPosts(limit: limit)
        }

        if AppConfig.useDemoDataset {
            return mergePosts(real: real, demo: await demo.sampleGlobalPosts(limit: limit), limit: limit)
        }
        return real
    }

    private func fetchHomeCountryPosts(limit: Int) async -> [CountryPost] {
        guard let code = await resolvedHomeCountryCode() else { return [] }
        return (try? await listByCountry(code, limit: limit)) ?? []
    }

    private func prepareFeedContext() async {
        _ = try? await AuthService.shared.ensureValidToken()
        _ = await resolvedHomeCountryCode()
    }

    private func resolvedHomeCountryCode() async -> String? {
        if let code = ContentCache.shared.profileCountryCode(), !code.isEmpty {
            return code
        }
        if let code = ContentCache.shared.cachedProfile()?.countryCode?.uppercased(), !code.isEmpty {
            ContentCache.shared.setProfileCountryCode(code)
            return code
        }
        if let profile = try? await ProfileService.shared.meProfile(),
           let code = profile.countryCode?.uppercased(), !code.isEmpty {
            ContentCache.shared.setProfile(profile)
            return code
        }
        return nil
    }

    private func currentAuthorID() -> String? {
        if let userID = ContentCache.shared.cachedProfile()?.userID, !userID.isEmpty {
            return userID
        }
        return AuthService.shared.currentUser?.id
    }

    private func fetchOwnPosts(limit: Int) async -> [CountryPost] {
        guard let userID = currentAuthorID() else { return [] }
        for attempt in 0..<2 {
            do {
                let posts = try await listForAuthor(userID, limit: limit).excludingSparks()
                ContentCache.shared.setPosts(posts, for: .profilePosts)
                return posts
            } catch {
                if attempt == 0 {
                    _ = try? await AuthService.shared.ensureValidToken()
                    continue
                }
            }
        }
        return ContentCache.shared.posts(for: .profilePosts) ?? []
    }

    private func fallbackFeedPosts(limit: Int) async -> [CountryPost] {
        var batches: [[CountryPost]] = []

        let own = await fetchOwnPosts(limit: limit)
        if !own.isEmpty { batches.append(own) }

        let home = await fetchHomeCountryPosts(limit: limit)
        if !home.isEmpty { batches.append(home) }

        if batches.isEmpty, let cached = ContentCache.shared.posts(for: .profilePosts) {
            batches.append(cached)
        }

        if batches.isEmpty, let code = await resolvedHomeCountryCode() {
            let retry = (try? await listByCountry(code, limit: limit)) ?? []
            if !retry.isEmpty { batches.append(retry) }
        }

        guard !batches.isEmpty else { return [] }
        return mergeFeedSources(batches, limit: limit)
    }

    private func fallbackGlobalPosts(limit: Int) async -> [CountryPost] {
        await fallbackFeedPosts(limit: limit)
    }

    func mergeFeedSources(_ batches: [[CountryPost]], limit: Int) -> [CountryPost] {
        var seen = Set<String>()
        var merged: [CountryPost] = []
        let sortedBatches = batches.map {
            $0.sorted { ($0.createdDate ?? .distantPast) > ($1.createdDate ?? .distantPast) }
        }
        var indices = Array(repeating: 0, count: sortedBatches.count)

        while merged.count < limit {
            var appended = false
            for batchIndex in sortedBatches.indices {
                let batch = sortedBatches[batchIndex]
                while indices[batchIndex] < batch.count {
                    let post = batch[indices[batchIndex]]
                    indices[batchIndex] += 1
                    guard !seen.contains(post.id), !post.isStory else { continue }
                    seen.insert(post.id)
                    merged.append(post)
                    appended = true
                    break
                }
                if merged.count >= limit { break }
            }
            if !appended { break }
        }

        return merged
    }

    func mergePosts(real: [CountryPost], demo: [CountryPost], limit: Int) -> [CountryPost] {
        mergeFeedSources([real, demo], limit: limit)
    }

    /// Newest `created_at` first (matches GraphQL `recentPosts` and own-post pin behavior).
    func chronologicalNewestFirst(_ posts: [CountryPost]) -> [CountryPost] {
        var seen = Set<String>()
        return posts
            .filter { seen.insert($0.id).inserted && !$0.isStory }
            .sorted { ($0.createdDate ?? .distantPast) > ($1.createdDate ?? .distantPast) }
    }

    /// GraphQL `before` / cursor — always ISO-8601 (never bare epoch ms for Postgres).
    static func graphqlTimestamptzCursor(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.contains("-") || s.contains("T") { return s }
        if let n = Double(s) {
            let seconds = n > 1_000_000_000_000 ? n / 1000.0 : n
            return ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: seconds))
        }
        return s
    }

    /// Home feed order: **newest upload first** so R2 / backend / user posts always surface at top.
    /// Optional pinIDs stay above the timeline (e.g. in-flight local posts); no shuffle.
    func sessionFreshOrder(
        _ posts: [CountryPost],
        pinAuthorID: String? = nil,
        pinIDs: Set<String> = []
    ) -> [CountryPost] {
        _ = pinAuthorID // no longer sticky-own-first — global recency wins
        var seen = Set<String>()
        let unique = posts.filter { seen.insert($0.id).inserted && !$0.isStory }
        guard unique.count > 1 else { return unique }

        var pinned: [CountryPost] = []
        var rest: [CountryPost] = []

        for post in unique {
            if pinIDs.contains(post.id) {
                pinned.append(post)
            } else {
                rest.append(post)
            }
        }

        pinned.sort { ($0.createdDate ?? .distantPast) > ($1.createdDate ?? .distantPast) }
        rest.sort { ($0.createdDate ?? .distantPast) > ($1.createdDate ?? .distantPast) }
        return pinned + rest
    }

    private func uploadVideoThumbnail(
        from videoFileURL: URL,
        prefetchedImage: UIImage?
    ) async throws -> String? {
        let image: UIImage?
        if let prefetchedImage {
            image = prefetchedImage
        } else {
            image = await VideoCompressionService.shared.generateThumbnail(from: videoFileURL)
        }
        guard let image,
              let data = image.jpegData(compressionQuality: 0.82)
        else { return nil }

        let upload = try await MediaService.shared.uploadPostMedia(
            data: data,
            fileExtension: "jpg",
            mimeType: "image/jpeg"
        )
        return upload.publicURL
    }
}

enum PostsServiceError: LocalizedError {
    case momentCannotBeSharedAsPost
    case shareFailed(String)

    var errorDescription: String? {
        switch self {
        case .momentCannotBeSharedAsPost:
            "Moments live in Globe — they can't be shared as feed posts."
        case .shareFailed(let message):
            message
        }
    }
}

// MARK: - Temporary Spark discovery (same file as PostsService so Xcode always compiles it)

/// Pre-launch stand-in for the official recommender.
/// **Hard rule:** always prefer posts/Sparks the user has **not** already viewed.
enum SparkDiscoveryEngine {
    private static let defaultsKey = "spark.discovery.impressions.v2"
    /// Keep enough history for a large R2 library (was 2.5k → recycled too early).
    private static let maxPersisted = 20_000
    /// Viewed = suppressed for this long before eligible as last-resort recycle.
    private static let impressionTTLDays: Double = 90
    private static let lock = NSLock()

    private static var impressions: [String: TimeInterval] = load()
    private static var sessionServed: Set<String> = []

    static func markImpressed(_ postID: String) {
        guard !postID.isEmpty else { return }
        let key = normalizeID(postID)
        lock.lock()
        sessionServed.insert(key)
        impressions[key] = Date().timeIntervalSince1970
        lock.unlock()
        trimAndSave()
    }

    static func markImpressed(_ posts: [CountryPost]) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        for post in posts {
            for key in discoveryKeys(for: post) {
                sessionServed.insert(key)
                impressions[key] = now
            }
        }
        lock.unlock()
        trimAndSave()
    }

    static func markWatched(_ postID: String) {
        markImpressed(postID)
        ReelsRankingEngine.markWatched(normalizeID(postID))
    }

    /// Mark every identity for this clip (post id, share id, spark origin) so feed shares
    /// and Sparks originals never reappear as "fresh" after one watch.
    static func markWatched(_ post: CountryPost) {
        for key in discoveryKeys(for: post) {
            markWatched(key)
        }
    }

    /// True if this user already viewed the post this session or within the TTL window.
    static func isViewed(_ postID: String) -> Bool {
        guard !postID.isEmpty else { return false }
        let key = normalizeID(postID)
        let now = Date().timeIntervalSince1970
        let ttl = impressionTTLDays * 24 * 3600
        lock.lock()
        defer { lock.unlock() }
        if sessionServed.contains(key) { return true }
        if let t = impressions[key], now - t < ttl { return true }
        // Also match raw key in case older history used mixed casing.
        if sessionServed.contains(postID) { return true }
        if let t = impressions[postID], now - t < ttl { return true }
        return false
    }

    /// Clip-level viewed (share + original + marker origin collapse to one watch).
    static func isViewed(_ post: CountryPost) -> Bool {
        discoveryKeys(for: post).contains { isViewed($0) }
    }

    /// Stable ids that all mean "this same Spark/clip" for de-dupe / unviewed rules.
    static func discoveryKeys(for post: CountryPost) -> [String] {
        var keys: [String] = []
        func add(_ raw: String?) {
            guard let n = raw.map(normalizeID), !n.isEmpty, !keys.contains(n) else { return }
            keys.append(n)
        }
        add(post.id)
        add(post.sharedPostID)
        add(SparkShareMarker.originID(from: post.body))
        add(post.mediaPayload?.r2Key)
        // Collapse same underlying file across authors (share + original).
        let hk = post.homeFeedContentKey
        if hk.hasPrefix("spark:") {
            add(String(hk.dropFirst("spark:".count)))
        } else if hk.hasPrefix("r2:") {
            add(String(hk.dropFirst("r2:".count)))
            add(hk)
        } else if hk.hasPrefix("pack:") {
            add(hk)
            add(String(hk.dropFirst("pack:".count)))
        } else if hk.hasPrefix("clip:") {
            add(String(hk.dropFirst("clip:".count)))
            add(hk)
        } else if hk.hasPrefix("media:") || hk.hasPrefix("imgcap:") {
            add(hk)
        }
        // Always persist the content key so thin cards with new UUIDs still match.
        if !hk.isEmpty { add(hk) }
        return keys
    }

    private static func normalizeID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// IDs to exclude from API `discoverSparks` / paging (newest watches first).
    static func viewedIDList(limit: Int = 800) -> [String] {
        let now = Date().timeIntervalSince1970
        let ttl = impressionTTLDays * 24 * 3600
        lock.lock()
        let session = sessionServed
        let imp = impressions
        lock.unlock()
        var pairs: [(String, TimeInterval)] = session.map { ($0, now) }
        for (id, t) in imp where now - t < ttl {
            pairs.append((id, t))
        }
        var seen = Set<String>()
        var out: [String] = []
        for (id, _) in pairs.sorted(by: { $0.1 > $1.1 }) {
            guard seen.insert(id).inserted else { continue }
            out.append(id)
            if out.count >= limit { break }
        }
        return out
    }

    static func resetSession() {
        // Keep durable impressions — only clear in-session set for UI state if needed.
        // Do NOT wipe sessionServed mid-browse or the same Sparks reappear immediately.
        ReelsRankingEngine.resetSession()
    }

    /// Call when the user explicitly starts a *new* Sparks session (optional soft reset).
    static func beginNewBrowseSession() {
        lock.lock()
        sessionServed.removeAll()
        lock.unlock()
        ReelsRankingEngine.resetSession()
    }

    static func clearAllHistory() {
        lock.lock()
        sessionServed.removeAll()
        impressions.removeAll()
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        UserDefaults.standard.removeObject(forKey: "spark.discovery.impressions.v1")
        ReelsRankingEngine.resetSession()
    }

    /// Unviewed first; watched clips always at the **end** of the queue (LRV).
    /// Endless surfaces keep the full pool — never drop watched while unviewed remain.
    static func rankForDiscovery(
        _ candidates: [CountryPost],
        excluding: Set<String> = [],
        limit: Int? = nil
    ) -> [CountryPost] {
        var seen = Set<String>()
        let pool = candidates.filter { post in
            guard seen.insert(post.id).inserted else { return false }
            guard !excluding.contains(post.id) else { return false }
            return true
        }
        guard !pool.isEmpty else { return [] }

        let now = Date().timeIntervalSince1970
        let ttl = impressionTTLDays * 24 * 3600

        lock.lock()
        let sessionSnap = sessionServed
        let impSnap = impressions
        lock.unlock()

        var unviewed: [CountryPost] = []
        var viewed: [(CountryPost, TimeInterval)] = []

        for post in pool {
            let keys = discoveryKeys(for: post)
            if keys.contains(where: { sessionSnap.contains($0) || sessionSnap.contains(post.id) }) {
                viewed.append((post, now))
                continue
            }
            var seenAt: TimeInterval?
            for k in keys {
                if let t = impSnap[k], now - t < ttl {
                    seenAt = min(seenAt ?? t, t)
                }
            }
            if let t = seenAt {
                viewed.append((post, t))
            } else {
                unviewed.append(post)
            }
        }

        func diversityShuffle(_ items: [CountryPost]) -> [CountryPost] {
            guard items.count > 2 else { return items.shuffled() }
            let r2 = items.filter(\.isR2HostedMedia).shuffled()
            let rest = items.filter { !$0.isR2HostedMedia }.shuffled()
            return spacedPick(from: r2 + rest, limit: items.count)
        }

        // HARD RULE: never recommend watched ahead of unviewed.
        // Watched stay in the queue at the end so Feed / Hubs / Sparks stay endless.
        let fresh = diversityShuffle(unviewed)
        let recycled = diversityShuffle(viewed.sorted { $0.1 < $1.1 }.map(\.0))
        var out = spacedPick(from: fresh + recycled, limit: fresh.count + recycled.count)

        if let limit, limit > 0, out.count > limit {
            // Prefer filling the limit from fresh; only spill into recycled at the tail.
            if fresh.count >= limit {
                return Array(fresh.prefix(limit))
            }
            return Array(out.prefix(limit))
        }
        return out
    }

    /// Feed-friendly order: unviewed only (same rules as session open).
    static func preferUnviewedFeedOrder(_ posts: [CountryPost]) -> [CountryPost] {
        sessionHomeFeedOrder(posts, followingIDs: [], myUserID: nil, sessionSeed: 0)
    }

    /// Home feed open / reload / app open order.
    /// **Hard rule:** watched posts never return on Home (90-day impression suppress).
    /// Priority:
    /// 1) Your unviewed posts
    /// 2) **Unviewed posts from people you follow** (newest first)
    /// 3) Other unviewed shares / Sparks (session-seeded shuffle → different every open)
    static func sessionHomeFeedOrder(
        _ posts: [CountryPost],
        followingIDs: Set<String>,
        myUserID: String?,
        sessionSeed: UInt64
    ) -> [CountryPost] {
        var seen = Set<String>()
        let unique = posts.filter { seen.insert($0.id).inserted && !$0.isStory }
        guard !unique.isEmpty else { return [] }

        let me = myUserID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        func isMine(_ p: CountryPost) -> Bool { !me.isEmpty && p.authorID == me }
        func isFollow(_ p: CountryPost) -> Bool { followingIDs.contains(p.authorID) }

        var mineUnviewed: [CountryPost] = []
        var followUnviewed: [CountryPost] = []
        var otherUnviewed: [CountryPost] = []
        var viewedPool: [(CountryPost, TimeInterval)] = []

        let now = Date().timeIntervalSince1970
        lock.lock()
        let impSnap = impressions
        lock.unlock()

        for p in unique {
            // Pure text/written can stay eligible; Home image cards follow once-seen like video.
            if isViewed(p),
               !(PlayPlatformBridge.isWrittenHomePost(p) && !PlayPlatformBridge.isHomeImageCard(p)) {
                let keys = discoveryKeys(for: p)
                let t = keys.compactMap { impSnap[$0] }.min() ?? now
                viewedPool.append((p, t))
                continue
            }
            if isMine(p) {
                mineUnviewed.append(p)
            } else if isFollow(p) {
                followUnviewed.append(p)
            } else {
                otherUnviewed.append(p)
            }
        }

        // Recency = max(created, updated) so R2-synced bumps float above stale creates.
        func feedRecency(_ p: CountryPost) -> Date {
            let c = p.createdDate ?? .distantPast
            let u = p.updatedDate ?? .distantPast
            return c > u ? c : u
        }
        func newestFirst(_ items: [CountryPost]) -> [CountryPost] {
            items.sorted { feedRecency($0) > feedRecency($1) }
        }

        // Following unviewed = priority, but **not a sticky chronological block**.
        // Light session-shuffle within recency so every open feels different.
        let followFresh = sessionSeed == 0
            ? newestFirst(followUnviewed)
            : seededShuffle(newestFirst(followUnviewed), seed: sessionSeed ^ 0xA11CE)
        let mineFresh = newestFirst(mineUnviewed)
        // Global shares / discovery: full session shuffle, then Sparks↔Hubs format weave.
        let otherFresh = sessionSeed == 0
            ? newestFirst(otherUnviewed)
            : seededShuffle(otherUnviewed, seed: sessionSeed)
        let discoveryMixed = weaveSparkAndHubFormats(otherFresh, seed: sessionSeed)

        // HARD RULE (Home): watched never reappear — only unviewed are recommended.
        // Pull-to-refresh / away reshuffle still use this path; impressions (90d) suppress.
        let fresh = weaveHomeFeed(
            primary: mineFresh + followFresh,
            discovery: discoveryMixed,
            seed: sessionSeed
        )
        _ = viewedPool // retained for diagnostics; intentionally not recycled onto Home
        // Final pass: written cards spaced through media (never a text block at the top).
        return weaveWrittenThroughFeed(fresh)
    }

    /// Even Home mix: spark → hub → image → text (round-robin).
    private static func weaveWrittenThroughFeed(_ posts: [CountryPost]) -> [CountryPost] {
        weaveSparkAndHubFormats(posts, seed: 0xFEED)
    }

    /// Interleave Sparks, Hubs, images, and text so Home shows every kind.
    private static func weaveSparkAndHubFormats(_ posts: [CountryPost], seed: UInt64) -> [CountryPost] {
        guard posts.count > 1 else { return posts }
        var sparks: [CountryPost] = []
        var hubs: [CountryPost] = []
        var images: [CountryPost] = []
        var texts: [CountryPost] = []
        var other: [CountryPost] = []
        for p in posts {
            if PlayPlatformBridge.isWrittenHomePost(p) {
                let mt = (p.mediaType ?? "").lowercased()
                if mt == "image" || mt == "photo" || mt == "gif" || p.feedImageURL != nil {
                    images.append(p)
                } else {
                    texts.append(p)
                }
            } else if PlayPlatformBridge.isHubFeedCardVideo(p) || PlayPlatformBridge.isHubOriginShare(p) {
                hubs.append(p)
            } else if PlayPlatformBridge.isSparkFeedCard(p) || p.isReel || p.isSpark {
                sparks.append(p)
            } else {
                other.append(p)
            }
        }
        _ = seed // reserved for future seeded shuffle within lanes
        var lanes = [sparks, hubs, images, texts]
        var idxs = [0, 0, 0, 0]
        var out: [CountryPost] = []
        out.reserveCapacity(posts.count)
        var guardCount = 0
        let total = sparks.count + hubs.count + images.count + texts.count
        while out.count < total, guardCount < total * 4 {
            guardCount += 1
            var progressed = false
            for li in 0..<4 {
                if idxs[li] < lanes[li].count {
                    out.append(lanes[li][idxs[li]])
                    idxs[li] += 1
                    progressed = true
                }
            }
            if !progressed { break }
        }
        out.append(contentsOf: other)
        return out.isEmpty ? posts : out
    }

    /// Interleave relationship posts with discovery so the top of feed is not a frozen follow-timeline.
    private static func weaveHomeFeed(
        primary: [CountryPost],
        discovery: [CountryPost],
        seed: UInt64
    ) -> [CountryPost] {
        guard !discovery.isEmpty else { return primary }
        guard !primary.isEmpty else { return discovery }
        var out: [CountryPost] = []
        out.reserveCapacity(primary.count + discovery.count)
        var p = primary
        var d = discovery
        var rng = FeedSeededRNG(seed: seed == 0 ? 0xFEED : seed ^ 0xC0FFEE)
        // First card: slight bias to a follow / own post when available.
        if !p.isEmpty, rng.next() % 5 != 0 {
            out.append(p.removeFirst())
        }
        while !p.isEmpty || !d.isEmpty {
            let takeDiscovery: Bool
            if p.isEmpty {
                takeDiscovery = true
            } else if d.isEmpty {
                takeDiscovery = false
            } else {
                // ~40% discovery slots so explore breaks chronological follow monotony.
                takeDiscovery = (rng.next() % 5) < 2
            }
            if takeDiscovery, !d.isEmpty {
                out.append(d.removeFirst())
            } else if !p.isEmpty {
                out.append(p.removeFirst())
            }
        }
        return out
    }

    private static func seededShuffle(_ items: [CountryPost], seed: UInt64) -> [CountryPost] {
        guard items.count > 1 else { return items }
        var rng = FeedSeededRNG(seed: seed == 0 ? 0xC0FFEE : seed)
        var arr = items
        arr.shuffle(using: &rng)
        return arr
    }

    private struct FeedSeededRNG: RandomNumberGenerator {
        private var state: UInt64
        init(seed: UInt64) { state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    static func nextBatch(
        from candidates: [CountryPost],
        excluding existingIDs: Set<String>,
        limit: Int,
        tail: [CountryPost] = [],
        allowRecycle: Bool = false
    ) -> [CountryPost] {
        guard limit > 0 else { return [] }

        let eligible = candidates.filter {
            !existingIDs.contains($0.id) && ReelsRankingEngine.isSparkEligible($0)
        }
        // Always try unviewed first — ignore allowRecycle until unviewed pool is empty.
        let unviewed = eligible.filter { !isViewed($0) }
        let pool: [CountryPost]
        if !unviewed.isEmpty {
            pool = unviewed
        } else if allowRecycle {
            // Recycle only least-recently-viewed, never session-just-watched if alternatives exist.
            pool = rankForDiscovery(eligible, excluding: existingIDs)
        } else {
            pool = []
        }
        guard !pool.isEmpty else { return [] }

        let ranked = rankForDiscovery(pool, excluding: existingIDs)
        var picked: [CountryPost] = []
        var context = tail
        var remaining = ranked

        while picked.count < limit, !remaining.isEmpty {
            let recentAuthors = Set(context.suffix(3).map(\.authorID))
            let recentCountries = Set(context.suffix(2).compactMap { $0.countryCode?.uppercased() })

            let diverse = remaining.enumerated().filter { _, post in
                // Never pick viewed while any unviewed remains in remaining.
                if isViewed(post), remaining.contains(where: { !isViewed($0) }) {
                    return false
                }
                if recentAuthors.contains(post.authorID) { return false }
                if let c = post.countryCode?.uppercased(), recentCountries.contains(c) { return false }
                return true
            }

            let choice: CountryPost
            if let d = diverse.first {
                choice = remaining.remove(at: d.offset)
            } else if let u = remaining.firstIndex(where: { !isViewed($0) }) {
                choice = remaining.remove(at: u)
            } else {
                choice = remaining.removeFirst()
            }
            picked.append(choice)
            context.append(choice)
        }

        // Do NOT markImpressed here — only when actually focused / viewed.
        return picked
    }

    private static func spacedPick(from items: [CountryPost], limit: Int) -> [CountryPost] {
        guard !items.isEmpty else { return [] }
        var remaining = items
        var out: [CountryPost] = []
        var lastAuthor: String?
        var lastCountry: String?

        while out.count < limit, !remaining.isEmpty {
            let idx = remaining.firstIndex { post in
                if let lastAuthor, post.authorID == lastAuthor { return false }
                if let lastCountry,
                   let c = post.countryCode?.uppercased(),
                   c == lastCountry {
                    return false
                }
                return true
            } ?? remaining.startIndex
            let post = remaining.remove(at: idx)
            out.append(post)
            lastAuthor = post.authorID
            lastCountry = post.countryCode?.uppercased()
        }
        return out
    }

    private static func load() -> [String: TimeInterval] {
        let now = Date().timeIntervalSince1970
        let ttl = impressionTTLDays * 24 * 3600
        var merged: [String: TimeInterval] = [:]
        for key in [defaultsKey, "spark.discovery.impressions.v1"] {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let decoded = try? JSONDecoder().decode([String: TimeInterval].self, from: data)
            else { continue }
            for (id, t) in decoded where now - t < ttl {
                if let existing = merged[id] {
                    merged[id] = max(existing, t)
                } else {
                    merged[id] = t
                }
            }
        }
        return merged
    }

    private static func trimAndSave() {
        lock.lock()
        if impressions.count > maxPersisted {
            let sorted = impressions.sorted { $0.value > $1.value }
            impressions = Dictionary(uniqueKeysWithValues: sorted.prefix(maxPersisted).map { ($0.key, $0.value) })
        }
        let snap = impressions
        lock.unlock()
        if let data = try? JSONEncoder().encode(snap) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}