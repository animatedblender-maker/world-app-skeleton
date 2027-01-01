import SwiftUI

private enum YouTubeRoute: Equatable {
    case watch(CountryPost)
    case channel(YouTubeChannel)
    /// In-app library (History / Sparks / Saved / Liked / Uploads) — not a modal sheet.
    case library
}

struct YouTubeAppView: View {
    @Environment(AppState.self) private var appState

    @State private var allVideos: [CountryPost] = []
    @State private var channels: [YouTubeChannel] = []
    @State private var channelProfiles: [String: Profile] = [:]
    @State private var followerCounts: [String: Int] = [:]
    @State private var homeFilter: YouTubeHomeFilter = .all
    @State private var librarySection: YouTubeLibrarySection = .history
    @State private var route: YouTubeRoute?
    @State private var showSearch = false
    @State private var scrollToSubscriptions = false
    @State private var searchQuery = ""
    @State private var isLoading = true
    @State private var errorMessage: String?
    /// Shuffled Sparks rail — pure random every Hubs visit.
    @State private var sparksStrip: [CountryPost] = []
    /// For you / shelf rows — discovery-ranked (unviewed + following first).
    @State private var stableHomeVideos: [CountryPost] = []
    @State private var stableDiscoverVideos: [CountryPost] = []
    /// Full ranked For you pool (endless scroll grows the display window from this).
    @State private var hubsForYouPool: [CountryPost] = []
    /// How many ranked rows LazyVStack may show (grows on scroll — never ends).
    /// Match related-shelf richness: For you must not look sparse while Watch “More” is endless.
    @State private var hubsDisplayLimit: Int = 160
    @State private var isLoadingMoreHubs = false
    @State private var hubsLoadMoreQueued = false
    /// True only after server inventory is exhausted — never silent reshuffle (architecture).
    @State private var hubsCaughtUp = false
    /// Coalesce mid-fling settle top-ups / thumb warms (onAppear storms).
    @State private var hubsSettledTopUpQueued = false
    @State private var hubsSettledThumbWarmIndex: Int? = nil
    /// Session seed for For you mix (new every open / pull / filter).
    @State private var hubsSessionSeed: UInt64 = UInt64.random(in: 1...UInt64.max)
    /// Continue-watching strip order (shuffled subset of history).
    @State private var stableContinueWatching: [CountryPost] = []
    /// Following preview videos (shuffled).
    @State private var stableFollowingVideos: [CountryPost] = []
    @State private var stableFollowingChannels: [YouTubeChannel] = []
    @State private var homeListEpoch: Int = 0
    /// Bumps whenever we intentionally re-roll Hubs surfaces (tab enter / home return).
    @State private var hubsVisitEpoch: Int = 0
    /// Cached Netflix rails — recomputing `hubsVibeRails` every body pass filtered the pool on MainActor.
    @State private var cachedVibeRails: [HubsVibeRail] = []
    @State private var cachedMoreWatchRails: [HubsMoreRail] = []
    @State private var cachedBecauseYouWatched: HubsMoreRail? = nil
    /// Deduped “From people like you” rail (built with global claim set).
    @State private var cachedPeopleRail: [CountryPost] = []
    /// Last time we did a network soft-refresh after a painted tab enter.
    @State private var lastHubsSoftRefreshAt: Date = .distantPast

    /// First-hop paint stays light; denser Netflix fill lands after the first frame.
    private static let hubsFirstWindow = 28
    private static let hubsGrowBy = 24
    /// Soft ranked-pool ceiling — deeper head so endless For you never waits.
    private static let hubsCatalogMemoryCap = 720
    /// Rank sample on the navigate hop — larger samples freeze first open.
    private static let hubsFirstPaintRankCap = 96
    /// Unique cards per rail. UIKit loops 2× this set — keep lean for scroll weight.
    private static let hubsRailCardCount = 8
    /// First-hop vibe rows (expanded after paint).
    private static let hubsVibeRailCountFirstPaint = 2
    /// Full Netflix vibe rows after deferred densify.
    private static let hubsVibeRailCount = 2
    /// Extra “More to watch” chunk rows under the vibe shelves.
    private static let hubsMoreRailRowsFirstPaint = 1
    private static let hubsMoreRailRows = 1
    /// Thumb warm head per shelf — ahead of the finger for instant rail scroll.
    private static let hubsRailPrefetchCount = 5
    /// Netflix-wide shelf posters (~62% of screen, peek of next card).
    /// Size is visual only — warm/RAM stay ultra-light (prefetch 2, catalog cap 480).
    private static var hubsRailCardWidth: CGFloat {
        let screen = UIScreen.main.bounds.width
        return min(280, max(220, (screen * 0.62).rounded()))
    }
    private static var hubsPeopleRailCardWidth: CGFloat {
        let screen = UIScreen.main.bounds.width
        return min(300, max(240, (screen * 0.68).rounded()))
    }
    /// True after first useful paint — rebuildCachedHubsRails uses denser counts.
    @State private var hubsRailsDense = false
    /// Skip network/warm on quick Hubs re-entry when the shell is already useful.
    private static let hubsSoftRefreshInterval: TimeInterval = 120
    /// How many times we re-cycle the ranked pool after the full catalog is shown (endless scroll).
    @State private var hubsEndlessCycle: Int = 0

    private enum PlayScrollAnchor {
        static let subscriptions = "play-subscriptions"
    }

    private let catalog = YouTubeCatalogService.shared

    private var playReels: [CountryPost] { catalog.reels(from: allVideos) }

    private var continueWatching: [CountryPost] {
        if !stableContinueWatching.isEmpty { return stableContinueWatching }
        return Array(catalog.historyVideos(from: allVideos).filter { !$0.isReel }.prefix(Self.hubsRailCardCount))
    }

    private var homeVideos: [CountryPost] {
        stableHomeVideos
    }

    private var discoverVideos: [CountryPost] {
        stableDiscoverVideos
    }

    /// Pure random for strips only (Continue / Following previews) — not For you.
    private static func pureShuffle<T>(_ items: [T]) -> [T] {
        guard items.count > 1 else { return items }
        var copy = items
        var rng = SystemRandomNumberGenerator()
        copy.shuffle(using: &rng)
        return copy
    }

