import Foundation
import Network
import SwiftUI
import UIKit

/// Compatibility façade — Feed Media Plane owns the real sliding window.
/// Call sites may use either name; both resolve to the same singleton.
typealias FeedMediaPreloadManager = FeedMediaPlane

/// # Feed Media Plane — deep pass
///
/// Owns Home Feed readiness. Decisions:
/// - **what** to warm (sliding window around the finger)
/// - **priority** (visible / next / ahead / far) via `FeedImageScheduler`
/// - **AV** window via `SparkWarmPool.prepareFeedWindow`
///
/// Cells must paint from memory when possible; scheduler posts
/// `.feedImageDidDecode` the instant a bitmap lands.
///
/// Lives in this long-standing Sources file so Xcode target membership
/// cannot drop the type (separate FeedMediaPlane.swift was invisible to some builds).
@MainActor
final class FeedMediaPlane {
    static let shared = FeedMediaPlane()

    static let photoPixels: CGFloat = 540
    static let avatarPixels: CGFloat = 72

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "matterya.feed.media.plane.net")
    private var constrained = false
    private var expensive = false

    private var lastIndex = 0
    private var lastDirection: Direction = .forward
    private var lastFeedIDs: [String] = []
    private var generation: UInt64 = 0

    /// Cellular / hotspot — BunnyFilmBudget serializes concurrent warms.
    var isExpensiveNetwork: Bool { expensive || constrained }

    enum Direction {
        case forward
        case backward
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let expensivePath = path.isExpensive || path.isConstrained || path.status != .satisfied
            BunnyFilmBudget.networkExpensive = expensivePath
            Task { @MainActor in
                self?.constrained = path.isConstrained || path.status != .satisfied
                self?.expensive = path.isExpensive
            }
        }
        monitor.start(queue: monitorQueue)
    }

    /// UIScrollView velocity → warm direction (forward = later posts).
    func setScrollDirectionForward(_ forward: Bool) {
        lastDirection = forward ? .forward : .backward
    }

    func seedHead(feed: [CountryPost]) {
        guard !feed.isEmpty else { return }
        lastFeedIDs = feed.map(\.id)
        generation &+= 1
        lastIndex = 0
        lastDirection = .forward
        Task { await FeedImageScheduler.shared.bumpGeneration() }
        // One window only — runWindow already warmVideoBands tip+ahead. A second call with
        // destinationFeedIndex=ahead inflated spanAhead to 2× budget (enter lag storm).
        runWindow(around: 0, feed: feed, fling: false)
    }

    func noteVisible(
        post: CountryPost,
        index: Int,
        feed: [CountryPost],
        fling: Bool
    ) {
        guard !feed.isEmpty else { return }
        let ids = feed.map(\.id)
        if ids != lastFeedIDs {
            lastFeedIDs = ids
            generation &+= 1
            Task { await FeedImageScheduler.shared.bumpGeneration() }
        }
        if index != lastIndex {
            if index > lastIndex { lastDirection = .forward }
            else if index < lastIndex { lastDirection = .backward }
            lastIndex = index
        }
        runWindow(around: index, feed: feed, fling: fling)
    }

    func inventoryDidUpdate(feed: [CountryPost], paintedCount: Int) {
        guard !feed.isEmpty else { return }
        lastFeedIDs = feed.map(\.id)
        generation &+= 1
        Task { await FeedImageScheduler.shared.bumpGeneration() }
        let n = min(max(paintedCount, 12), feed.count, constrained ? 12 : 24)
        // Hard-priority decode of the painted head before the user scrolls.
        runWindow(around: 0, feed: Array(feed.prefix(n)), fling: false)
        if lastIndex > 0, lastIndex < feed.count {
            runWindow(around: lastIndex, feed: feed, fling: false)
        }
    }

    /// Near-tail: decode photos + warm AV for the next page **before** loadMore returns.
    func prepareNearTail(feed: [CountryPost], fromIndex: Int) {
        guard !feed.isEmpty else { return }
        let lo = max(0, fromIndex)
        let hi = min(feed.count, fromIndex + (constrained ? 10 : 16))
        guard lo < hi else { return }
        runWindow(around: lo, feed: feed, fling: false)
        // Also force a window at the far edge of the near-tail band.
        let edge = min(feed.count - 1, hi - 1)
        if edge > lo {
            runWindow(around: edge, feed: feed, fling: true)
        }
    }

    private func runWindow(around index: Int, feed: [CountryPost], fling: Bool) {
        guard !feed.isEmpty else { return }
        let idx = min(max(0, index), feed.count - 1)
        let tight = constrained || expensive

        let visibleAhead = 1
        let nextAhead = tight ? 2 : 3
        let aheadBand = tight ? 5 : 10
        // Keep 1 behind even mid-fling (Sparks parity) so reverse scroll stays instant.
        let behind = fling ? max(1, SparkWarmPool.MediaBudget.playerBehind) : (tight ? 1 : 2)

        // Keep-set identities so scheduler can drop far work.
        var keep = Set<String>()
        let keepLo = max(0, idx - behind)
        let keepHi = min(feed.count, idx + aheadBand + 1)
        for post in feed[keepLo..<keepHi] {
            for u in photoURLs(for: post, fullGallery: true) {
                keep.insert(ImageCache.stableIdentityPublic(for: u))
            }
            if let raw = post.author?.avatarURL {
                let resolved = MediaService.normalizedAvatarURL(raw).flatMap(URL.init(string:))
                    ?? URL(string: raw)
                if let u = resolved {
                    keep.insert(ImageCache.stableIdentityPublic(for: u))
                }
            }
        }

        if !fling {
            // VISIBLE — full gallery, highest priority
            let visLo = idx
            let visHi = min(feed.count, idx + visibleAhead + 1)
            schedulePhotos(
                Array(feed[visLo..<visHi]),
                fullGallery: true,
                priority: .visible,
                keep: keep
            )

            // NEXT — full gallery
            let nextLo = visHi
            let nextHi = min(feed.count, idx + nextAhead + 1)
            if nextLo < nextHi {
                schedulePhotos(
                    Array(feed[nextLo..<nextHi]),
                    fullGallery: true,
                    priority: .next,
                    keep: keep
                )
            }

            // AHEAD — lead image only (farther)
            let farLo = nextHi
            let farHi = min(feed.count, idx + aheadBand + 1)
            if farLo < farHi {
                schedulePhotos(
                    Array(feed[farLo..<farHi]),
                    fullGallery: false,
                    priority: .ahead,
                    keep: keep
                )
            }

            // BEHIND — lead only
            if behind > 0 {
                let bLo = max(0, idx - behind)
                if bLo < idx {
                    schedulePhotos(
                        Array(feed[bLo..<idx]),
                        fullGallery: false,
                        priority: .ahead,
                        keep: keep
                    )
                }
            }

            // Avatars for visible+next
            let avatarBand = Array(feed[keepLo..<min(feed.count, idx + nextAhead + 1)])
            let avatars = avatarBand.compactMap { post -> URL? in
                guard let raw = post.author?.avatarURL else { return nil }
                if let n = MediaService.normalizedAvatarURL(raw), let u = URL(string: n) { return u }
                return URL(string: raw)
            }
            Task {
                await FeedImageScheduler.shared.schedule(
                    urls: avatars,
                    maxPixelSize: Self.avatarPixels,
                    priority: .next,
                    keepIdentities: keep
                )
            }
        }

        // Video window — ONE continuous keep-set from tip → destination.
        // A second prepareFeedWindow used to EVICTthe tip pool (black until scroll-back).
        // Sparks overlay owns Bunny radio — never compete with tip warm.
        guard FeedVideoFocus.shared.allowsFeedAVWarm else { return }
        warmVideoBand(feed: feed, tipIndex: idx, fling: fling, tight: tight)
    }

    /// Instagram-class: background AVPlayer pool with first-frame preroll ahead of finger.
    /// `destinationFeedIndex` comes from UIScrollView willEndDragging when available.
    func warmVideoBand(
        feed: [CountryPost],
        tipIndex: Int,
        fling: Bool,
        tight: Bool? = nil,
        destinationFeedIndex: Int? = nil
    ) {
        guard FeedVideoFocus.shared.allowsFeedAVWarm else { return }
        guard !feed.isEmpty else { return }
        let videos = HomeFeedStore.feedWarmVideoQueue(from: feed)
        guard !videos.isEmpty else { return }
        let idx = min(max(0, tipIndex), feed.count - 1)
        let tip = feed[idx]
        let warmIdx =
            HomeFeedStore.feedWarmIndex(
                for: tip,
                in: videos,
                feedIndex: idx,
                feed: feed
            ) ?? 0
        let isTight = tight ?? (constrained || expensive)
        let dirForward = lastDirection == .forward
        // AV warm band must match BunnyFilmBudget — MediaBudget.playerAheadFeed (8–15)
        // used to queue dozens of soft warms, saturate cellular, and starve tip play
        // (device: warmSoft storm + coldSkip=warming + /v1/feed|/v1/sparks -1001).
        let budgetAhead = BunnyFilmBudget.ahead(for: .feed)
        let budgetDeep = BunnyFilmBudget.deepTip(for: .feed)
        let videoAhead = fling
            ? min(SparkWarmPool.MediaBudget.flingAhead, budgetAhead)
            : (isTight ? min(budgetAhead, max(1, budgetDeep + 1)) : budgetAhead)
        let videoBehind = BunnyFilmBudget.behind
        let tipDeep = budgetDeep

        // Map optional feed-index destination → video-queue index.
        var destWarm = warmIdx
        if let destFeed = destinationFeedIndex, feed.indices.contains(destFeed) {
            destWarm = HomeFeedStore.feedWarmIndex(
                for: feed[destFeed],
                in: videos,
                feedIndex: destFeed,
                feed: feed
            ) ?? warmIdx
        } else if fling {
            let jump = SparkWarmPool.MediaBudget.flingAhead
            destWarm = dirForward
                ? min(videos.count - 1, warmIdx + jump)
                : max(0, warmIdx - jump)
        }

        // Single window anchored at tip, stretched to cover destination + ahead.
        // Never call prepare twice — eviction would wipe the other half of the pool.
        let spanAhead: Int
        if destWarm >= warmIdx {
            spanAhead = max(videoAhead, (destWarm - warmIdx) + videoAhead)
        } else {
            spanAhead = videoAhead
        }
        let spanBehind: Int
        if destWarm < warmIdx {
            spanBehind = max(videoBehind, (warmIdx - destWarm) + videoBehind)
        } else {
            spanBehind = videoBehind
        }

        // AV tip FIRST — edge Range prefetch used to race the same Bunny pipes and
        // delay readyToPlay under the finger by hundreds of ms per card.
        SparkWarmPool.shared.prepareFeedWindow(
            posts: videos,
            around: warmIdx,
            ahead: spanAhead,
            behind: spanBehind
        )

        // Stills while settled — mid-fling thumb storms hitch the finger.
        if !fling {
            let stillLo = max(0, warmIdx - 1)
            let stillHi = min(videos.count - 1, warmIdx + max(1, spanAhead))
            if stillLo <= stillHi {
                let band = Array(videos[stillLo...stillHi])
                ImageCache.shared.prefetchPostThumbnails(band, maxPixelSize: 720, aggressive: false)
                Task(priority: .utility) {
                    await Frame0PosterResolver.shared.prefetch(postIDs: band.map(\.id))
                }
            }
        } else if videos.indices.contains(warmIdx) {
            // Tip still only — enough to avoid black without decode thrash.
            ImageCache.shared.prefetchPostThumbnails(
                [videos[warmIdx]],
                maxPixelSize: 480,
                aggressive: false
            )
        }

        // Mid-fling: tip deep only — tip+next deep warms lagged scroll.
        if fling {
            let post = videos[warmIdx]
            if !SparkWarmPool.shared.isReadyAtStart(postID: post.id),
               let raw = post.playableVideoURL ?? MediaURLResolver.videoURL(for: post) {
                let url = MediaURLResolver.bunnyCDNURL(rewriting: raw) ?? raw
                SparkWarmPool.shared.warmSingle(
                    postID: post.id,
                    url: url,
                    deep: true,
                    prioritize: true
                )
            }
            // Soft-warm next without deep buffer (settle finishes deep).
            let nextIdx = dirForward
                ? min(videos.count - 1, warmIdx + 1)
                : max(0, warmIdx - 1)
            if nextIdx != warmIdx, videos.indices.contains(nextIdx) {
                let next = videos[nextIdx]
                if !SparkWarmPool.shared.isReadyAtStart(postID: next.id),
                   let raw = next.playableVideoURL ?? MediaURLResolver.videoURL(for: next) {
                    let url = MediaURLResolver.bunnyCDNURL(rewriting: raw) ?? raw
                    SparkWarmPool.shared.warmSingle(
                        postID: next.id,
                        url: url,
                        deep: false,
                        prioritize: false
                    )
                }
            }
            return
        }

        // Settled: tip + destination first, then outward.
        var priority: [Int] = [warmIdx, destWarm]
        for step in 1...max(spanAhead, spanBehind) {
            let a = warmIdx + step
            let b = warmIdx - step
            let c = destWarm + step
            let d = destWarm - step
            if videos.indices.contains(a) { priority.append(a) }
            if videos.indices.contains(c), c != a { priority.append(c) }
            if videos.indices.contains(b) { priority.append(b) }
            if videos.indices.contains(d), d != b { priority.append(d) }
        }
        var seen = Set<Int>()
        var tipBoost = 0
        for vi in priority where seen.insert(vi).inserted {
            let post = videos[vi]
            guard !SparkWarmPool.shared.isReadyAtStart(postID: post.id),
                  let raw = post.playableVideoURL ?? MediaURLResolver.videoURL(for: post)
            else { continue }
            let url = MediaURLResolver.bunnyCDNURL(rewriting: raw) ?? raw
            let distance = abs(vi - warmIdx)
            let deep = distance <= tipDeep
            let boost = tipBoost < tipDeep
            if BunnyHotPathGate.shared.shouldDeferWarm(url: url) {
                BunnyHotPathGate.shared.probeURL(url, postID: post.id)
                // Tip always warms; far LongForm can wait on miss-only defer.
                if !boost { continue }
            }
            tipBoost += 1
            SparkWarmPool.shared.warmSingle(
                postID: post.id,
                url: url,
                deep: deep,
                prioritize: boost
            )
        }

        // No BunnyEdgePrefetch — Range LocalDataTasks raced AV and timed out (-1001).
        // Probe pending LongForm from the wider feed (not warm queue — those are Bunny-OK).
        // Confirmed hits admit via bunnyHotPathAvailable; misses never enter the pool.
        let probeLo = max(0, tipIndex)
        let probeHi = min(feed.count, tipIndex + 12)
        if probeLo < probeHi {
            BunnyHotPathGate.shared.probeFeedVideos(Array(feed[probeLo..<probeHi]), limit: 3)
        }
    }

    private func schedulePhotos(
        _ posts: [CountryPost],
        fullGallery: Bool,
        priority: FeedImageScheduler.Priority,
        keep: Set<String>
    ) {
        var urls: [URL] = []
        for post in posts {
            urls.append(contentsOf: photoURLs(for: post, fullGallery: fullGallery))
        }
        guard !urls.isEmpty else { return }
        Task {
            await FeedImageScheduler.shared.schedule(
                urls: urls,
                maxPixelSize: Self.photoPixels,
                priority: priority,
                keepIdentities: keep
            )
        }
    }

    private func photoURLs(for post: CountryPost, fullGallery: Bool) -> [URL] {
        guard !post.hasVideo else { return [] }
        let gallery = post.feedImageURLs.filter { MediaURLResolver.isUsablePosterURL($0) }
        if gallery.isEmpty { return [] }
        if fullGallery { return gallery }
        return gallery.first.map { [$0] } ?? []
    }
}

