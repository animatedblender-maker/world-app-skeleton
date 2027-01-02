import SwiftUI
import UIKit

private enum ReelsHaptics {
    /// Intentional like only — never fire on scroll/snap (Instagram-style silent paging).
    static func like() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.55)
    }
}

/// Sparks AV warm — BunnyFilmEngine only when flag on (hard cut from SparkWarmPool).
@MainActor
private func sparksPrepareAV(
    posts: [CountryPost],
    around tip: Int,
    policy: SparkWarmPool.PreparePolicy = .settled
) {
    guard posts.indices.contains(tip) else { return }
    // Stills: tip+next only while flinging (heavy Frame0 storms lagged the pager).
    let fling = ScrollBudget.isFlinging || policy == .flingProtect
    let lo = max(0, tip - (fling ? 0 : 1))
    let hi = min(posts.count - 1, tip + (fling ? 1 : BunnyFilmBudget.ahead(for: .sparks)))
    if lo <= hi {
        let band = Array(posts[lo...hi])
        ImageCache.shared.prefetchPostThumbnails(
            band,
            maxPixelSize: fling ? 480 : 720,
            aggressive: !fling
        )
        if !fling {
            Task(priority: .utility) {
                await Frame0PosterResolver.shared.prefetch(postIDs: band.map(\.id))
            }
        }
    }
    if BunnyFilmBudget.engineEnabled {
        let refs: [BunnyFilmEngine.PostRef] = posts.compactMap { p in
            guard let u = p.playableVideoURL ?? MediaURLResolver.videoURL(for: p) else { return nil }
            return .init(postID: p.id, url: u)
        }
        guard !refs.isEmpty else { return }
        let tipRef = refs.firstIndex(where: { $0.postID == posts[tip].id }) ?? 0
        BunnyFilmEngine.shared.prepare(posts: refs, tipIndex: tipRef, surface: .sparks)
        return
    }
    SparkWarmPool.shared.preparePlayerWindow(posts: posts, around: tip, policy: policy)
}

/// Vertical Sparks feed — **UIKit paging** (TikTok / IG style), not SwiftUI ScrollView.
struct ReelsVerticalFeed: View {
    @Environment(AppState.self) private var appState
    @Binding var posts: [CountryPost]
    @Binding var activeIndex: Int

    var bottomInset: CGFloat = Theme.tabBarHeight + 12
    var showsOpenPostAction = true
    var showsProgressRail = true
    var viewerCountryCode: String? = nil
    var isScrollEnabled: Bool = true
    var onNearEnd: (() -> Void)? = nil
    var onNearStart: (() -> Void)? = nil
    var onOpenComments: ((String) -> Void)? = nil
    /// Swipe right to close the Sparks full-screen viewer.
    var onDismiss: (() -> Void)? = nil
    /// First page continues mid-clip from the feed card (skip warm-window race on open).
    var continueFromFeedPostID: String? = nil

    var body: some View {
        ZStack(alignment: .top) {
            SparksUIKitPager(
                posts: $posts,
                activeIndex: $activeIndex,
                bottomInset: bottomInset,
                showsOpenPostAction: showsOpenPostAction,
                viewerCountryCode: viewerCountryCode,
                isScrollEnabled: isScrollEnabled,
                onNearEnd: onNearEnd,
                onNearStart: onNearStart,
                onOpenComments: onOpenComments,
                onLikeToggle: { post in Task { await toggleLike(post) } },
                onOpenPost: { post in openPost(post) },
                onDismiss: onDismiss,
                continueFromFeedPostID: continueFromFeedPostID
            )
            .ignoresSafeArea(.all)

            if showsProgressRail, posts.count > 1 {
                ReelsProgressRail(
                    posts: posts,
                    activeIndex: activeIndex,
                    viewerCountryCode: viewerCountryCode
                )
                // Sit just under the status bar / Dynamic Island.
                .padding(.top, 58)
                .padding(.horizontal, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .ignoresSafeArea(.all)
        .onAppear {
            // Don’t silenceAll / pauseAll here — feed already soft-handed off; wiping
            // the warm buffer made open feel like a cold start.
            // presentGlobalSparks already landing-warmed focus+next; ReelsScrollViewer.task
            // refills after claim. Skip a third MainActor prepare on the open frame.
            if posts.indices.contains(activeIndex) {
                appState.reelsFocusPostID = posts[activeIndex].id
                recordView(at: activeIndex)
            }
        }
        .onDisappear {
            // closeReelsViewer already muted + unlocked Feed tip. A second pool silence
            // here re-mutes the tip after remount. Only hush if Sparks is still open.
            guard appState.reelsViewerContext != nil else { return }
            MediaPlaybackCoordinator.shared.silenceSparksDismissPreservingHubsMini()
        }
        .onChange(of: activeIndex) { _, idx in
            if posts.indices.contains(idx) {
                appState.reelsFocusPostID = posts[idx].id
            }
            // Discovery/network off the focus tick — claim + first frame win first.
            DispatchQueue.main.async {
                recordView(at: idx)
            }
            // Always refill ahead — mid-fling deep-warms next clips so enter is frame 0.
            sparksPrepareAV(
                posts: posts,
                around: idx,
                policy: ScrollBudget.isFlinging ? .flingProtect : .settled
            )
            // Request next catalog bulk early — waiting until -16 left the player
            // stalled on load-more / rotate at the tail.
            if !ScrollBudget.isFlinging, idx >= max(0, posts.count - 24) {
                DispatchQueue.main.async { onNearEnd?() }
            }
        }
    }

    private func openPost(_ post: CountryPost) {
        appState.closeReelsViewer()
        appState.openPostInFeed(postID: post.id)
    }

    private func recordView(at index: Int) {
        guard posts.indices.contains(index) else { return }
        let post = posts[index]
        SparkDiscoveryEngine.markWatched(post)
        Task { await PostsService.shared.recordView(post) }
        // Do NOT reorder the live queue here — swipe up then down must keep the same
        // clips in the same places (TikTok/IG history). New pages append only.
    }

    private func toggleLike(_ post: CountryPost) async {
        guard let index = posts.firstIndex(where: { $0.id == post.id }) else { return }
        // Always use the *current* array state — UIKit cells capture a stale `post`
        // at configure time, so `post.likedByMe` can never flip to unlike.
        let current = posts[index]
        let wasLiked = current.likedByMe
        let nextLiked = !wasLiked
        let nextCount = nextLiked
            ? current.likeCount + 1
            : max(0, current.likeCount - 1)

        // Optimistic UI so the heart flips immediately (including unlike).
        // Prefer withEngagement so we keep every media/author field intact.
        let optimistic = current.withEngagement(
            likedByMe: nextLiked,
            likeCount: nextCount,
            commentCount: current.commentCount
        )
        posts[index] = optimistic

        // unlikePost / likePost are local-first and do not throw on network failure.
        if wasLiked {
            try? await PostsService.shared.unlikePost(
                current.id,
                baseLikeCount: current.likeCount
            )
        } else {
            try? await PostsService.shared.likePost(
                current.id,
                baseLikeCount: current.likeCount
            )
        }
        EngagementTracker.shared.enqueueLike(post: current, liked: nextLiked)
    }
}

private struct ReelsProgressRail: View {
    let posts: [CountryPost]
    let activeIndex: Int
    let viewerCountryCode: String?

    var body: some View {
        let window = min(posts.count, 12)
        HStack(spacing: 3) {
            ForEach(0..<window, id: \.self) { index in
                let isActive = index == activeIndex % 12
                Capsule()
                    .fill(segmentColor(isActive: isActive))
                    .frame(height: 2.5)
                    .frame(maxWidth: isActive ? 18 : 8)
                    .animation(.easeOut(duration: 0.18), value: activeIndex)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
    }

    private func segmentColor(isActive: Bool) -> Color {
        if isActive {
            return Theme.reelsAccent
        }
        return Color.white.opacity(0.28)
    }
}

/// Slim amber trail on glass dock — readable without a heavy bar.
private struct SparksTimelineBar: View {
    let currentSeconds: Double
    let durationSeconds: Double
    @Binding var isScrubbing: Bool
    let onSeek: (Double) -> Void

    @State private var dragFraction: Double = 0

    private var fraction: Double {
        guard durationSeconds.isFinite, durationSeconds > 0.35 else { return 0 }
        if isScrubbing { return min(1, max(0, dragFraction)) }
        guard currentSeconds.isFinite else { return 0 }
        return min(1, max(0, currentSeconds / durationSeconds))
    }

    private var timeLabel: String {
        guard durationSeconds > 0.35 else { return "" }
        let t = isScrubbing ? dragFraction * durationSeconds : currentSeconds
        return "\(formatClock(t)) · \(formatClock(durationSeconds))"
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            if isScrubbing, durationSeconds > 0.35 {
                Text(timeLabel)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.paper.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .transition(.opacity)
            }

            GeometryReader { geo in
                let trackH: CGFloat = isScrubbing ? 3.5 : 1.5
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Theme.paper.opacity(0.18))
                        .frame(height: trackH)
                    Capsule()
                        .fill(Theme.accentBright.opacity(0.95))
                        .frame(width: max(trackH, geo.size.width * fraction), height: trackH)
                        // Smooth advance between ~10 Hz player ticks (no jumpy rail).
                        .animation(isScrubbing ? nil : .linear(duration: 0.1), value: fraction)
                    if isScrubbing {
                        Circle()
                            .fill(Theme.paper)
                            .overlay(Circle().stroke(Theme.accentBright, lineWidth: 1.2))
                            .frame(width: 11, height: 11)
                            .offset(x: max(0, geo.size.width * fraction - 5.5))
                    }
                }
                .frame(maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                // High-priority so horizontal scrub wins over page dismiss / vertical paging.
                .highPriorityGesture(
                    DragGesture(minimumDistance: 2, coordinateSpace: .local)
                        .onChanged { value in
                            let w = max(geo.size.width, 1)
                            let dx = abs(value.translation.width)
                            let dy = abs(value.translation.height)
                            if !isScrubbing {
                                // Strictly horizontal only — never compete with Sparks paging.
                                if dy > 12, dy >= dx * 1.15 { return }
                                if dx < 3, dy > 6 { return }
                            }
                            if !isScrubbing {
                                isScrubbing = true
                                NotificationCenter.default.post(
                                    name: .sparksTimelineScrubbing,
                                    object: nil,
                                    userInfo: ["active": true]
                                )
                            }
                            let f = min(1, max(0, value.location.x / w))
                            dragFraction = f
                            // Live seek while dragging (BunnyFilmPlayer consumes seekToSeconds).
                            if durationSeconds > 0.35 {
                                onSeek(f * durationSeconds)
                            }
                        }
                        .onEnded { value in
                            defer {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    isScrubbing = false
                                }
                                NotificationCenter.default.post(
                                    name: .sparksTimelineScrubbing,
                                    object: nil,
                                    userInfo: ["active": false]
                                )
                            }
                            guard isScrubbing else { return }
                            let w = max(geo.size.width, 1)
                            let f = min(1, max(0, value.location.x / w))
                            dragFraction = f
                            if durationSeconds > 0.35 {
                                onSeek(f * durationSeconds)
                            }
                        }
                )
            }
            // Taller hit target — easier scrub without starting a dismiss swipe.
            .frame(height: 28)
        }
        .animation(.easeOut(duration: 0.12), value: isScrubbing)
        .accessibilityLabel("Spark timeline")
        .accessibilityValue(timeLabel)
    }

    private func formatClock(_ seconds: Double) -> String {
        let s = max(0, SafeNumeric.int(seconds, max: 359_999))
        let m = s / 60
        let r = s % 60
        return String(format: "%d:%02d", m, r)
    }
}

/// In-place Sparks focus. Mutating this must **not** remount `VideoPlayerView`.
/// Remounting on deactivate parked+reclaimed and sought to t=0 while the outgoing
/// cell was still sliding off — that flashed the watched spark’s first frame.
@MainActor
final class SparksPageFocus: ObservableObject {
    @Published var isActive: Bool
    @Published var focusGeneration: UInt

    init(isActive: Bool = false, focusGeneration: UInt = 0) {
        self.isActive = isActive
        self.focusGeneration = focusGeneration
    }
}

struct ReelsPagerCard: View {
    @Environment(AppState.self) private var appState

    let post: CountryPost
    @ObservedObject var pageFocus: SparksPageFocus
    var bottomInset: CGFloat = Theme.tabBarHeight + 12
    var showsOpenPostAction = true
    var viewerCountryCode: String? = nil
    /// Mount already mid-clip from Home feed (sticky — never flip restart token).
    var continueFromFeed: Bool = false
    var onLikeToggle: () -> Void
    var onOpenPost: () -> Void
    var onOpenComments: () -> Void = {}

    private var isActive: Bool { pageFocus.isActive }
    private var focusGeneration: UInt { pageFocus.focusGeneration }

    private var isHomeCountry: Bool {
        MatteryaCountryBridge.isHomeCountry(post: post, viewerCountryCode: viewerCountryCode)
    }

    @State private var saveFeedback: String?
    @State private var isPaused = false
    /// Center play glyph — fades in on pause, then fades out and disappears (video stays frozen).
    @State private var showPauseGlyph = false
    @State private var pauseGlyphTask: Task<Void, Never>?
    @State private var showLikeBurst = false
    @State private var likeButtonScale: CGFloat = 1
    @State private var showLikers = false
    @State private var pendingSingleTap: DispatchWorkItem?
    /// Sparks timeline (YouTube Shorts–style bottom scrubber).
    @State private var progressSeconds: Double
    @State private var durationSeconds: Double = 0
    @State private var seekToSeconds: Double? = nil
    @State private var isScrubbingTimeline = false
    /// Natural size → portrait fills; landscape only fills when crop is small.
    @State private var videoNaturalSize: CGSize = .zero
    /// Locked after first real size so gravity does not thrash mid-play.
    @State private var gravityLocked = false
    /// Optimistic gravity before `onVideoSize`. Default **fit** so landscape ShortForm never
    /// mounts zoom-cropped (clips the bottom dock). Size callback may switch to fill
    /// for true vertical TikTok packs.
    /// Fill under the notch (full stage height). Portrait Sparks use aspect-fill;
    /// landscape stays fit so content is never zoom-cropped.
    @State private var useFill: Bool = true
    /// Feed→Sparks continue: sticky for this focus so clearing pool flags doesn't flip
    /// `restartFromBeginningToken` and force seek-to-0 (that was the black blink).
    @State private var feedHandoffSticky: Bool
    @State private var handoffResumeSeconds: Double
    /// Emit open/handoff/swipe first-frame milestones once per focus paint.
    @State private var didEmitPaintMetrics = false

    init(
        post: CountryPost,
        pageFocus: SparksPageFocus,
        bottomInset: CGFloat = Theme.tabBarHeight + 12,
        showsOpenPostAction: Bool = true,
        viewerCountryCode: String? = nil,
        continueFromFeed: Bool = false,
        onLikeToggle: @escaping () -> Void,
        onOpenPost: @escaping () -> Void,
        onOpenComments: @escaping () -> Void = {}
    ) {
        self.post = post
        self.pageFocus = pageFocus
        self.bottomInset = bottomInset
        self.showsOpenPostAction = showsOpenPostAction
        self.viewerCountryCode = viewerCountryCode
        self.continueFromFeed = continueFromFeed
        self.onLikeToggle = onLikeToggle
        self.onOpenPost = onOpenPost
        self.onOpenComments = onOpenComments
        var resume = 0.0
        if continueFromFeed {
            if let parked = SparkWarmPool.shared.parkedPlayer(for: post.id) {
                let t = parked.currentTime().seconds
                if t.isFinite, t > 0.05 { resume = t }
            }
            if resume < 0.05 {
                resume = YouTubeCatalogService.shared.playbackPosition(for: post.id)
            }
        }
        _feedHandoffSticky = State(initialValue: continueFromFeed)
        _handoffResumeSeconds = State(initialValue: resume)
        if continueFromFeed, resume > 0.05 {
            _progressSeconds = State(initialValue: resume)
        } else {
            _progressSeconds = State(initialValue: 0)
        }
    }

    /// Optimistic before measure: **fill** under the notch. Wide packs may flip to fit in `noteVideoSize`.
    /// Optimistic fill under the notch until we measure; landscape flips to fit.
    private var prefersFillUntilMeasured: Bool { true }

    private var isFeedHandoffContinue: Bool {
        // Sticky / exact-id continue only — never blanket hasContinuingParked (old-spark flash).
        feedHandoffSticky
            || SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: post.id)
            || appState.shouldContinuePlayback(for: post.id)
    }

    /// Sparks vertical player: always start at 0 on focus (instant TikTok-style sessions).
    /// Feed→Sparks handoff still continues mid-clip via SparkWarmPool continue flag + claim.
    private var restartFromBeginningToken: UInt {
        // Sticky handoff must stay at 0 for the whole first focus — never flip mid-mount.
        if isFeedHandoffContinue { return 0 }
        return isActive ? max(1, focusGeneration) : 0
    }

    /// Only used for feed→Sparks continue; normal Sparks swipe uses restart token → 0.
    private var resumeStartTime: Double {
        guard isFeedHandoffContinue else { return 0 }
        if handoffResumeSeconds > 0.05 { return handoffResumeSeconds }
        // Prefer live parked playhead (exact feed moment) over stale catalog.
        if let parked = SparkWarmPool.shared.parkedPlayer(for: post.id) {
            let t = parked.currentTime().seconds
            if t.isFinite, t > 0.05 { return t }
        }
        let t = YouTubeCatalogService.shared.playbackPosition(for: post.id)
        return t > 0.05 ? t : 0
    }

    private func captureFeedHandoffIfNeeded() {
        guard !feedHandoffSticky else { return }
        // Only THIS post's continue flags — blanket hasContinuingParked stole other clips.
        guard continueFromFeed
            || SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: post.id)
            || appState.shouldContinuePlayback(for: post.id)
        else { return }
        if let parked = SparkWarmPool.shared.parkedPlayer(for: post.id) {
            let t = parked.currentTime().seconds
            if t.isFinite, t > 0.05 { handoffResumeSeconds = t }
        }
        if handoffResumeSeconds < 0.05 {
            handoffResumeSeconds = YouTubeCatalogService.shared.playbackPosition(for: post.id)
        }
        feedHandoffSticky = true
    }

