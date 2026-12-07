import Foundation
import Network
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

    enum Direction {
        case forward
        case backward
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.constrained = path.isConstrained || path.status != .satisfied
                self?.expensive = path.isExpensive
            }
        }
        monitor.start(queue: monitorQueue)
    }

    func seedHead(feed: [CountryPost]) {
        guard !feed.isEmpty else { return }
        lastFeedIDs = feed.map(\.id)
        generation &+= 1
        lastIndex = 0
        lastDirection = .forward
        Task { await FeedImageScheduler.shared.bumpGeneration() }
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

        // Video window — Instagram-class: background player pool ahead of the finger.
        // Fast fling skips LazyVStack onAppear for intermediate cells, so warm must
        // jump toward a predicted destination, not only the last appeared tip.
        guard FeedVideoFocus.shared.allowsFeedAVWarm else { return }
        let videos = HomeFeedStore.feedWarmVideoQueue(from: feed)
        guard !videos.isEmpty else { return }
        let tip = feed[idx]
        let warmIdx =
            HomeFeedStore.feedWarmIndex(
                for: tip,
                in: videos,
                feedIndex: idx,
                feed: feed
            ) ?? 0
        let dirForward = lastDirection == .forward
        let videoAhead = fling
            ? max(5, SparkWarmPool.MediaBudget.flingAhead)
            : (tight ? max(3, SparkWarmPool.MediaBudget.playerAheadFeed) : SparkWarmPool.MediaBudget.playerAheadFeed)
        let videoBehind = max(1, SparkWarmPool.MediaBudget.playerBehind)

        // Destination predict: fling → warm around tip+jump (cells never appeared still get AV).
        let jump = fling ? max(4, SparkWarmPool.MediaBudget.flingAhead) : 0
        let predictedWarmIdx: Int = {
            guard jump > 0 else { return warmIdx }
            let dest = dirForward ? warmIdx + jump : warmIdx - jump
            return min(max(0, dest), videos.count - 1)
        }()

        SparkWarmPool.shared.prepareFeedWindow(
            posts: videos,
            around: warmIdx,
            ahead: videoAhead,
            behind: videoBehind
        )
        if predictedWarmIdx != warmIdx {
            // Second window at the fling destination — same Shared Media Engine.
            SparkWarmPool.shared.prepareFeedWindow(
                posts: videos,
                around: predictedWarmIdx,
                ahead: max(3, videoAhead / 2),
                behind: 1
            )
        }

        // Deep-warm every clip from tip → destination (and a few past) so extreme
        // flings still land on a decoded first frame.
        let predictLo: Int
        let predictHi: Int
        if dirForward {
            predictLo = warmIdx
            predictHi = min(videos.count - 1, max(predictedWarmIdx, warmIdx) + videoAhead)
        } else {
            predictLo = max(0, min(predictedWarmIdx, warmIdx) - videoAhead)
            predictHi = warmIdx
        }
        if predictLo <= predictHi {
            for vi in predictLo...predictHi {
                let post = videos[vi]
                guard !SparkWarmPool.shared.isReadyAtStart(postID: post.id),
                      let url = post.playableVideoURL ?? MediaURLResolver.videoURL(for: post)
                else { continue }
                SparkWarmPool.shared.warmSingle(postID: post.id, url: url, deep: true)
            }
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