// MARK: - UIScrollView warm bridge (KVO — never steal SwiftUI's scroll delegate)

/// Observes the hosting `UIScrollView` via KVO + pan state. Does **not** replace
/// `scrollView.delegate` (that broke Feed focus/play when SwiftUI lost its delegate).
struct FeedScrollWarmBridge: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        DispatchQueue.main.async {
            context.coordinator.attach(from: view)
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if context.coordinator.scrollView == nil {
            DispatchQueue.main.async {
                context.coordinator.attach(from: uiView)
            }
        }
    }

    final class Coordinator: NSObject {
        weak var scrollView: UIScrollView?
        private var offsetObs: NSKeyValueObservation?
        private var panObs: NSKeyValueObservation?
        private var attached = false
        private var lastWarmAt: Date = .distantPast
        private var wasDecelerating = false

        func attach(from anchor: UIView) {
            guard !attached else { return }
            guard let sv = Self.findScrollView(from: anchor) else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    self?.attach(from: anchor)
                }
                return
            }
            attached = true
            scrollView = sv
            offsetObs = sv.observe(\.contentOffset, options: [.new]) { [weak self] scroll, _ in
                let offsetY = scroll.contentOffset.y
                let vy = scroll.panGestureRecognizer.velocity(in: scroll).y
                let dragging = scroll.isDragging
                let decelerating = scroll.isDecelerating
                DispatchQueue.main.async {
                    self?.onScroll(offsetY: offsetY, velocityY: vy, dragging: dragging, decelerating: decelerating)
                }
            }
            panObs = sv.panGestureRecognizer.observe(\.state, options: [.new]) { [weak self] pan, _ in
                guard let scroll = self?.scrollView else { return }
                let state = pan.state
                let offsetY = scroll.contentOffset.y
                let vy = pan.velocity(in: scroll).y
                DispatchQueue.main.async {
                    self?.onPan(state: state, offsetY: offsetY, velocityY: vy)
                }
            }
        }

        @MainActor
        private func onPan(state: UIGestureRecognizer.State, offsetY: CGFloat, velocityY: CGFloat) {
            switch state {
            case .began:
                // Do not mark fling on touch-down — wait for real velocity.
                break
            case .ended, .cancelled, .failed:
                ScrollBudget.noteScrollActivity(velocityY: velocityY / 1000, dragging: false)
                let projected = offsetY - velocityY * 0.35
                HomeFeedStore.shared.noteScrollWarm(
                    offsetY: offsetY,
                    velocityY: velocityY,
                    targetY: projected
                )
                if abs(velocityY) < 120 {
                    ScrollBudget.noteSettled()
                }
            default:
                break
            }
        }

        @MainActor
        private func onScroll(offsetY: CGFloat, velocityY: CGFloat, dragging: Bool, decelerating: Bool) {
            if wasDecelerating, !decelerating, !dragging {
                wasDecelerating = false
                ScrollBudget.noteSettled()
            } else {
                wasDecelerating = decelerating
            }
            let now = Date()
            guard now.timeIntervalSince(lastWarmAt) >= 0.08 else { return }
            lastWarmAt = now
            // Fling warm only on real motion / deceleration — not every slow drag tick.
            if decelerating || abs(velocityY) > 80 {
                ScrollBudget.noteScrollActivity(velocityY: velocityY / 1000, dragging: dragging)
                HomeFeedStore.shared.noteScrollWarm(
                    offsetY: offsetY,
                    velocityY: velocityY,
                    targetY: nil
                )
            } else if dragging, abs(velocityY) <= 80 {
                // Finger nearly still — clear fling so autoplay can elect under the finger.
                ScrollBudget.noteScrollActivity(velocityY: 0, dragging: true)
            }
        }

        private static func findScrollView(from view: UIView) -> UIScrollView? {
            var parent: UIView? = view.superview
            while let p = parent {
                if let sv = p as? UIScrollView { return sv }
                for sub in p.subviews {
                    if let sv = sub as? UIScrollView, sv.bounds.height > 120 {
                        return sv
                    }
                }
                parent = p.superview
            }
            var root: UIView? = view
            while let s = root?.superview { root = s }
            return root.flatMap { deepestScrollView(in: $0) }
        }

        private static func deepestScrollView(in root: UIView) -> UIScrollView? {
            var best: UIScrollView?
            var stack: [UIView] = [root]
            while let v = stack.popLast() {
                if let sv = v as? UIScrollView,
                   sv.bounds.height > 200,
                   sv.contentSize.height > sv.bounds.height + 40 {
                    if best == nil || sv.bounds.height > best!.bounds.height {
                        best = sv
                    }
                }
                stack.append(contentsOf: v.subviews)
            }
            return best
        }

        deinit {
            offsetObs?.invalidate()
            panObs?.invalidate()
        }
    }
}