    /// Butter-smooth SLOs: open / feed handoff / swipe → first painted frame.
    private func noteSparkFirstPaint() {
        guard isActive, !didEmitPaintMetrics else { return }
        didEmitPaintMetrics = true
        let meta = ["post": String(post.id.prefix(12))]
        let handoff = isFeedHandoffContinue || continueFromFeed
        if handoff {
            PerformanceTelemetry.milestone(
                "sparks_feed_handoff_first_frame",
                surface: "sparks",
                from: "sparks_feed_handoff_start",
                meta: meta
            )
            PerformanceTelemetry.milestone(
                "sparks_open_first_frame",
                surface: "sparks",
                from: "sparks_open_start",
                meta: meta.merging(["path": "open_continue"]) { _, n in n }
            )
        } else {
            PerformanceTelemetry.milestone(
                "sparks_open_first_frame",
                surface: "sparks",
                from: "sparks_open_start",
                meta: meta.merging(["path": "open_instant"]) { _, n in n }
            )
            PerformanceTelemetry.milestone(
                "reel_swipe_first_frame",
                surface: "sparks",
                from: "reel_swipe_start",
                meta: meta
            )
        }
        PerformanceTelemetry.flushSoon()
    }

    /// Best-effort play URL — primary resolver plus raw media/thumb fallbacks.
    private var sparkPlayURL: URL? {
        if let url = post.playableVideoURL { return url }
        if let raw = post.mediaURL, let url = MediaURLResolver.resolve(raw),
           !MediaURLResolver.isImageURL(url) {
            return url
        }
        if let raw = post.primaryMediaURL, let url = MediaURLResolver.resolve(raw),
           !MediaURLResolver.isImageURL(url) {
            return url
        }
        if let raw = post.thumbURL, let url = MediaURLResolver.resolve(raw),
           MediaURLResolver.isVideoURL(url) {
            return url
        }
        return nil
    }

    private func noteVideoSize(_ size: CGSize) {
        guard size.width > 2, size.height > 2 else { return }
        if gravityLocked { return }
        videoNaturalSize = size
        // Portrait → fill stage height under the notch.
        // Landscape / 4:3 → fit only (never zoom-crop the frame).
        useFill = size.height >= size.width * 1.01
        gravityLocked = true
    }

    private func resetGravityForCurrentPost() {
        videoNaturalSize = .zero
        gravityLocked = false
        useFill = prefersFillUntilMeasured
    }

