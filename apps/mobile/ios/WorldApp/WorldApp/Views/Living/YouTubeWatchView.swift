import SwiftUI

/// Tracks meta ScrollView offset so pull-down-to-fullscreen only fires at the top.
private enum HubWatchMetaScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct YouTubeWatchView: View {
    @Environment(AppState.self) private var appState

    let post: CountryPost
    let channel: YouTubeChannel?
    let related: [CountryPost]
    var subscriberCount: Int?
    /// When false, the parent owns a continuous player layer (seamless minimize).
    var embedsPlayer: Bool = true
    var onBack: () -> Void
    var onOpenVideo: (CountryPost) -> Void
    var onOpenChannel: (YouTubeChannel) -> Void

    @State private var currentPost: CountryPost
    @State private var inlineComments: [PostComment] = []
    @State private var commentError: String?
    @State private var commentsExpanded = false
    @State private var dismissDragOffset: CGFloat = 0
    @State private var isPullingToMinimize = false
    @State private var isLiking = false
    /// Endless related shelf — grows as the user scrolls (unique long-form only, never loops).
    @State private var relatedWindow: [RelatedShelfItem] = []
    @State private var relatedCursor = 0
    /// Growing unique candidate pool (seed + SlugShelf pages). Never modulo-recycled.
    @State private var relatedPool: [CountryPost] = []
    @State private var relatedShownIDs: Set<String> = []
    @State private var isFetchingMoreRelated = false
    @State private var relatedNetworkExhausted = false
    /// Scroll offset of meta content (0 = at top). Pull-down-to-FS only when near top.
    @State private var metaScrollOffset: CGFloat = 0
    /// Live pull progress for YT-style grab-to-fullscreen on non-video chrome.
    @State private var fullscreenPullProgress: CGFloat = 0
    /// FS pull only if the drag *began* at scroll top (YouTube: mid-thread scroll stays scroll).
    @State private var metaFSPullArmed = false
    @State private var showReportConfirm = false
    @State private var watchActionToast: String?



    init(
        post: CountryPost,
        channel: YouTubeChannel?,
        related: [CountryPost],
        subscriberCount: Int? = nil,
        embedsPlayer: Bool = true,
        onBack: @escaping () -> Void,
        onOpenVideo: @escaping (CountryPost) -> Void,
        onOpenChannel: @escaping (YouTubeChannel) -> Void
    ) {
        self.post = post
        self.channel = channel
        self.related = related
        self.subscriberCount = subscriberCount
        self.embedsPlayer = embedsPlayer
        self.onBack = onBack
        self.onOpenVideo = onOpenVideo
        self.onOpenChannel = onOpenChannel
        _currentPost = State(initialValue: HubEngagementStore.shared.applyLikeState(to: post).withCommentCount(
            HubEngagementStore.shared.commentCount(post.id, seed: post.commentCount)
        ))
    }

    /// 1 = full chrome visible; 0 = only video.
    /// Tracks pull like a slider: finger down → fade out, finger up → fade in (1:1).
    private var chromeOpacity: Double {
        let localPull = MatteryaPullDownDismiss.pullProgress(forOffset: dismissDragOffset)
        let continuousPull = max(0, min(1, appState.hubPlaybackPullProgress))
        let pull = max(localPull, continuousPull)
        // Soft ease near the ends so the last/first 10% feels less abrupt.
        let t = Double(pull)
        let eased = t * t * (3 - 2 * t)
        return 1 - eased
    }

    /// Whole watch surface opacity — continuous path snaps off as soon as pull/morph starts
    /// so Theme.canvas never fades as a grey rectangle behind the shrinking film.
    private var watchContentOpacity: Double {
        if embedsPlayer {
            return appState.hubPlaybackExpanded ? 1 : 0
        }
        guard appState.hubPlaybackExpanded else { return 0 }
        // Once pull/morph starts, snap chrome off — delayed fade left a grey trail.
        if appState.hubPlaybackPullProgress > 0.01 { return 0 }
        return chromeOpacity
    }

    private var isMinimizingGrab: Bool {
        isPullingToMinimize
            || dismissDragOffset > 2
            || appState.hubPlaybackPullProgress > 0.01
    }

    private static let watchScrollTopID = "hub-watch-meta-top"

    /// Paper under chrome when expanded. Continuous path stays clear — home/paper underlay
    /// paints through; canvas here was the grey box behind the morphing film.
    private var watchChromeBackground: Color {
        if !embedsPlayer { return .clear }
        // Any pull/morph → instant clear (never interpolate canvas→clear = grey trail).
        if isMinimizingGrab || appState.hubPlaybackPullProgress > 0.01 {
            return .clear
        }
        return Theme.canvas
    }

    /// Root backdrop — continuous path always clear so minimize never flashes canvas/ink.
    private var watchRootBackground: Color {
        if !embedsPlayer { return .clear }
        if isMinimizingGrab || appState.hubPlaybackPullProgress > 0.01 {
            return .clear
        }
        return Theme.canvas
    }

