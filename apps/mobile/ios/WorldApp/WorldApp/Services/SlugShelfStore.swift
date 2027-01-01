import Foundation

/// Slug-first Hubs load unit — thin pages; grows toward full LongForm inventory (~1.9k).
///
/// Surfaces:
/// - `for_you` → GET /v1/hubs/for-you
/// - chip slug → GET /v1/hubs/shelves/:slug
///
/// Memory: for_you + a few chip shelves; warm only active + 1 neighbor.
@MainActor
final class SlugShelfStore {
    static let shared = SlugShelfStore()

    /// Max posts retained per slug (or for_you) — soft ceiling for whole-app RAM.
    static let maxPerShelf = 240
    /// Max distinct shelves kept in RAM (for_you + vibe slugs).
    static let maxShelves = 5
    /// Page size — fatter pages so Hubs scroll never waits on a thin round-trip.
    static let pageSize = 24

    /// Synthetic key for the mixed For you stream.
    static let forYouKey = "for_you"

    struct Page: Sendable {
        var items: [CountryPost]
        var nextCursor: String?
        var slugsUsed: [String]
        var session: String?
    }

    private struct ShelfState {
        var posts: [CountryPost] = []
        var nextCursor: String?
        var exhausted = false
        var lastFetchAt: Date?
        /// Retry-safe batch key for /v1/hubs/for-you (architecture §5).
        var pendingIdempotencyKey: String?
    }

    private var shelves: [String: ShelfState] = [:]
    private var sessionToken: String = {
        "s\(UInt64.random(in: 1...UInt64.max))-\(Int(Date().timeIntervalSince1970))"
    }()
    /// In-flight page loads — waiters **join** the same Task (never return empty mid-fetch).
    private var inFlightTasks: [String: Task<Page, Never>] = [:]

    private init() {}

    /// Rotate session (pull-to-refresh / new Hubs visit).
    func newSession() {
        sessionToken = "s\(UInt64.random(in: 1...UInt64.max))-\(Int(Date().timeIntervalSince1970))"
        // Keep cached shelves but clear for_you so mix refreshes.
        shelves[Self.forYouKey] = ShelfState()
    }

    func cachedPosts(for key: String) -> [CountryPost] {
        shelves[key]?.posts ?? []
    }

    func hasMore(for key: String) -> Bool {
        guard let s = shelves[key] else { return true }
        return !s.exhausted
    }

    // MARK: - Public load

    /// First page of For you (or cached if warm).
    func loadForYou(force: Bool = false) async -> Page {
        await loadPage(key: Self.forYouKey, slug: nil, force: force, append: false)
    }

    /// Next page of For you.
    func loadMoreForYou() async -> Page {
        await loadPage(key: Self.forYouKey, slug: nil, force: false, append: true)
    }

    /// Chip shelf first page.
    func loadShelf(_ slug: String, force: Bool = false) async -> Page {
        let key = normalizeSlug(slug)
        return await loadPage(key: key, slug: key, force: force, append: false)
    }

    /// Chip shelf next page.
    func loadMoreShelf(_ slug: String) async -> Page {
        let key = normalizeSlug(slug)
        return await loadPage(key: key, slug: key, force: false, append: true)
    }

    /// Prefetch neighbor shelf thumbs + Frame 0 (slug sliding warm).
    func warmNeighbor(of slug: String?) {
        let parent = normalizeSlug(slug ?? "daily")
        let neighbor = Self.neighbor(of: parent)
        Task(priority: .utility) {
            let page = await loadShelf(neighbor, force: false)
            let band = Array(page.items.prefix(min(2, SparkWarmPool.MediaBudget.thumbAhead)))
            ImageCache.shared.prefetchHubsListThumbnails(
                band,
                maxPixelSize: YouTubeMediaLayout.hubsListThumbMaxPixel
            )
            await Frame0PosterResolver.shared.prefetch(postIDs: Array(band.prefix(1).map(\.id)), allowDuringFeedFilm: true)
        }
    }

    /// Active key for current home filter.
    static func key(for filter: YouTubeHomeFilter) -> String {
        if let slug = filter.hubSlug { return slug }
        return forYouKey
    }

    // MARK: - Internals

