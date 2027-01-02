import SwiftUI

/// Home feed UI — rendering + engagement. Loading / cache / cursor paging live in `HomeFeedStore`.
struct FeedView: View {
    @Environment(AppState.self) private var appState
    @State private var store = HomeFeedStore.shared
    /// @Observable singleton — Bindable so scrollDisabled tracks pinch begin/end.
    @Bindable private var photoZoomGate = FeedPhotoZoomGate.shared

    @State private var continueWatching: [CountryPost] = []
    @State private var newOnPlay: [CountryPost] = []
    @State private var feedReels: [CountryPost] = []
    @State private var errorMessage: String?
    /// Prevents hammering strip network when task re-runs.
    @State private var stripsNetworkGeneration = 0
    /// Detect real feed-fresh bumps (open / 5m away / pull) vs share-only gen bumps.
    @State private var lastHandledFreshToken = -1
    /// ProMotion scroll FPS — same sampler as Sparks (`sparks_scroll_frame_ms`).
    @State private var feedFrameProfiler = SurfaceFrameProfiler(
        metricName: "feed_scroll_frame_ms",
        surface: "feed"
    )

    /// Sparks + Continue watching rails on Home top (New on Hubs stays off).
    private var hasAnyStrip: Bool {
        !ReviewThinCatalog.isActive && (!feedReels.isEmpty || !continueWatching.isEmpty)
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                MatteryaTopBar(showsSearch: true) {
                    appState.navigate(to: .search)
                }

                Group {
                    // Full-screen spinner only when we have nothing at all to show.
                    // Hubs / Sparks rails paint from cache even while posts still load.
                    if store.showsSkeleton && !hasAnyStrip {
                        ProgressView("Loading feed…")
                            .tint(Theme.accent)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let err = store.errorMessage ?? errorMessage,
                              store.displayedPosts.isEmpty, !hasAnyStrip {
                        ContentUnavailableView(
                            "Feed unavailable",
                            systemImage: "exclamationmark.triangle",
                            description: Text(err)
                        )
                    } else if store.displayedPosts.isEmpty && !hasAnyStrip {
                        ContentUnavailableView(
                            "Your feed is quiet",
                            systemImage: "newspaper",
                            description: Text("Posts from everywhere will show up here as people share.")
                        )
                    } else {
                        feedList
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .screenBackground()
        }
        .toolbar(.hidden, for: .navigationBar)
        .refreshable {
            paintStripsFromCache()
            // Explicit pull — full reshape is OK (user asked for a new mix).
            await store.beginFreshSession(forceReplace: true)
            await refreshStrips(network: true)
        }
        .task(id: "\(appState.contentLoadGeneration)-\(appState.feedFreshSessionToken)") {
            // Short coalesce — keep open snappy.
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard !Task.isCancelled else { return }

            // App open / away: reshape. contentLoadGeneration also fires on share — still reshape
            // but rank is off-main. Strips network is deferred so first scroll stays smooth.
            PerformanceTelemetry.markIfAbsent("feed_task_start")
            paintStripsFromCache()
            // Emit at first scrollable paint (cache) — do not wait for network reshape.
            store.noteLaunchPaintMilestonesIfNeeded(source: "feed_task_pre_reshape")
            // Cold open / 5m away / pull → full reshape. Share-only gen bumps soft-merge.
            let freshBump = appState.feedFreshSessionToken != lastHandledFreshToken
            lastHandledFreshToken = appState.feedFreshSessionToken
            let forceReshape = freshBump || !store.didPaint || store.displayedPosts.isEmpty
            // Cache strips only on open — kick strip stills immediately (don't wait for film).
            paintStripsFromCache()
            prefetchStripThumbnails()
            await store.beginFreshSession(forceReplace: forceReshape)
            guard !Task.isCancelled else { return }
            paintStripsFromCache()
            prefetchStripThumbnails()
            // Fallback if paint happened only at end of reshape (cold empty cache).
            store.noteLaunchPaintMilestonesIfNeeded(source: "feed_task_post_reshape")
            // Audible autoplay unlocks from WorldAppApp after splash dismiss — not here.
            // Network strip refresh can wait for AV gate; stills already warming above.
            Task { @MainActor in
                for _ in 0..<40 {
                    if FeedVideoFocus.shared.allowsFeedAVWarm { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                await refreshFeedReels(network: true)
                refreshNewOnPlay()
                await refreshContinueWatching(network: false)
                prefetchStripThumbnails()
            }
        }
        .onAppear {
            paintStripsFromCache()
            PerformanceTelemetry.markIfAbsent("feed_on_appear")
            // Soft return / remount: clear sticky fling gate and drain queued tail load-more.
            ScrollBudget.noteSettled()
            store.drainQueuedLoadMoreIfNeeded()
            // Feed Media Plane v2 — decode-ahead as soon as the list is on screen.
            FeedMediaPlane.shared.inventoryDidUpdate(
                feed: store.displayedPosts,
                paintedCount: min(16, store.displayedPosts.count)
            )
            feedFrameProfiler.start()
        }
        .onDisappear {
            feedFrameProfiler.stopAndReport()
        }
        .onReceive(NotificationCenter.default.publisher(for: .scrollBudgetDidSettle)) { _ in
            store.drainQueuedLoadMoreIfNeeded()
            // Settled refill like Sparks DidEndDecelerating — force AV window around tip.
            store.refillMediaWindowAfterSettle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .userPostsDidChange)) { notification in
            guard let changed = notification.userInfo?["post"] as? CountryPost else { return }
            if changed.isStory { return }
            // Update in place when an existing card got a fresher media URL (was thumbnail-only).
            if store.posts.contains(where: { $0.id == changed.id }) {
                store.applyLocalUpdate(changed)
            } else if !(changed.isSpark && !changed.isSparkFeedShare) {
                store.insertNewPost(changed)
            }
            if changed.isSparkFeedShare || changed.hasVideo || changed.isSpark {
                Task { await refreshFeedReels(network: true) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .userPostDidDelete)) { notification in
            guard let id = notification.userInfo?["postID"] as? String else { return }
            store.removePost(id: id)
            feedReels.removeAll { $0.id == id || $0.sharedPostID == id }
            continueWatching.removeAll { $0.id == id || $0.sharedPostID == id }
            newOnPlay.removeAll { $0.id == id || $0.sharedPostID == id }
        }
    }

    private var feedList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    // UIScrollView → Shared Media Engine (willEndDragging destination warm).
                    FeedScrollWarmBridge()
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)

                    Color.clear.frame(height: 1).id("feed-top")

                    // Home top rails: Sparks strip + Continue watching (Hubs).
                    // New on Hubs stays off this pass. Vertical MIND feed follows.
                    if !ReviewThinCatalog.isActive {
                        if !feedReels.isEmpty {
                            feedReelsStrip
                                .padding(.bottom, 8)
                        }
                        if !continueWatching.isEmpty {
                            continueWatchingStrip
                        }
                    }

                    // Uploading video sits as the first feed card under the rails.
                    ForEach(store.pendingUploads) { draft in
                        FeedUploadingShadowCard(draft: draft)
                            .id("upload-\(draft.id)")
                            .transition(
                                .asymmetric(
                                    insertion: .opacity.combined(with: .move(edge: .top)),
                                    removal: .opacity.combined(with: .scale(scale: 0.96))
                                )
                            )
                    }

                    // Posts still bootstrapping but rails already visible.
                    if store.showsSkeleton && store.displayedPosts.isEmpty {
                        ProgressView()
                            .padding(.vertical, 28)
                            .frame(maxWidth: .infinity)
                    }

                    ForEach(store.displayedPosts) { post in
                        FacebookPostCard(
                            post: post,
                            edgeToEdge: true,
                            showsAuthorHeader: false,
                            showsAuthorInJournal: true,
                            onLikeToggle: { Task { await toggleLike(post) } },
                            onOpenPost: { appState.navigate(to: .post(post.id)) },
                            onOpenVideo: {
                                appState.openPost(post)
                            },
                            onOpenReel: {
                                // Prefer strip + in-frame Feed neighbors so Sparks never opens alone.
                                var seeds = feedReels
                                if seeds.count < 8 {
                                    for p in store.displayedPosts {
                                        if seeds.contains(where: { $0.id == p.id }) { continue }
                                        seeds.append(p)
                                        if seeds.count >= 24 { break }
                                    }
                                }
                                appState.openGlobalSparksViewer(
                                    startingPost: post,
                                    seedPosts: seeds
                                )
                            },
                            onPostDeleted: { id in store.removePost(id: id) },
                            onPostUpdated: { updated in store.applyLocalUpdate(updated) },
                            onHide: { id in
                                store.applyNegativeFeedback(postID: id, kind: .hide)
                                appState.showToast("Hidden from your feed.", style: .info)
                            },
                            onNotInterested: { id in
                                store.applyNegativeFeedback(postID: id, kind: .notInterested)
                                appState.showToast("We'll show less like this.", style: .info)
                            }
                        )
                        .id(post.id)
                        .onAppear {
                            store.onRowAppear(post: post)
                            // Media session 09: mid-fling skip engagement/network (scroll budget).
                            guard !ScrollBudget.isFlinging else { return }
                            EngagementTracker.shared.feedPostAppeared(
                                post,
                                surface: RecommendationSurface.homeForYou.rawValue
                            )
                            // Do NOT markWatched videos on fleeting appear — that starved Home.
                            // Image cards mark seen on dwell/disappear (EngagementTracker) and
                            // on pull-to-refresh head snapshot (HomeFeedStore).
                        }
                        .onDisappear {
                            EngagementTracker.shared.feedPostDisappeared(post)
                        }
                    }

                    Color.clear
                        .frame(height: 1)
                        // Endless Home: re-fire when the window grows OR when an empty
                        // load-more bumps endlessLoadEpoch (otherwise the absolute bottom
                        // goes quiet forever after filtered-viewed pages).
                        .task(id: "\(store.windowLimit)-\(store.endlessLoadEpoch)") {
                            // Short yield so empty-retry backoff is not defeated by an
                            // immediate re-entry when endlessLoadEpoch alone changes —
                            // keep it tight so the absolute bottom never feels stuck.
                            try? await Task.sleep(nanoseconds: 80_000_000)
                            store.drainQueuedLoadMoreIfNeeded()
                            store.requestLoadMore(forceNetwork: true)
                        }
                    if store.isLoadingMore, store.hasMore {
                        ProgressView()
                            .padding(.vertical, 16)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 16)
                .animation(MatteryaMotion.insert, value: store.pendingUploads.map(\.id))
            }
            // Hold the feed still while pinching a photo (Instagram-style).
            .scrollDisabled(photoZoomGate.isZooming)
            .onChange(of: appState.feedScrollToTopToken) { _, _ in
                scrollFeedToUploadOrHead(proxy: proxy, animated: true)
            }
            .onChange(of: store.pendingUploads.first?.id) { _, newID in
                guard newID != nil else { return }
                // After rails paint, land on the uploading card under Sparks / Continue / New.
                scrollFeedToUploadOrHead(proxy: proxy, animated: true, preferUpload: true)
            }
        }
    }