    private func scrollMetaToTop(_ proxy: ScrollViewProxy) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            proxy.scrollTo(Self.watchScrollTopID, anchor: .top)
        }
    }

    private var isHubContent: Bool {
        PlayPlatformBridge.isHubCatalogContent(currentPost)
            || HubEngagementStore.isHubContentID(currentPost.id)
    }

    var body: some View {
        GeometryReader { geo in
            // Pure 16:9 below the safe area — matches continuous player (y = safeTop).
            // Dynamic Island stays above the video, never inside it.
            let reservedPlayerHeight = YouTubeMediaLayout.hubsExpandedStageHeight(
                containerWidth: geo.size.width,
                videoAspect: appState.hubPlaybackVideoAspect
            )

            VStack(spacing: 0) {
                playerSection
                    .frame(width: geo.size.width, height: max(120, reservedPlayerHeight))
                    // Continuous player paints the stage — never ink/canvas under the hole
                    // (animated ink→clear was the grey box behind minimize).
                    .background(embedsPlayer ? Theme.ink : Color.clear)
                    .background {
                        GeometryReader { stageGeo in
                            Color.clear.preference(
                                key: HubWatchStageFrameKey.self,
                                value: stageGeo.frame(in: .global)
                            )
                        }
                    }
                    .clipped()
                    .zIndex(2)

                // Title + Like/Send/Keep OUTSIDE ScrollView — only non-scroll FS grab surface
                // (plus continuous player swipe-up on the film). Never attach FS drag to comments.
                titleAndActionsChrome
                    .background(watchChromeBackground)
                    .opacity(chromeOpacity)
                    .allowsHitTesting(chromeOpacity > 0.25)
                    // Drag **down** on title only → FS. Comments ScrollView has zero FS gesture.
                    .highPriorityGesture(titleFullscreenDragGesture)

                // Scroll from top (channel → comments). Related is below — never land there
                // when opening a new video from "More on Matterya".
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Color.clear
                                .frame(height: 1)
                                .id(Self.watchScrollTopID)

                            channelSection
                                .padding(.top, 10)

                            descriptionSection
                                .padding(.horizontal, Theme.pagePadding)
                                .padding(.top, 8)
                                .id("desc-\(currentPost.id)")

                            Divider()
                                .padding(.horizontal, Theme.pagePadding)
                                .padding(.top, 8)

                            commentsSection
                                .padding(.top, 4)
                                .id("comments-\(currentPost.id)")

                            if !relatedWindow.isEmpty || !relatedPool.isEmpty || !related.isEmpty {
                                relatedHeader
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(relatedWindow) { item in
                                        YouTubeVideoListRow(post: item.post) {
                                            onOpenVideo(item.post)
                                        }
                                        .onAppear {
                                            if item.id == relatedWindow.last?.id {
                                                appendRelatedPage()
                                            }
                                            warmRelatedAround(item)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.bottom, 28)
                        // Full-content minY is reliable; zero-height top probes often stick at 0
                        // and permanently steal the pan gesture from comments.
                        .background {
                            GeometryReader { g in
                                Color.clear.preference(
                                    key: HubWatchMetaScrollOffsetKey.self,
                                    value: g.frame(in: .named("hub-watch-meta-scroll")).minY
                                )
                            }
                        }
                    }
                    .coordinateSpace(name: "hub-watch-meta-scroll")
                    .onPreferenceChange(HubWatchMetaScrollOffsetKey.self) { y in
                        metaScrollOffset = y
                        // Left the top while pulling → cancel FS, hand control back to scroll.
                        if !isMetaAtScrollTop, fullscreenPullProgress > 0 || metaFSPullArmed {
                            cancelMetaFullscreenPull(animated: false)
                        }
                    }
                    .contentMargins(.all, 0, for: .scrollContent)
                    .scrollDismissesKeyboard(.interactively)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(watchChromeBackground.opacity(chromeOpacity))
                    .opacity(chromeOpacity)
                    .allowsHitTesting(chromeOpacity > 0.25)
                    // CRITICAL: no DragGesture / simultaneousGesture on this ScrollView.
                    // Continuous player pass-through only claims the video stage rect, so
                    // comment pans never open fullscreen.
                    .onAppear {
                        scrollMetaToTop(proxy)
                    }
                    .onChange(of: post.id) { _, _ in
                        scrollMetaToTop(proxy)
                    }
                    .onChange(of: currentPost.id) { _, _ in
                        scrollMetaToTop(proxy)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            // Live grab feedback while pulling meta toward fullscreen (YT-style).
            .overlay(alignment: .top) {
                if fullscreenPullProgress > 0.02 {
                    Capsule()
                        .fill(Color.white.opacity(0.35 + Double(fullscreenPullProgress) * 0.4))
                        .frame(width: 36 + fullscreenPullProgress * 28, height: 4)
                        .padding(.top, 6)
                        .allowsHitTesting(false)
                }
            }
            // Continuous: hide as soon as pull/morph starts so canvas never fades behind film.
            .opacity(watchContentOpacity)
            .allowsHitTesting(watchContentOpacity > 0.4)
        }
        // Continuous player: never flash paper-white under a faded watch route.
        .background(watchRootBackground)
        // No implicit chrome animation while grabbing — 1:1 with finger via pull progress.
        .animation(isMinimizingGrab ? nil : MatteryaMotion.micro, value: chromeOpacity)
        .transaction { txn in
            if isMinimizingGrab { txn.disablesAnimations = true }
        }
        // Stay in the safe area — video begins *below* the Dynamic Island.
        // Feed / non-expanded share still uses the sheet. Expanded Hubs uses an overlay so
        // GlobalHubPlaybackLayer never pauses or collapses to mini.
        .sharePostSheet(appState: appState)
        .overlay {
            if appState.hubPlaybackExpanded,
               !isMinimizingGrab,
               let sharePost = appState.sharePostSheet {
                HubsShareOverlay(post: sharePost) {
                    appState.sharePostSheet = nil
                    appState.hubPlaybackPlaying = true
                    NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(80)
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.9), value: appState.sharePostSheet?.id)
        .task(id: currentPost.id) {
            // Instant warm paint, then progressive comments (never block on 2k rows).
            if let warm = CommentsWarmCache.shared.cached(currentPost.id), !warm.isEmpty {
                inlineComments = warm
            }
            await hydrateEngagement()
            YouTubeCatalogService.shared.recordWatch(currentPost.id)
            resetRelatedShelf()
        }
        .onChange(of: post.id) { _, _ in
            currentPost = HubEngagementStore.shared.applyLikeState(to: post)
            // Drop previous video's thread so we don't flash wrong comments.
            if let warm = CommentsWarmCache.shared.cached(post.id), !warm.isEmpty {
                inlineComments = warm
            } else {
                inlineComments = []
            }
            commentsExpanded = false
            resetRelatedShelf()
        }
        .onChange(of: related.count) { _, _ in
            if relatedWindow.isEmpty { resetRelatedShelf() }
        }
        .onChange(of: inlineComments.count) { _, count in
            guard isHubContent else { return }
            if count != currentPost.commentCount {
                currentPost = currentPost.withEngagement(
                    likedByMe: currentPost.likedByMe,
                    likeCount: currentPost.likeCount,
                    commentCount: count
                )
            }
        }
    }

    private func hydrateEngagement() async {
        let postID = currentPost.id
        // Re-apply local likes first (never wipe optimistic engagement).
        // Skip getPostByID on the hot path — it delayed first comments paint by a full RTT.
        if isHubContent {
            currentPost = HubEngagementStore.shared.applyLikeState(to: currentPost)
        }

        // Progressive comments: first page paints fast; fuller thread tops up in background.
        // Also seeds CommentsWarmCache so PostCommentsView does not re-fetch 2000 rows.
        let loaded = await CommentsWarmCache.shared.loadProgressive(postID)
        guard !Task.isCancelled, currentPost.id == postID else { return }
        if !loaded.isEmpty || inlineComments.isEmpty {
            inlineComments = loaded
        }
        if isHubContent || loaded.count > currentPost.commentCount {
            currentPost = currentPost.withEngagement(
                likedByMe: currentPost.likedByMe,
                likeCount: currentPost.likeCount,
                commentCount: max(currentPost.commentCount, loaded.count)
            )
        }

        // Background top-up → update the live binding (cache alone wouldn't refresh UI).
        Task { @MainActor in
            let more = (try? await PostsService.shared.listComments(
                postID,
                limit: PostsService.commentsBackgroundLimit,
                resolveOrigin: true
            )) ?? []
            guard currentPost.id == postID, more.count > inlineComments.count else { return }
            inlineComments = more
            CommentsWarmCache.shared.store(postID, comments: more)
            currentPost = currentPost.withEngagement(
                likedByMe: currentPost.likedByMe,
                likeCount: currentPost.likeCount,
                commentCount: max(currentPost.commentCount, more.count)
            )
        }

        // Optional light post refresh (likes) after comments are already on screen.
        if !isHubContent {
            Task {
                if let refreshed = try? await PostsService.shared.getPostByID(postID),
                   currentPost.id == postID {
                    currentPost = HubEngagementStore.shared.applyLikeState(to: refreshed)
                }
            }
        }
    }

    private func descriptionText(for post: CountryPost) -> String {
        let body = post.displayBody.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { return body }
        return (post.displayCaption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @ViewBuilder
    private var descriptionSection: some View {
        let text = descriptionText(for: currentPost)
        if text.isEmpty {
            EmptyView()
        } else {
            // Same expand control for hub + live — only appears when text is truncated.
            YouTubeExpandableDescription(text: text)
        }
    }

    private var playerSection: some View {
        ZStack(alignment: .topLeading) {
            // Continuous layer paints into this hole when embedsPlayer is false.
            playerSurface

            // No chevron — pull-down on the video minimizes (continuous layer owns the gesture).
            if embedsPlayer {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(minimizeDragGesture)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(embedsPlayer ? Theme.ink : Color.clear)
        .onDisappear {
            dismissDragOffset = 0
            isPullingToMinimize = false
        }
    }

    private var minimizeDragGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .local)
            .onChanged { value in
                var offset = dismissDragOffset
                var dragging = isPullingToMinimize
                MatteryaPullDownDismiss.applyChanged(value, offset: &offset, isDragging: &dragging)
                // Use raw translation for 1:1 slider fade (offset may rubber-band).
                let liveOffset = dragging ? max(0, value.translation.height) : 0
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    dismissDragOffset = liveOffset
                    isPullingToMinimize = dragging
                }
            }
            .onEnded { value in
                // Same rule as continuous layer: leave grab mid-pull → mini now.
                if MatteryaPullDownDismiss.shouldMinimizeOnRelease(
                    value,
                    dragOffset: dismissDragOffset,
                    pullProgress: MatteryaPullDownDismiss.pullProgress(forOffset: dismissDragOffset)
                ) {
                    dismissDragOffset = 0
                    isPullingToMinimize = false
                    onBack()
                } else {
                    withAnimation(.easeOut(duration: 0.16)) {
                        dismissDragOffset = 0
                        isPullingToMinimize = false
                    }
                }
            }
    }

    /// True when meta ScrollView cannot scroll up any further (YouTube gate for FS pull).
    private var isMetaAtScrollTop: Bool {
        // Content top ≈ 0 when pinned; scrolled content is clearly negative.
        // Slightly looser than before so rubber-band bounce doesn't arm FS mid-thread.
        metaScrollOffset >= -2
    }

    /// Allow FS gesture on the scroll view only at top or while an armed pull is in flight.
    private var metaScrollAllowsFSPull: Bool {
        // Never leave FS drag armed once we've left the top — pure comments scroll.
        if metaFSPullArmed || fullscreenPullProgress > 0.02 {
            return isMetaAtScrollTop || fullscreenPullProgress > 0.02
        }
        return isMetaAtScrollTop
    }

    /// Title/actions sit outside the ScrollView — always eligible for pull-to-fullscreen.
    private var titleFullscreenDragGesture: some Gesture {
        metaFullscreenDragGesture(requiresScrollTop: false)
    }

    /// Comments / related — FS only if the drag began while scroll was at top.
    private var scrollMetaFullscreenDragGesture: some Gesture {
        metaFullscreenDragGesture(requiresScrollTop: true)
    }

    /// YouTube-style: drag **down** → fullscreen **only** when there is no more scroll-up.
    /// Mid-thread (comments / More on Matterya): normal scroll only.
    private func metaFullscreenDragGesture(requiresScrollTop: Bool) -> some Gesture {
        DragGesture(minimumDistance: requiresScrollTop ? 28 : 10, coordinateSpace: .local)
            .onChanged { value in
                guard appState.hubPlaybackPost != nil, appState.hubPlaybackExpanded else { return }
                guard !isMinimizingGrab else { return }

                let y = value.translation.height
                let x = abs(value.translation.width)

                // Arm once at drag start.
                if !metaFSPullArmed, fullscreenPullProgress < 0.01 {
                    if requiresScrollTop {
                        // Must already be at top — otherwise this drag is pure scroll.
                        guard isMetaAtScrollTop else { return }
                        // Clear downward pull only (finger down). Upward = comments scroll.
                        guard y > 22, y > x * 1.1 else { return }
                        metaFSPullArmed = true
                    } else {
                        // Title chrome — arm on clear downward pull.
                        guard y > 8, y > x * 0.85 else { return }
                        metaFSPullArmed = true
                    }
                }

                guard metaFSPullArmed || !requiresScrollTop else { return }
                // If we scrolled off the top mid-gesture, abort FS.
                if requiresScrollTop, !isMetaAtScrollTop, fullscreenPullProgress < 0.08 {
                    cancelMetaFullscreenPull(animated: false)
                    return
                }

                guard y > 0, y > x * 0.75 else {
                    if fullscreenPullProgress > 0 {
                        cancelMetaFullscreenPull(animated: false)
                    }
                    return
                }

                // 1:1 grab feel (cap at 1) — drives continuous player morph + pill.
                let p = min(1, max(0, y / 140))
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    fullscreenPullProgress = p
                    appState.setHubFullscreenPullProgress(p)
                }
            }
            .onEnded { value in
                defer { metaFSPullArmed = false }

                guard appState.hubPlaybackPost != nil, appState.hubPlaybackExpanded else {
                    cancelMetaFullscreenPull(animated: true)
                    return
                }
                guard !isMinimizingGrab else {
                    cancelMetaFullscreenPull(animated: true)
                    return
                }
                // Scroll-area pull: must have been armed at top.
                if requiresScrollTop, !metaFSPullArmed, fullscreenPullProgress < 0.05 {
                    cancelMetaFullscreenPull(animated: false)
                    return
                }
                if requiresScrollTop, !isMetaAtScrollTop, fullscreenPullProgress < 0.2 {
                    cancelMetaFullscreenPull(animated: true)
                    return
                }

                let y = value.translation.height
                let x = abs(value.translation.width)
                let predicted = value.predictedEndTranslation.height
                guard y > x * 0.75 else {
                    cancelMetaFullscreenPull(animated: true)
                    return
                }
                if y > 52 || predicted > 120 || fullscreenPullProgress > 0.42 {
                    // Commit FS — leave hubFullscreenPullProgress for continuous layer morph.
                    ReelsTwistHaptics.pullDismiss()
                    withAnimation(MatteryaMotion.micro) {
                        fullscreenPullProgress = 0
                    }
                    appState.requestHubFullscreen()
                } else {
                    cancelMetaFullscreenPull(animated: true)
                }
            }
    }

    private func cancelMetaFullscreenPull(animated: Bool) {
        metaFSPullArmed = false
        let clear = {
            fullscreenPullProgress = 0
            appState.setHubFullscreenPullProgress(0)
        }
        if animated {
            withAnimation(MatteryaMotion.ytMorph) { clear() }
        } else {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { clear() }
        }
    }

    private var playerSurface: some View {
        Group {
            if embedsPlayer, let url = currentPost.playableVideoURL {
                YouTubeVideoFrame(style: .watch) {
                    VideoPlayerView(
                        url: url,
                        posterURL: currentPost.posterImageURL,
                        placement: "video",
                        countryCode: currentPost.countryCode,
                        contentCountryCode: currentPost.countryCode,
                        postID: currentPost.id,
                        adsEnabled: false,
                        isActive: true,
                        loops: false,
                        muted: false,
                        showsControls: true,
                        allowsFullscreen: false,
                        startTime: YouTubeCatalogService.shared.playbackPosition(for: currentPost.id),
                        fillsFrame: false, // fit full frame — never crop Hubs watch
                        onViewed: { Task { await PostsService.shared.recordView(currentPost) } }
                    )
                }
            } else if embedsPlayer {
                YouTubeVideoFrame(style: .watch) {
                    YouTubeVideoThumbnail(
                        post: currentPost,
                        maxPixelSize: 900,
                        frameStyle: .watch,
                        embedsFrame: false
                    )
                }
            } else {
                // Continuous GlobalHubPlaybackLayer draws the video into this hole.
                // Never solid black — that stayed on screen as a “black slab” after minimize.
                YouTubeVideoFrame(style: .watch) {
                    Color.clear
                }
            }
        }
    }

    /// Title + meta + Like/Send/Keep — single tight stack (YouTube: title then actions, no air gap).
    @ViewBuilder
    private var titleAndActionsChrome: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                // One caption: body when present; headline only when body empty.
                if !currentPost.displayExcerpt.isEmpty {
                    Text(currentPost.displayExcerpt)
                        .font(.system(size: 16, weight: .semibold, design: .default))
                        .foregroundStyle(isMinimizingGrab ? Theme.paper : Theme.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
                // Meta — 2pt under title.
                if currentPost.viewCount > 0 || !currentPost.createdAt.isEmpty {
                    HStack(spacing: 6) {
                        if currentPost.viewCount > 0 {
                            Text("\(currentPost.viewCount.formatted()) views")
                                .font(.caption2)
                                .foregroundStyle(isMinimizingGrab ? Theme.paper.opacity(0.7) : Theme.inkMuted)
                        }
                        if currentPost.viewCount > 0, !currentPost.createdAt.isEmpty {
                            Text("·")
                                .font(.caption2)
                                .foregroundStyle(isMinimizingGrab ? Theme.paper.opacity(0.5) : Theme.inkMuted)
                        }
                        if !currentPost.createdAt.isEmpty {
                            Text(RelativeTime.format(currentPost.createdAt))
                                .font(.caption2)
                                .foregroundStyle(isMinimizingGrab ? Theme.paper.opacity(0.7) : Theme.inkMuted)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.top, 8)

            // Like · Send · Keep · ⋮ — vertical dots on the right of the action row.
            actionSection
                .padding(.top, 3)
                .padding(.bottom, 6)
        }
        .matteryaReportDialog("Report this video", isPresented: $showReportConfirm) { reason in
            Task { await reportCurrentVideo(reason: reason) }
        }
        .overlay(alignment: .bottom) {
            if let watchActionToast {
                Text(watchActionToast)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.paper)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Theme.ink.opacity(0.92), in: Capsule())
                    .padding(.bottom, 4)
                    .transition(.opacity)
            }
        }
    }

    private var hubsWatchOverflowMenu: some View {
        Menu {
            Button {
                showReportConfirm = true
            } label: {
                Label("Report video", systemImage: "flag")
            }
            if !currentPost.authorID.isEmpty {
                Button(role: .destructive) {
                    appState.blockUser(
                        currentPost.authorID,
                        username: currentPost.author?.username,
                        displayName: currentPost.author?.displayName
                    )
                } label: {
                    Label("Block creator", systemImage: "hand.raised")
                }
            }
        } label: {
            Image(systemName: "ellipsis.vertical")
                .font(.body.weight(.semibold))
                .foregroundStyle(isMinimizingGrab ? Theme.paper.opacity(0.85) : Theme.ink)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Video options")
    }

    private func reportCurrentVideo(reason: String) async {
        do {
            let reported = try await PostsService.shared.reportPost(currentPost.id, reason: reason)
            await MainActor.run {
                watchActionToast = reported ? "Video reported. Thank you." : "Could not report video."
            }
        } catch {
            await MainActor.run {
                watchActionToast = error.localizedDescription
            }
        }
        try? await Task.sleep(nanoseconds: 2_200_000_000)
        await MainActor.run {
            if watchActionToast != nil { watchActionToast = nil }
        }
    }

    @ViewBuilder
    private var channelSection: some View {
        if let channel {
            YouTubeChannelRow(
                channel: channel,
                subscriberCount: subscriberCount,
                onTapChannel: { onOpenChannel(channel) }
            )
            .padding(.horizontal, Theme.pagePadding)
        } else {
            YouTubeVideoMetadataRow(post: currentPost, showsMenu: true)
                .padding(.horizontal, Theme.pagePadding)
        }
    }

    /// Matterya action chips — plain HStack, no nested ScrollView (that added a tall gap).
    private var actionSection: some View {
        HStack(spacing: 8) {
            watchActionChip(
                icon: currentPost.likedByMe ? "heart.fill" : "heart",
                label: currentPost.likeCount > 0 ? "\(currentPost.likeCount)" : "Like",
                accent: currentPost.likedByMe,
                accentColor: Theme.like
            ) {
                toggleLike()
            }
            .disabled(isLiking)

            watchActionChip(icon: "arrowshape.turn.up.right", label: "Send") {
                appState.hubPlaybackPlaying = true
                appState.presentShareSheet(for: currentPost)
                NotificationCenter.default.post(
                    name: .matteryaResumePlaybackAfterInterrupt,
                    object: nil
                )
            }

            watchActionChip(
                icon: appState.isPostSaved(currentPost.id) ? "bookmark.fill" : "bookmark",
                label: appState.isPostSaved(currentPost.id) ? "Kept" : "Keep",
                accent: appState.isPostSaved(currentPost.id)
            ) {
                Task { _ = await appState.toggleSavePost(currentPost) }
            }

            Spacer(minLength: 0)

            hubsWatchOverflowMenu
        }
        .padding(.horizontal, Theme.pagePadding)
        .padding(.vertical, 0)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func watchActionChip(
        icon: String,
        label: String,
        accent: Bool = false,
        accentColor: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(label)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(
                accent
                    ? (accentColor != nil ? accentColor! : Theme.paper)
                    : Theme.ink
            )
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(
                    accent
                        ? (accentColor != nil ? accentColor!.opacity(0.14) : Theme.ink)
                        : Theme.surface
                )
            )
            .overlay(
                Capsule().stroke(
                    accent
                        ? (accentColor ?? Theme.border).opacity(0.35)
                        : Theme.border.opacity(0.8),
                    lineWidth: 0.5
                )
            )
        }
        .buttonStyle(.plain)
    }

    private var commentsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(max(currentPost.commentCount, inlineComments.count)) Comments")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                if max(currentPost.commentCount, inlineComments.count) > 3 {
                    Button(commentsExpanded ? "Show less" : "View all") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            commentsExpanded.toggle()
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accentBright)
                }
            }
            .padding(.horizontal, Theme.pagePadding)

            PostCommentsView(
                postID: currentPost.id,
                comments: $inlineComments,
                showsComposer: true,
                maxVisibleComments: commentsExpanded ? nil : 3,
                totalCommentCount: max(currentPost.commentCount, inlineComments.count),
                onViewAllComments: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        commentsExpanded = true
                    }
                },
                onError: { message in
                    // Suppress GraphQL Yoga masked failures on hub seed videos.
                    if message.localizedCaseInsensitiveContains("unexpected") { return }
                    commentError = message
                }
            )
            .padding(.horizontal, Theme.pagePadding)

            if let commentError, !commentError.localizedCaseInsensitiveContains("unexpected") {
                Text(commentError)
                    .font(.caption)
                    .foregroundStyle(Theme.danger)
                    .padding(.horizontal, Theme.pagePadding)
            }
        }
        .padding(.bottom, 8)
    }

    private var relatedHeader: some View {
        Text(MatteryaCopy.moreOnHubs)
            .font(.system(.headline, design: .serif))
            .fontWeight(.regular)
            .foregroundStyle(Theme.ink)
            .matteryaBrandLine()
            .padding(.horizontal, Theme.pagePadding)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct RelatedShelfItem: Identifiable {
        let id: String
        let post: CountryPost
    }

    private func resetRelatedShelf() {
        relatedCursor = 0
        relatedWindow = []
        relatedShownIDs = [currentPost.id]
        relatedNetworkExhausted = false
        relatedPool = buildInitialRelatedPool()
        // Netflix-dense related shelf under the player.
        appendRelatedPage(count: 24)
        Task { await ensureRelatedHeadroom(minRemaining: 24) }
    }

    /// Seed from parent related + cached For you / slug shelves — never a tiny looping list.
    private func buildInitialRelatedPool() -> [CountryPost] {
        var seen = Set<String>([currentPost.id])
        var pool: [CountryPost] = []
        func take(_ items: [CountryPost]) {
            for post in items {
                guard post.id != currentPost.id else { continue }
                guard PlayPlatformBridge.isHubsForYouLongForm(post)
                    || (post.hasVideo && !post.isReel)
                else { continue }
                guard seen.insert(post.id).inserted else { continue }
                pool.append(post)
            }
        }
        take(related)
        let slug = YouTubeCatalogService.parentHubSlug(for: currentPost)
        take(SlugShelfStore.shared.cachedPosts(for: slug))
        take(SlugShelfStore.shared.cachedPosts(for: SlugShelfStore.forYouKey))
        return pool
    }

    private var relatedRemainingCount: Int {
        relatedPool.reduce(0) { partial, post in
            partial + (relatedShownIDs.contains(post.id) ? 0 : 1)
        }
    }

    /// Append the next unique page. Never modulo-recycles the same videos.
    private func appendRelatedPage(count: Int = 24) {
        let remaining = relatedPool.filter { !relatedShownIDs.contains($0.id) }
        if remaining.isEmpty {
            Task { await fetchMoreRelatedThenAppend(count: count) }
            return
        }
        let batch = Array(remaining.prefix(count))
        var next: [RelatedShelfItem] = []
        next.reserveCapacity(batch.count)
        for (i, post) in batch.enumerated() {
            relatedShownIDs.insert(post.id)
            next.append(RelatedShelfItem(id: "\(post.id)-\(relatedCursor + i)", post: post))
        }
        relatedCursor += batch.count
        relatedWindow.append(contentsOf: next)
        warmRelatedMedia(prefix: min(3, next.count), from: next, resolveArchive: relatedWindow.count <= 24)
        if relatedRemainingCount < 16 {
            Task { await ensureRelatedHeadroom(minRemaining: 24) }
        }
    }

    @MainActor
    private func fetchMoreRelatedThenAppend(count: Int) async {
        await ensureRelatedHeadroom(minRemaining: max(count, 24))
        let remaining = relatedPool.filter { !relatedShownIDs.contains($0.id) }
        guard !remaining.isEmpty else { return }
        appendRelatedPage(count: count)
    }

    /// Pull more unique long-form from slug + For you shelves until headroom is filled.
    @MainActor
    private func ensureRelatedHeadroom(minRemaining: Int) async {
        guard !isFetchingMoreRelated else { return }
        guard relatedRemainingCount < minRemaining else { return }
        guard !relatedNetworkExhausted else { return }
        isFetchingMoreRelated = true
        defer { isFetchingMoreRelated = false }

        let slug = YouTubeCatalogService.parentHubSlug(for: currentPost)
        let watchID = currentPost.id
        var pages = 0
        var sawFresh = false

        while relatedRemainingCount < minRemaining, pages < 2 {
            if Task.isCancelled { return }
            pages += 1

            let page: SlugShelfStore.Page
            if SlugShelfStore.shared.hasMore(for: slug) {
                // Ensure first page exists before load-more.
                if SlugShelfStore.shared.cachedPosts(for: slug).isEmpty {
                    page = await SlugShelfStore.shared.loadShelf(slug, force: false)
                } else {
                    page = await SlugShelfStore.shared.loadMoreShelf(slug)
                }
            } else if SlugShelfStore.shared.hasMore(for: SlugShelfStore.forYouKey) {
                if SlugShelfStore.shared.cachedPosts(for: SlugShelfStore.forYouKey).isEmpty {
                    page = await SlugShelfStore.shared.loadForYou(force: false)
                } else {
                    page = await SlugShelfStore.shared.loadMoreForYou()
                }
            } else if pages == 1 {
                // Cold shelves — force a For you page once.
                page = await SlugShelfStore.shared.loadForYou(force: false)
            } else {
                relatedNetworkExhausted = true
                break
            }

            let existing = Set(relatedPool.map(\.id)).union(relatedShownIDs)
            let fresh = page.items.filter { post in
                guard !existing.contains(post.id), post.id != watchID else { return false }
                return PlayPlatformBridge.isHubsForYouLongForm(post)
                    || (post.hasVideo && !post.isReel)
            }
            if !fresh.isEmpty {
                sawFresh = true
                relatedPool.append(contentsOf: fresh)
            }
            if page.nextCursor == nil, fresh.isEmpty {
                // This shelf is dry — loop will try For you / stop.
                if !SlugShelfStore.shared.hasMore(for: slug),
                   !SlugShelfStore.shared.hasMore(for: SlugShelfStore.forYouKey) {
                    relatedNetworkExhausted = true
                    break
                }
            }
        }

        if !sawFresh,
           !SlugShelfStore.shared.hasMore(for: slug),
           !SlugShelfStore.shared.hasMore(for: SlugShelfStore.forYouKey) {
            relatedNetworkExhausted = true
        }
    }

    private func warmRelatedAround(_ item: RelatedShelfItem) {
        guard let idx = relatedWindow.firstIndex(where: { $0.id == item.id }) else { return }
        ScrollBudget.noteCellAppear()
        // Mid-fling: skip prefetch (cells paint from memory). Settled: 5-ahead sliding window.
        guard !ScrollBudget.isFlinging else { return }
        let ahead = SparkWarmPool.MediaBudget.playerAheadHubs
        let end = min(relatedWindow.count, idx + ahead + 1)
        guard idx < end else { return }
        warmRelatedMedia(prefix: end - idx, from: Array(relatedWindow[idx..<end]), resolveArchive: false)
        // AV sliding window on related queue — tap next hubs without black cold-start.
        SparkWarmPool.shared.prepareHubsWindow(
            posts: relatedWindow.map(\.post),
            around: idx
        )
    }

    private func warmRelatedMedia(
        prefix: Int,
        from items: [RelatedShelfItem]? = nil,
        resolveArchive: Bool = false
    ) {
        let slice = items ?? Array(relatedWindow.prefix(prefix))
        let posts = slice.map(\.post)
        // Thumbnails (cheap JPEG posters). Match list maxPixelSize.
        ImageCache.shared.prefetchPostThumbnails(
            posts,
            maxPixelSize: YouTubeMediaLayout.hubsListThumbMaxPixel,
            aggressive: false
        )
        // First page of related: park 5 ahead under the concurrent warm cap.
        if relatedWindow.count <= 16 || resolveArchive {
            SparkWarmPool.shared.prepareHubsWindow(posts: relatedWindow.map(\.post), around: 0)
        }
        guard resolveArchive else { return }
        for post in posts.prefix(SparkWarmPool.MediaBudget.playerAheadHubs + 1) {
            if let url = post.playableVideoURL, ArchiveVideoPlayback.isArchiveURL(url) {
                ArchiveVideoPlayback.warmResolve(url)
            }
        }
    }

    /// Optimistic like — seed/hub IDs always succeed locally (no GraphQL "Unexpected error").
    private func toggleLike() {
        guard !isLiking else { return }
        isLiking = true
        let wasLiked = currentPost.likedByMe
        let previous = currentPost
        let nextLiked = !wasLiked
        let nextCount = nextLiked ? currentPost.likeCount + 1 : max(0, currentPost.likeCount - 1)
        currentPost = currentPost.withEngagement(
            likedByMe: nextLiked,
            likeCount: nextCount,
            commentCount: currentPost.commentCount
        )
        commentError = nil

        Task { @MainActor in
            defer { isLiking = false }
            // likePost/unlikePost never throw for seed/hub; GraphQL failures fall back locally.
            if wasLiked {
                try? await PostsService.shared.unlikePost(previous.id, baseLikeCount: previous.likeCount)
            } else {
                try? await PostsService.shared.likePost(previous.id, baseLikeCount: previous.likeCount)
            }
            // Keep optimistic UI; re-apply store when it has a recorded state.
            let applied = HubEngagementStore.shared.applyLikeState(
                to: previous.withEngagement(
                    likedByMe: nextLiked,
                    likeCount: nextCount,
                    commentCount: previous.commentCount
                )
            )
            currentPost = applied
            PostsService.shared.publishPostChange(currentPost)
            commentError = nil
        }
    }
}

private extension CountryPost {
    func withCommentCount(_ count: Int) -> CountryPost {
        withEngagement(likedByMe: likedByMe, likeCount: likeCount, commentCount: count)
    }
}

/// Attaches FS pull **only** when enabled — detaching fully restores comments scroll.
private struct HubMetaFSPullModifier<G: Gesture>: ViewModifier {
    let enabled: Bool
    let gesture: G

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.simultaneousGesture(gesture)
        } else {
            content
        }
    }
}
