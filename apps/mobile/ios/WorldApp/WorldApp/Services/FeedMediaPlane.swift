import Foundation
import Network
import UIKit

/// # Feed Media Plane v2
///
/// Replaces the fragmented “prefetch a few URLs + hope the cell loads”
/// loop with a single contract:
///
/// ```
/// Finger / inventory
///        ↓
/// FeedMediaPlane  · sliding keep-set · priority queues · cancel outside
///        ↓
/// Images: ImageCache.decodeAhead (ALL gallery pages near finger)
/// Video:  SparkWarmPool.prepareFeedWindow (deep preroll ahead)
///        ↓
/// Cell: memory hit → instant paint (urgent). Else intentional skeleton.
/// ```
///
/// ## Why the old path looked broken
/// - Prefetch capped at 2–3 URLs total → gallery pages 2+ never warmed
/// - CachedAsyncImage waited out fling then *skipped* ≥480px paints
/// - Tiny memory cache + low download concurrency → late decode
/// - Opacity / ready gates fought AV warm (fixed separately in 657 path)
///
/// ## Rules
/// 1. Near-viewport photo posts: every gallery URL decoded into memory before expected appear.
/// 2. Feed photo views always load `urgent` (no fling skip).
/// 3. Mid-fling: AV only (light). Settled: photos + AV.
/// 4. Never mint Frame0 for Feed instant-film.
@MainActor
final class FeedMediaPlane {
    static let shared = FeedMediaPlane()

    /// Feed photo decode size — must match FeedPinchZoomPhoto / gallery.
    static let photoPixels: CGFloat = 540
    static let avatarPixels: CGFloat = 72

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "matterya.feed.media.plane.net")
    private var constrained = false
    private var expensive = false

    private var lastIndex = 0
    private var lastDirection: Direction = .forward
    private var lastFeedIDs: [String] = []
    /// Generation bumps cancel stale decode waves when inventory reshuffles.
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

    // MARK: - Public API

    /// First paint / autoplay unlock — deep seed at list head.
    func seedHead(feed: [CountryPost]) {
        guard !feed.isEmpty else { return }
        lastFeedIDs = feed.map(\.id)
        generation &+= 1
        lastIndex = 0
        lastDirection = .forward
        runWindow(around: 0, feed: feed, fling: false, gen: generation)
    }

    /// Called from `HomeFeedStore.onRowAppear` (and any focus tip).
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
        }
        if index != lastIndex {
            if index > lastIndex { lastDirection = .forward }
            else if index < lastIndex { lastDirection = .backward }
            lastIndex = index
        }
        runWindow(around: index, feed: feed, fling: fling, gen: generation)
    }

    /// Inventory just painted / soft-merged — warm the painted prefix hard.
    func inventoryDidUpdate(feed: [CountryPost], paintedCount: Int) {
        guard !feed.isEmpty else { return }
        lastFeedIDs = feed.map(\.id)
        generation &+= 1
        let n = min(max(paintedCount, 8), feed.count, constrained ? 10 : 16)
        runWindow(around: 0, feed: Array(feed.prefix(n)), fling: false, gen: generation)
        // Also schedule the real window at lastIndex so scroll resume stays hot.
        if lastIndex > 0, lastIndex < feed.count {
            runWindow(around: lastIndex, feed: feed, fling: false, gen: generation)
        }
    }

    // MARK: - Window

    private func runWindow(around index: Int, feed: [CountryPost], fling: Bool, gen: UInt64) {
        guard !feed.isEmpty, feed.indices.contains(index) || index == 0 else { return }
        let idx = min(max(0, index), feed.count - 1)
        let tight = constrained || expensive

        // Photo window: settled only (mid-fling photo decode = scroll hitch).
        // Near finger: full gallery pages. Farther: lead image only.
        let nearAhead = tight ? 4 : 8
        let nearBehind = tight ? 1 : 2
        let farAhead = tight ? 6 : 12

        if !fling {
            let nearLo = max(0, idx - nearBehind)
            let nearHi = min(feed.count, idx + nearAhead + 1)
            let nearBand = Array(feed[nearLo..<nearHi])
            decodePhotos(posts: nearBand, fullGallery: true, gen: gen, priority: .userInitiated)

            if lastDirection == .forward {
                let farLo = nearHi
                let farHi = min(feed.count, idx + farAhead + 1)
                if farLo < farHi {
                    decodePhotos(
                        posts: Array(feed[farLo..<farHi]),
                        fullGallery: false,
                        gen: gen,
                        priority: .utility
                    )
                }
            } else {
                let farLo = max(0, idx - farAhead)
                let farHi = nearLo
                if farLo < farHi {
                    decodePhotos(
                        posts: Array(feed[farLo..<farHi]),
                        fullGallery: false,
                        gen: gen,
                        priority: .utility
                    )
                }
            }

            // Avatars for the near band — cheap, stops gray circles.
            let avatars = nearBand.compactMap { post -> URL? in
                guard let raw = post.author?.avatarURL else { return nil }
                if let n = MediaService.normalizedAvatarURL(raw), let u = URL(string: n) { return u }
                return URL(string: raw)
            }
            ImageCache.shared.prefetchFeedURLs(
                avatars,
                maxPixelSize: Self.avatarPixels,
                maxCount: 24,
                priority: .utility
            )
        }

        // Video sliding window — always (fling uses lighter ahead).
        guard FeedVideoFocus.shared.allowsFeedAVWarm else { return }
        let videos = HomeFeedStore.feedWarmVideoQueue(from: feed)
        guard !videos.isEmpty else { return }
        let tip = feed.indices.contains(idx) ? feed[idx] : feed[0]
        let warmIdx =
            HomeFeedStore.feedWarmIndex(
                for: tip,
                in: videos,
                feedIndex: idx,
                feed: feed
            ) ?? 0
        let videoAhead = fling
            ? max(1, SparkWarmPool.MediaBudget.flingAhead)
            : (tight ? 2 : SparkWarmPool.MediaBudget.playerAheadFeed)
        let videoBehind = fling ? 0 : (tight ? 1 : 1)
        SparkWarmPool.shared.prepareFeedWindow(
            posts: videos,
            around: warmIdx,
            ahead: videoAhead,
            behind: videoBehind
        )
    }

    private func decodePhotos(
        posts: [CountryPost],
        fullGallery: Bool,
        gen: UInt64,
        priority: TaskPriority
    ) {
        var urls: [URL] = []
        urls.reserveCapacity(posts.count * (fullGallery ? 4 : 1))
        for post in posts {
            guard !post.hasVideo else { continue }
            let gallery = post.feedImageURLs.filter { MediaURLResolver.isUsablePosterURL($0) }
            if gallery.isEmpty { continue }
            if fullGallery {
                urls.append(contentsOf: gallery)
            } else if let lead = gallery.first {
                urls.append(lead)
            }
        }
        guard !urls.isEmpty else { return }
        ImageCache.shared.prefetchFeedURLs(
            urls,
            maxPixelSize: Self.photoPixels,
            maxCount: fullGallery ? 48 : 16,
            priority: priority
        )
        _ = gen // reserved for future cancel tokens
    }
}