    /// Scroll so an in-flight upload (under the rails) is the first visible feed card.
    private func scrollFeedToUploadOrHead(
        proxy: ScrollViewProxy,
        animated: Bool,
        preferUpload: Bool = false
    ) {
        let run = {
            if preferUpload || !store.pendingUploads.isEmpty,
               let firstUpload = store.pendingUploads.first {
                proxy.scrollTo("upload-\(firstUpload.id)", anchor: .top)
            } else if let first = store.displayedPosts.first {
                proxy.scrollTo(first.id, anchor: .top)
            } else {
                proxy.scrollTo("feed-top", anchor: .top)
            }
        }
        if animated {
            // Two ticks: LazyVStack needs the upload row registered under the rails first.
            DispatchQueue.main.async {
                withAnimation(MatteryaMotion.scroll) { run() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    withAnimation(MatteryaMotion.scroll) { run() }
                }
            }
        } else {
            run()
        }
    }

    private var feedReelsStrip: some View {
        SparksHorizontalStrip(
            posts: feedReels,
            // First-frame posters (Frame0 / thumb) — black tiles looked broken.
            showsPosters: true,
            onOpen: { post in
                // Pass strip rail as seeds so open skips cold catalog / GraphQL.
                appState.openGlobalSparksViewer(startingPost: post, seedPosts: feedReels)
            },
            onBrandTap: { appState.openPlay() }
        )
    }