    private func loadPage(
        key: String,
        slug: String?,
        force: Bool,
        append: Bool
    ) async -> Page {
        // Join in-flight first-page fetch — never hand back an empty shelf mid-load.
        if !append, let existing = inFlightTasks[key] {
            return await existing.value
        }

        var state = shelves[key] ?? ShelfState()
        if !force, !append, !state.posts.isEmpty, let at = state.lastFetchAt, Date().timeIntervalSince(at) < 45 {
            return Page(items: state.posts, nextCursor: state.nextCursor, slugsUsed: [], session: sessionToken)
        }
        // Exhausted → empty page (not the cached head). Callers recycle / grow locally.
        if append, state.exhausted {
            return Page(items: [], nextCursor: nil, slugsUsed: [], session: sessionToken)
        }
        if append, state.nextCursor == nil, !state.posts.isEmpty {
            state.exhausted = true
            shelves[key] = state
            return Page(items: [], nextCursor: nil, slugsUsed: [], session: sessionToken)
        }

        let flightKey = append ? "\(key)#more" : key
        if let existing = inFlightTasks[flightKey] {
            return await existing.value
        }

        let task = Task { @MainActor in
            await self.performLoadPage(key: key, slug: slug, force: force, append: append)
        }
        inFlightTasks[flightKey] = task
        let page = await task.value
        inFlightTasks[flightKey] = nil
        return page
    }

    private func performLoadPage(
        key: String,
        slug: String?,
        force: Bool,
        append: Bool
    ) async -> Page {
        var state = shelves[key] ?? ShelfState()
        let cursor = append ? state.nextCursor : nil
        let remote: Page?
        if let slug {
            remote = await fetchShelf(slug: slug, cursor: cursor)
        } else {
            remote = await fetchForYou(cursor: cursor)
        }

        guard let remote else {
            // Network failed — keep cache; signal empty page for append.
            // Do NOT fall back to session LongForm when the seed catalog is hidden —
            // that re-painted pipeline Hubs during App Review.
            let seedPublic = RemoteConfigClient.bool("seed_catalog_public", default: true)
            if !append, state.posts.isEmpty, seedPublic {
                let local = localFallback(slug: slug)
                if !local.isEmpty {
                    state.posts = Array(local.prefix(Self.maxPerShelf))
                    state.lastFetchAt = Date()
                    shelves[key] = state
                    pruneShelves(keeping: key)
                    return Page(items: state.posts, nextCursor: nil, slugsUsed: slug.map { [$0] } ?? [], session: sessionToken)
                }
            }
            return Page(items: append ? [] : state.posts, nextCursor: state.nextCursor, slugsUsed: [], session: sessionToken)
        }

        if append {
            var seen = Set(state.posts.map(\.id))
            var merged = state.posts
            for p in remote.items where seen.insert(p.id).inserted {
                merged.append(p)
            }
            if merged.count > Self.maxPerShelf {
                merged = Array(merged.suffix(Self.maxPerShelf))
            }
            state.posts = merged
        } else {
            // Successful empty API page must clear the shelf (no sticky LongForm).
            state.posts = Array(remote.items.prefix(Self.maxPerShelf))
        }
        state.nextCursor = remote.nextCursor
        state.exhausted = remote.nextCursor == nil || remote.items.isEmpty
        state.lastFetchAt = Date()
        shelves[key] = state
        pruneShelves(keeping: key)

        // Ultra-light slug first paint — visible lead only (was 12 thumbs / Frame0×6).
        let warmBand = Array(
            (append ? remote.items : state.posts).prefix(SparkWarmPool.MediaBudget.thumbAhead)
        )
        ImageCache.shared.prefetchHubsListThumbnails(
            warmBand,
            maxPixelSize: YouTubeMediaLayout.hubsListThumbMaxPixel
        )
        let needFrame0 = warmBand
            .filter { MediaURLResolver.r2LongformYouTubePosterURL(for: $0) == nil }
            .prefix(2)
            .map(\.id)
        if !needFrame0.isEmpty {
            Task {
                await Frame0PosterResolver.shared.prefetch(postIDs: Array(needFrame0), allowDuringFeedFilm: true)
            }
        }

        return Page(
            items: append ? remote.items : state.posts,
            nextCursor: state.nextCursor,
            slugsUsed: remote.slugsUsed,
            session: remote.session ?? sessionToken
        )
    }

    private func pruneShelves(keeping key: String) {
        guard shelves.count > Self.maxShelves else { return }
        let drop = shelves.keys.filter { $0 != key && $0 != Self.forYouKey }
        for k in drop.prefix(shelves.count - Self.maxShelves) {
            shelves.removeValue(forKey: k)
        }
    }