    var body: some View {
        // IMPORTANT: do NOT `.ignoresSafeArea(.all)` on this card.
        // Combined with UIHostingController safeAreaRegions=[], that expanded the
        // layout *wider than the screen* so the dock looked stretched off L/R.
        // Edge-to-edge film comes from the pager host (safeAreaRegions = []), not here.
        ZStack(alignment: .bottom) {
            filmStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Fill under Dynamic Island — do NOT use `.ignoresSafeArea(.all)` (widens past screen).
                .ignoresSafeArea(edges: .top)
                .clipped()
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    guard !post.isSponsoredAd else { return }
                    pendingSingleTap?.cancel()
                    keepPlayingThroughUIAction()
                    triggerLike(fromButton: false)
                }
                .onTapGesture(count: 1) {
                    guard !post.isSponsoredAd else { return }
                    handleSingleTapPause()
                }

            // Lock dock to *physical screen* width — SwiftUI’s proposed width can be
            // wider than the phone on some fullscreen packs; that spilled L/R.
            // Sponsored cards own their CTA chrome — hide organic Like/Chat dock.
            if !post.isSponsoredAd {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    sparkDock
                        .frame(width: Self.dockWidth)
                        .clipped()
                    Spacer(minLength: 0)
                }
                .padding(.bottom, max(10, bottomInset - 4))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .background(Color.black)
        .animation(MatteryaMotion.like, value: showLikeBurst)
        .onChange(of: isActive) { _, active in
            if !active {
                isPaused = false
                hidePauseGlyph(animated: false)
                pendingSingleTap?.cancel()
                seekToSeconds = nil
                isScrubbingTimeline = false
                // Next focus is a normal swipe — allow t=0 restart again.
                feedHandoffSticky = false
                handoffResumeSeconds = 0
                didEmitPaintMetrics = false
            } else {
                // Focus start is owned by focusGeneration — only reset local UI state here.
                didEmitPaintMetrics = false
                captureFeedHandoffIfNeeded()
                isPaused = false
                hidePauseGlyph(animated: false)
                if !feedHandoffSticky {
                    progressSeconds = 0
                }
                seekToSeconds = nil
                isScrubbingTimeline = false
                // Film warm is SparksPageCell + BunnyFilmEngine only (hard cut).
            }
        }
        .onAppear {
            captureFeedHandoffIfNeeded()
            // ShortForm must not mount already zoom-cropped (landscape packs).
            if !gravityLocked {
                useFill = prefersFillUntilMeasured
            }
            // Film warm is SparksPageCell + BunnyFilmEngine only (hard cut).
        }
        .onChange(of: post.id) { _, _ in
            feedHandoffSticky = false
            handoffResumeSeconds = 0
            didEmitPaintMetrics = false
            captureFeedHandoffIfNeeded()
            progressSeconds = feedHandoffSticky ? handoffResumeSeconds : 0
            durationSeconds = 0
            seekToSeconds = nil
            isScrubbingTimeline = false
            isPaused = false
            hidePauseGlyph(animated: false)
            resetGravityForCurrentPost()
            // Film warm is SparksPageCell + BunnyFilmEngine only (hard cut).
        }
        .onDisappear {
            pendingSingleTap?.cancel()
            isPaused = false
            hidePauseGlyph(animated: false)
        }
        // Share / comments overlay may briefly interrupt AVPlayer — re-solo when they open.
        .onReceive(NotificationCenter.default.publisher(for: .matteryaResumePlaybackAfterInterrupt)) { _ in
            guard isActive else { return }
            isPaused = false
        }
    }

    /// Prefer live Frame0 cache, then resolver, then nested shared origin.
    private var sparkPosterURL: URL? {
        if let cached = Frame0PosterCache.url(for: post.id),
           MediaURLResolver.isUsablePosterURL(cached) {
            return cached
        }
        if let url = MediaURLResolver.posterURL(for: post),
           MediaURLResolver.isUsablePosterURL(url) {
            return url
        }
        if let shared = post.sharedPost.flatMap({ MediaURLResolver.posterURL(for: $0.asCountryPost) }),
           MediaURLResolver.isUsablePosterURL(shared) {
            return shared
        }
        return nil
    }

    /// Still under the Sparks stage for the whole swipe — never black mid-pager.
    @ViewBuilder
    private var sparksStillUnderlay: some View {
        if let poster = sparkPosterURL {
            CachedAsyncImage(
                url: poster,
                maxPixelSize: 720,
                contentMode: useFill ? .fill : .fit,
                placeholder: AnyView(Color.black)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .allowsHitTesting(false)
        } else if let playURL = sparkPlayURL {
            FrameZeroFallbackPoster(
                postID: post.id,
                videoURL: playURL,
                fillsFrame: useFill,
                allowClientExtract: false,
                seedPosterURL: Frame0PosterCache.url(for: post.id)
            )
            .allowsHitTesting(false)
        }
    }

    /// Full-stage under the notch. Portrait fills; wide clips fit when fill would crop hard.
    private var filmStage: some View {
        ZStack {
            Color.black

            // Always paint a still under the finger while swiping — even before AV peeks.
            if !post.isSponsoredAd {
                sparksStillUnderlay
            }

            if post.isSponsoredAd {
                SparkAdStandaloneCard(post: post, isActive: isActive)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
            // Poster underlay until first decoded frame — NEVER a black void while warming.
            if let url = sparkPlayURL {
                Group {
                    if ArchiveVideoPlayback.isArchiveURL(url) || post.isHubSeedVideo {
                        ArchiveVideoPlayerView(
                            url: url,
                            posterURL: sparkPosterURL,
                            isActive: isActive,
                            muted: appState.feedVideosMuted,
                            startTime: resumeStartTime,
                            loops: true,
                            fillsFrame: useFill,
                            postID: post.id,
                            interactive: false,
                            onReady: {
                                noteSparkFirstPaint()
                                Task { await PostsService.shared.recordView(post) }
                            },
                            onProgress: { current, duration in
                                applyTimelineProgress(current: current, duration: duration)
                            },
                            onVideoSize: { noteVideoSize($0) },
                            seekToSeconds: seekToSeconds,
                            onSeekConsumed: { seekToSeconds = nil },
                            restartFromBeginningToken: restartFromBeginningToken,
                            isPausedByUser: isPaused,
                            allowsContinuingHandoffClaim: isFeedHandoffContinue || continueFromFeed
                        )
                    } else {
                        // Sole Sparks film path — BunnyFilmEngine + BunnyFilmPlayer.
                        BunnyFilmPlayer(
                            url: url,
                            postID: post.id,
                            posterURL: sparkPosterURL,
                            isActive: isActive,
                            isMuted: appState.feedVideosMuted,
                            loops: true,
                            fillsFrame: useFill,
                            startTime: resumeStartTime > 0.25 ? resumeStartTime : nil,
                            onFramesReady: {
                                noteSparkFirstPaint()
                                Task { await PostsService.shared.recordView(post) }
                            },
                            onProgress: { current, duration in
                                applyTimelineProgress(current: current, duration: duration)
                            },
                            onVideoSize: { noteVideoSize($0) },
                            isPausedByUser: isPaused,
                            seekToSeconds: seekToSeconds,
                            onSeekConsumed: { seekToSeconds = nil }
                        )
                    }
                }
                // Force remount on post change so reused hosts never keep prior AV/poster state.
                .id(post.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .animation(nil, value: useFill)
                .allowsHitTesting(false)
            }
            }

            // Light vignette only — video stays immersive; dock floats over film.
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [Theme.ink.opacity(0.22), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 64)
                Spacer(minLength: 0)
                LinearGradient(
                    colors: [.clear, Theme.ink.opacity(0.18), Theme.ink.opacity(0.42)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 160)
            }
            .allowsHitTesting(false)

            // Flat off-white matte — pause icon when pausing, play icon when resuming.
            Image(systemName: isPaused ? "pause.fill" : "play.fill")
                .font(.system(size: 64, weight: .semibold))
                .foregroundStyle(Theme.matte.opacity(0.78))
                .offset(x: isPaused ? 0 : 3) // optical center for play triangle only
                .opacity(showPauseGlyph ? 1 : 0)
                .scaleEffect(showPauseGlyph ? 1 : 0.92)
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.22), value: showPauseGlyph)
                .animation(nil, value: isPaused)

            if showLikeBurst {
                Image(systemName: "heart.fill")
                    .font(.system(size: 88, weight: .bold))
                    .foregroundStyle(Theme.like)
                    .shadow(color: Theme.ink.opacity(0.25), radius: 12)
                    .scaleEffect(showLikeBurst ? 1 : 0.55)
                    .opacity(showLikeBurst ? 0.95 : 0)
                    .allowsHitTesting(false)
            }

            if let message = saveFeedback {
                Text(message)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Theme.paper.opacity(0.94), in: Capsule())
                    .shadow(color: Theme.ink.opacity(0.15), radius: 8, y: 3)
                    .padding(.top, 56)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Fixed on-screen width for the dock (16pt inset each side of the phone).
    private static var dockWidth: CGFloat {
        max(240, SparksStageLayout.physicalScreenSize.width - 32)
    }

    /// Meta card + action chips (all inside one frosted box). Width forced by `dockWidth`.
    private var sparkDock: some View {
        VStack(alignment: .leading, spacing: 8) {
            authorRow

            if let text = post.sparkDisplayCaption, !text.isEmpty {
                // Collapse to 2 lines; See more reveals the full caption (scroll if very tall).
                TranslatableCaption(
                    text: text,
                    collapsedLineLimit: 2,
                    font: .system(.subheadline, design: .serif),
                    color: Theme.paper.opacity(0.94),
                    lineSpacing: 2,
                    uiTextStyle: .subheadline,
                    buttonTint: Theme.paper.opacity(0.92),
                    expandable: true,
                    expandedLineLimit: nil,
                    expandedMaxHeight: SparksStageLayout.physicalScreenSize.height * 0.42
                )
                .id("spark-caption-\(post.id)")
                .shadow(color: Theme.ink.opacity(0.45), radius: 6, y: 1)
            }

            // Timeline above Like / Chat / Keep / Send (all inside the same box).
            if isActive {
                SparksTimelineBar(
                    currentSeconds: progressSeconds,
                    durationSeconds: durationSeconds,
                    isScrubbing: $isScrubbingTimeline,
                    onSeek: { seconds in
                        progressSeconds = seconds
                        seekToSeconds = seconds
                    }
                )
                .frame(maxWidth: .infinity)
            }

            sparkActionsRow
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // Very light frost — film stays readable through the dock (TikTok-style).
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .opacity(0.42)
        }
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Theme.ink.opacity(0.18))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Theme.paper.opacity(0.12), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: Theme.ink.opacity(0.10), radius: 5, y: 3)
    }