    private var newOnPlayStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(MatteryaCopy.newOnHubs)
                    .font(.headline)
                    .foregroundStyle(Theme.ink)
                    .matteryaBrandLine()
                    .layoutPriority(1)
                Spacer()
                Button {
                    appState.openPlay(tab: .subscriptions)
                } label: {
                    PlayBrandMark(compact: true)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, Theme.pagePadding)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(newOnPlay) { post in
                        HubsShelfThumbCard(
                            post: post,
                            width: 268,
                            extractFrameIfNeeded: false
                        ) {
                            appState.openPost(post)
                        }
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
            }
        }
        .padding(.bottom, 12)
    }

    private var continueWatchingStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(MatteryaCopy.continueWatching)
                    .font(.headline)
                    .foregroundStyle(Theme.ink)
                    .layoutPriority(1)
                Spacer()
                Button {
                    appState.openPlay(tab: .home)
                } label: {
                    Text(MatteryaCopy.matteryaHubs)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accentBright)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, Theme.pagePadding)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(continueWatching) { post in
                        HubsShelfThumbCard(
                            post: post,
                            width: 268,
                            extractFrameIfNeeded: false
                        ) {
                            appState.openPost(post)
                        }
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
            }
        }
        .padding(.bottom, 12)
    }

    // MARK: - Strips (instant cache → light network)

    /// Zero-network paint so Hubs / Sparks rails appear with the first frame.
    private func paintStripsFromCache() {
        // App Review: never paint Sparks for you / Hubs rails from sticky local catalogs.
        if ReviewThinCatalog.isActive {
            feedReels = []
            continueWatching = []
            newOnPlay = []
            return
        }

        let living = ContentCache.shared.posts(for: .livingVideos) ?? []
        let catalog = PostsService.shared.sparksCatalogSnapshot()
        let home = ContentCache.shared.posts(for: .homeFeed) ?? store.posts
        let sessionHubs = PostsService.shared.hubsSessionCatalog

        // Sparks-for-you rail — only seed when empty. Network rotation lives in
        // `refreshFeedReels` (same `/v1/sparks` pager + discovery rank as Sparks player).
        if feedReels.isEmpty {
            var seen = Set<String>()
            var reels: [CountryPost] = []
            let pool = (catalog + living + home + sessionHubs)
                .filter {
                    ReelsRankingEngine.isSparkEligible($0)
                        && $0.playableVideoURL != nil
                        && !SparkDiscoveryEngine.isViewed($0)
                }
                .shuffled()
            for post in pool {
                guard seen.insert(post.id).inserted else { continue }
                reels.append(post)
                if reels.count >= 14 { break }
            }
            if !reels.isEmpty {
                feedReels = reels
                let strip = Array(reels.prefix(14))
                ImageCache.shared.prefetchPostThumbnails(
                    strip,
                    maxPixelSize: 420,
                    aggressive: true
                )
                // First-frame strip thumbs — Frame0 for the whole visible rail.
                Task {
                    await Frame0PosterResolver.shared.prefetch(
                        postIDs: strip.map(\.id),
                        allowDuringFeedFilm: true
                    )
                }
            }
        }

        // New on Hubs — always fill from cache pools.
        refreshNewOnPlay(from: living)

        // Continue watching — cache + history only (no Archive seed walk, no network).
        if continueWatching.isEmpty {
            continueWatching = buildContinueWatching(
                pools: [living, home, sessionHubs],
                allowSeed: false
            )
        }

        // Dense Hubs thumb path — Frame0 only after Feed AV unlock (batch -1001 under splash).
        let hubsStrip = Array(continueWatching + newOnPlay)
        if !hubsStrip.isEmpty {
            ImageCache.shared.prefetchHubsListThumbnails(
                hubsStrip,
                maxPixelSize: YouTubeMediaLayout.hubsListThumbMaxPixel
            )
            // Frame0 deferred — Feed film owns the radio after autoplay unlock.
        }
    }

    private func refreshStrips(network: Bool) async {
        // Always re-paint cache first so UI updates even if network is slow.
        paintStripsFromCache()
        guard network else { return }

        stripsNetworkGeneration += 1
        let gen = stripsNetworkGeneration

        // Sparks rail only on the hot path — never pull hubs longform catalog here
        // (that froze Feed while Hubs tab’s own loader already runs loadLivingVideos).
        await refreshFeedReels(network: true)
        guard gen == stripsNetworkGeneration else { return }
        // Cache-only hubs strips; network hubs stay on the Hubs tab.
        refreshNewOnPlay()
        await refreshContinueWatching(network: false)
    }

    private func refreshFeedReels(network: Bool) async {
        // Top Sparks strip — same rotation spine as Sparks player (`fetchSparksPages` +
        // `rankForDiscovery` + skip viewed). Keep LIGHT: never `beginFreshSparksSession`
        // (deep GraphQL catalog) for a 12-tile rail.
        if ReviewThinCatalog.isActive {
            feedReels = []
            return
        }

        let previouslyShown = Self.readStripShownIDs()
        var excluding = Set(previouslyShown)
        excluding.formUnion(feedReels.map(\.id))

        var pool: [CountryPost] = []
        if network {
            // Same pager as Sparks player / homeFeedSparkTopUp — walk unviewed pages
            // so the strip is not stuck on sticky page-1 forever.
            let surface = await SurfacePageClient.fetchSparksPages(
                want: 28,
                startingCursor: nil,
                maxPages: 3,
                excluding: excluding,
                skipViewed: true
            )
            if surface.reviewThin {
                ReviewThinCatalog.noteServerReviewThin()
                feedReels = []
                return
            }
            pool = surface.items
            // Soft fill from session catalog only when the pager is thin.
            if pool.count < 12 {
                pool.append(contentsOf: PostsService.shared.sparksCatalogSnapshot())
            }
        } else {
            var snapshot = PostsService.shared.sparksCatalogSnapshot()
            if snapshot.count > 1 { snapshot.shuffle() }
            pool = snapshot
        }

        // Same discovery rank as Sparks player — unviewed only.
        // Demote last strip head; prefer unseen IDs so the rail rotates.
        let ranked = SparkDiscoveryEngine.rankForDiscovery(
            pool.filter {
                ReelsRankingEngine.isSparkEligible($0)
                    && $0.playableVideoURL != nil
                    && !SparkDiscoveryEngine.isViewed($0)
            }
        )
        var seen = Set<String>()
        var fresh: [CountryPost] = []
        var stale: [CountryPost] = []
        let recentHead = Set(previouslyShown.prefix(16))
        for post in ranked {
            guard seen.insert(post.id).inserted else { continue }
            guard !SparkDiscoveryEngine.isViewed(post) else { continue }
            if recentHead.contains(post.id) {
                stale.append(post)
            } else {
                fresh.append(post)
            }
            if fresh.count >= 12 { break }
            if fresh.count + stale.count >= 20 { break }
        }
        // Need ≥8 new tiles before padding with last-shown — otherwise sticky same clips.
        var merged = Array(fresh.prefix(12))
        if merged.count < 8 {
            for post in stale where merged.count < 12 {
                merged.append(post)
            }
        }
        if !merged.isEmpty {
            feedReels = merged
            Self.writeStripShownIDs(merged.map(\.id))
            // First-frame thumbs: CDN posters + Frame0 for the whole rail.
            let strip = Array(merged.prefix(14))
            ImageCache.shared.prefetchPostThumbnails(
                strip,
                maxPixelSize: 420,
                aggressive: true
            )
            Task {
                await Frame0PosterResolver.shared.prefetch(
                    postIDs: strip.map(\.id),
                    allowDuringFeedFilm: true
                )
            }
        }
    }

    /// Persist last Sparks-for-you strip head so the next refresh advances the pool
    /// (same spirit as Sparks player viewed/exclude — strip-local, not player session).
    private static let stripShownKey = "matterya.feed.sparksStrip.shown.v1"

    private static func readStripShownIDs() -> [String] {
        (UserDefaults.standard.array(forKey: stripShownKey) as? [String]) ?? []
    }

    private static func writeStripShownIDs(_ ids: [String]) {
        var merged: [String] = []
        var seen = Set<String>()
        for id in ids + readStripShownIDs() {
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            merged.append(id)
            if merged.count >= 64 { break }
        }
        UserDefaults.standard.set(merged, forKey: stripShownKey)
    }

    /// Warm Sparks For you stills ASAP — parallel AV extract + thumb prefetch.
    private func prefetchStripThumbnails() {
        let sparks = Array(feedReels.prefix(14))
        let hubs = Array((newOnPlay + continueWatching).prefix(3))
        if !sparks.isEmpty {
            ImageCache.shared.prefetchPostThumbnails(sparks, maxPixelSize: 420, aggressive: true)
            // Parallel near-head frame extract — Frame0 CDN often 404s on Bunny.
            VideoFrameCache.shared.warmSparksStripStills(posts: sparks, limit: 12)
            Task(priority: .utility) {
                await Frame0PosterResolver.shared.prefetch(
                    postIDs: sparks.map(\.id),
                    allowDuringFeedFilm: true
                )
            }
        }
        if !hubs.isEmpty {
            ImageCache.shared.prefetchPostThumbnails(hubs, maxPixelSize: 280, aggressive: false)
        }
    }

    private func refreshNewOnPlay(from livingOverride: [CountryPost]? = nil) {
        let living = livingOverride ?? ContentCache.shared.posts(for: .livingVideos) ?? []
        let following = appState.followingIDs
        var candidates = living.filter {
            PlayPlatformBridge.isHubFeedCardVideo($0)
                && (following.isEmpty || following.contains($0.authorID))
        }
        if candidates.isEmpty {
            candidates = living.filter { PlayPlatformBridge.isHubFeedCardVideo($0) }
        }
        if candidates.isEmpty {
            candidates = store.posts.filter { PlayPlatformBridge.isHubFeedCardVideo($0) }
        }
        // Session hubs catalog (may already be warm from Hubs tab).
        if candidates.count < 4 {
            let session = PostsService.shared.hubsSessionCatalog.filter {
                PlayPlatformBridge.isHubFeedCardVideo($0)
            }
            candidates.append(contentsOf: session)
        }
        var seen = Set<String>()
        newOnPlay = candidates
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(8)
            .map { $0 }
    }

    /// Light hubs longform for New on Hubs when disk/session cache is thin.
    private func refreshNewOnPlayNetwork(gen: Int) async {
        let living = ContentCache.shared.posts(for: .livingVideos) ?? []
        let sessionLong = PostsService.shared.hubsSessionCatalog.filter {
            PlayPlatformBridge.isHubFeedCardVideo($0)
        }
        guard living.count + sessionLong.count < 6 else { return }
        let fast = await PostsService.shared.loadLivingVideos(
            globalLimit: 16,
            forceRefresh: false,
            fast: true
        )
        guard gen == stripsNetworkGeneration else { return }
        if !fast.isEmpty {
            refreshNewOnPlay(from: fast)
        }
    }

    private func refreshContinueWatching(network: Bool) async {
        let catalog = YouTubeCatalogService.shared
        guard !catalog.historyIDs().isEmpty else {
            continueWatching = []
            return
        }
        var pools: [[CountryPost]] = [
            ContentCache.shared.posts(for: .livingVideos) ?? [],
            store.posts,
            PostsService.shared.hubsSessionCatalog,
        ]
        // Only hit network if we still have nothing to show from cache.
        if network, buildContinueWatching(pools: pools, allowSeed: false).isEmpty {
            let fast = await PostsService.shared.loadLivingVideos(
                globalLimit: 16,
                forceRefresh: false,
                fast: true
            )
            pools.append(fast)
        }
        continueWatching = buildContinueWatching(pools: pools, allowSeed: false)
        if !continueWatching.isEmpty {
            ImageCache.shared.prefetchHubsListThumbnails(
                continueWatching,
                maxPixelSize: YouTubeMediaLayout.hubsListThumbMaxPixel
            )
        }
    }

    private func buildContinueWatching(pools: [[CountryPost]], allowSeed: Bool) -> [CountryPost] {
        let catalog = YouTubeCatalogService.shared
        var pool: [CountryPost] = []
        var seen = Set<String>()
        for batch in pools {
            for post in batch where seen.insert(post.id).inserted {
                pool.append(post)
            }
        }
        if allowSeed, AppConfig.archiveContentEnabled {
            // Intentionally skipped on hot path.
        }

        let hubLongForm = pool.filter {
            !$0.isReel && PlayPlatformBridge.isHubCatalogContent($0) && $0.playableVideoURL != nil
        }

        var ordered: [CountryPost] = []
        var orderedIDs = Set<String>()
        for post in catalog.historyVideos(from: hubLongForm) where orderedIDs.insert(post.id).inserted {
            ordered.append(post)
        }
        let inProgress = hubLongForm
            .filter { catalog.playbackPosition(for: $0.id) >= 1 }
            .sorted {
                catalog.playbackPosition(for: $0.id) > catalog.playbackPosition(for: $1.id)
            }
        for post in inProgress where orderedIDs.insert(post.id).inserted {
            ordered.append(post)
        }
        return Array(ordered.prefix(8))
    }

    private func toggleLike(_ post: CountryPost) async {
        do {
            let updated: CountryPost
            if post.likedByMe {
                try await PostsService.shared.unlikePost(post.id, baseLikeCount: post.likeCount)
                updated = post.withEngagement(
                    likedByMe: false,
                    likeCount: max(0, post.likeCount - 1),
                    commentCount: post.commentCount
                )
            } else {
                try await PostsService.shared.likePost(post.id, baseLikeCount: post.likeCount)
                updated = post.withEngagement(
                    likedByMe: true,
                    likeCount: post.likeCount + 1,
                    commentCount: post.commentCount
                )
            }
            store.applyLocalUpdate(updated)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