    private func localFallback(slug: String?) -> [CountryPost] {
        let pool = PostsService.shared.hubsSessionCatalog
            .filter { PlayPlatformBridge.isHubsForYouLongForm($0) }
        guard !pool.isEmpty else { return [] }
        if let slug {
            let parent = normalizeSlug(slug)
            return pool.filter { YouTubeCatalogService.parentHubSlug(for: $0) == parent }
        }
        return YouTubeCatalogService.shared.rankForYouBySlugs(
            Array(pool.prefix(120)),
            followingIDs: [],
            myUserID: nil,
            sessionSeed: UInt64(Date().timeIntervalSince1970),
            focusSlug: nil
        )
    }

    private func normalizeSlug(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.isEmpty { return "daily" }
        if HubCategoryClassifier.categories.contains(s) { return s }
        let parent = HubCategoryClassifier.parentCategory(of: s)
        return parent
    }

    static func neighbor(of slug: String) -> String {
        let cats = HubCategoryClassifier.categories
        guard let i = cats.firstIndex(of: slug) else { return "daily" }
        return cats[(i + 1) % cats.count]
    }

    // MARK: - Network

    private func fetchForYou(cursor: String?) async -> Page? {
        var state = shelves[Self.forYouKey] ?? ShelfState()
        let idem = state.pendingIdempotencyKey ?? UUID().uuidString
        state.pendingIdempotencyKey = idem
        shelves[Self.forYouKey] = state

        var comps = URLComponents(string: "\(AppConfig.apiBaseURL)/v1/hubs/for-you")
        var q: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: "\(Self.pageSize)"),
            URLQueryItem(name: "session", value: sessionToken),
            // Architecture §5 — one logical batch per key (retry-safe).
            URLQueryItem(name: "idempotencyKey", value: idem),
        ]
        if let cursor, !cursor.isEmpty {
            q.append(URLQueryItem(name: "cursor", value: cursor))
        }
        comps?.queryItems = q
        guard let url = comps?.url else { return nil }
        let page = await getPage(url: url, defaultSlug: nil)
        if page != nil {
            var cleared = shelves[Self.forYouKey] ?? ShelfState()
            cleared.pendingIdempotencyKey = nil
            shelves[Self.forYouKey] = cleared
        }
        return page
    }

    private func fetchShelf(slug: String, cursor: String?) async -> Page? {
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        var comps = URLComponents(string: "\(AppConfig.apiBaseURL)/v1/hubs/shelves/\(encoded)")
        var q: [URLQueryItem] = [
            URLQueryItem(name: "limit", value: "\(Self.pageSize)"),
        ]
        if let cursor, !cursor.isEmpty {
            q.append(URLQueryItem(name: "cursor", value: cursor))
        }
        comps?.queryItems = q
        guard let url = comps?.url else { return nil }
        return await getPage(url: url, defaultSlug: slug)
    }

    private func getPage(url: URL, defaultSlug: String?) async -> Page? {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // Cold shelf classify + freshen can exceed 8s; 12s still timed out on first chip.
        req.timeoutInterval = 20
        // Cached access token only (public shelves work without auth too).
        if let token = AuthService.shared.accessToken() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        do {
            // Survive SwiftUI `.task(id:)` cancellation on launch generation bumps.
            let (data, response) = try await UncancellableHTTP.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            guard
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                json["ok"] as? Bool == true,
                let rawItems = json["items"] as? [[String: Any]]
            else { return nil }

            let posts = rawItems.compactMap {
                SurfacePageClient.mapThinCard($0, allowMissingMedia: false, fallbackSlug: defaultSlug)
            }
            let next = json["nextCursor"] as? String
            let slugsUsed = json["slugsUsed"] as? [String] ?? []
            let session = json["session"] as? String
            #if DEBUG
            print("[SlugShelf] \(url.path) items=\(posts.count) next=\(next != nil)")
            #endif
            // Media session 09: shelf list = posters only. Prefer YouTube hqdefault warm.
            let head = Array(posts.prefix(SparkWarmPool.MediaBudget.thumbAhead))
            ImageCache.shared.prefetchHubsListThumbnails(
                head,
                maxPixelSize: YouTubeMediaLayout.hubsListThumbMaxPixel
            )
            let needFrame0 = head
                .filter { MediaURLResolver.r2LongformYouTubePosterURL(for: $0) == nil }
                .prefix(2)
                .map(\.id)
            if !needFrame0.isEmpty {
                Task {
                    await Frame0PosterResolver.shared.prefetch(postIDs: Array(needFrame0), allowDuringFeedFilm: true)
                }
            }
            return Page(items: posts, nextCursor: next, slugsUsed: slugsUsed, session: session)
        } catch {
            #if DEBUG
            print("[SlugShelf] fail \(url.path): \(error.localizedDescription)")
            #endif
            return nil
        }
    }

}