    /// Rebuild **all** Hubs home surfaces with a fresh discovery mix.
    /// Call on every navigate-to-Hubs / return-to-home / pull-to-refresh.
    private func refreshHubsVisitShuffle(remountList: Bool = true) {
        hubsVisitEpoch &+= 1
        hubsCaughtUp = false
        hubsSessionSeed = UInt64.random(in: 1...UInt64.max)
            ^ UInt64(Date().timeIntervalSince1970 * 1_000_000)
        rebuildStableHomeLists(shuffle: true, remountList: remountList)
        rebuildContinueAndFollowingShuffled()
        // Sparks strip network top-up is expensive on first Hubs hop — defer.
        Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard appState.selectedTab == .hubs else { return }
            await reshuffleSparksStrip()
        }
    }

    /// Build home/discover lists with **slug-shelf algorithm** (YouTube-light).
    /// Ranking runs **off MainActor** so Hubs scroll never freezes on open/chip change.
    private func rebuildStableHomeLists(shuffle: Bool = true, remountList: Bool = true) {
        // Strict long-form only — Sparks live on the Sparks strip, never For you / chips.
        var home = catalog.filterVideos(
            allVideos,
            homeFilter: homeFilter,
            followingIDs: appState.followingIDs,
            viewerCountry: appState.currentProfile?.countryCode
        ).filter { PlayPlatformBridge.isHubsForYouLongForm($0) }

        if home.isEmpty {
            home = allVideos.filter { PlayPlatformBridge.isHubsForYouLongForm($0) }
        }

        if shuffle {
            hubsSessionSeed = UInt64.random(in: 1...UInt64.max)
                ^ UInt64(Date().timeIntervalSince1970 * 1_000)
        }

        // First hop: small seeded sample (variety without freezing navigate).
        // After paint: expand toward hubsCatalogMemoryCap off MainActor.
        let lightPaint = !hubsRailsDense || stableDiscoverVideos.isEmpty
        let rankCap = lightPaint ? Self.hubsFirstPaintRankCap : Self.hubsCatalogMemoryCap
        let rankInput = Self.seededSample(home, cap: rankCap, seed: hubsSessionSeed)
        let following = appState.followingIDs
        let myID = appState.currentProfile?.userID ?? AuthService.shared.currentUser?.id
        let seed = hubsSessionSeed
        let focus = homeFilter.hubSlug
        let displayLimit = hubsDisplayLimit
        let firstWindow = Self.hubsFirstWindow
        // Affinity from Continue strip only — scanning allVideos here froze first Hubs hop.
        let affinity = catalog.watchAffinity(from: Array(continueWatching.prefix(24)))

        // Provisional paint NOW so the hop never waits on ranking (blank/spinner froze feel).
        let needsProvisional = stableDiscoverVideos.isEmpty
        if needsProvisional {
            let provisional = Array(rankInput.prefix(firstWindow))
            var txn = Transaction()
            txn.disablesAnimations = true
            withTransaction(txn) {
                hubsForYouPool = provisional
                hubsDisplayLimit = provisional.count
                stableHomeVideos = provisional
                stableDiscoverVideos = provisional
            }
            // Light rails on next beat — never on this navigate frame.
            Task(priority: .userInitiated) { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000)
                guard appState.selectedTab == .hubs else { return }
                rebuildCachedHubsRails()
            }
        }

        // Always rank off MainActor — even small samples + affinity froze first Hubs hop.
        Task { @MainActor in
            let ranked = await Task.detached(priority: .userInitiated) {
                return YouTubeCatalogService.rankForYouBySlugsPure(
                    rankInput,
                    followingIDs: following,
                    myUserID: myID,
                    sessionSeed: seed,
                    focusSlug: focus,
                    affinity: affinity
                )
            }.value
            applyRankedHome(ranked, shuffle: shuffle, remountList: remountList, displayLimit: displayLimit, firstWindow: firstWindow)
            scheduleHubsDensifyIfNeeded()
        }
    }

    /// After the hop paints, expand rails + ranked pool toward Netflix density.
    /// Delay long enough that the navigate frame is done; never reshuffle (that re-froze Hubs).
    private func scheduleHubsDensifyIfNeeded() {
        guard !hubsRailsDense else { return }
        Task(priority: .utility) { @MainActor in
            // Wait until the hop is idle — early densify + poster storm froze Hubs.
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard appState.selectedTab == .hubs else { return }
            if ScrollBudget.isFlinging {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard appState.selectedTab == .hubs else { return }
            }
            hubsRailsDense = true
            rebuildStableHomeLists(shuffle: false, remountList: false)
        }
    }

    /// Partial Fisher–Yates sample so rank input spans the whole catalog, not just `prefix`.
    private static func seededSample(_ items: [CountryPost], cap: Int, seed: UInt64) -> [CountryPost] {
        guard items.count > cap, cap > 0 else { return items }
        var arr = items
        var state = seed == 0 ? 0xC0FFEE : seed
        for i in 0..<cap {
            state = state &* 1_103_515_245 &+ 12_345
            let span = arr.count - i
            let j = i + Int(state % UInt64(max(span, 1)))
            if j > i, j < arr.count { arr.swapAt(i, j) }
        }
        return Array(arr.prefix(cap))
    }

    private func applyRankedHome(
        _ ranked: [CountryPost],
        shuffle: Bool,
        remountList: Bool,
        displayLimit: Int,
        firstWindow: Int
    ) {
        hubsForYouPool = ranked
        var limit = displayLimit
        if shuffle || limit < firstWindow {
            limit = min(firstWindow, max(ranked.count, 0))
        } else {
            limit = min(max(limit, firstWindow), ranked.count)
        }
        hubsDisplayLimit = limit
        let window = Array(ranked.prefix(limit))
        var txn = Transaction()
        txn.disablesAnimations = true
        withTransaction(txn) {
            stableHomeVideos = window
            stableDiscoverVideos = window
        }
        if remountList {
            homeListEpoch &+= 1
        }
        // Rails AFTER the hop paints — sync rebuild on this frame froze navigate-to-Hubs.
        let dense = hubsRailsDense
        Task(priority: dense ? .utility : .userInitiated) { @MainActor in
            try? await Task.sleep(nanoseconds: dense ? 40_000_000 : 1_000_000)
            guard appState.selectedTab == .hubs else { return }
            rebuildCachedHubsRails()
        }
    }

    /// Prefetch N more thin slug pages into the pool while user still scrolls the head.
    private func prefetchNextSlugPages(count: Int) async {
        // Prefetch several pages silently so deep scroll never waits on a cold round-trip.
        let n = max(1, min(count, 8))
        for _ in 0..<n {
            guard appState.selectedTab == .hubs, !hubsCaughtUp else { return }
            await loadMoreActiveShelf()
            if hubsForYouPool.count - hubsDisplayLimit >= Self.hubsMinPoolHeadroom { break }
            if hubsForYouPool.count >= Self.hubsCatalogMemoryCap { break }
        }
        // Thumbs come from settled onAppearRow / grow — no fat butterWarm after every page.
    }

    /// Prefetch earlier than the last row — keep For you dense like Watch related.
    private static let hubsPrefetchRemaining = 32
    private static let hubsMinPoolHeadroom = 96

    /// Endless For you: grow locally first; prefetch network long before the tail.
    private func ensureMoreForYou(around index: Int) {
        guard !hubsCaughtUp else { return }
        let remaining = max(0, stableDiscoverVideos.count - index - 1)
        let nearTail = remaining <= Self.hubsPrefetchRemaining
        let poolHeadroom = hubsForYouPool.count - hubsDisplayLimit
        let shouldPrefetchNetwork = nearTail || poolHeadroom <= Self.hubsMinPoolHeadroom
        guard nearTail || poolHeadroom > 0 || shouldPrefetchNetwork else { return }

        // 1) Grow local pool instantly — never wait on network for the next cells.
        if hubsDisplayLimit < hubsForYouPool.count {
            growForYouDisplay(by: Self.hubsGrowBy, warmThumbs: true)
        }

        // 2) Background top-up — silent, no spinner; queue if busy/flinging.
        guard shouldPrefetchNetwork else { return }
        guard !ScrollBudget.isFlinging, !isLoadingMoreHubs else {
            if ScrollBudget.isFlinging {
                scheduleSettledHubsTopUp()
            } else {
                hubsLoadMoreQueued = true
            }
            return
        }
        Task { @MainActor in
            guard appState.selectedTab == .hubs, !hubsCaughtUp else { return }
            if ScrollBudget.isFlinging {
                scheduleSettledHubsTopUp()
                return
            }
            if hubsDisplayLimit < hubsForYouPool.count {
                growForYouDisplay(by: Self.hubsGrowBy, warmThumbs: true)
            }
            // Two silent pages so For you stays as rich as Watch “More”.
            await loadMoreActiveShelf()
            if hubsForYouPool.count - hubsDisplayLimit < Self.hubsMinPoolHeadroom {
                await loadMoreActiveShelf()
            }
            if hubsDisplayLimit >= hubsForYouPool.count {
                requestMoreHubsLongForm()
            }
        }
    }

    private func growForYouDisplay(by growBy: Int, warmThumbs: Bool) {
        let previous = hubsDisplayLimit
        let next = min(
            hubsForYouPool.count,
            hubsDisplayLimit + max(growBy, Self.hubsGrowBy)
        )
        guard next > hubsDisplayLimit else { return }
        hubsDisplayLimit = next
        let window = Array(hubsForYouPool.prefix(hubsDisplayLimit))
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            stableHomeVideos = window
            stableDiscoverVideos = window
        }
        if warmThumbs {
            let fresh = Array(window.dropFirst(previous).prefix(min(4, Self.hubsGrowBy)))
            let band = fresh.isEmpty ? Array(window.suffix(4)) : fresh
            ImageCache.shared.prefetchHubsListThumbnails(
                band,
                maxPixelSize: YouTubeMediaLayout.hubsListThumbMaxPixel
            )
        }
    }

    /// Mid-fling onAppear skips prefetch — re-warm once settled so thumbs don't stay blank.
    private func scheduleSettledThumbWarm(around index: Int) {
        let shouldStart = hubsSettledThumbWarmIndex == nil
        hubsSettledThumbWarmIndex = index
        guard shouldStart else { return }
        Task { @MainActor in
            defer { hubsSettledThumbWarmIndex = nil }
            for _ in 0..<5 {
                try? await Task.sleep(nanoseconds: 220_000_000)
                if !ScrollBudget.isFlinging { break }
            }
            guard appState.selectedTab == .hubs, !ScrollBudget.isFlinging else { return }
            guard !stableDiscoverVideos.isEmpty else { return }
            let target = hubsSettledThumbWarmIndex ?? index
            let clamped = min(max(0, target), stableDiscoverVideos.count - 1)
            ImageCache.shared.prefetchHubsWindow(
                posts: stableDiscoverVideos,
                around: clamped,
                behind: 1,
                ahead: 2
            )
        }
    }

    private func scheduleSettledHubsTopUp() {
        guard !hubsSettledTopUpQueued else { return }
        hubsSettledTopUpQueued = true
        Task { @MainActor in
            defer { hubsSettledTopUpQueued = false }
            // Wait out fling; retry a few times so endless never dies mid-momentum.
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 280_000_000)
                if !ScrollBudget.isFlinging { break }
            }
            guard appState.selectedTab == .hubs, !ScrollBudget.isFlinging else { return }
            if hubsDisplayLimit < hubsForYouPool.count {
                growForYouDisplay(by: Self.hubsGrowBy, warmThumbs: true)
                return
            }
            guard !isLoadingMoreHubs else {
                hubsLoadMoreQueued = true
                return
            }
            await loadMoreActiveShelf()
            // Shelf may be exhausted — recycle / legacy must still run.
            if hubsDisplayLimit >= hubsForYouPool.count {
                requestMoreHubsLongForm()
            }
        }
    }

    private func requestMoreHubsLongForm() {
        if isLoadingMoreHubs {
            hubsLoadMoreQueued = true
            return
        }
        Task { await loadMoreHubsLongForm() }
    }

    private func loadMoreHubsLongForm() async {
        if isLoadingMoreHubs {
            hubsLoadMoreQueued = true
            return
        }
        isLoadingMoreHubs = true
        defer {
            isLoadingMoreHubs = false
            if hubsLoadMoreQueued {
                hubsLoadMoreQueued = false
                Task { await loadMoreHubsLongForm() }
            }
        }

        let beforeLong = allVideos.filter { PlayPlatformBridge.isHubsForYouLongForm($0) }.count
        var added = 0

        // A) Next slug shelf page (primary — light).
        let page: SlugShelfStore.Page
        if let slug = homeFilter.hubSlug {
            page = await SlugShelfStore.shared.loadMoreShelf(slug)
        } else {
            page = await SlugShelfStore.shared.loadMoreForYou()
        }
        if !page.items.isEmpty {
            let existing = Set(allVideos.map(\.id))
            let fresh = page.items.filter {
                existing.contains($0.id) == false
                    && (PlayPlatformBridge.isHubsForYouLongForm($0) || $0.hasVideo)
            }
            if !fresh.isEmpty {
                softMergeHubCatalog(fresh)
                added += fresh.count
            }
        }

        // B) Still empty → one modest legacy page (never 500×channels).
        if added == 0 {
            let more = await PostsService.shared.loadPlayCatalog(
                globalLimit: 40,
                forceRefresh: false,
                viewerCountry: appState.currentProfile?.countryCode,
                followingIDs: appState.followingIDs,
                fast: true
            )
            if !more.isEmpty {
                let existing = Set(allVideos.map(\.id))
                let fresh = more.filter {
                    existing.contains($0.id) == false
                        && PlayPlatformBridge.isHubsForYouLongForm($0)
                }
                if !fresh.isEmpty {
                    softMergeHubCatalog(Array(fresh.prefix(24)))
                    added += min(fresh.count, 24)
                }
            }
        }

        // C) Ensure display can keep scrolling.
        // softMerge may still be waiting out a fling before rebuilding the pool —
        // force a growth/rebuild here so we never stall at the tail.
        if added > 0 {
            applySoftMergeDisplayGrowth(added: added)
            if hubsDisplayLimit < hubsForYouPool.count {
                growForYouDisplay(by: Self.hubsGrowBy, warmThumbs: true)
            }
        } else if hubsDisplayLimit < hubsForYouPool.count {
            growForYouDisplay(by: Self.hubsGrowBy, warmThumbs: true)
        } else {
            // One more cursor-aware server page (no silent reshuffle of watched IDs).
            let gotFresh = await fetchUnseenHubsPage()
            if !gotFresh {
                hubsCaughtUp = true
            }
        }

        #if DEBUG
        let afterLong = allVideos.filter { PlayPlatformBridge.isHubsForYouLongForm($0) }.count
        print("[Hubs] loadMore before=\(beforeLong) after=\(afterLong) pool=\(hubsForYouPool.count) display=\(hubsDisplayLimit) +\(added) caughtUp=\(hubsCaughtUp)")
        #endif
    }

    /// Fetch a server page of not-yet-shown LongForm. Returns false when inventory is dry.
    @discardableResult
    private func fetchUnseenHubsPage() async -> Bool {
        let shown = Set(hubsForYouPool.map(\.id))
        let page: SlugShelfStore.Page
        if let slug = homeFilter.hubSlug {
            if SlugShelfStore.shared.hasMore(for: slug) {
                page = await SlugShelfStore.shared.loadMoreShelf(slug)
            } else {
                return false
            }
        } else if SlugShelfStore.shared.hasMore(for: SlugShelfStore.forYouKey) {
            page = await SlugShelfStore.shared.loadMoreForYou()
        } else {
            return false
        }
        let fresh = page.items.filter {
            !shown.contains($0.id)
                && (PlayPlatformBridge.isHubsForYouLongForm($0)
                    || PlayPlatformBridge.belongsInHubsCatalog($0)
                    || ($0.hasVideo && !$0.isReel))
        }
        guard !fresh.isEmpty else { return page.nextCursor != nil }
        softMergeHubCatalog(fresh)
        let existingPool = Set(hubsForYouPool.map(\.id))
        let newcomers = fresh.filter { !existingPool.contains($0.id) }
        if !newcomers.isEmpty {
            hubsForYouPool.append(contentsOf: newcomers)
            growForYouDisplay(by: Self.hubsGrowBy, warmThumbs: true)
            hubsCaughtUp = false
            return true
        }
        return page.nextCursor != nil
    }

    private func rebuildContinueAndFollowingShuffled() {
        let history = catalog.historyVideos(from: allVideos)
            .filter { !$0.isReel && PlayPlatformBridge.isHubsForYouLongForm($0) }
        // Resume trail first; pad only if history is thin (still long-form).
        let pool = hubsForYouPool.isEmpty ? allVideos : hubsForYouPool
        let continueSeed = Array(history.prefix(Self.hubsRailCardCount))
        stableContinueWatching = Self.padContinueRail(
            continueSeed,
            target: Self.hubsRailCardCount,
            from: pool
        )
        warmContinueWatchingThumbnails()

        let following = catalog.subscriptionFeed(
            videos: allVideos,
            channels: channels,
            followingIDs: appState.followingIDs
        ).filter { PlayPlatformBridge.isHubsForYouLongForm($0) }
        stableFollowingVideos = Array(Self.pureShuffle(following).prefix(Self.hubsRailCardCount))

        let ch = catalog.subscriptionChannels(channels, followingIDs: appState.followingIDs)
        stableFollowingChannels = Self.pureShuffle(ch)
    }

    /// Every Continue watching card must paint a real poster — never stay black.
    /// Prefetch only the visible lead; LazyHStack loads the rest as you swipe.
    private func warmContinueWatchingThumbnails() {
        let strip = Array(continueWatching.prefix(Self.hubsRailPrefetchCount))
        guard !strip.isEmpty else { return }
        ImageCache.shared.prefetchHubsListThumbnails(
            strip,
            maxPixelSize: YouTubeMediaLayout.hubsListThumbMaxPixel
        )
        Task(priority: .utility) {
            await Frame0PosterResolver.shared.prefetch(postIDs: strip.map(\.id), allowDuringFeedFilm: true)
        }
    }

    private var subscriptionVideos: [CountryPost] {
        if !stableFollowingVideos.isEmpty { return stableFollowingVideos }
        return catalog.subscriptionFeed(
            videos: allVideos,
            channels: channels,
            followingIDs: appState.followingIDs
        )
        .filter { PlayPlatformBridge.isHubsForYouLongForm($0) }
    }

    private var subscriptionChannels: [YouTubeChannel] {
        if !stableFollowingChannels.isEmpty { return stableFollowingChannels }
        return catalog.subscriptionChannels(channels, followingIDs: appState.followingIDs)
    }

    private var searchResults: (videos: [CountryPost], channels: [YouTubeChannel]) {
        catalog.search(query: searchQuery, videos: allVideos, channels: channels)
    }

    /// Mini session is owned by `GlobalHubPlaybackLayer` (any tab).
    private var isMiniPlayback: Bool {
        appState.hubPlaybackPost != nil && !appState.hubPlaybackExpanded
    }

    /// Keep Hubs home covered for the entire expanded watch session (incl. pull/morph).
    /// Revealing home at pull>0 inserted the header + painted the catalog under the film
    /// and stalled minimize on the top-half stage for 1–2 seconds.
    /// Backdrop during morph is the cheap scrim on `GlobalHubPlaybackLayer`, not home.
    private var watchFullyCoveringHome: Bool {
        guard case .watch = route else { return false }
        return appState.hubPlaybackExpanded
    }

    /// Watch overlay opacity — snaps clear once pull/morph starts so canvas never
    /// fades as a grey box behind the continuous film shrinking to mini.
    private var watchOverlayOpacity: Double {
        guard appState.hubPlaybackExpanded else { return 0 }
        let pull = Double(appState.hubPlaybackPullProgress)
        // Snap clear immediately on minimize — fading canvas looked like a grey hole.
        if pull > 0.01 { return 0 }
        return 1
    }

    /// Content under the watch overlay — always kept alive so mini never leaves a white hole.
    @ViewBuilder
    private var underWatchContent: some View {
        switch route {
        case .channel(let channel):
            YouTubeChannelView(
                channel: channel,
                subscriberCount: followerCounts[channel.authorID],
                onBack: { route = nil },
                onOpenVideo: { openVideo($0) }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .library:
            libraryScreen
        case .watch, nil:
            // Home stays mounted even while watching.
            mainContent
        }
    }

    var body: some View {
        GeometryReader { geo in
            // Home always painted under watch. Cover only while fully expanded.
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    if !watchFullyCoveringHome {
                        YouTubeAppHeader(
                            onSearch: { showSearch = true },
                            onLibrary: { openLibrary() }
                        )
                    }
                    underWatchContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Hide home only when watch fully covers — never when mini/pulling.
                .opacity(watchFullyCoveringHome ? 0 : 1)
                .allowsHitTesting(!watchFullyCoveringHome)

                // Drop watch as soon as minimize grab begins (pull≥0.05). Keeping it at
                // opacity 0 still rebuilt related(120) every drag tick → 1–2s morph stall.
                if case .watch(let post) = route,
                   appState.hubPlaybackExpanded,
                   appState.hubPlaybackPullProgress < 0.05 {
                    let watchPost = PlayPlatformBridge.hubWatchPresentation(for: post)
                    // Rich seed from For you pool + catalog — Watch shelf pages more unique
                    // long-form from SlugShelfStore (never modulo-loops a 24-clip list).
                    let relatedSource: [CountryPost] = {
                        var byID: [String: CountryPost] = [:]
                        for p in hubsForYouPool { byID[p.id] = p }
                        for p in allVideos where byID[p.id] == nil { byID[p.id] = p }
                        return Array(byID.values)
                    }()
                    YouTubeWatchView(
                        post: watchPost,
                        channel: channelForWatch(watchPost),
                        related: catalog.relatedVideos(to: watchPost, from: relatedSource, limit: 120),
                        subscriberCount: followerCounts[watchPost.authorID],
                        embedsPlayer: false,
                        onBack: { closeWatch(minimize: true) },
                        onOpenVideo: { openVideo($0) },
                        onOpenChannel: { openChannel($0) }
                    )
                    .id("hub-watch-\(watchPost.id)")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .frame(
                width: geo.size.width > 0 ? geo.size.width : nil,
                height: geo.size.height > 0 ? geo.size.height : nil
            )
        }
        .screenBackground()
        .toolbar(.hidden, for: .navigationBar)
        .refreshable {
            await loadVideos(forceRefresh: true, mode: .full)
            refreshHubsVisitShuffle(remountList: true)
        }
        .task(id: appState.contentLoadGeneration) {
            // Coalesce launch/share generation bumps — avoid cancelling for-you mid-flight.
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }

            // Fresh mark every task run — markIfAbsent made hubs_first_useful look like minutes
            // when the tab stayed mounted and .task re-fired later.
            PerformanceTelemetry.mark("hubs_task_start")
            await consumePendingLivingVideoIfNeeded()
            // Off-tab / cold dual-mount: do nothing until Hubs is selected.
            guard appState.selectedTab == .hubs else { return }
            paintInstantHubsIfPossible()
            if !allVideos.isEmpty {
                PerformanceTelemetry.milestone(
                    "hubs_first_useful",
                    surface: "hubs",
                    from: "hubs_task_start",
                    meta: ["source": "session_or_cache"]
                )
            }
            // Never remount LazyVStack on every content generation — that froze Hubs scroll.
            if !allVideos.isEmpty, stableDiscoverVideos.isEmpty {
                rebuildStableHomeLists(shuffle: false, remountList: false)
            }

            // Already useful: first frame stays light. Network soft-refresh later (or skip).
            if hubsShellIsUseful {
                PerformanceTelemetry.milestone(
                    "hubs_interactive",
                    surface: "hubs",
                    from: "hubs_task_start",
                    meta: ["path": "painted_skip_storm"]
                )
                AdsService.shared.prefetchServe(
                    placement: "video",
                    countryCode: appState.currentProfile?.countryCode
                )
                await consumePendingRoutingIfNeeded()
                scheduleSoftHubsRefreshIfNeeded()
                return
            }

            // Cold empty: yield one frame after instant paint, then fetch (was 280ms — felt stuck).
            try? await Task.sleep(nanoseconds: 48_000_000)
            guard !Task.isCancelled, appState.selectedTab == .hubs else { return }
            await loadVideos(forceRefresh: false, mode: .fast)
            guard !Task.isCancelled else { return }
            if hubsForYouPool.count < Self.hubsFirstWindow || stableDiscoverVideos.isEmpty {
                rebuildStableHomeLists(shuffle: false, remountList: false)
            }
            butterWarmHubCatalog(Array(stableDiscoverVideos.prefix(2)))
            lastHubsSoftRefreshAt = Date()
            // Next video open should hit AdServeCache, not a cold GraphQL spinner.
            AdsService.shared.prefetchServe(
                placement: "video",
                countryCode: appState.currentProfile?.countryCode
            )
            PerformanceTelemetry.milestone(
                "hubs_interactive",
                surface: "hubs",
                from: "hubs_task_start",
                meta: ["longForm": "\(allVideos.filter { !$0.isReel }.count)"]
            )
            await consumePendingRoutingIfNeeded()
            scheduleDeferredFullCatalogWarm()
        }
        .onAppear {
            syncRouteFromHubSession()
            Task { await consumePendingLivingVideoIfNeeded() }
            guard appState.selectedTab == .hubs else { return }
            paintInstantHubsIfPossible()
            EngagementTracker.shared.hubsOpened()
            // Don’t kick a second loadVideos / butterWarm here — `.task(id:)` owns first paint.
        }
        .onChange(of: appState.selectedTab) { _, tab in
            guard tab == .hubs else { return }
            EngagementTracker.shared.hubsOpened()
            paintInstantHubsIfPossible()
            isLoading = false
            // Maximize / mini handoff: never reshuffle (that lagged tab switches + expand).
            if appState.hubPlaybackPost != nil {
                syncRouteFromHubSession()
                return
            }
            // Already painted: zero warm/reload — hop must feel instant.
            // Fresh mix after a real away is owned by hubsFreshSessionToken.
            if hubsShellIsUseful {
                AdsService.shared.prefetchServe(
                    placement: "video",
                    countryCode: appState.currentProfile?.countryCode
                )
                scheduleSoftHubsRefreshIfNeeded()
                return
            }
            guard allVideos.isEmpty else { return }
            Task { @MainActor in
                await loadVideos(forceRefresh: false, mode: .fast)
                butterWarmHubCatalog(Array(stableDiscoverVideos.prefix(2)))
                AdsService.shared.prefetchServe(
                    placement: "video",
                    countryCode: appState.currentProfile?.countryCode
                )
            }
        }
        .onChange(of: appState.hubsFreshSessionToken) { _, token in
            guard token > 0 else { return }
            guard appState.selectedTab == .hubs else { return }
            guard appState.hubPlaybackPost == nil else { return }
            Task { @MainActor in
                hubsEndlessCycle = 0
                hubsCaughtUp = false
                errorMessage = nil
                // Keep densify state if the shell is already painted — resetting rails
                // mid-hop was a tab-switch freeze.
                if allVideos.isEmpty {
                    isLoading = true
                    await loadVideos(forceRefresh: false, mode: .fast)
                }
                if hubsShellIsUseful {
                    // Light reshuffle only — no remount, no densify reset, no network storm.
                    refreshHubsVisitShuffle(remountList: false)
                    lastHubsSoftRefreshAt = Date()
                    return
                }
                hubsRailsDense = false
                refreshHubsVisitShuffle(remountList: false)
                warmContinueWatchingThumbnails()
                lastHubsSoftRefreshAt = Date()
                Task(priority: .utility) {
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    guard appState.selectedTab == .hubs, appState.hubPlaybackPost == nil else { return }
                    await loadVideos(forceRefresh: false, mode: .fast)
                }
            }
        }
        .onChange(of: homeFilter) { _, filter in
            // Chip change = load **that slug page only** (not re-filter a fat catalog).
            EngagementTracker.shared.hubShelfSelected(filter.rawValue)
            hubsCaughtUp = false
            Task { @MainActor in
                isLoading = allVideos.isEmpty
                let page: SlugShelfStore.Page
                if let slug = filter.hubSlug {
                    page = await SlugShelfStore.shared.loadShelf(slug, force: false)
                } else {
                    page = await SlugShelfStore.shared.loadForYou(force: false)
                }
                if !page.items.isEmpty {
                    let filtered = BlockService.shared.filterPosts(page.items)
                        .filter {
                            PlayPlatformBridge.isHubsForYouLongForm($0)
                                || PlayPlatformBridge.belongsInHubsCatalog($0)
                                || ($0.hasVideo && !$0.isReel)
                        }
                    // Paint the first slug page immediately — densify in the background.
                    applyHubCatalog(
                        filtered,
                        shuffle: true,
                        persist: true,
                        remountList: true
                    )
                    butterWarmHubCatalog(filtered)
                    isLoading = false
                    SlugShelfStore.shared.warmNeighbor(of: filter.hubSlug ?? page.slugsUsed.first)
                    if let slug = filter.hubSlug, filtered.count < Self.hubsFirstWindow {
                        Task(priority: .utility) {
                            await densifyActiveSlugShelf(slug, target: Self.hubsFirstWindow)
                        }
                    }
                } else {
                    // Offline / empty shelf — rank whatever we already hold for this slug.
                    rebuildStableHomeLists(shuffle: true, remountList: true)
                    isLoading = false
                }
            }
        }
        .onChange(of: route) { oldRoute, newRoute in
            // Reshuffle only when intentionally leaving channel/library → home.
            // Minimize (watch → nil) must NOT remount For you — that was the white lag.
            guard newRoute == nil, let oldRoute, appState.selectedTab == .hubs else { return }
            switch oldRoute {
            case .watch:
                return
            case .channel, .library:
                if !allVideos.isEmpty {
                    refreshHubsVisitShuffle(remountList: true)
                }
            }
        }
        .onChange(of: appState.hubPlaybackPost?.id) { _, _ in
            syncRouteFromHubSession()
        }
        .onChange(of: appState.hubPlaybackExpanded) { _, _ in
            syncRouteFromHubSession()
        }
        .onChange(of: appState.pendingLivingVideoID) { _, newID in
            guard newID != nil else { return }
            Task { await consumePendingLivingVideoIfNeeded() }
        }
        .onChange(of: appState.pendingLivingVideo?.id) { _, newID in
            guard newID != nil else { return }
            Task { await consumePendingLivingVideoIfNeeded() }
        }
        .onChange(of: appState.pendingPlayTab) { _, tab in
            guard let tab else { return }
            applyPendingPlayTab(tab)
            appState.pendingPlayTab = nil
        }
        .onChange(of: appState.pendingPlayChannelAuthorID) { _, authorID in
            guard authorID != nil else { return }
            Task { await consumePendingChannelIfNeeded() }
        }
        .onChange(of: appState.pendingPlayChannelUsername) { _, username in
            guard username != nil else { return }
            Task { await consumePendingChannelIfNeeded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .userPostsDidChange)) { notification in
            // Only intentional Hubs channel publishes join the Hubs catalog.
            // Feed shares of Archive/Sparks must never land in For you.
            guard let created = notification.userInfo?["post"] as? CountryPost,
                  catalog.livingEligible(created),
                  PlayPlatformBridge.belongsInHubsCatalog(created),
                  PlayPlatformBridge.isHubChannelUpload(created) || created.isHubSeedVideo,
                  !allVideos.contains(where: { $0.id == created.id })
            else { return }
            allVideos.insert(created, at: 0)
            rebuildChannels()
        }
        .sheet(isPresented: $showSearch) {
            YouTubeSearchSheet(
                query: $searchQuery,
                videos: searchResults.videos,
                channels: searchResults.channels,
                onSelectVideo: { post in
                    showSearch = false
                    openVideo(post)
                },
                onSelectChannel: { channel in
                    showSearch = false
                    openChannel(channel)
                }
            )
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        if isLoading && allVideos.isEmpty {
            ProgressView(MatteryaCopy.loadingHubs)
                .tint(Theme.accentBright)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError = errorMessage, allVideos.isEmpty {
            // Retry affordance — first-open races used to strand users on unavailable.
            ContentUnavailableView(
                MatteryaCopy.hubsUnavailable,
                systemImage: "globe.americas",
                description: Text(loadError)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                Button("Try again") {
                    errorMessage = nil
                    isLoading = true
                    Task {
                        SlugShelfStore.shared.newSession()
                        await loadVideos(forceRefresh: true, mode: .fast)
                        refreshHubsVisitShuffle(remountList: false)
                        await prefetchNextSlugPages(count: 2)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accentBright)
                .padding(.bottom, 40)
            }
        } else {
            homeScreen
        }
    }

    private var homeScreen: some View {
        VStack(spacing: 0) {
            // Brand + Library live in YouTubeAppHeader — no second “Matterya Hubs” title row.
            if homeScreenIsEmpty {
                ContentUnavailableView(
                    "No videos here yet",
                    systemImage: "globe.americas",
                    description: Text(MatteryaCopy.hubsPublishHint)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 28) {
                            // Netflix-style: hero + horizontal rails. Categories are rows, not chips.
                            if let hero = hubsHeroPost {
                                hubsHeroBillboard(hero)
                                    .padding(.bottom, 6)
                            }

                            if !continueWatching.isEmpty {
                                hubsNetflixRail(
                                    title: "Continue watching",
                                    posts: Array(continueWatching.prefix(Self.hubsRailCardCount)),
                                    cardWidth: Self.hubsRailCardWidth
                                )
                            }

                            if let because = cachedBecauseYouWatched, !because.posts.isEmpty {
                                hubsNetflixRail(
                                    title: because.title,
                                    posts: because.posts,
                                    cardWidth: Self.hubsRailCardWidth
                                )
                            }

                            if !cachedPeopleRail.isEmpty {
                                hubsNetflixRail(
                                    title: "From people like you",
                                    posts: cachedPeopleRail,
                                    cardWidth: Self.hubsPeopleRailCardWidth,
                                    onNearEnd: {
                                        ensureMoreForYou(around: max(0, stableDiscoverVideos.count - 1))
                                    }
                                )
                            }

                            if !subscriptionChannels.isEmpty || !subscriptionVideos.isEmpty {
                                followingNetflixSection
                                    .id(PlayScrollAnchor.subscriptions)
                            }

                            // Sparks strip stays on Feed/Sparks — embedding it here remounted
                            // short-form thumbs on every Hubs hop and made navigation feel heavy.

                            // Vibe rows (former chips) — cached so body updates don't refilter the pool.
                            ForEach(cachedVibeRails, id: \.slug) { rail in
                                hubsNetflixRail(
                                    title: rail.title,
                                    posts: rail.posts,
                                    cardWidth: Self.hubsRailCardWidth
                                )
                            }

                            // Endless Netflix rows — chunk the For-you pool into more shelves
                            // as you scroll (pure horizontal cinema, no vertical list).
                            ForEach(cachedMoreWatchRails, id: \.id) { rail in
                                hubsNetflixRail(
                                    title: rail.title,
                                    posts: rail.posts,
                                    cardWidth: Self.hubsRailCardWidth
                                )
                            }

                            Color.clear
                                .frame(height: 1)
                                .onAppear {
                                    let tail = max(0, stableDiscoverVideos.count - 1)
                                    ensureMoreForYou(around: tail)
                                    if !hubsCaughtUp, hubsDisplayLimit >= hubsForYouPool.count {
                                        requestMoreHubsLongForm()
                                    }
                                }
                        }
                        .padding(.top, 4)
                        .padding(.bottom, isMiniPlayback ? YouTubeMiniPlayerBar.contentBottomInset : 20)
                    }
                    .scrollDismissesKeyboard(.immediately)
                    .onChange(of: scrollToSubscriptions) { _, shouldScroll in
                        guard shouldScroll else { return }
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo(PlayScrollAnchor.subscriptions, anchor: .top)
                        }
                        scrollToSubscriptions = false
                    }
                }
            }
        }
        .onAppear {
            // Netflix home always browses the mixed For you stream (no category chips).
            if homeFilter != .all {
                homeFilter = .all
            }
        }
    }

    // MARK: - Netflix-style Hubs home (UGC)

    private var hubsHeroPost: CountryPost? {
        continueWatching.first
            ?? stableDiscoverVideos.first
            ?? hubsForYouPool.first
            ?? allVideos.first { PlayPlatformBridge.isHubsForYouLongForm($0) }
    }

    private struct HubsVibeRail: Sendable {
        let slug: String
        let title: String
        let posts: [CountryPost]
    }

    private struct HubsMoreRail: Identifiable, Sendable {
        let id: String
        let title: String
        let posts: [CountryPost]
    }

    /// True when Hubs can paint without a network round-trip.
    /// When seed catalog is hidden, never treat sticky local LongForm as "useful".
    /// Default `true` matches server `DEFAULT_FLAGS` — `false` blocked instant paint until
    /// remote config loaded and made every Hubs hop feel cold.
    private var hubsShellIsUseful: Bool {
        if ReviewThinCatalog.isActive { return false }
        guard RemoteConfigClient.bool("seed_catalog_public", default: true) else { return false }
        return !stableDiscoverVideos.isEmpty && hubsForYouPool.count >= 8
    }

    /// Wipe in-memory + disk Hubs LongForm so Review doesn't keep showing pipeline videos.
    private func clearHubsCatalogForReview() {
        allVideos = []
        stableDiscoverVideos = []
        hubsForYouPool = []
        hubsDisplayLimit = 0
        hubsCaughtUp = true
        sparksStrip = []
        PostsService.shared.clearHubsSessionCatalog()
        ContentCache.shared.invalidate(.livingVideos)
        SlugShelfStore.shared.newSession()
    }

    /// Cheap media fingerprint for rail dedupe — avoid `homeFeedContentKey` regex on the hop.
    private static func hubsRailMediaKey(_ post: CountryPost) -> String {
        if let r2 = post.mediaPayload?.r2Key?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           !r2.isEmpty {
            return "r2:\(r2)"
        }
        if let url = post.playableVideoURL?.absoluteString
            ?? post.mediaURL
            ?? post.mediaPayload?.primaryURL {
            let bare = url.split(separator: "?").first.map(String.init) ?? url
            return "media:\(bare.lowercased())"
        }
        return "id:\(post.id.lowercased())"
    }

    private func rebuildCachedHubsRails() {
        let heroID = hubsHeroPost?.id
        let ranked = hubsForYouPool.isEmpty ? stableDiscoverVideos : hubsForYouPool
        let railN = Self.hubsRailCardCount
        // Product: every painted row aims for 15. Soft floor only on the first thin hop.
        // After densify: hard floor of 15 — skip thin categories, pick the next library slug.
        let minRail = hubsRailsDense ? railN : min(10, railN)
        let vibeCount = hubsRailsDense ? Self.hubsVibeRailCount : Self.hubsVibeRailCountFirstPaint
        let moreRows = hubsRailsDense ? Self.hubsMoreRailRows : Self.hubsMoreRailRowsFirstPaint
        // Affinity from Continue strip only — never walk the full catalog on the hop.
        let affinity = catalog.watchAffinity(from: Array(continueWatching.prefix(24)))

        // ONE-PASS slug buckets (ranked order). Never re-scan catalog per slug —
        // that O(slugs×N) path froze first navigate into Hubs.
        var buckets: [String: [CountryPost]] = [:]
        buckets.reserveCapacity(24)
        var mediaKeys: [String: String] = [:]
        mediaKeys.reserveCapacity(ranked.count + 16)
        func mediaKey(_ post: CountryPost) -> String {
            if let cached = mediaKeys[post.id] { return cached }
            let key = Self.hubsRailMediaKey(post)
            mediaKeys[post.id] = key
            return key
        }
        var bucketSeenMedia: [String: Set<String>] = [:]
        for post in ranked {
            guard PlayPlatformBridge.isHubsForYouLongForm(post) || (post.hasVideo && !post.isReel) else { continue }
            let slug = YouTubeCatalogService.parentHubSlug(for: post)
            let key = mediaKey(post)
            var seen = bucketSeenMedia[slug] ?? []
            guard seen.insert(key).inserted else { continue }
            bucketSeenMedia[slug] = seen
            var list = buckets[slug] ?? []
            // Cap per bucket — densify can refill; hop must stay O(n).
            if list.count < railN * 2 {
                list.append(post)
                buckets[slug] = list
            }
        }

        var claimedIDs = Set([heroID].compactMap { $0 })
        var claimedMedia = Set<String>()
        if let hero = hubsHeroPost {
            claimedMedia.insert(mediaKey(hero))
        }
        for post in continueWatching.prefix(railN) {
            claimedIDs.insert(post.id)
            claimedMedia.insert(mediaKey(post))
        }

        func claim(_ posts: [CountryPost], limit: Int) -> [CountryPost] {
            var out: [CountryPost] = []
            out.reserveCapacity(min(limit, posts.count))
            for post in posts {
                guard !claimedIDs.contains(post.id) else { continue }
                let key = mediaKey(post)
                guard !claimedMedia.contains(key) else { continue }
                claimedIDs.insert(post.id)
                claimedMedia.insert(key)
                out.append(post)
                if out.count >= limit { break }
            }
            return out
        }

        // Because you watched — dense only; same-slug from buckets (no relatedVideos over allVideos).
        if hubsRailsDense {
            let seed =
                continueWatching.first
                ?? appState.hubPlaybackPost
            if let seed {
                claimedIDs.insert(seed.id)
                claimedMedia.insert(mediaKey(seed))
                let seedSlug = YouTubeCatalogService.parentHubSlug(for: seed)
                let related = (buckets[seedSlug] ?? []).filter { $0.id != seed.id }
                let becausePosts = claim(related, limit: railN)
                if becausePosts.count >= minRail {
                    cachedBecauseYouWatched = HubsMoreRail(
                        id: "because-\(seed.id)",
                        title: Self.becauseYouWatchedTitle(for: seed),
                        posts: becausePosts
                    )
                } else {
                    cachedBecauseYouWatched = nil
                }
            } else {
                cachedBecauseYouWatched = nil
            }
        } else {
            cachedBecauseYouWatched = nil
        }

        var slugOrder = HubVideoSeedService.hubOrder
        if !affinity.isEmpty {
            slugOrder.sort {
                let wa = affinity.slugWeight($0)
                let wb = affinity.slugWeight($1)
                if abs(wa - wb) > 0.01 { return wa > wb }
                return $0 < $1
            }
        }
        let extras = buckets.keys.filter { !slugOrder.contains($0) }
            .sorted { affinity.slugWeight($0) > affinity.slugWeight($1) }
        slugOrder.append(contentsOf: extras)

        // Leftovers used to pad a near-full rail up to the product floor of 15.
        func padToRailN(_ seed: [CountryPost]) -> [CountryPost] {
            guard seed.count < railN else { return Array(seed.prefix(railN)) }
            var out = seed
            let filler = ranked.filter {
                !claimedIDs.contains($0.id) && !claimedMedia.contains(mediaKey($0))
            }
            let extra = claim(filler, limit: railN - out.count)
            out.append(contentsOf: extra)
            return out
        }

        var vibe: [HubsVibeRail] = []
        for slug in slugOrder {
            guard vibe.count < vibeCount else { break }
            let seed = buckets[slug] ?? []
            var posts = claim(seed, limit: railN)
            // Pad toward 15 from unclaimed ranked leftovers (still unique media).
            if posts.count < railN, posts.count >= max(4, minRail - 4) {
                posts = padToRailN(posts)
            }
            // Thin category — leave unclaimed leftovers for later rails; try next library slug.
            // First hop accepts soft floor; dense requires the full 15.
            guard posts.count >= minRail else {
                for post in posts {
                    claimedIDs.remove(post.id)
                    claimedMedia.remove(mediaKey(post))
                }
                continue
            }
            let title = YouTubeHomeFilter(rawValue: slug)?.title ?? slug.capitalized
            vibe.append(HubsVibeRail(slug: slug, title: title, posts: Array(posts.prefix(railN))))
        }
        cachedVibeRails = vibe

        let peopleCandidates = ranked.filter {
            !claimedIDs.contains($0.id) && !claimedMedia.contains(mediaKey($0))
        }
        cachedPeopleRail = Array(padToRailN(claim(peopleCandidates, limit: railN)).prefix(railN))

        var more: [HubsMoreRail] = []
        let rest = ranked.filter {
            !claimedIDs.contains($0.id) && !claimedMedia.contains(mediaKey($0))
        }
        let fillerTitles = [
            "Fresh uploads", "Keep browsing", "More to watch", "Popular now",
            "Still more", "Worth another look", "Deep cuts", "Browse all",
        ]
        var offset = 0
        var row = 0
        let moreFloor = hubsRailsDense ? railN : max(6, minRail)
        while offset < rest.count, row < moreRows {
            let window = Array(rest[offset..<min(offset + railN * 2, rest.count)])
            var slice = claim(window, limit: railN)
            if slice.count < railN, slice.count >= moreFloor {
                slice = padToRailN(slice)
            }
            offset += railN
            guard slice.count >= moreFloor else { break }
            let title = fillerTitles[min(row, fillerTitles.count - 1)]
            more.append(HubsMoreRail(id: "more-\(row)", title: title, posts: Array(slice.prefix(railN))))
            row += 1
        }
        cachedMoreWatchRails = more
    }

    /// “Because you watched Midnight train…” — keeps the rail title readable.
    private static func becauseYouWatchedTitle(for post: CountryPost) -> String {
        let raw = (post.displayHeadline ?? post.displayTitle ?? post.displayBody)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        guard !cleaned.isEmpty else { return "Because you watched" }
        let maxChars = 42
        if cleaned.count <= maxChars {
            return "Because you watched \(cleaned)"
        }
        let trimmed = String(cleaned.prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return "Because you watched \(trimmed)…"
    }

    /// Background soft refresh after a painted hop — never on the navigate critical path.
    private func scheduleSoftHubsRefreshIfNeeded() {
        let due = Date().timeIntervalSince(lastHubsSoftRefreshAt) >= Self.hubsSoftRefreshInterval
        guard due else { return }
        Task(priority: .utility) {
            // Stay off the hop frame — 1.4s so tab morph + first scroll settle first.
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard appState.selectedTab == .hubs, appState.hubPlaybackPost == nil else { return }
            guard Date().timeIntervalSince(lastHubsSoftRefreshAt) >= Self.hubsSoftRefreshInterval else { return }
            lastHubsSoftRefreshAt = Date()
            await loadVideos(forceRefresh: false, mode: .fast)
            scheduleDeferredFullCatalogWarm()
        }
    }

    /// Pull thin pages for each vibe slug so R2 long-form fills Netflix shelves.
    private func densifyVibeShelvesFromNetwork() async {
        guard appState.selectedTab == .hubs, appState.hubPlaybackPost == nil else { return }
        for slug in HubVideoSeedService.hubOrder {
            guard appState.selectedTab == .hubs else { return }
            let page = await SlugShelfStore.shared.loadShelf(slug, force: false)
            let filtered = BlockService.shared.filterPosts(page.items)
                .filter {
                    PlayPlatformBridge.isHubsForYouLongForm($0)
                        || PlayPlatformBridge.belongsInHubsCatalog($0)
                        || ($0.hasVideo && !$0.isReel)
                }
            if !filtered.isEmpty {
                softMergeHubCatalog(filtered)
                ImageCache.shared.prefetchHubsListThumbnails(
                    Array(filtered.prefix(Self.hubsRailPrefetchCount)),
                    maxPixelSize: YouTubeMediaLayout.hubsListThumbMaxPixel
                )
                Task {
                    await Frame0PosterResolver.shared.prefetch(
                        postIDs: Array(filtered.prefix(Self.hubsRailPrefetchCount).map(\.id)),
                        allowDuringFeedFilm: true
                    )
                }
            }
            // Sparse slug — one more page before moving on (floor is hubsRailCardCount).
            if filtered.count < Self.hubsRailCardCount, SlugShelfStore.shared.hasMore(for: slug) {
                let more = await SlugShelfStore.shared.loadMoreShelf(slug)
                let extra = BlockService.shared.filterPosts(more.items)
                    .filter { PlayPlatformBridge.isHubsForYouLongForm($0) || ($0.hasVideo && !$0.isReel) }
                if !extra.isEmpty { softMergeHubCatalog(extra) }
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        rebuildStableHomeLists(shuffle: false, remountList: false)
    }

    private func hubsHeroBillboard(_ post: CountryPost) -> some View {
        Button {
            openVideo(post)
        } label: {
            ZStack(alignment: .bottomLeading) {
                YouTubeVideoThumbnail(
                    post: post,
                    maxPixelSize: 900,
                    showsPlayIcon: false,
                    frameStyle: .card,
                    embedsFrame: false,
                    extractFrameIfNeeded: false,
                    showsHubBadge: false
                )
                .frame(maxWidth: .infinity)
                // Cinema billboard — warm band stays tiny; decode size is visual only.
                .frame(height: min(320, max(260, UIScreen.main.bounds.width * 0.72)))
                .clipped()

                LinearGradient(
                    colors: [
                        .clear,
                        Theme.ink.opacity(0.08),
                        Theme.ink.opacity(0.55),
                        Theme.ink.opacity(0.92),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack(alignment: .leading, spacing: 12) {
                    Text("People's cinema")
                        .font(.caption.weight(.bold))
                        .tracking(1.2)
                        .foregroundStyle(Theme.paper.opacity(0.78))
                        .textCase(.uppercase)
                    Text(post.displayHeadline ?? post.displayTitle ?? "Watch now")
                        .font(.title.weight(.bold))
                        .foregroundStyle(Theme.paper)
                        .lineLimit(2)
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                    HStack(spacing: 12) {
                        Label("Play", systemImage: "play.fill")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(Theme.ink)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 11)
                            .background(Theme.paper, in: Capsule())
                        if let name = ContentSanitizer.clean(post.author?.displayName)
                            ?? ContentSanitizer.clean(post.author?.username) {
                            Text(name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.paper.opacity(0.9))
                                .lineLimit(1)
                        }
                    }
                }
                .padding(22)
            }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(.horizontal, Theme.pagePadding)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play featured video")
    }

    private func hubsNetflixRail(
        title: String,
        posts: [CountryPost],
        cardWidth: CGFloat,
        onNearEnd: (() -> Void)? = nil
    ) -> some View {
        // Netflix-wide cards; rail loops endlessly sideways (lean unique set × 3 cycles).
        let railPosts = Array(posts.prefix(Self.hubsRailCardCount))
        let rowHeight = HubsShelfThumbCard.rowHeight(width: cardWidth, showsMetadata: true)
        return VStack(alignment: .leading, spacing: 12) {
            if !title.isEmpty {
                Text(title)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.pagePadding)
            }

            HubsLoopingHorizontalRail(
                posts: railPosts,
                spacing: 14,
                rowHeight: rowHeight,
                onNearEnd: onNearEnd
            ) { post, _ in
                HubsShelfThumbCard(
                    post: post,
                    width: cardWidth,
                    showsMetadata: true,
                    titleFont: .subheadline.weight(.semibold),
                    extractFrameIfNeeded: false,
                    onTap: { openVideo(post) }
                )
            }
        }
    }

    /// Pad Continue watching toward the rail floor — history first, then affinity-ranked long-form.
    /// Dedupe by media fingerprint so the same clip from two channels never sits adjacent.
    private static func padContinueRail(
        _ seed: [CountryPost],
        target: Int,
        from rankedPool: [CountryPost]
    ) -> [CountryPost] {
        var out: [CountryPost] = []
        var seenIDs = Set<String>()
        var seenMedia = Set<String>()
        for post in seed {
            guard seenIDs.insert(post.id).inserted else { continue }
            guard seenMedia.insert(post.homeFeedContentKey).inserted else { continue }
            out.append(post)
            if out.count >= target { return out }
        }
        for post in rankedPool {
            guard PlayPlatformBridge.isHubsForYouLongForm(post) else { continue }
            guard seenIDs.insert(post.id).inserted else { continue }
            guard seenMedia.insert(post.homeFeedContentKey).inserted else { continue }
            out.append(post)
            if out.count >= target { break }
        }
        return out
    }

    private var followingNetflixSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Following")
                .font(.title3.weight(.bold))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, Theme.pagePadding)

            if !subscriptionChannels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(subscriptionChannels) { channel in
                            Button {
                                openChannel(channel)
                            } label: {
                                VStack(spacing: 6) {
                                    AvatarView(url: channel.author?.avatarURL, seed: channel.authorID, size: 56)
                                    Text(channel.title)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(1)
                                        .frame(width: 72)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Theme.pagePadding)
                }
            }

            if !subscriptionVideos.isEmpty {
                hubsNetflixRail(
                    title: "",
                    posts: Array(subscriptionVideos.prefix(Self.hubsRailCardCount)),
                    cardWidth: Self.hubsRailCardWidth
                )
            }
        }
    }

    private var homeScreenIsEmpty: Bool {
        if homeFilter == .all {
            return continueWatching.isEmpty
                && subscriptionVideos.isEmpty
                && playReels.isEmpty
                && discoverVideos.isEmpty
        }
        return homeVideos.isEmpty
    }

    private var followingPreviewVideos: [CountryPost] {
        Array(subscriptionVideos.prefix(3))
    }

    private var followingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            hubsSectionHeader("Following")

            if !subscriptionChannels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(subscriptionChannels) { channel in
                            Button {
                                openChannel(channel)
                            } label: {
                                VStack(spacing: 6) {
                                    AvatarView(url: channel.author?.avatarURL, seed: channel.authorID, size: 52)
                                    Text(channel.title)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(1)
                                        .frame(width: 72)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Theme.pagePadding)
                }
            }

            ForEach(followingPreviewVideos) { post in
                YouTubeVideoListRow(post: post) {
                    openVideo(post)
                }
                .padding(.bottom, 4)
            }
        }
    }

    private func hubsSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.inkMuted)
            .textCase(.uppercase)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.pagePadding)
    }

    private var homeReelsStrip: some View {
        // Full Sparks rail from catalog + strip — not a 10-item toy list.
        let fromCatalog = playReels
        let rail: [CountryPost] = {
            if !sparksStrip.isEmpty { return sparksStrip }
            return Array(fromCatalog.prefix(36))
        }()
        return SparksHorizontalStrip(
            posts: rail,
            onOpen: { post in
                openReelsPlayback(starting: post, seed: rail + fromCatalog)
            },
            onBrandTap: {
                openReelsPlayback(starting: rail.first ?? fromCatalog.first, seed: rail + fromCatalog)
            }
        )
        // Stable id — remounting the whole strip on every shuffle froze Hubs scroll.
        .id("hubs-sparks-strip")
        .onAppear {
            for post in rail.prefix(4) {
                if let url = post.playableVideoURL, ArchiveVideoPlayback.isArchiveURL(url) {
                    ArchiveVideoPlayback.warmResolve(url)
                }
            }
        }
    }

    /// Sparks rail: pure shuffle every call — no sticky discovery rank until algorithm lands.
    private func reshuffleSparksStrip() async {
        if ReviewThinCatalog.isActive {
            sparksStrip = []
            return
        }
        var seen = Set<String>()
        var pool: [CountryPost] = []

        func take(_ posts: [CountryPost], cap: Int) {
            for post in Self.pureShuffle(posts) {
                guard post.playableVideoURL != nil else { continue }
                guard seen.insert(post.id).inserted else { continue }
                pool.append(post)
                if pool.count >= cap { return }
            }
        }

        // 1) Catalog sparks (shuffled).
        take(playReels, cap: 48)

        // 2) Channel sparks top-up.
        if pool.count < 24 {
            let channelSparks = await PostsService.shared.fetchFocusMarketHubSparks(limitPerAuthor: 80)
            take(channelSparks, cap: 48)
        }

        // 3) General reels feed top-up.
        if pool.count < 16 {
            let network = await PostsService.shared.loadReelsFeed(
                globalLimit: 64,
                viewerCountry: appState.currentProfile?.countryCode,
                followingIDs: appState.followingIDs
            )
            take(network, cap: 48)
        }

        if pool.count < 8 {
            let seed = UInt64.random(in: 1...UInt64.max)
                ^ UInt64(Date().timeIntervalSince1970 * 1_000)
            let seeds = await HubVideoSeedService.shared.sparkSeedVideos(limit: 40, shuffleSeed: seed)
            take(seeds, cap: 48)
        }

        // Final pure shuffle of the assembled pool (different order every visit).
        let next = Self.pureShuffle(pool)
        await MainActor.run {
            if !next.isEmpty {
                var byID = Dictionary(allVideos.map { ($0.id, $0) }, uniquingKeysWith: { _, n in n })
                for post in next { byID[post.id] = post }
                let merged = Array(byID.values)
                allVideos = merged
                PostsService.shared.rememberHubsSessionCatalog(merged)
                rebuildChannels()
            }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { sparksStrip = next }
            // Thumbs only — no AV warm on Hubs Sparks strip (freezes For you scroll).
            ImageCache.shared.prefetchFeedMedia(Array(next.prefix(8)), maxPixelSize: 320)
        }
    }

    /// Full-screen library inside Hubs (same pattern as channel / watch — not a bottom sheet).
    private var libraryScreen: some View {
        VStack(spacing: 0) {
            libraryTopBar

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(YouTubeLibrarySection.allCases) { section in
                        Button {
                            librarySection = section
                        } label: {
                            // Text-only chips — fixed height so selection never resizes the bar.
                            Text(section.title)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .pillTab(isSelected: librarySection == section)
                    }
                }
                .frame(height: 40)
                .padding(.horizontal, Theme.pagePadding)
                .padding(.vertical, 4)
            }
            .frame(height: 48)
            .overlay(alignment: .bottom) {
                Theme.divider.frame(height: 0.5)
            }

            if libraryVideos.isEmpty {
                libraryEmptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 22) {
                        if librarySection == .reels {
                            // 3 equal columns, each cell locked to 9:16 — no size jitter.
                            LazyVGrid(
                                columns: Array(
                                    repeating: GridItem(.flexible(minimum: 0), spacing: 8),
                                    count: 3
                                ),
                                alignment: .center,
                                spacing: 8
                            ) {
                                ForEach(libraryVideos) { post in
                                    PlayReelTile(post: post) {
                                        openFromLibrary(post)
                                    }
                                }
                            }
                            .padding(.horizontal, Theme.pagePadding)
                        } else {
                            ForEach(libraryVideos) { post in
                                YouTubeVideoListRow(post: post) {
                                    openFromLibrary(post)
                                }
                            }
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, isMiniPlayback ? YouTubeMiniPlayerBar.contentBottomInset : 12)
                }
            }
        }
        .background(Theme.canvas)
    }

    private var libraryTopBar: some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    route = nil
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .frame(width: 36, height: 36)
                    .background(Theme.surface.opacity(0.94), in: Circle())
                    .overlay(Circle().stroke(Theme.border, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")

            Text("Library")
                .font(.headline)
                .foregroundStyle(Theme.ink)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.pagePadding)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Theme.divider.frame(height: 0.5)
        }
    }

    @ViewBuilder
    private var libraryEmptyState: some View {
        switch librarySection {
        case .history:
            ContentUnavailableView(
                "Nothing in history yet",
                systemImage: "clock",
                description: Text("Videos you watch will appear here.")
            )
        case .reels:
            playLibraryEmptyState(
                title: "No saved \(MatteryaCopy.sparks.lowercased())",
                icon: "sparkles",
                message: MatteryaCopy.saveSparksHint,
                buttonTitle: MatteryaCopy.browseSparks
            ) {
                if let first = playReels.first {
                    openReelsPlayback(starting: first, seed: playReels)
                } else {
                    withAnimation(.easeInOut(duration: 0.18)) { route = nil }
                }
            }
        case .watchLater:
            playLibraryEmptyState(
                title: "No saved videos",
                icon: "bookmark",
                message: "Tap Save on any video to watch later.",
                buttonTitle: MatteryaCopy.exploreHubs
            ) {
                withAnimation(.easeInOut(duration: 0.18)) { route = nil }
            }
        case .liked:
            ContentUnavailableView(
                "No liked videos",
                systemImage: "hand.thumbsup",
                description: Text("Like videos while watching to collect them here.")
            )
        case .uploads:
            playLibraryEmptyState(
                title: "No uploads yet",
                icon: "film",
                message: "Publish a long-form video or \(MatteryaCopy.spark.lowercased()) from the create menu.",
                buttonTitle: "Create video"
            ) {
                Task { await appState.presentCreateSheet(.video) }
            }
        }
    }

    private func playLibraryEmptyState(
        title: String,
        icon: String,
        message: String,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 16) {
            ContentUnavailableView(title, systemImage: icon, description: Text(message))
            Button(buttonTitle, action: action)
                .buttonStyle(.borderedProminent)
                .tint(Theme.accentBright)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, Theme.pagePadding)
    }

    private var continueWatchingStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            hubsSectionHeader("Continue watching")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(continueWatching) { post in
                        MatteryaHubVideoCard(post: post, width: 152, onTap: { openVideo(post) })
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
            }
        }
    }

    private var libraryVideos: [CountryPost] {
        switch librarySection {
        case .history:
            return catalog.historyVideos(from: allVideos)
        case .reels:
            var savedReels = appState.savedReelPosts
            let uploads = catalog.myUploads(allVideos, userID: appState.currentProfile?.userID).filter(\.isReel)
            for post in uploads where !savedReels.contains(where: { $0.id == post.id }) {
                savedReels.append(post)
            }
            return savedReels
        case .watchLater:
            return appState.savedVideoPosts
        case .liked:
            return catalog.likedVideos(allVideos)
        case .uploads:
            return catalog.myUploads(allVideos, userID: appState.currentProfile?.userID)
        }
    }

    // MARK: - Instant first paint (slug shelves)

    private enum HubsLoadMode {
        /// 4 longform channels only — first paint network path.
        case fast
        /// Sparks + deeper longform — background / pull-to-refresh.
        case full
    }

    /// Synchronous paint from session memory or ContentCache — never waits on network.
    private func paintInstantHubsIfPossible() {
        guard allVideos.isEmpty else {
            isLoading = false
            return
        }
        // App Review: pipeline LongForm is hidden — never paint sticky local catalog.
        // Default true matches server — false until remote config arrives blocked first paint.
        if ReviewThinCatalog.isActive
            || !RemoteConfigClient.bool("seed_catalog_public", default: true)
        {
            return
        }

        // 1) Session memory (same launch, re-open Hubs tab).
        var source = PostsService.shared.hubsSessionCatalog
        // 2) Disk/memory cache (stale OK).
        if source.isEmpty {
            source = ContentCache.shared.posts(for: .livingVideos) ?? []
        }
        guard !source.isEmpty else { return }

        // Cap the scan — filtering a fat hubsSessionCatalog (hundreds/thousands)
        // on MainActor froze first navigate into Hubs.
        let scanCap = 180
        let head = source.count > scanCap ? Array(source.prefix(scanCap)) : source
        let filtered = BlockService.shared.filterPosts(head).filter { post in
            if !AppConfig.archiveContentEnabled, post.isHubSeedVideo { return false }
            return post.hasVideo || post.playableVideoURL != nil
        }
        let capped = Self.slugCappedFirstPaint(filtered, perSlug: 4)
        guard !capped.isEmpty else { return }
        // No shuffle on instant paint — ranking on the hop froze tab navigation.
        applyHubCatalog(capped, shuffle: false, persist: false)
        isLoading = false
        errorMessage = nil
        // Thumbs after first frame — never on the navigate critical path.
        Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard appState.selectedTab == .hubs else { return }
            butterWarmHubCatalog(Array(stableDiscoverVideos.prefix(2)))
        }
        #if DEBUG
        print("[Hubs] instant paint count=\(capped.count) scanned=\(head.count)/\(source.count) session=\(PostsService.shared.hubsSessionIsWarm())")
        #endif
    }

    /// Interleave long-form by hub_slug / parent category so every chip has content on first paint.
    /// Uses the same slug set as TF shelves: social, travel, nature, music, …
    private static func slugCappedFirstPaint(_ posts: [CountryPost], perSlug: Int = 12) -> [CountryPost] {
        let order = HubVideoSeedService.hubOrder
        var buckets: [String: [CountryPost]] = [:]
        var sparks: [CountryPost] = []
        for post in posts {
            if post.isReel {
                if sparks.count < 28 { sparks.append(post) }
                continue
            }
            guard post.hasVideo || post.playableVideoURL != nil else { continue }
            let parent = resolvedHubParentSlug(for: post)
            guard (buckets[parent]?.count ?? 0) < perSlug else { continue }
            buckets[parent, default: []].append(post)
        }

        // Round-robin across hubOrder so For you is diverse and chips aren't empty.
        var out: [CountryPost] = []
        var seen = Set<String>()
        var depth = 0
        var progressed = true
        while progressed && depth < perSlug {
            progressed = false
            for slug in order {
                let list = buckets[slug] ?? []
                guard depth < list.count else { continue }
                let post = list[depth]
                if seen.insert(post.id).inserted {
                    out.append(post)
                    progressed = true
                }
            }
            depth += 1
        }
        // Leftovers (unknown slugs / overflow).
        for slug in order {
            for post in buckets[slug] ?? [] where seen.insert(post.id).inserted {
                out.append(post)
            }
        }
        for (slug, list) in buckets where !order.contains(slug) {
            for post in list where seen.insert(post.id).inserted {
                out.append(post)
            }
        }
        out.append(contentsOf: sparks.filter { seen.insert($0.id).inserted })
        return out
    }

    /// Resolve shelf slug: explicit hub_slug / externalRefID, else classify title/body.
    private static func resolvedHubParentSlug(for post: CountryPost) -> String {
        if let raw = (post.hubSlug ?? post.externalRefID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           !raw.isEmpty {
            return HubCategoryClassifier.parentCategory(of: raw)
        }
        return HubCategoryClassifier.classify(
            title: post.title,
            body: post.body,
            tags: [],
            creator: post.author?.displayName,
            seedSlug: nil
        )
    }

    private func applyHubCatalog(
        _ videos: [CountryPost],
        shuffle: Bool,
        persist: Bool,
        remountList: Bool = true
    ) {
        // Prefer long-form Hubs inventory; never blank a dense slug page.
        let longForm = videos.filter { PlayPlatformBridge.isHubsForYouLongForm($0) || ($0.hasVideo && !$0.isReel) }
        allVideos = longForm.isEmpty ? videos : longForm
        if persist, !allVideos.isEmpty {
            ContentCache.shared.setPosts(
                Array(allVideos.prefix(ContentCache.maxCachedPosts)),
                for: .livingVideos
            )
        }
        // Defer channel rebuild — it was filtering the list on the hot path.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            rebuildChannels()
        }
        if shuffle {
            refreshHubsVisitShuffle(remountList: remountList)
        } else {
            rebuildStableHomeLists(shuffle: false, remountList: remountList)
        }
    }

    /// Soft-merge catalog into session without nuking the visible list.
    /// Keeps **all** long-form (endless For you). Only sparks are lightly capped.
    private func softMergeHubCatalog(_ videos: [CountryPost]) {
        guard !videos.isEmpty else { return }
        // Catalog can hold dups after soft-merge / seed — never uniqueKeysWithValues (fatal).
        var byID = Dictionary(allVideos.map { ($0.id, $0) }, uniquingKeysWith: { _, n in n })
        var added = 0
        for post in videos {
            if byID[post.id] == nil { added += 1 }
            byID[post.id] = post
        }
        let all = Array(byID.values)
        var longForm = all.filter {
            PlayPlatformBridge.isHubsForYouLongForm($0)
                || PlayPlatformBridge.belongsInHubsCatalog($0)
                || ($0.externalRefType?.lowercased() == "hub" && $0.hasVideo && !$0.isReel)
        }
        // Prefer newer first if we ever hit the extreme memory ceiling.
        if longForm.count > Self.hubsCatalogMemoryCap {
            longForm.sort { ($0.createdDate ?? .distantPast) > ($1.createdDate ?? .distantPast) }
            longForm = Array(longForm.prefix(Self.hubsCatalogMemoryCap))
        }
        let sparks = Array(all.filter(\.isReel).prefix(80))
        var seen = Set(longForm.map(\.id))
        var merged = longForm
        for s in sparks where seen.insert(s.id).inserted {
            merged.append(s)
        }
        allVideos = merged
        // Defer disk + channel rebuild so scroll never freezes on merge.
        // Stay on MainActor (no detached capture of non-Sendable catalog).
        let cacheSlice = Array(merged.prefix(ContentCache.maxCachedPosts))
        let catalogSnapshot = merged
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            PostsService.shared.rememberHubsSessionCatalog(catalogSnapshot)
            ContentCache.shared.setPosts(cacheSlice, for: .livingVideos)
        }
        // Skip channel rebuild mid-fling — list only needs long-form pool growth.
        if !ScrollBudget.isFlinging {
            rebuildChannels()
        } else {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !ScrollBudget.isFlinging else { return }
                rebuildChannels()
            }
        }
        if added > 0 {
            if ScrollBudget.isFlinging {
                Task { @MainActor in
                    // Retry until settled — dropping the merge left displayLimit stuck at pool end.
                    for _ in 0..<8 {
                        try? await Task.sleep(nanoseconds: 280_000_000)
                        if !ScrollBudget.isFlinging { break }
                    }
                    applySoftMergeDisplayGrowth(added: added)
                }
            } else {
                applySoftMergeDisplayGrowth(added: added)
            }
        }
        #if DEBUG
        print("[Hubs] soft-merge +\(added) total=\(merged.count) longForm=\(longForm.count) pool=\(hubsForYouPool.count) display=\(stableDiscoverVideos.count)")
        #endif
    }

    private func applySoftMergeDisplayGrowth(added: Int) {
        rebuildStableHomeLists(shuffle: false, remountList: false)
        if hubsDisplayLimit < hubsForYouPool.count {
            hubsDisplayLimit = min(
                hubsForYouPool.count,
                max(hubsDisplayLimit, Self.hubsFirstWindow) + (added > 8 ? Self.hubsGrowBy : 0)
            )
            let window = Array(hubsForYouPool.prefix(hubsDisplayLimit))
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                stableHomeVideos = window
                stableDiscoverVideos = window
            }
            rebuildCachedHubsRails()
        }
    }

    private func warmSlugShelvesInBackground() {
        let videos = allVideos
        guard !videos.isEmpty else { return }
        let thumbPx = YouTubeMediaLayout.hubsListThumbMaxPixel
        // Only warm the first few shelves — full hubOrder × 24 was a download storm.
        Task.detached(priority: .background) {
            for slug in HubVideoSeedService.hubOrder.prefix(3) {
                ImageCache.shared.prefetchHubSlug(slug, from: videos, limit: Self.hubsRailPrefetchCount, maxPixelSize: thumbPx)
            }
        }
    }

    /// Idle top-up — neighbor + one For you page (avoid Frame0/slug storms that freeze Hubs).
    private func scheduleDeferredFullCatalogWarm() {
        Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard appState.selectedTab == .hubs else { return }
            // Skip heavy warm while a hubs video is open/minimized — keeps morph smooth.
            guard appState.hubPlaybackPost == nil else { return }
            SlugShelfStore.shared.warmNeighbor(of: homeFilter.hubSlug)
            await prefetchNextSlugPages(count: 1)
        }
    }

    /// Load active surface via slug shelves (thin pages). Falls back to legacy catalog once.
    /// Detached so `.task(id: contentLoadGeneration)` cancel can't abort for-you mid-flight.
    private func loadVideos(forceRefresh: Bool, mode: HubsLoadMode = .full) async {
        let work = Task { @MainActor in
            await self.runLoadVideos(forceRefresh: forceRefresh, mode: mode)
        }
        _ = await work.result
    }

    private func runLoadVideos(forceRefresh: Bool, mode: HubsLoadMode) async {
        ReviewThinCatalog.refreshFromSession()
        if ReviewThinCatalog.isActive {
            clearHubsCatalogForReview()
            isLoading = false
            errorMessage = nil
            hubsCaughtUp = true
            return
        }
        // Never blank an already-painted catalog with a full-screen spinner.
        if allVideos.isEmpty { isLoading = true }
        errorMessage = nil

        let hadPaint = !allVideos.isEmpty

        // Never skip the thin /v1/hubs page — disk/session paint alone looked "very few".
        // Soft-merge below densifies without remounting when already painted.

        if forceRefresh {
            SlugShelfStore.shared.newSession()
        }

        // ── Slug-first path (light) ──────────────────────────────────────────
        let key = SlugShelfStore.key(for: homeFilter)
        let page: SlugShelfStore.Page
        if let slug = homeFilter.hubSlug {
            page = await SlugShelfStore.shared.loadShelf(slug, force: forceRefresh)
        } else {
            page = await SlugShelfStore.shared.loadForYou(force: forceRefresh)
        }

        if !page.items.isEmpty {
            let filtered = BlockService.shared.filterPosts(page.items)
                .filter {
                    PlayPlatformBridge.isHubsForYouLongForm($0)
                        || PlayPlatformBridge.belongsInHubsCatalog($0)
                        || ($0.hasVideo && !$0.isReel)
                }
            if !filtered.isEmpty {
                if hadPaint, !forceRefresh {
                    softMergeHubCatalog(filtered)
                } else {
                    applyHubCatalog(
                        filtered,
                        shuffle: forceRefresh || !hadPaint,
                        persist: true,
                        remountList: !hadPaint || forceRefresh
                    )
                    // Session holds only the active window — not thousands of rows.
                    PostsService.shared.rememberHubsSessionCatalog(
                        Array((filtered + allVideos).prefix(SlugShelfStore.maxPerShelf * 2))
                    )
                }
                isLoading = false
                errorMessage = nil
                butterWarmHubCatalog(allVideos)
                if let slug = homeFilter.hubSlug {
                    SlugShelfStore.shared.warmNeighbor(of: slug)
                } else if let first = page.slugsUsed.first {
                    SlugShelfStore.shared.warmNeighbor(of: first)
                }
                // Densify after first paint — awaiting extra shelf pages made Hubs feel stuck.
                if let slug = homeFilter.hubSlug, filtered.count < Self.hubsFirstWindow {
                    Task(priority: .utility) {
                        await densifyActiveSlugShelf(slug, target: Self.hubsFirstWindow)
                    }
                } else if hubsForYouPool.count < Self.hubsFirstWindow || hubsDisplayLimit < Self.hubsFirstWindow {
                    Task(priority: .utility) {
                        await loadMoreActiveShelf()
                        if hubsDisplayLimit < hubsForYouPool.count {
                            growForYouDisplay(by: Self.hubsGrowBy, warmThumbs: true)
                        }
                    }
                }
                #if DEBUG
                print("[Hubs] slug path key=\(key) items=\(filtered.count) force=\(forceRefresh) pool=\(hubsForYouPool.count)")
                #endif
                if forceRefresh {
                    Task(priority: .utility) {
                        await loadChannelProfiles()
                        await loadFollowerCounts()
                    }
                }
                return
            }
        }

        // Empty for-you: wipe sticky LongForm only for the App Review account.
        // Normal accounts must never clear Hubs on a transient/ledger-empty page —
        // that left Matterya Hubs blank for every signed-in non-iostester user.
        if page.items.isEmpty {
            let isForYou = homeFilter.hubSlug == nil || key == "for-you"
            if isForYou, ReviewThinCatalog.isReviewAccount {
                clearHubsCatalogForReview()
                isLoading = false
                errorMessage = nil
                hubsCaughtUp = true
                #if DEBUG
                print("[Hubs] empty API key=\(key) review wipe")
                #endif
                return
            }
            #if DEBUG
            print("[Hubs] empty API key=\(key) — keep paint / try legacy")
            #endif
            // Fall through to legacy catalog / session paint for normal accounts.
        }

        // ── Legacy fallback (once) if shelves empty / API down ───────────────
        if !forceRefresh,
           PostsService.shared.hubsSessionIsWarm(),
           allVideos.isEmpty {
            paintInstantHubsIfPossible()
            if !allVideos.isEmpty {
                isLoading = false
                if mode == .fast { return }
            }
        }

        var byID: [String: CountryPost] = Dictionary(
            allVideos.map { ($0.id, $0) },
            uniquingKeysWith: { _, n in n }
        )

        // Cap legacy pull — never 500×N channels for first paint.
        let network = await PostsService.shared.loadPlayCatalog(
            globalLimit: forceRefresh ? 80 : (mode == .fast ? 36 : 60),
            forceRefresh: forceRefresh,
            viewerCountry: appState.currentProfile?.countryCode,
            followingIDs: appState.followingIDs,
            fast: true
        )
        for post in network {
            if PlayPlatformBridge.isFeedOnlyShare(post),
               !PlayPlatformBridge.isHubOriginShare(post) {
                continue
            }
            guard PlayPlatformBridge.belongsInHubsCatalog(post)
                || PlayPlatformBridge.isHubChannelUpload(post)
                || PlayPlatformBridge.isHubOriginShare(post)
                || PlayPlatformBridge.isHubsForYouLongForm(post)
            else { continue }
            byID[post.id] = post
        }

        var videos = BlockService.shared.filterPosts(Array(byID.values))
        if !AppConfig.archiveContentEnabled {
            videos = videos.excludingArchiveContent()
        }
        // Memory cap even on fallback.
        if videos.count > 120 {
            videos = Array(Self.slugCappedFirstPaint(videos, perSlug: 8).prefix(120))
        }

        isLoading = false

        if videos.isEmpty, allVideos.isEmpty {
            // One forced slug retry before “unavailable” — cold first open often races DNS/API.
            let retry = await SlugShelfStore.shared.loadForYou(force: true)
            let retryFiltered = BlockService.shared.filterPosts(retry.items)
                .filter {
                    PlayPlatformBridge.isHubsForYouLongForm($0)
                        || PlayPlatformBridge.belongsInHubsCatalog($0)
                        || ($0.hasVideo && !$0.isReel)
                }
            if !retryFiltered.isEmpty {
                applyHubCatalog(
                    retryFiltered,
                    shuffle: true,
                    persist: true,
                    remountList: true
                )
                PostsService.shared.rememberHubsSessionCatalog(
                    Array(retryFiltered.prefix(SlugShelfStore.maxPerShelf * 2))
                )
                errorMessage = nil
                butterWarmHubCatalog(allVideos)
                return
            }
            paintInstantHubsIfPossible()
            if !allVideos.isEmpty {
                errorMessage = nil
                return
            }
            errorMessage = MatteryaCopy.hubsLoadError
            return
        }

        if !videos.isEmpty {
            errorMessage = nil
            if hadPaint, mode == .full, !forceRefresh {
                softMergeHubCatalog(videos)
            } else {
                let painted = Self.slugCappedFirstPaint(videos, perSlug: 8)
                applyHubCatalog(
                    painted,
                    shuffle: forceRefresh || !hadPaint,
                    persist: true,
                    remountList: !hadPaint || forceRefresh
                )
                PostsService.shared.rememberHubsSessionCatalog(painted)
            }
        }

        #if DEBUG
        let longForm = allVideos.filter { !$0.isReel }.count
        print("[Hubs] legacy fallback mode=\(mode) longForm=\(longForm) force=\(forceRefresh)")
        #endif
        if !hadPaint || forceRefresh {
            butterWarmHubCatalog(allVideos)
        }

        if forceRefresh {
            Task(priority: .utility) {
                await loadChannelProfiles()
                await loadFollowerCounts()
            }
        }
    }

    /// Background top-up for a sparse chip — never blocks first paint.
    private func densifyActiveSlugShelf(_ slug: String, target: Int) async {
        guard appState.selectedTab == .hubs else { return }
        guard homeFilter.hubSlug == slug else { return }
        for _ in 0..<3 {
            guard SlugShelfStore.shared.hasMore(for: slug) else { break }
            let longFormCount = allVideos.filter { PlayPlatformBridge.isHubsForYouLongForm($0) }.count
            if hubsForYouPool.count >= target || longFormCount >= target { break }
            let more = await SlugShelfStore.shared.loadMoreShelf(slug)
            guard !more.items.isEmpty else { break }
            let extra = BlockService.shared.filterPosts(more.items)
                .filter {
                    PlayPlatformBridge.isHubsForYouLongForm($0)
                        || PlayPlatformBridge.belongsInHubsCatalog($0)
                        || ($0.hasVideo && !$0.isReel)
                }
            softMergeHubCatalog(extra)
        }
        rebuildStableHomeLists(shuffle: false, remountList: false)
        if hubsDisplayLimit < hubsForYouPool.count {
            growForYouDisplay(by: Self.hubsGrowBy, warmThumbs: true)
        }
    }

    /// Next page of the active slug / For you stream.
    private func loadMoreActiveShelf() async {
        let page: SlugShelfStore.Page
        if let slug = homeFilter.hubSlug {
            page = await SlugShelfStore.shared.loadMoreShelf(slug)
        } else {
            page = await SlugShelfStore.shared.loadMoreForYou()
        }
        guard !page.items.isEmpty else { return }
        let filtered = BlockService.shared.filterPosts(page.items)
            .filter { PlayPlatformBridge.isHubsForYouLongForm($0) || $0.hasVideo }
        softMergeHubCatalog(filtered)
        // Grow display + warm new thumbs (onAppear alone skipped mid-fling → blank cells).
        if hubsDisplayLimit < hubsForYouPool.count {
            growForYouDisplay(by: Self.hubsGrowBy, warmThumbs: true)
        } else {
            rebuildStableHomeLists(shuffle: false, remountList: false)
            growForYouDisplay(by: Self.hubsGrowBy, warmThumbs: true)
        }
    }

    /// Media session 09: Hubs list = posters/Frame0 only. AV warm only in Watch/related.
    private func butterWarmHubCatalog(_ videos: [CountryPost]) {
        if ScrollBudget.isFlinging {
            // Open/paint during fling used to skip forever — warm once settled.
            Task { @MainActor in
                for _ in 0..<5 {
                    try? await Task.sleep(nanoseconds: 220_000_000)
                    if !ScrollBudget.isFlinging { break }
                }
                guard !ScrollBudget.isFlinging else { return }
                butterWarmHubCatalog(videos)
            }
            return
        }
        let thumbPx = YouTubeMediaLayout.hubsListThumbMaxPixel
        // Visible head only — never filter the full catalog on MainActor (that froze Hubs).
        let head: [CountryPost]
        if !stableDiscoverVideos.isEmpty {
            head = stableDiscoverVideos
        } else {
            head = Array(videos.prefix(6))
        }
        let warmBand = Array(head.prefix(2))
        ImageCache.shared.prefetchHubsListThumbnails(warmBand, maxPixelSize: thumbPx)
        let needFrame0 = warmBand
            .filter { MediaURLResolver.r2LongformYouTubePosterURL(for: $0) == nil }
            .map(\.id)
        if !needFrame0.isEmpty {
            Task(priority: .utility) {
                await Frame0PosterResolver.shared.prefetch(postIDs: needFrame0, allowDuringFeedFilm: true)
            }
        }
    }

    private func rebuildChannels() {
        var profiles = channelProfiles
        if let me = appState.currentProfile {
            profiles[me.userID] = me
        }
        // Build channel rails from catalog rows — do NOT rewrite `allVideos`.
        // Filtering allVideos here emptied For you (thin slug cards looked like feed shares).
        let channelSource = allVideos.filter { post in
            let id = post.id.lowercased()
            if post.isHubSeedVideo
                || HubVideoSeedService.isArchiveChannelAuthor(post.authorID)
                || id.hasPrefix("ia_")
                || id.hasPrefix("hub_spark_") {
                return true
            }
            return PlayPlatformBridge.belongsInHubsCatalog(post)
        }
        channels = catalog.buildChannels(from: channelSource, profiles: profiles)
    }

    private func loadChannelProfiles() async {
        var profiles = channelProfiles
        if let me = appState.currentProfile {
            profiles[me.userID] = me
        }

        let authorIDs = Array(Set(channels.map(\.authorID))).prefix(48)
        await withTaskGroup(of: (String, Profile?).self) { group in
            for authorID in authorIDs where profiles[authorID] == nil {
                group.addTask {
                    let profile = try? await ProfileService.shared.profileByID(authorID)
                    return (authorID, profile)
                }
            }
            for await (authorID, profile) in group {
                if let profile {
                    profiles[authorID] = profile
                }
            }
        }

        channelProfiles = profiles
        channels = catalog.buildChannels(from: allVideos, profiles: profiles)
    }

    private func loadFollowerCounts() async {
        var counts = followerCounts
        var loadedIDs: [String] = []
        await withTaskGroup(of: (String, Int).self) { group in
            for channel in channels {
                group.addTask {
                    let result = await FollowService.shared.counts(userID: channel.authorID)
                    return (channel.authorID, result.followers)
                }
            }
            for await (authorID, count) in group {
                counts[authorID] = count
                loadedIDs.append(authorID)
            }
        }
        followerCounts = counts
        // Fresh bases — drop optimistic deltas so we don't double-count.
        appState.clearFollowerCountDeltas(for: loadedIDs)
    }

    private func applyPendingPlayTab(_ tab: YouTubeMainTab) {
        switch tab {
        case .home:
            break
        case .subscriptions:
            scrollToSubscriptions = true
        case .library:
            openLibrary(section: .history)
        }
    }

    private func openLibrary(section: YouTubeLibrarySection = .history) {
        librarySection = section
        withAnimation(.easeInOut(duration: 0.18)) {
            route = .library
        }
    }

    private func consumePendingRoutingIfNeeded() async {
        if let tab = appState.pendingPlayTab {
            applyPendingPlayTab(tab)
            appState.pendingPlayTab = nil
        }
        await consumePendingLivingVideoIfNeeded()
        await consumePendingChannelIfNeeded()
    }

    /// Opens the pending watch target from feed / notifications.
    /// Prefer the full `pendingLivingVideo` so hub seeds open even before catalog load.
    private func consumePendingLivingVideoIfNeeded() async {
        if let post = appState.pendingLivingVideo {
            appState.clearPendingLivingVideo()
            openVideo(post)
            return
        }
        guard let id = appState.pendingLivingVideoID else { return }
        await openVideo(id: id)
    }

    private func consumePendingChannelIfNeeded() async {
        let authorID = appState.pendingPlayChannelAuthorID
        let username = appState.pendingPlayChannelUsername
        guard authorID != nil || username != nil else { return }

        if allVideos.isEmpty {
            await loadVideos(forceRefresh: false)
        }

        if let authorID {
            appState.pendingPlayChannelAuthorID = nil
            await openChannel(authorID: authorID)
            return
        }

        if let username {
            appState.pendingPlayChannelUsername = nil
            if let profile = try? await ProfileService.shared.profileByUsername(username) {
                await openChannel(authorID: profile.userID)
            } else {
                appState.showToast("Creator @\(username) wasn’t found.", style: .error)
            }
        }
    }

    private func openChannel(authorID: String) async {
        // The Archive (and legacy hub_* seed authors): full catalog as one channel.
        if HubVideoSeedService.isArchiveChannelAuthor(authorID) {
            let allHub = await HubVideoSeedService.shared.allVideos()
            let eligible = allHub.filter(catalog.livingEligible)
            if let built = catalog.buildChannels(from: eligible)
                .first(where: { HubVideoSeedService.isArchiveChannelAuthor($0.authorID) })
                ?? catalog.buildChannels(from: eligible).first
            {
                // Force display name in case mixed legacy ids remain in memory.
                let archive = YouTubeChannel(
                    id: HubVideoSeedService.archiveChannelAuthorID,
                    authorID: HubVideoSeedService.archiveChannelAuthorID,
                    title: HubVideoSeedService.archiveChannelDisplayName,
                    handle: "@\(HubVideoSeedService.archiveChannelUsername)",
                    author: PostAuthor(
                        userID: HubVideoSeedService.archiveChannelAuthorID,
                        displayName: HubVideoSeedService.archiveChannelDisplayName,
                        username: HubVideoSeedService.archiveChannelUsername,
                        avatarURL: nil,
                        countryName: nil,
                        countryCode: nil,
                        lastReadAt: nil
                    ),
                    videos: built.videos,
                    reels: built.reels,
                    hasCustomChannelName: true
                )
                openChannel(archive)
                return
            }
        }

        if let channel = catalog.channel(for: authorID, in: channels),
           !channel.videos.isEmpty || !channel.reels.isEmpty {
            openChannel(channel)
            return
        }

        // Only intentional Hubs channel publishes — feed shares / Archive re-hosts never open a personal channel.
        let posts = (try? await PostsService.shared.listForAuthor(authorID, limit: 40)) ?? []
        let eligible = posts.filter {
            catalog.livingEligible($0)
                && PlayPlatformBridge.isHubChannelUpload($0)
                && !PlayPlatformBridge.isHubFeedReshare($0)
                && !PlayPlatformBridge.isArchiveCatalogMedia($0)
        }
        if let built = catalog.buildChannels(from: eligible).first(where: { $0.authorID == authorID }) {
            if !allVideos.contains(where: {
                $0.authorID == authorID && PlayPlatformBridge.isHubChannelUpload($0)
            }) {
                allVideos.insert(contentsOf: eligible, at: 0)
                rebuildChannels()
            }
            openChannel(built)
        } else {
            appState.showToast(MatteryaCopy.hubsNoChannelVideos, style: .info)
        }
    }

    private func openFromLibrary(_ post: CountryPost) {
        let section = librarySection
        let sectionVideos = libraryVideos
        if shouldOpenAsSpark(post, in: section) {
            let seed = librarySparkSeed(for: section, videos: sectionVideos)
            openReelsPlayback(starting: post, seed: seed)
        } else {
            openVideo(post)
        }
    }

    private func shouldOpenAsSpark(_ post: CountryPost, in section: YouTubeLibrarySection) -> Bool {
        switch section {
        case .reels:
            return true
        case .uploads:
            return post.isReel || appState.reelPresentationSavedIDs.contains(post.id)
        default:
            return post.isReel
        }
    }

    private func librarySparkSeed(for section: YouTubeLibrarySection, videos: [CountryPost]) -> [CountryPost] {
        switch section {
        case .reels:
            return videos
        case .uploads:
            return videos.filter {
                $0.isReel || appState.reelPresentationSavedIDs.contains($0.id)
            }
        default:
            return playReels
        }
    }

    /// Keep watch route in sync with the global continuous player session.
    private func syncRouteFromHubSession() {
        if appState.hubPlaybackExpanded, let post = appState.hubPlaybackPost {
            let watchPost = PlayPlatformBridge.hubWatchPresentation(for: post)
            if case .watch(let existing) = route, existing.id == watchPost.id { return }
            // No tree animation — home is already under the overlay.
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                route = .watch(watchPost)
            }
        } else if case .watch = route {
            // Instant clear — home is already painted underneath (no white, no remount).
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                route = nil
            }
        }
    }

    /// Channel row for watch: catalog match, else synthetic from the post's author
    /// (critical for origin shares so the sharer never appears as the channel).
    private func channelForWatch(_ post: CountryPost) -> YouTubeChannel? {
        // Catalog / Archive clips always show The Archive.
        if post.isHubSeedVideo || HubVideoSeedService.isArchiveChannelAuthor(post.authorID) {
            if let existing = catalog.channel(for: HubVideoSeedService.archiveChannelAuthorID, in: channels)
                ?? catalog.channel(for: post.authorID, in: channels)
            {
                return YouTubeChannel(
                    id: HubVideoSeedService.archiveChannelAuthorID,
                    authorID: HubVideoSeedService.archiveChannelAuthorID,
                    title: HubVideoSeedService.archiveChannelDisplayName,
                    handle: "@\(HubVideoSeedService.archiveChannelUsername)",
                    author: existing.author,
                    videos: existing.videos,
                    reels: existing.reels,
                    hasCustomChannelName: true
                )
            }
            return YouTubeChannel(
                id: HubVideoSeedService.archiveChannelAuthorID,
                authorID: HubVideoSeedService.archiveChannelAuthorID,
                title: HubVideoSeedService.archiveChannelDisplayName,
                handle: "@\(HubVideoSeedService.archiveChannelUsername)",
                author: PostAuthor(
                    userID: HubVideoSeedService.archiveChannelAuthorID,
                    displayName: HubVideoSeedService.archiveChannelDisplayName,
                    username: HubVideoSeedService.archiveChannelUsername,
                    avatarURL: nil,
                    countryName: nil,
                    countryCode: nil,
                    lastReadAt: nil
                ),
                videos: PlayPlatformBridge.isChannelSparkContent(post) ? [] : [post],
                reels: PlayPlatformBridge.isChannelSparkContent(post) ? [post] : [],
                hasCustomChannelName: true
            )
        }
        if let existing = catalog.channel(for: post.authorID, in: channels) {
            return existing
        }
        let title = post.author?.displayName
            ?? post.authorDisplayName
        let spark = PlayPlatformBridge.isChannelSparkContent(post)
        return YouTubeChannel(
            id: post.authorID,
            authorID: post.authorID,
            title: title,
            handle: post.author?.username.map { "@\($0)" },
            author: post.author,
            videos: spark ? [] : [post],
            reels: spark ? [post] : [],
            hasCustomChannelName: false
        )
    }

    /// Opens the **Hubs long-form player** only.
    /// Sparks player is only via `openReelsPlayback` (Sparks strip / library Sparks).
    private func openVideo(_ post: CountryPost) {
        // Instant open — no await before first paint/play (resolve upgrades in background).
        var watchPost = PlayPlatformBridge.hubWatchPresentation(for: post)
        if watchPost.isReel || watchPost.isSpark || ReelsRankingEngine.isSparkEligible(watchPost) {
            watchPost = post
        }
        EngagementTracker.shared.hubVideoOpened(watchPost)
        // Continuous layer owns AV; startHubPlayback slides a 5-ahead warm window for related taps.
        appState.startHubPlayback(watchPost, expanded: true)
        // No easeInOut on the whole hubs tree — that lagged related taps + minimize.
        // .id(watchPost.id) on YouTubeWatchView resets scroll to title/comments (not related).
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            route = .watch(watchPost)
        }
        // Optional catalog upgrade (channel name / better media) without blocking start.
        Task { @MainActor in
            let resolved = await PlayPlatformBridge.resolveHubWatchPresentation(for: post)
            guard !resolved.isReel, !ReelsRankingEngine.isSparkEligible(resolved) else { return }
            if case .watch(let current) = route, current.id == post.id || current.id == watchPost.id {
                if resolved.authorID != current.authorID {
                    var u = Transaction()
                    u.disablesAnimations = true
                    withTransaction(u) { route = .watch(resolved) }
                }
            }
        }
    }

    private func openReelsPlayback(starting post: CountryPost?, seed: [CountryPost]? = nil) {
        guard let post else { return }
        appState.stopHubPlayback()
        route = nil
        appState.openReelsViewer(startingPost: post, seedPosts: seed ?? playReels)
    }

    private func openVideo(id: String) async {
        // Resolve first; only clear pending once we actually open (or definitively fail).
        if let cached = allVideos.first(where: { $0.id == id }) {
            appState.clearPendingLivingVideo()
            openVideo(cached)
            return
        }
        // Hub seed / cache without waiting for the full hubs catalog.
        if let hub = await HubVideoSeedService.shared.post(id: id), hub.hasVideo {
            appState.clearPendingLivingVideo()
            if !allVideos.contains(where: { $0.id == hub.id }) {
                allVideos.insert(hub, at: 0)
                rebuildChannels()
            }
            openVideo(hub)
            return
        }
        if let cached = PostsService.shared.cachedPostForDetail(id: id), cached.hasVideo {
            appState.clearPendingLivingVideo()
            openVideo(cached)
            return
        }
        if allVideos.isEmpty {
            await loadVideos(forceRefresh: false)
            if let cached = allVideos.first(where: { $0.id == id }) {
                appState.clearPendingLivingVideo()
                openVideo(cached)
                return
            }
        }
        if let fetched = try? await PostsService.shared.getPostByID(id), fetched.hasVideo {
            appState.clearPendingLivingVideo()
            if !allVideos.contains(where: { $0.id == fetched.id }) {
                allVideos.insert(fetched, at: 0)
                rebuildChannels()
            }
            openVideo(fetched)
        } else {
            appState.clearPendingLivingVideo()
            appState.showToast(MatteryaCopy.hubsVideoUnavailable, style: .error)
        }
    }

    private func openChannel(_ channel: YouTubeChannel) {
        // Leaving watch chrome → keep audio as mini, free the screen for the channel.
        appState.minimizeHubPlayback(returnToChat: false)
        withAnimation(.easeInOut(duration: 0.2)) {
            route = .channel(channel)
        }
    }

    private func closeWatch(minimize: Bool) {
        if minimize {
            // Pull-down / close → mini morph; home is already under the overlay.
            appState.minimizeHubPlayback(returnToChat: true)
        } else {
            appState.stopHubPlayback()
        }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { route = nil }
        // Watched hub goes to the end of For you — keep the list endless and fresh up front.
        rebuildStableHomeLists(shuffle: false, remountList: false)
    }
}