    /// Like / Chat / Keep / Send — flexible chips inside a known max width (see GeometryReader).
    private var sparkActionsRow: some View {
        HStack(spacing: 6) {
            // Heart toggles like; count opens who liked (identity Sparks only).
            HStack(spacing: 3) {
                Button {
                    keepPlayingThroughUIAction()
                    triggerLike(fromButton: true)
                } label: {
                    Image(systemName: post.likedByMe ? "heart.fill" : "heart")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(post.likedByMe ? Theme.like : Theme.paper)
                        .scaleEffect(likeButtonScale)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(post.likedByMe ? "Unlike" : "Like")

                if post.likeCount > 0 {
                    Button {
                        keepPlayingThroughUIAction()
                        showLikers = true
                        reassertPlayback()
                    } label: {
                        Text(Self.compactCount(post.likeCount))
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Theme.paper)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("View who liked")
                } else {
                    Text("Like")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Theme.paper)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background {
                Capsule(style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                    .opacity(0.35)
            }
            .background {
                Capsule(style: .continuous)
                    .fill(Theme.ink.opacity(0.22))
            }
            .overlay(
                Capsule(style: .continuous)
                    .stroke(Theme.paper.opacity(0.14), lineWidth: 0.5)
            )
            .sheet(isPresented: $showLikers) {
                PostLikersSheet(postID: post.id, likeCountHint: post.likeCount)
                    .environment(appState)
            }
            sparkAction(
                icon: "bubble.right",
                label: post.commentCount > 0 ? Self.compactCount(post.commentCount) : "Chat",
                accent: Theme.paper
            ) {
                keepPlayingThroughUIAction()
                CommentsWarmCache.shared.warm(post.id)
                onOpenComments()
                reassertPlayback()
            }
            sparkAction(
                icon: appState.isPostSaved(post.id) ? "bookmark.fill" : "bookmark",
                label: appState.isPostSaved(post.id) ? "Kept" : "Keep",
                accent: appState.isPostSaved(post.id) ? Theme.accentBright : Theme.paper
            ) {
                keepPlayingThroughUIAction()
                Task { await toggleSave() }
            }
            sparkAction(
                icon: "arrowshape.turn.up.right",
                label: "Send",
                accent: Theme.paper
            ) {
                keepPlayingThroughUIAction()
                appState.presentShareSheet(for: post)
                reassertPlayback()
            }
            if showsOpenPostAction {
                sparkAction(icon: "arrow.up.right", label: "Open", accent: Theme.paper) {
                    keepPlayingThroughUIAction()
                    onOpenPost()
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func sparkAction(
        icon: String,
        label: String,
        accent: Color,
        scale: CGFloat = 1,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .scaleEffect(scale)
                Text(label)
                    .font(.caption2.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .allowsTightening(true)
            }
            .foregroundStyle(accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background {
                Capsule(style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                    .opacity(0.35)
            }
            .background {
                Capsule(style: .continuous)
                    .fill(Theme.ink.opacity(0.22))
            }
            .overlay(
                Capsule(style: .continuous)
                    .stroke(Theme.paper.opacity(0.14), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    /// 12487 → "12.5K" so four/five chips fit without side-slicing.
    private static func compactCount(_ n: Int) -> String {
        let v = abs(n)
        switch v {
        case 1_000_000...:
            let m = Double(v) / 1_000_000
            return m >= 10 ? String(format: "%.0fM", m) : String(format: "%.1fM", m)
        case 1_000...:
            let k = Double(v) / 1_000
            return k >= 10 ? String(format: "%.0fK", k) : String(format: "%.1fK", k)
        default:
            return "\(v)"
        }
    }

    /// Update Sparks timeline from AVPlayer ticks.
    /// Safe to call from a preloaded (inactive) time-observer closure — @State storage is shared.
    private func applyTimelineProgress(current: Double, duration: Double) {
        // Persist playhead so swipe away/back + feed handoff can continue mid-clip.
        if current >= 0.2 {
            YouTubeCatalogService.shared.notePlaybackPosition(
                current,
                for: post.id,
                duration: duration > 0 ? duration : nil
            )
        }
        guard !isScrubbingTimeline else { return }
        let cur = current.isFinite ? max(0, current) : 0
        progressSeconds = cur
        if duration.isFinite, duration > 0.25 {
            durationSeconds = duration
        }
    }

    /// Single-tap pause with a short delay so double-tap like can cancel it.
    /// Only invoked from film-stage taps — never from dock buttons.
    private func handleSingleTapPause() {
        pendingSingleTap?.cancel()
        let work = DispatchWorkItem {
            togglePause()
        }
        pendingSingleTap = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }

    private func togglePause() {
        isPaused.toggle()
        // Pause → show pause glyph; play → show play glyph (same flash style).
        flashTransportGlyph()
    }

    /// Fade transport glyph in, hold a beat, then fade out.
    private func flashTransportGlyph() {
        pauseGlyphTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            showPauseGlyph = true
        }
        pauseGlyphTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                showPauseGlyph = false
            }
        }
    }

    private func hidePauseGlyph(animated: Bool) {
        pauseGlyphTask?.cancel()
        pauseGlyphTask = nil
        if animated {
            withAnimation(.easeInOut(duration: 0.2)) {
                showPauseGlyph = false
            }
        } else {
            showPauseGlyph = false
        }
    }

    /// Cancel any pending film single-tap pause and force the Spark to keep playing.
    private func keepPlayingThroughUIAction() {
        pendingSingleTap?.cancel()
        pendingSingleTap = nil
        isPaused = false
        hidePauseGlyph(animated: true)
    }

    /// Kick solo audio again after overlays / sheets that may have interrupted AVPlayer.
    private func reassertPlayback() {
        guard isActive else { return }
        isPaused = false
        hidePauseGlyph(animated: false)
        // Slight delay so sheet/overlay presentation settles first.
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
        }
    }

    private func triggerLike(fromButton: Bool) {
        // Always keep audio rolling through like (button or double-tap).
        keepPlayingThroughUIAction()
        // Heart button always toggles (like *and* unlike). Double-tap only likes
        // (Instagram-style) so a second double-tap does not strip the like.
        if fromButton {
            onLikeToggle()
        } else if !post.likedByMe {
            onLikeToggle()
        }
        ReelsHaptics.like()
        // Burst only when liking, not when unliking.
        let willLike = fromButton ? !post.likedByMe : !post.likedByMe
        if willLike || !fromButton {
            withAnimation(MatteryaMotion.like) {
                showLikeBurst = true
                likeButtonScale = 1.18
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                withAnimation(MatteryaMotion.micro) {
                    showLikeBurst = false
                    likeButtonScale = 1
                }
            }
        }
        reassertPlayback()
    }

    private var authorRow: some View {
        HStack(spacing: 8) {
            Button {
                appState.openPublicProfile(username: post.author?.username, userID: post.authorID)
            } label: {
                HStack(spacing: 8) {
                    AvatarView(url: post.author?.avatarURL, seed: post.authorID, size: 34)
                        .overlay(Circle().stroke(Theme.paper.opacity(0.35), lineWidth: 0.5))
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(post.author?.displayName ?? "Member")
                                .font(.system(.subheadline, design: .serif).weight(.semibold))
                                .foregroundStyle(Theme.paper)
                                .shadow(color: Theme.ink.opacity(0.4), radius: 4, y: 1)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if post.author?.showsVerifiedBadge == true {
                                MatteryaVerifiedBadge(size: 13)
                            }
                        }
                        HStack(spacing: 6) {
                            if let handle = post.author?.username, !handle.isEmpty {
                                Text("@\(handle)")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Theme.paper.opacity(0.7))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            if post.countryCode != nil || post.countryName != nil {
                                Text("·")
                                    .font(.caption2)
                                    .foregroundStyle(Theme.paper.opacity(0.4))
                                Text(post.countryName ?? post.countryCode?.uppercased() ?? "")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Theme.paper.opacity(0.65))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(0)

            if post.authorID != appState.currentProfile?.userID, !post.authorID.isEmpty {
                FollowButton(userID: post.authorID, compact: true, onDark: true)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func toggleSave() async {
        let willSave = !appState.isPostSaved(post.id)
        if let error = await appState.toggleSavePost(post, reelPresentation: true) {
            withAnimation(.easeInOut(duration: 0.2)) {
                saveFeedback = error
            }
            try? await Task.sleep(for: .seconds(2.5))
            if saveFeedback == error {
                withAnimation(.easeInOut(duration: 0.2)) {
                    saveFeedback = nil
                }
            }
            return
        }
        // Confirm Keep landed in Saved Sparks (profile → Saved Sparks).
        let message = willSave ? "Saved to \(MatteryaCopy.savedSparks)" : "Removed from saved"
        withAnimation(.easeInOut(duration: 0.2)) {
            saveFeedback = message
        }
        try? await Task.sleep(for: .seconds(1.6))
        if saveFeedback == message {
            withAnimation(.easeInOut(duration: 0.2)) {
                saveFeedback = nil
            }
        }
    }
}

private struct ReelsCommentTarget: Identifiable {
    let id: String
}

/// Bottom share card over the live Sparks player — video keeps playing underneath.
private struct SparksShareOverlay: View {
    @Environment(AppState.self) private var appState
    let post: CountryPost
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture(perform: onClose)
                .allowsHitTesting(true)

            SharePostSheet(
                post: post,
                onClose: onClose,
                keepsSparksPlaying: true
            )
            .withAppState(appState)
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: 18,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 18,
                    style: .continuous
                )
            )
            .background(
                UnevenRoundedRectangle(
                    topLeadingRadius: 18,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 18,
                    style: .continuous
                )
                .fill(Theme.surface)
                .shadow(color: .black.opacity(0.35), radius: 20, y: -4)
            )
            .frame(maxHeight: UIScreen.main.bounds.height * 0.52)
            .padding(.bottom, 0)
        }
        .ignoresSafeArea(edges: .bottom)
        .onAppear {
            // Only the current solo Spark may keep audio under the share sheet.
            MediaPlaybackCoordinator.shared.enforceSoloAudioOnly()
            NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
        }
    }
}

/// Bottom comments card over the live Sparks player — video keeps playing (no .sheet).
/// Dismiss: tap outside (dimmer) or drag the grabber down — **no Close button**.
/// Dimmer + sheet shadow fade with drag/dismiss so nothing black stains the film.
private struct SparksCommentsOverlay: View {
    @Environment(AppState.self) private var appState
    let postID: String
    let onClose: () -> Void

    @State private var dragOffset: CGFloat = 0
    @State private var isDismissing = false
    /// Full-screen dim strength; always fades to 0 on dismiss (never leaves a black veil).
    @State private var dimOpacity: Double = 0.32

    private var sheetShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 18,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: 18,
            style: .continuous
        )
    }

    var body: some View {
        GeometryReader { geo in
            let maxSheetH = max(geo.size.height * 0.62, 280)
            // Fade dimmer as the user pulls the sheet down (1:1 with finger).
            let dragProgress = min(1, max(0, dragOffset / max(maxSheetH * 0.55, 120)))
            let liveDim = isDismissing ? dimOpacity : dimOpacity * (1 - dragProgress * 0.92)
            // Hide upward sheet shadow while dragging / dismissing — that was the black stain.
            let shadowOpacity = (isDismissing || dragOffset > 6) ? 0.0 : 0.18

            ZStack(alignment: .bottom) {
                // Full-screen dimmer — opacity-driven so dismiss never leaves a black rectangle.
                Color.black
                    .opacity(liveDim)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismiss() }
                    .allowsHitTesting(!isDismissing)
                    .accessibilityLabel("Dismiss comments")
                    .accessibilityAddTraits(.isButton)

                VStack(spacing: 0) {
                    // Grab handle — drag down to close without fighting the comments list.
                    VStack(spacing: 0) {
                        Capsule()
                            .fill(Theme.inkMuted.opacity(0.45))
                            .frame(width: 44, height: 5)
                            .padding(.top, 10)
                            .padding(.bottom, 10)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .gesture(dismissDragGesture)
                    .accessibilityLabel("Drag down to close comments")

                    NavigationStack {
                        // Don't Environment.dismiss the Sparks full-screen cover when opening a profile.
                        // No Close/Done toolbar — dimmer + grabber only (Instagram-style).
                        PostCommentsPageView(postID: postID, dismissesOnProfileOpen: false)
                            .toolbar(.hidden, for: .navigationBar)
                            // Paper sheet chrome only — do NOT use preferredColorScheme(.light)
                            // (that flips the notch clock dark over Sparks film).
                            .environment(\.colorScheme, .light)
                    }
                    .withAppState(appState)
                    .environment(\.colorScheme, .light)
                }
                .frame(maxWidth: .infinity)
                .frame(height: maxSheetH, alignment: .top)
                .background(Theme.surface)
                .clipShape(sheetShape)
                .environment(\.colorScheme, .light)
                // Clip shadow to the sheet bounds so it can't paint over the video after dismiss.
                .compositingGroup()
                .shadow(color: .black.opacity(shadowOpacity), radius: 12, y: -2)
                .offset(y: max(0, dragOffset))
                .opacity(isDismissing ? max(0, 1 - dragProgress) : 1)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .bottom)
        }
        .ignoresSafeArea()
        .onAppear {
            // Prefetch already running from Chat tap; keep warm in case of cold path.
            CommentsWarmCache.shared.warm(postID)
            // Kill ghost audio from off-screen Sparks (UICollectionView cells can stay “active”).
            MediaPlaybackCoordinator.shared.enforceSoloAudioOnly()
            // Resume only the solo player (handlers ignore non-solo).
            NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                MediaPlaybackCoordinator.shared.enforceSoloAudioOnly()
                NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
            }
        }
    }

    private var dismissDragGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                guard !isDismissing else { return }
                dragOffset = max(0, value.translation.height)
            }
            .onEnded { value in
                guard !isDismissing else { return }
                let dy = value.translation.height
                let predicted = value.predictedEndTranslation.height
                if dy > 90 || predicted > 180 {
                    dismiss()
                } else {
                    withAnimation(MatteryaMotion.sheet) {
                        dragOffset = 0
                    }
                }
            }
    }

    private func dismiss() {
        guard !isDismissing else { return }
        isDismissing = true
        // Fade dimmer + drop sheet together — no residual black veil on the Spark.
        withAnimation(MatteryaMotion.sheet) {
            dragOffset = max(dragOffset, UIScreen.main.bounds.height * 0.55)
            dimOpacity = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            onClose()
        }
    }
}

/// Top chrome: close (X) top-leading · “SPARKS” centered · ⋯ menu top-trailing (like feed cards).
/// Sized to chrome only (not full-screen) so vertical paging is free on the rest of the stage.
private struct SparksTopChrome: View {
    @Environment(AppState.self) private var appState

    let post: CountryPost?
    let onClose: () -> Void
    var onNotInterested: (() -> Void)? = nil
    var onHide: (() -> Void)? = nil

    @State private var showReportConfirm = false
    @State private var actionBusy = false

    private let word = MatteryaCopy.sparks.uppercased()


    private var isOwnPost: Bool {
        guard let post, let me = appState.currentProfile?.userID else { return false }
        return post.authorID == me
    }

    var body: some View {
        ZStack {
            Text(word)
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .tracking(4.5)
                .foregroundStyle(
                    LinearGradient(
                        colors: [
                            Theme.paper.opacity(0.95),
                            Theme.accentBright.opacity(0.88),
                            Theme.paper.opacity(0.95),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .shadow(color: .black.opacity(0.55), radius: 6, y: 1)
                .allowsHitTesting(false)
                .accessibilityLabel(MatteryaCopy.sparks)

            HStack {
                ReelsChromeButton(
                    systemName: "xmark",
                    accessibilityLabel: "Close \(MatteryaCopy.sparks.lowercased())",
                    action: onClose
                )
                .offset(y: -2)

                Spacer(minLength: 0)
                    .allowsHitTesting(false)

                // Mute outside the dock island — icon only (no black circle).
                Button {
                    let next = !appState.feedVideosMuted
                    appState.feedVideosMuted = next
                    if !next {
                        MediaPlaybackCoordinator.shared.ensurePlaybackAudioSession()
                    }
                } label: {
                    Image(systemName: appState.feedVideosMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(appState.feedVideosMuted ? "Unmute" : "Mute")

                // Top-right ⋯ — same family of actions as feed cards.
                Menu {
                    if let post, !isOwnPost {
                        Button {
                            onNotInterested?()
                        } label: {
                            Label("Not interested", systemImage: "hand.thumbsdown")
                        }
                        Button {
                            onHide?()
                        } label: {
                            Label("Hide \(MatteryaCopy.spark.lowercased())", systemImage: "eye.slash")
                        }
                        Button {
                            appState.blockUser(
                                post.authorID,
                                username: post.author?.username,
                                displayName: post.author?.displayName
                            )
                            appState.showToast("Blocked \(post.authorDisplayName).", style: .info)
                            onNotInterested?()
                        } label: {
                            Label("Block \(post.authorDisplayName)", systemImage: "person.slash")
                        }
                    }
                    if post != nil {
                        Button("Report", role: .destructive) {
                            showReportConfirm = true
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(post == nil || actionBusy)
                .accessibilityLabel("More options")
                .offset(y: -2)
            }
        }
        .frame(height: 44)
        .padding(.horizontal, Theme.pagePadding - 4)
        .padding(.top, Self.notchInset + 2)
        .frame(maxWidth: .infinity)
        // Height = notch + bar only — never expand to full screen (that blocked first swipe).
        .allowsHitTesting(true)
        .ignoresSafeArea(edges: .top)
        .matteryaReportDialog(
            "Report this \(MatteryaCopy.spark.lowercased())",
            isPresented: $showReportConfirm
        ) { reason in
            Task { await reportCurrent(reason: reason) }
        }
    }

    private func reportCurrent(reason: String) async {
        guard let post else { return }
        actionBusy = true
        defer { actionBusy = false }
        do {
            let ok = try await PostsService.shared.reportPost(post.id, reason: reason)
            await MainActor.run {
                appState.showToast(
                    ok ? "Reported. Thank you." : "Could not report.",
                    style: ok ? .info : .error
                )
            }
            if ok {
                // Also skip past this clip after report.
                await MainActor.run { onNotInterested?() }
            }
        } catch {
            await MainActor.run {
                appState.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private static var notchInset: CGFloat {
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }),
           let top = scene.windows.first(where: \.isKeyWindow)?.safeAreaInsets.top,
           top > 20 {
            return top
        }
        return UIScreen.main.bounds.height >= 900 ? 54 : 50
    }

}

/// Nonisolated queue budgets (default args cannot reference MainActor-isolated statics).
private enum SparksQueueBudget {
    /// Fat ahead so the bottom never becomes a dead end after ~10 swipes.
    static let minQueueAhead = 24
    static let bulkBatchSize = 36
}


struct ReelsScrollViewer: View {
    @Environment(AppState.self) private var appState

    let context: ReelsViewerContext

    @State private var posts: [CountryPost]
    @State private var activeIndex = 0
    @State private var isExpandingFeed = false
    /// If near-end fires while a bulk load is in flight, run another bulk immediately after.
    @State private var loadMoreQueued = false
    @State private var feedCursor: String?
    @State private var hasMorePages = true
    @State private var recyclePass = 0
    @State private var commentsPostID: String?
    /// Organic Sparks since last standalone ad (random gap keeps density light).
    @State private var organicSinceAd = 0
    /// First ad arrives after a short random run; later gaps stay sparse.
    /// Density ranges live in `AdDeliveryPolicy` (Services/AdsModels.swift).
    @State private var nextAdAfterOrganic = Int.random(in: AdDeliveryPolicy.firstOrganicGap)
    @State private var isInsertingAd = false
    @State private var hasInsertedFirstAd = false

    // Budget constants live on SparksQueueBudget (nonisolated) so default args compile under Swift 6.

    init(context: ReelsViewerContext) {
        self.context = context
        let startID = context.startingPost.id
        // Prefer unviewed after the opened clip — but NEVER collapse to a single
        // item (UICollectionView cannot swipe with posts.count == 1).
        var seed = context.seedPosts.filter {
            $0.id == startID || !SparkDiscoveryEngine.isViewed($0)
        }
        if seed.count < 4 {
            for post in context.seedPosts {
                if seed.contains(where: { $0.id == post.id }) { continue }
                seed.append(post)
                if seed.count >= 8 { break }
            }
        }
        if !seed.contains(where: { $0.id == startID }) {
            seed.insert(context.startingPost, at: 0)
        }
        // Last sync pad from in-memory catalogs so Feed→Sparks never opens with 1 clip.
        if seed.count < 4 {
            seed = Self.padSparksOpenSeed(seed, startID: startID, want: 8)
        }
        if seed.isEmpty {
            seed = [context.startingPost]
        }
        _posts = State(initialValue: seed)
        _activeIndex = State(initialValue: max(0, seed.firstIndex(where: { $0.id == startID }) ?? 0))
    }

    /// Sync memory pad — catalog / home / displayed Feed. Viewed OK so swipe works.
    private static func padSparksOpenSeed(
        _ seed: [CountryPost],
        startID: String,
        want: Int
    ) -> [CountryPost] {
        var out = seed
        var seen = Set(out.map(\.id))
        func absorb(_ posts: [CountryPost]) {
            for post in posts {
                let resolved = ReelsRankingEngine.resolvePlayerStart(post)
                guard seen.insert(resolved.id).inserted else { continue }
                guard ReelsRankingEngine.isSparkEligible(resolved) else { continue }
                if BunnyHotPathGate.shared.shouldHideFromFeed(resolved) { continue }
                out.append(resolved)
                if out.count >= want { return }
            }
        }
        absorb(PostsService.shared.sparksCatalogSnapshot())
        if out.count < want, let home = ContentCache.shared.posts(for: .homeFeed) {
            absorb(home)
        }
        if out.count < want {
            absorb(HomeFeedStore.shared.displayedPosts)
        }
        // Still thin — allow known Bunny misses only as last resort (poster > empty pager).
        if out.count < min(want, 4) {
            for post in PostsService.shared.sparksCatalogSnapshot() {
                let resolved = ReelsRankingEngine.resolvePlayerStart(post)
                guard seen.insert(resolved.id).inserted else { continue }
                guard ReelsRankingEngine.isSparkEligible(resolved) else { continue }
                out.append(resolved)
                if out.count >= want { break }
            }
        }
        if !out.contains(where: { $0.id == startID }),
           let head = seed.first(where: { $0.id == startID }) {
            out.insert(head, at: 0)
        }
        return out
    }

    private func dismissSparks() {
        appState.closeReelsViewer()
    }

    var body: some View {
        reelsContent
    }

    private var reelsContent: some View {
        ZStack(alignment: .topLeading) {
            Color.black

            if posts.isEmpty {
                ContentUnavailableView(
                    "No \(MatteryaCopy.sparks.lowercased())",
                    systemImage: "video.slash",
                    description: Text("This \(MatteryaCopy.spark.lowercased()) is no longer available.")
                )
            } else {
                // Full physical screen from frame 0 — never reflows under safe area.
                ReelsVerticalFeed(
                    posts: $posts,
                    activeIndex: $activeIndex,
                    bottomInset: 28,
                    showsOpenPostAction: false,
                    showsProgressRail: false,
                    viewerCountryCode: appState.currentProfile?.countryCode,
                    isScrollEnabled: commentsPostID == nil && appState.sharePostSheet == nil,
                    onNearEnd: { requestLoadMore() },
                    onNearStart: { Task { await loadEarlierReels() } },
                    onOpenComments: { id in
                        CommentsWarmCache.shared.warm(id)
                        commentsPostID = id
                    },
                    onDismiss: { dismissSparks() },
                    continueFromFeedPostID: context.continueFromFeed
                        ? context.startingPost.id
                        : nil
                )
            }

            SparksTopChrome(
                post: posts.indices.contains(activeIndex) ? posts[activeIndex] : nil,
                onClose: { dismissSparks() },
                onNotInterested: { skipCurrentSpark(kind: .notInterested) },
                onHide: { skipCurrentSpark(kind: .hide) }
            )
            .zIndex(40)

            if let commentsID = commentsPostID {
                SparksCommentsOverlay(postID: commentsID) {
                    commentsPostID = nil
                    MediaPlaybackCoordinator.shared.enforceSoloAudioOnly()
                    NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
                }
                .zIndex(75)
                // Removal is pure opacity — move+opacity left a black dimmer stain over the film.
                .transition(
                    .asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .opacity
                    )
                )
                .onAppear { CommentsWarmCache.shared.warm(commentsID) }
            }

            if let sharePost = appState.sharePostSheet {
                SparksShareOverlay(post: sharePost) {
                    appState.sharePostSheet = nil
                    MediaPlaybackCoordinator.shared.enforceSoloAudioOnly()
                    NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
                }
                .zIndex(80)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea(.all))
        .ignoresSafeArea(.all)
        .animation(MatteryaMotion.sheet, value: appState.sharePostSheet?.id)
        .animation(MatteryaMotion.sheet, value: commentsPostID)
        .toolbar(.hidden, for: .navigationBar)
        // Keep time / battery / Wi‑Fi visible — people check them while watching.
        .statusBarHidden(false)
        .preferredColorScheme(.dark)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            MatteryaStatusBar.setLightContent(true)
        }
        .onDisappear {
            // Restore only if Sparks fully closed (menu may still want light glyphs).
            MatteryaStatusBar.setLightContent(appState.showAppMenu)
        }
        .onChange(of: activeIndex) { _, idx in
            // Idle-warm comments for the focused Spark so Chat is instant.
            guard posts.indices.contains(idx) else { return }
            // Never mutate `posts` or hit network mid-fling — that hitch is what made
            // Sparks feel heavy while audio kept playing. Settle first, then maintain.
            Task { @MainActor in
                await waitForSparksScrollSettle()
                guard posts.indices.contains(activeIndex) else { return }
                CommentsWarmCache.shared.warm(posts[activeIndex].id)
                // Never reorder on index change — swipe back must show the same clips.
                await ensureBulkQueueAhead()
                await considerStandaloneAdInsert(at: activeIndex)
            }
        }
        .task {
            // Open must paint immediately — never await warm/network on the critical path.
            // First-frame SLOs emit from the active card's onReady / onFramesReady.
            // Handoff start is marked at tap (presentGlobalSparks). Only seed missing marks here.
            PerformanceTelemetry.markIfAbsent("sparks_open_start")
            if context.continueFromFeed {
                PerformanceTelemetry.markIfAbsent("sparks_feed_handoff_start")
            } else {
                // Cold open: treat mount as swipe start so first card still records.
                PerformanceTelemetry.mark("reel_swipe_start")
            }
            // Claim/first paint own this turn. Tip landing only — catalog/network
            // storms used to mutate the pager while the first swipe was in flight
            // (scroll frozen for seconds). Defer bulk until after first settle.
            Task(priority: .userInitiated) { @MainActor in
                await Task.yield()
                // Feed open can leave ScrollBudget flinging — that blocked expand and
                // left Sparks stuck on one reel with swipe dead.
                ScrollBudget.forceSettleForSparksOpen()
                sparksPrepareAV(
                    posts: posts,
                    around: activeIndex,
                    policy: .landing
                )
                if posts.indices.contains(activeIndex) {
                    CommentsWarmCache.shared.warm(posts[activeIndex].id)
                }
                // Memory-only neighbor fill — never awaits network.
                seedFromWarmCatalogIfNeeded()
                sparksPrepareAV(
                    posts: posts,
                    around: activeIndex,
                    policy: .landing
                )
                // Always fatten on open — thin seeds were a hard wall after ~10 swipes.
                topUpAheadLocally(want: SparksQueueBudget.minQueueAhead, allowRecycle: true)
                await ensureBulkQueueAhead(target: SparksQueueBudget.minQueueAhead)
                await expandFeed()
                await loadMoreReels()
                sparksPrepareAV(posts: posts, around: activeIndex, policy: .settled)
                try? await Task.sleep(nanoseconds: 200_000_000)
                await waitForSparksScrollSettle()
                await ensureBulkQueueAhead(target: SparksQueueBudget.minQueueAhead)
                await expandFeed()
                await loadMoreReels()
                rotateQueueForEndless()
                topUpAheadLocally(want: SparksQueueBudget.minQueueAhead, allowRecycle: true)
                sparksPrepareAV(
                    posts: posts,
                    around: activeIndex,
                    policy: .settled
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .scrollBudgetDidSettle)) { _ in
            // Drain nearEnd that armed mid-fling — without this, Sparks died at ~10.
            if loadMoreQueued
                || max(0, posts.count - activeIndex - 1) < SparksQueueBudget.minQueueAhead {
                Task { await drainQueuedLoadMore() }
            }
        }
        .onDisappear {
            // closeReelsViewer owns mute + Feed tip remount. Skip when context is already
            // nil — re-silencing the pool after unlock killed Feed tip restore.
            guard appState.reelsViewerContext != nil else { return }
            MediaPlaybackCoordinator.shared.silenceSparksDismissPreservingHubsMini()
        }
    }

    /// Wait until the UIKit pager is no longer flinging — mutating `posts` mid-fling
    /// triggers UICollectionView batch/reload and freezes the swipe.
    private func waitForSparksScrollSettle(maxSpins: Int = 50) async {
        var spins = 0
        while ScrollBudget.isFlinging, spins < maxSpins {
            try? await Task.sleep(nanoseconds: 40_000_000)
            spins += 1
        }
        // One short beat after the fling flag clears so decelerate layout finishes.
        if spins > 0 {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Fire-and-forget catalog bulk; queues a second pass if one is already in flight.
    private func requestLoadMore() {
        // Mid-fling nearEnd used to set loadMoreQueued and never drain → dead end at ~10.
        loadMoreQueued = true
        Task { await drainQueuedLoadMore() }
    }

    /// Always runs after settle — never leave the tip on a terminal clip.
    private func drainQueuedLoadMore() async {
        await waitForSparksScrollSettle()
        guard loadMoreQueued || max(0, posts.count - activeIndex - 1) < SparksQueueBudget.minQueueAhead else {
            return
        }
        loadMoreQueued = false
        // Recycle OK — unviewed-only left the pager empty after a short watched streak.
        topUpAheadLocally(want: SparksQueueBudget.minQueueAhead, allowRecycle: true)
        if isExpandingFeed {
            loadMoreQueued = true
            return
        }
        await loadMoreReels()
        var ahead = max(0, posts.count - activeIndex - 1)
        if ahead < SparksQueueBudget.minQueueAhead {
            rotateQueueForEndless()
            topUpAheadLocally(want: SparksQueueBudget.minQueueAhead, allowRecycle: true)
            ahead = max(0, posts.count - activeIndex - 1)
        }
        if ahead < SparksQueueBudget.minQueueAhead {
            await loadMoreReels()
            rotateQueueForEndless()
        }
        hasMorePages = true
    }

    private enum SparkSkipKind {
        case notInterested
        case hide
    }

    /// ⋯ menu: hide / not interested / after report — remove clip and advance (or close).
    private func skipCurrentSpark(kind: SparkSkipKind) {
        guard posts.indices.contains(activeIndex) else { return }
        let post = posts[activeIndex]
        switch kind {
        case .notInterested:
            FeedFeedbackStore.shared.notInterested(post: post)
            EngagementTracker.shared.enqueueRecommendationEvent(
                type: "not_interested",
                contentId: post.id,
                authorId: post.authorID,
                surface: RecommendationSurface.sparks.rawValue,
                meta: ["place": "sparks_menu"]
            )
            appState.showToast("We'll show less like this.", style: .info)
        case .hide:
            FeedFeedbackStore.shared.hide(post: post)
            EngagementTracker.shared.enqueueRecommendationEvent(
                type: "hide",
                contentId: post.id,
                authorId: post.authorID,
                surface: RecommendationSurface.sparks.rawValue,
                meta: ["place": "sparks_menu"]
            )
            appState.showToast("Hidden from \(MatteryaCopy.sparks.lowercased()).", style: .info)
        }
        SparkDiscoveryEngine.markWatched(post)

        var next = posts
        next.removeAll { $0.id == post.id }
        if next.isEmpty {
            dismissSparks()
            return
        }
        let newIndex = min(activeIndex, next.count - 1)
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            posts = next
            activeIndex = newIndex
        }
        sparksPrepareAV(posts: next, around: newIndex)
        Task { await ensureBulkQueueAhead() }
    }

    /// Keep at least `target` clips after the focused index — **local first**, network second.
    /// Waiting on `/v1/sparks` timeouts (12s+) left the player stuck for ~a minute.
    private func ensureBulkQueueAhead(target: Int = SparksQueueBudget.minQueueAhead) async {
        await waitForSparksScrollSettle()
        // Memory fill after settle so swipe never hits a wall while API is slow.
        // Never recycle in the ahead path — that re-queued the same few clips.
        topUpAheadLocally(want: target, allowRecycle: false)
        var remaining = max(0, posts.count - activeIndex - 1)
        if remaining >= target {
            if !isExpandingFeed {
                Task { await loadMoreReels() }
            }
            return
        }

        var guardPasses = 0
        while guardPasses < 4 {
            guardPasses += 1
            await waitForSparksScrollSettle()
            remaining = max(0, posts.count - activeIndex - 1)
            guard remaining < target else { return }
            let before = posts.count
            await loadMoreReels()
            let afterRemaining = max(0, posts.count - activeIndex - 1)
            if afterRemaining > remaining || posts.count > before {
                sparksPrepareAV(posts: posts, around: activeIndex)
                continue
            }
            // Keep trying network; only recycle after loadMore exhausted the cursor.
            if feedCursor == nil, recyclePass > 0 {
                await waitForSparksScrollSettle()
                topUpAheadLocally(want: target, allowRecycle: true)
                sparksPrepareAV(posts: posts, around: activeIndex)
                return
            }
        }
    }

    /// Fill the ahead window from in-memory catalog / queue rotation — never awaits network.
    @discardableResult
    private func topUpAheadLocally(want: Int, allowRecycle: Bool) -> Int {
        // UICollectionView insertItems mid-fling freezes the Sparks pager.
        if ScrollBudget.isFlinging {
            return max(0, posts.count - activeIndex - 1)
        }
        let aheadBefore = max(0, posts.count - activeIndex - 1)
        guard aheadBefore < want else { return aheadBefore }

        var seen = Set(posts.map(\.id))
        var toAppend: [CountryPost] = []
        let need = want - aheadBefore
        let catalog = PostsService.shared.sparksCatalogSnapshot()
            .filter { ReelsRankingEngine.isSparkEligible($0) }

        let unviewed = SparkDiscoveryEngine.rankForDiscovery(catalog)
            .filter { !seen.contains($0.id) && !SparkDiscoveryEngine.isViewed($0) }
        for post in unviewed {
            guard seen.insert(post.id).inserted else { continue }
            let hasPath = MediaURLResolver.videoURL(for: post) != nil
                || !(post.mediaURL ?? "").isEmpty
                || post.hasVideo
            guard hasPath else { continue }
            toAppend.append(post)
            if toAppend.count >= need { break }
        }

        if toAppend.count < need, allowRecycle {
            // Prefer clips not already in the pager; then least-recent from catalog.
            let recycled = SparkDiscoveryEngine.rankForDiscovery(catalog)
                .filter { !seen.contains($0.id) }
            for post in recycled {
                guard seen.insert(post.id).inserted else { continue }
                let hasPath = MediaURLResolver.videoURL(for: post) != nil
                    || !(post.mediaURL ?? "").isEmpty
                    || post.hasVideo
                guard hasPath else { continue }
                toAppend.append(post)
                if toAppend.count >= need { break }
            }
        }

        if !toAppend.isEmpty {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                posts.append(contentsOf: toAppend)
            }
            hasMorePages = true
            #if DEBUG
            print("[Sparks] local top-up +\(toAppend.count) ahead=\(max(0, posts.count - activeIndex - 1))")
            #endif
        }

        var ahead = max(0, posts.count - activeIndex - 1)
        if ahead < want, allowRecycle {
            // Everything from catalog is already in the list — rotate far-behind to ahead.
            rotateQueueForEndless()
            ahead = max(0, posts.count - activeIndex - 1)
        }
        if ahead > aheadBefore {
            sparksPrepareAV(posts: posts, around: activeIndex)
        }
        return ahead
    }

    /// Instant neighbors from memory — uses ahead remaining, not total posts count.
    private func seedFromWarmCatalogIfNeeded() {
        topUpAheadLocally(want: SparksQueueBudget.minQueueAhead, allowRecycle: true)
    }

    private func expandFeed() async {
        guard !isExpandingFeed else {
            loadMoreQueued = true
            return
        }
        isExpandingFeed = true
        defer {
            isExpandingFeed = false
            if loadMoreQueued {
                loadMoreQueued = false
                Task { await loadMoreReels() }
            }
        }

        feedCursor = nil
        hasMorePages = true
        recyclePass = 0

        // Live clip under the finger (user may have swiped during network).
        let liveID = posts.indices.contains(activeIndex)
            ? posts[activeIndex].id
            : context.startingPostID
        let rankingAnchor = ReelsRankingEngine.resolvePlayerStart(
            posts.first(where: { $0.id == liveID }) ?? context.startingPost
        )
        let liveIndexBefore = posts.firstIndex(where: { $0.id == liveID }) ?? activeIndex
        let aheadBefore = max(0, posts.count - liveIndexBefore - 1)

        // Full discovery session: unviewed first + random library samples.
        var fresh = await PostsService.shared.beginFreshSparksSession(preferStart: rankingAnchor)
        // Server rank (scale path) — soft reorder; never blocks first paint (already open).
        if fresh.count >= 6 {
            let ranked = await RecommendationClient.rankPosts(
                fresh,
                surface: .sparks,
                sessionId: context.id.uuidString,
                followingIDs: Set<String>(),
                limit: min(fresh.count, 100)
            )
            if ranked.count >= 2 {
                fresh = ranked
            }
        }

        // Re-read live id after await (swipe during load).
        let keepID = posts.indices.contains(activeIndex)
            ? posts[activeIndex].id
            : liveID
        let liveIndex = posts.firstIndex(where: { $0.id == keepID }) ?? activeIndex

        // Always append-only after open — replacing upcoming mid-session made swipe-back
        // land on different clips than the ones just above/below the finger.
        applyExpandedFeed(fresh, preserveID: keepID)
        if posts.count < 4, rankingAnchor.playableVideoURL != nil || rankingAnchor.hasVideo {
            var tiny = [rankingAnchor]
            for p in fresh where p.id != rankingAnchor.id {
                tiny.append(p)
                if tiny.count >= 40 { break }
            }
            if posts.count < 2 {
                replacePlayerQueue(tiny, preserveID: keepID)
            } else {
                applyExpandedFeed(tiny, preserveID: keepID)
            }
        }

        hasMorePages = posts.count > 12 || !fresh.isEmpty
        sparksPrepareAV(posts: posts, around: activeIndex)
        #if DEBUG
        let unviewedAhead = posts.dropFirst(activeIndex + 1)
            .filter { !SparkDiscoveryEngine.isViewed($0) }.count
        print("[Sparks] expand append-only size=\(posts.count) live=\(keepID.prefix(8)) unviewedAhead=\(unviewedAhead) aheadBefore=\(aheadBefore)")
        #endif
    }

    /// Replace the swipe queue without animation (keeps current page under the finger).
    /// Never falls back to index 0 when preserve is missing — that was the “jump to entry” bug.
    private func replacePlayerQueue(_ feed: [CountryPost], preserveID: String) {
        guard !feed.isEmpty else { return }
        // Prefer the clip the user is watching *now* over a stale preserveID.
        let liveID = posts.indices.contains(activeIndex) ? posts[activeIndex].id : preserveID
        let targetID = feed.contains(where: { $0.id == liveID }) ? liveID
            : (feed.contains(where: { $0.id == preserveID }) ? preserveID : feed[0].id)
        let newIndex = feed.firstIndex(where: { $0.id == targetID }) ?? 0
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            posts = feed
            activeIndex = newIndex
        }
    }

    /// Append only — **never** mutates `activeIndex` (append cannot change the focused clip).
    /// Prefer unviewed; when ahead is thin, allow viewed so endless never starves.
    private func applyExpandedFeed(_ feed: [CountryPost], preserveID: String = "") {
        // insertItems mid-fling freezes the pager — caller should settle first.
        if ScrollBudget.isFlinging { return }
        let aheadNow = max(0, posts.count - activeIndex - 1)
        let allowViewedPad = aheadNow < SparksQueueBudget.minQueueAhead
        var seen = Set(posts.map(\.id))
        var fresh: [CountryPost] = []
        var viewedPad: [CountryPost] = []
        for p in feed where seen.insert(p.id).inserted {
            if !preserveID.isEmpty {
                guard ReelsRankingEngine.isSparkEligible(p) || p.id == preserveID else { continue }
            } else {
                guard ReelsRankingEngine.isSparkEligible(p) || p.hasVideo || p.playableVideoURL != nil
                else { continue }
            }
            if SparkDiscoveryEngine.isViewed(p), p.id != preserveID {
                if allowViewedPad { viewedPad.append(p) }
                continue
            }
            fresh.append(p)
        }
        if fresh.count < 8, allowViewedPad {
            fresh.append(contentsOf: viewedPad.prefix(SparksQueueBudget.bulkBatchSize))
        }
        guard !fresh.isEmpty else { return }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            posts.append(contentsOf: fresh)
            // Do NOT reassign activeIndex — even to the same id's index. Stale preserveIDs
            // from network start were snapping the user back to the entry spark.
        }
        // Skip thumb/Frame0 storms if the user is still flinging — settle warm covers it.
        if !ScrollBudget.isFlinging {
            ImageCache.shared.prefetchPostThumbnails(
                Array(fresh.prefix(SparkWarmPool.MediaBudget.thumbAhead)),
                maxPixelSize: 360,
                aggressive: false
            )
            Task {
                await Frame0PosterResolver.shared.prefetch(
                    postIDs: Array(fresh.prefix(SparkWarmPool.MediaBudget.thumbAhead).map(\.id))
                )
            }
        }
    }

    private func loadMoreReels() async {
        if isExpandingFeed {
            loadMoreQueued = true
            return
        }
        isExpandingFeed = true
        defer {
            isExpandingFeed = false
            if loadMoreQueued {
                loadMoreQueued = false
                Task { await loadMoreReels() }
            }
        }

        if ReviewThinCatalog.isActive {
            hasMorePages = false
            feedCursor = nil
            return
        }

        // Settle first — queue mutations during fling hitch the UICollectionView pager.
        await waitForSparksScrollSettle()

        // Local unviewed fill only — never recycle here (that re-queued the same clips).
        let ahead = topUpAheadLocally(want: SparksQueueBudget.minQueueAhead, allowRecycle: false)
        var existingIDs = Set(posts.map(\.id))
        let bulk = SparksQueueBudget.bulkBatchSize

        // Walk the /v1/sparks cursor deep before any recycle. A single filtered page
        // used to fall through to rotateQueueForEndless → same videos after ~5 swipes.
        var surface = await SurfacePageClient.fetchSparksPages(
            want: min(bulk, 36),
            startingCursor: feedCursor,
            maxPages: 6,
            excluding: existingIDs,
            skipViewed: true
        )
        if surface.reviewThin {
            ReviewThinCatalog.noteServerReviewThin()
            hasMorePages = false
            feedCursor = nil
            return
        }
        var walks = 0
        while surface.items.isEmpty, walks < 10 {
            walks += 1
            if let next = surface.nextCursor {
                feedCursor = next
            } else if walks == 1 {
                // Unviewed filter ate the window — keep walking without skipViewed.
                surface = await SurfacePageClient.fetchSparksPages(
                    want: min(bulk, 36),
                    startingCursor: feedCursor,
                    maxPages: 6,
                    excluding: existingIDs,
                    skipViewed: false
                )
                if surface.reviewThin {
                    ReviewThinCatalog.noteServerReviewThin()
                    hasMorePages = false
                    feedCursor = nil
                    return
                }
                if !surface.items.isEmpty { break }
                if surface.nextCursor == nil { break }
                continue
            } else {
                break
            }
            surface = await SurfacePageClient.fetchSparksPages(
                want: min(bulk, 36),
                startingCursor: feedCursor,
                maxPages: 4,
                excluding: existingIDs,
                skipViewed: walks <= 4
            )
            if surface.reviewThin {
                ReviewThinCatalog.noteServerReviewThin()
                hasMorePages = false
                feedCursor = nil
                return
            }
            if !surface.items.isEmpty { break }
        }
        if !surface.items.isEmpty {
            applyExpandedFeed(ReelsRankingEngine.sessionFreshOrder(surface.items))
            feedCursor = surface.nextCursor ?? feedCursor
            hasMorePages = true
            sparksPrepareAV(posts: posts, around: activeIndex)
            // Still thin after a filtered page — keep filling in this call.
            let aheadNow = max(0, posts.count - activeIndex - 1)
            if aheadNow >= SparksQueueBudget.minQueueAhead { return }
        } else if let next = surface.nextCursor {
            // Never return empty-handed — keep walking the cursor in this call.
            feedCursor = next
            hasMorePages = true
            var keepWalking = 0
            while keepWalking < 8 {
                keepWalking += 1
                let more = await SurfacePageClient.fetchSparksPages(
                    want: min(bulk, 36),
                    startingCursor: feedCursor,
                    maxPages: 3,
                    excluding: existingIDs,
                    skipViewed: keepWalking <= 3
                )
                if more.reviewThin { break }
                if let n = more.nextCursor { feedCursor = n }
                if !more.items.isEmpty {
                    applyExpandedFeed(ReelsRankingEngine.sessionFreshOrder(more.items))
                    existingIDs = Set(posts.map(\.id))
                    let aheadNow = max(0, posts.count - activeIndex - 1)
                    if aheadNow >= SparksQueueBudget.minQueueAhead {
                        sparksPrepareAV(posts: posts, around: activeIndex)
                        hasMorePages = true
                        return
                    }
                }
                if more.nextCursor == nil { break }
            }
        }

        // Memory catalog unviewed only.
        existingIDs = Set(posts.map(\.id))
        let catalog = PostsService.shared.sparksCatalogSnapshot()
        let remaining = SparkDiscoveryEngine.rankForDiscovery(
            catalog.filter {
                !existingIDs.contains($0.id)
                    && ReelsRankingEngine.isSparkEligible($0)
                    && !SparkDiscoveryEngine.isViewed($0)
            }
        )
        if !remaining.isEmpty {
            applyExpandedFeed(Array(remaining.prefix(bulk)))
            hasMorePages = true
            sparksPrepareAV(posts: posts, around: activeIndex)
            let aheadNow = max(0, posts.count - activeIndex - 1)
            if aheadNow >= SparksQueueBudget.minQueueAhead { return }
        }

        let discovered = await PostsService.shared.fetchDiscoverSparks(
            limit: min(80, bulk + 20),
            excluding: Array(existingIDs.prefix(48))
        )
        let discoveredFresh = SparkDiscoveryEngine.rankForDiscovery(discovered, excluding: existingIDs)
            .filter { !SparkDiscoveryEngine.isViewed($0) }
        if !discoveredFresh.isEmpty {
            applyExpandedFeed(Array(discoveredFresh.prefix(bulk)))
            hasMorePages = true
            sparksPrepareAV(posts: posts, around: activeIndex)
            let aheadNow = max(0, posts.count - activeIndex - 1)
            if aheadNow >= SparksQueueBudget.minQueueAhead { return }
        }

        // Soft-recycle — Sparks must never land on a dead last page.
        recyclePass += 1
        topUpAheadLocally(want: SparksQueueBudget.minQueueAhead, allowRecycle: true)
        existingIDs = Set(posts.map(\.id))
        let tail = Array(posts.suffix(8))
        let recycled = ReelsRankingEngine.nextBatch(
            from: catalog.isEmpty ? posts : catalog,
            excluding: existingIDs,
            limit: bulk,
            viewerCountry: appState.currentProfile?.countryCode,
            followingIDs: appState.followingIDs,
            tail: tail,
            allowRecycle: true
        )
        if !recycled.isEmpty {
            rotateInRecycled(ReelsRankingEngine.sessionFreshOrder(recycled))
            hasMorePages = true
            #if DEBUG
            print("[Sparks] soft-recycle after cursor end n=\(recycled.count) pass=\(recyclePass)")
            #endif
        }
        // Always rotate when ahead is thin — never leave the user on a terminal clip.
        let aheadAfter = max(0, posts.count - activeIndex - 1)
        if aheadAfter < SparksQueueBudget.minQueueAhead {
            rotateQueueForEndless()
        }
        hasMorePages = true
        sparksPrepareAV(posts: posts, around: activeIndex)
    }

    /// Insert a sponsored video as its own Sparks page (random light density).
    private func considerStandaloneAdInsert(at index: Int) async {
        guard AdDeliveryPolicy.adsEnabled else { return }
        guard !isInsertingAd, posts.indices.contains(index) else { return }
        let current = posts[index]
        if current.isSponsoredAd {
            organicSinceAd = 0
            return
        }
        organicSinceAd += 1
        guard organicSinceAd >= nextAdAfterOrganic else { return }
        // Avoid stacking ads near each other in the upcoming window.
        let upcoming = posts.suffix(from: index).prefix(AdDeliveryPolicy.upcomingAdAvoidWindow)
        if upcoming.contains(where: \.isSponsoredAd) {
            organicSinceAd = max(0, nextAdAfterOrganic - 25)
            return
        }

        isInsertingAd = true
        defer { isInsertingAd = false }

        let country = appState.currentProfile?.countryCode
        var slot: AdSlot?
        do {
            slot = try await AdsService.shared.serveVideoAd(
                placement: "reel",
                countryCode: country,
                contentCountryCode: country,
                postID: nil
            )
            if slot == nil {
                slot = try await AdsService.shared.serveVideoAd(
                    placement: "video",
                    countryCode: country,
                    contentCountryCode: country,
                    postID: nil
                )
            }
        } catch {
            organicSinceAd = max(0, nextAdAfterOrganic - 40)
            return
        }
        guard let slot else {
            // No eligible campaign — try again later without feeling spammy.
            nextAdAfterOrganic = hasInsertedFirstAd
                ? Int.random(in: AdDeliveryPolicy.emptyServeLaterGap)
                : Int.random(in: AdDeliveryPolicy.emptyServeFirstGap)
            organicSinceAd = 0
            return
        }

        await waitForSparksScrollSettle()
        guard posts.indices.contains(activeIndex) else { return }

        let adPost = CountryPost.sponsoredAd(from: slot)
        SparkAdRegistry.remember(slot, forPostID: adPost.id)
        // Pure append only — mid-list insert forces UICollectionView reloadData (fling hitch).
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            posts.append(adPost)
        }
        organicSinceAd = 0
        hasInsertedFirstAd = true
        nextAdAfterOrganic = Int.random(in: AdDeliveryPolicy.laterOrganicGap)
        #if DEBUG
        print("[Sparks] appended standalone ad at \(posts.count - 1) nextGap=\(nextAdAfterOrganic)")
        #endif
    }

    /// Re-queue clips that are already in the player list by moving them after the live page.
    /// `applyExpandedFeed` cannot append duplicate IDs — without this, endless scroll dies
    /// once the session has absorbed the library.
    private func rotateInRecycled(_ batch: [CountryPost]) {
        // Never mid-fling. Prefer append / endless-rotate batch path over full replace —
        // replacePlayerQueue used to reloadData and stop the playing spark mid-clip.
        guard !ScrollBudget.isFlinging else { return }
        guard !batch.isEmpty, !posts.isEmpty else { return }
        let liveID = posts.indices.contains(activeIndex) ? posts[activeIndex].id : posts[0].id
        let liveIndex = posts.firstIndex(where: { $0.id == liveID }) ?? activeIndex
        var seen = Set(posts.map(\.id))
        var toAppend: [CountryPost] = []
        for p in batch where p.id != liveID && seen.insert(p.id).inserted {
            toAppend.append(p)
            if toAppend.count >= SparksQueueBudget.bulkBatchSize { break }
        }
        if !toAppend.isEmpty {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                posts.append(contentsOf: toAppend)
            }
            hasMorePages = true
            sparksPrepareAV(posts: posts, around: activeIndex)
            return
        }
        // Everything in batch is already in the list — move far-behind to the tail
        // (pager applies delete+insert without remounting the focused cell).
        rotateQueueForEndless()
    }

    /// Endless recycle only when the ahead pool is exhausted.
    /// Preserve recent history order so swipe-up / swipe-down stays stable.
    private func rotateQueueForEndless() {
        // Full reorder → UICollectionView reloadData — never during fling.
        guard !ScrollBudget.isFlinging else { return }
        guard posts.count >= 3 else { return }
        let liveID = posts.indices.contains(activeIndex) ? posts[activeIndex].id : posts[0].id
        let liveIndex = posts.firstIndex(where: { $0.id == liveID }) ?? activeIndex
        let ahead = max(0, posts.count - liveIndex - 1)
        // Thin ahead → recycle aggressively so the bottom never becomes a dead end.
        let keepBehind = ahead < 8 ? 2 : 12
        let dropCount = max(0, liveIndex - keepBehind)
        if dropCount >= 1 {
            let moved = Array(posts.prefix(dropCount))
            let keep = Array(posts.dropFirst(dropCount))
            replacePlayerQueue(keep + moved, preserveID: liveID)
            #if DEBUG
            print("[Sparks] rotateQueueForEndless moved=\(moved.count) aheadNow=\(max(0, posts.count - (posts.firstIndex(where: { $0.id == liveID }) ?? 0) - 1))")
            #endif
            return
        }
        // Near the start with nothing ahead — append shuffled behind clips after tip.
        guard ahead < 4, liveIndex + 1 < posts.count || liveIndex > 0 else { return }
        let behind = Array(posts.prefix(liveIndex))
        let tipAndAhead = Array(posts.suffix(from: liveIndex))
        let reshuffled = behind.shuffled()
        guard !reshuffled.isEmpty else { return }
        replacePlayerQueue(tipAndAhead + reshuffled, preserveID: liveID)
        #if DEBUG
        print("[Sparks] rotateQueueForEndless reshuffleBehind=\(reshuffled.count)")
        #endif
    }

    private func loadEarlierReels() async {
        guard !isExpandingFeed, let first = posts.first else { return }
        isExpandingFeed = true
        defer { isExpandingFeed = false }

        // Capture the live clip *before* network so a mid-flight swipe still maps correctly.
        let liveID = posts.indices.contains(activeIndex) ? posts[activeIndex].id : first.id

        let prepend = await PostsService.shared.loadReelsNewerBatch(
            than: first.createdAt,
            excludingIDs: Set(posts.map(\.id)),
            batchSize: 8,
            viewerCountry: appState.currentProfile?.countryCode,
            followingIDs: appState.followingIDs,
            head: Array(posts.prefix(4))
        )
        let freshPrepend = prepend.filter { !SparkDiscoveryEngine.isViewed($0) }
        if !freshPrepend.isEmpty {
            prependKeepingFocus(freshPrepend, liveID: liveID)
            return
        }

        // No newer unviewed Sparks — do not recycle watched into swipe-back.
    }

    /// Prepend + retarget `activeIndex` to the same post id in one transaction.
    /// Split updates (posts then index) briefly pointed activeIndex at the wrong clip
    /// and the pager scrolled to the entry spark.
    private func prependKeepingFocus(_ batch: [CountryPost], liveID: String) {
        guard !batch.isEmpty else { return }
        // Re-read live id in case the user swiped during the network call.
        let focusID = posts.indices.contains(activeIndex) ? posts[activeIndex].id : liveID
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            posts.insert(contentsOf: batch, at: 0)
            if let idx = posts.firstIndex(where: { $0.id == focusID }) {
                activeIndex = idx
            } else {
                // Should not happen (focus was already in the list) — clamp, never force 0.
                activeIndex = min(activeIndex + batch.count, max(0, posts.count - 1))
            }
        }
        sparksPrepareAV(posts: posts, around: activeIndex)
    }
}

private func copyPost(_ post: CountryPost, likedByMe: Bool, likeCount: Int) -> CountryPost {
    CountryPost(
        id: post.id, title: post.title, body: post.body,
        mediaType: post.mediaType, mediaURL: post.mediaURL, thumbURL: post.thumbURL,
        mediaCaption: post.mediaCaption, sharedPostID: post.sharedPostID,
        visibility: post.visibility, likeCount: likeCount, commentCount: post.commentCount,
        viewCount: post.viewCount, likedByMe: likedByMe, savedByMe: post.savedByMe,
        createdAt: post.createdAt, updatedAt: post.updatedAt,
        authorID: post.authorID, countryName: post.countryName,
        countryCode: post.countryCode, cityName: post.cityName, author: post.author
    )
}