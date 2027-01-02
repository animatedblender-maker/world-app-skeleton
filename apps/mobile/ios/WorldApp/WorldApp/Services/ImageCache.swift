import CryptoKit
import ImageIO
import Observation
import SwiftUI
import UIKit

/// Fast image pipeline: memory first, disk/network off the main thread.
/// Never blocks scroll — decoding and file I/O run in the background.
/// Caps concurrent network loads so first-scroll avatar storms don't jank.
/// Swift 6–safe: no NSLock in async contexts; string keys only.
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()

    private let memoryCache = NSCache<NSString, UIImage>()
    private let inflight = InflightTable()
    /// Cap concurrent image loads — raised for Feed Media Plane gallery decode-ahead.
    private let downloadGate = DownloadGate(maxConcurrent: 10)
    private let session: URLSession
    private let diskDirectory: URL
    private let ioQueue = DispatchQueue(label: "com.matterya.imagecache.io", qos: .utility)
    /// Sizes we may have prefetched — used to hit memory even if display size differs slightly.
    private static let sizeBuckets: [CGFloat] = [240, 280, 320, 360, 420, 480, 720, 1080, 1440]

    private init() {
        // Feed Media Plane v2: hold a full near-viewport band of 540px photos + avatars.
        // 120/32MB was thrashing → blank cells after a few gallery swipes.
        memoryCache.countLimit = 280
        memoryCache.totalCostLimit = 96 * 1024 * 1024

        let configuration = URLSessionConfiguration.default
        // Short timeouts — fail fast and fall back to services/img rather than hang on .thumbs.
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 14
        // Feed galleries need parallel page fetches (was 3 → serial feel on multi-image).
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.waitsForConnectivity = false
        configuration.urlCache = URLCache(
            memoryCapacity: 48 * 1024 * 1024,
            diskCapacity: 256 * 1024 * 1024
        )
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        session = URLSession(configuration: configuration)

        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        diskDirectory = base.appendingPathComponent("MatteryaImageCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }

    static func configureSharedCache() {
        URLCache.shared = URLCache(
            memoryCapacity: 48 * 1024 * 1024,
            diskCapacity: 256 * 1024 * 1024
        )
    }

    /// Memory only — safe to call from the main thread during scroll.
    /// May reuse a **larger-or-equal** size bucket for the same URL — never a smaller one
    /// (that made full-width feed photos look soft after a 420px prefetch).
    func imageIfCached(for url: URL, maxPixelSize: CGFloat) -> UIImage? {
        let identity = Self.stableCacheIdentity(for: url)
        let want = Int(maxPixelSize)
        let primary = cacheKey(forIdentity: identity, maxPixelSize: maxPixelSize)
        if let hit = memoryCache.object(forKey: primary as NSString) { return hit }
        for size in Self.sizeBuckets where Int(size) >= want && Int(size) != want {
            let key = cacheKey(forIdentity: identity, maxPixelSize: size)
            if let hit = memoryCache.object(forKey: key as NSString) { return hit }
        }
        return nil
    }

    /// Background prefetch for upcoming feed / Hubs rows.
    /// - Parameter aggressive: settled scroll only — far-ahead warm. Mid-fling always stays tiny.
    func prefetch(_ urls: [URL], maxPixelSize: CGFloat = 420, aggressive: Bool = false) {
        let fling = ScrollBudget.isFlinging
        // Fast fling: starve the network so decode/download don't hitch the main thread.
        // Settled: light ahead — Feed Media Plane uses `prefetchFeedURLs` for real bands.
        let cap: Int
        if fling {
            cap = 1
        } else {
            cap = aggressive ? 6 : 4
        }
        let unique = Array(Set(urls.map(\.absoluteString))).prefix(cap).compactMap(URL.init(string:))
        let priority: TaskPriority = fling ? .background : .utility
        for url in unique {
            if imageIfCached(for: url, maxPixelSize: maxPixelSize) != nil { continue }
            Task.detached(priority: priority) {
                _ = await ImageCache.shared.image(for: url, maxPixelSize: maxPixelSize)
            }
        }
    }

    /// Feed Media Plane decode-ahead — **no tiny 2-URL cap**.
    /// Dedupes, skips memory hits, fires up to `maxCount` downloads at `priority`.
    func prefetchFeedURLs(
        _ urls: [URL],
        maxPixelSize: CGFloat,
        maxCount: Int = 32,
        priority: TaskPriority = .utility
    ) {
        guard !urls.isEmpty, maxCount > 0 else { return }
        var seen = Set<String>()
        var batch: [URL] = []
        batch.reserveCapacity(min(urls.count, maxCount))
        for url in urls {
            let id = Self.stableCacheIdentity(for: url)
            guard seen.insert(id).inserted else { continue }
            if imageIfCached(for: url, maxPixelSize: maxPixelSize) != nil { continue }
            batch.append(url)
            if batch.count >= maxCount { break }
        }
        for url in batch {
            Task.detached(priority: priority) {
                _ = await ImageCache.shared.image(for: url, maxPixelSize: maxPixelSize)
            }
        }
    }

    func prefetchPostThumbnails(_ posts: [CountryPost], maxPixelSize: CGFloat = 420, aggressive: Bool = false) {
        var missingFrame0IDs: [String] = []
        let urls = posts.compactMap { post -> URL? in
            if let u = MediaURLResolver.hubsListPosterURL(for: post),
               MediaURLResolver.isUsablePosterURL(u) {
                return u
            }
            // Expired / missing thumb — must mint Frame 0 or shelves stay black forever.
            missingFrame0IDs.append(post.id)
            return nil
        }
        prefetch(urls, maxPixelSize: maxPixelSize, aggressive: aggressive)
        // Skip Frame0 here — Feed/Sparks strip callers were stampeding /v1/poster
        // while Bunny film loaded. Hubs shelves use prefetchHubsListThumbnails.
        _ = missingFrame0IDs
    }

    /// Hubs For you / shelves — every visible card needs a poster. Balanced-light Feed caps
    /// (prefetch 4) left most hub rows black; this path warms a denser settled band + Frame0.
    func prefetchHubsListThumbnails(
        _ posts: [CountryPost],
        maxPixelSize: CGFloat = YouTubeMediaLayout.hubsListThumbMaxPixel
    ) {
        guard !posts.isEmpty else { return }
        var missingFrame0IDs: [String] = []
        let urls = posts.compactMap { post -> URL? in
            if let u = MediaURLResolver.hubsListPosterURL(for: post),
               MediaURLResolver.isUsablePosterURL(u) {
                return u
            }
            missingFrame0IDs.append(post.id)
            return nil
        }
        let fling = ScrollBudget.isFlinging
        // Cap is independent of how many poster URLs already resolve — when every
        // row needs Frame0, urls.count==0 used to zero the cap and leave black tiles.
        // Ultra-light: visible lead only (butterWarm already prefixes a tiny band).
        let cap = fling ? 1 : 4
        let unique = Array(Set(urls.map(\.absoluteString))).prefix(min(cap, max(urls.count, 0)))
            .compactMap(URL.init(string:))
        let priority: TaskPriority = fling ? .background : .utility
        for url in unique {
            if imageIfCached(for: url, maxPixelSize: maxPixelSize) != nil { continue }
            Task.detached(priority: priority) {
                _ = await ImageCache.shared.image(for: url, maxPixelSize: maxPixelSize)
            }
        }
        let frame0Source = missingFrame0IDs.isEmpty
            ? posts.map(\.id)
            : missingFrame0IDs
        let frame0IDs = Array(frame0Source.prefix(cap))
        if !frame0IDs.isEmpty {
            Task {
                await Frame0PosterResolver.shared.prefetch(postIDs: frame0IDs, allowDuringFeedFilm: true)
            }
        }
    }

    /// Hubs For you: prefetch a sliding window around `index` (behind + ahead).
    /// Settled-only callers pass a Feed-sized window; mid-fling stays tiny.
    func prefetchHubsWindow(
        posts: [CountryPost],
        around index: Int,
        behind: Int = 1,
        ahead: Int = 3,
        maxPixelSize: CGFloat = YouTubeMediaLayout.hubsListThumbMaxPixel
    ) {
        guard !posts.isEmpty else { return }
        let fling = ScrollBudget.isFlinging
        let useBehind = fling ? min(behind, 0) : min(behind, 1)
        let useAhead = fling ? min(ahead, 1) : min(ahead, 3)
        let lo = max(0, index - useBehind)
        let hi = min(posts.count, index + useAhead + 1)
        guard lo < hi else { return }
        // Dense hubs thumb path — Feed prefetchPostThumbnails caps left most cards black.
        prefetchHubsListThumbnails(
            Array(posts[lo..<hi]),
            maxPixelSize: maxPixelSize
        )
    }

    /// Prefetch an entire hub_slug shelf (category chip) for instant filter switches.
    func prefetchHubSlug(
        _ slug: String,
        from posts: [CountryPost],
        limit: Int = 16,
        maxPixelSize: CGFloat = YouTubeMediaLayout.hubsListThumbMaxPixel
    ) {
        let needle = slug.lowercased()
        let matched = posts.filter { post in
            let s = (post.hubSlug ?? post.externalRefID ?? "").lowercased()
            return s == needle || s.hasPrefix(needle + "_")
        }
        prefetchPostThumbnails(Array(matched.prefix(limit)), maxPixelSize: maxPixelSize, aggressive: true)
    }

    /// Feed cold-start warm: avatars + **real** media URLs so first scroll hits memory.
    /// Photos warm at ≥540 (matches FeedPinchZoomPhoto). No Frame0 mint — Instagram
    /// readiness is the actual image/video bytes, not extracted stills.
    func prefetchFeedMedia(
        _ posts: [CountryPost],
        maxPixelSize: CGFloat = 360,
        mintFrame0IfMissing: Bool = false
    ) {
        // Avatars first — every feed card has one; media is secondary for text-heavy demos.
        // Must match AvatarView feed maxPixelSize (size 36 → max(72, 72) = 72) or cache misses.
        let avatarMax: CGFloat = 72
        // Photos stay 540 for display cache hits; gallery lead 2 (was 4) — kill decode storms.
        let photoMax: CGFloat = max(540, maxPixelSize)
        var missingFrame0IDs: [String] = []
        var photoURLs: [URL] = []
        var posterURLs: [URL] = []
        for post in posts {
            let isPhoto = !post.hasVideo && post.feedImageURL != nil
            if isPhoto {
                let gallery = post.feedImageURLs.filter { MediaURLResolver.isUsablePosterURL($0) }
                if !gallery.isEmpty {
                    // Full gallery for the requested band — Plane owns window size.
                    photoURLs.append(contentsOf: gallery)
                    continue
                }
            }
            // Only API/CDN-provided stills (thumb_url / embedded posters) — never invent Frame0.
            let candidates = [
                post.feedImageURL,
                post.thumbURL.flatMap(URL.init(string:)),
                post.posterImageURL,
                MediaURLResolver.hubsListPosterURL(for: post),
            ]
            var hit = false
            for candidate in candidates {
                guard let url = candidate, MediaURLResolver.isUsablePosterURL(url) else { continue }
                posterURLs.append(url)
                hit = true
                break
            }
            if !hit, mintFrame0IfMissing, post.hasVideo {
                missingFrame0IDs.append(post.id)
            }
        }
        let avatarURLs = posts.compactMap { post -> URL? in
            guard let raw = post.author?.avatarURL else { return nil }
            if let normalized = MediaService.normalizedAvatarURL(raw), let url = URL(string: normalized) {
                return url
            }
            return URL(string: raw)
        }
        prefetchFeedURLs(avatarURLs, maxPixelSize: avatarMax, maxCount: 32, priority: .utility)
        prefetchFeedURLs(photoURLs, maxPixelSize: photoMax, maxCount: 48, priority: .userInitiated)
        prefetchFeedURLs(posterURLs, maxPixelSize: max(maxPixelSize, 420), maxCount: 24, priority: .utility)
        if mintFrame0IfMissing, !missingFrame0IDs.isEmpty {
            Task {
                await Frame0PosterResolver.shared.prefetch(postIDs: missingFrame0IDs, allowDuringFeedFilm: true)
            }
        }
    }

    func image(for url: URL, maxPixelSize: CGFloat) async -> UIImage? {
        // Never fetch banned pub-*.r2.dev (CF 1010) — callers should fall through to Frame0.
        if MediaURLResolver.isBlockedR2PublicURL(url) { return nil }
        // Unresolved `r2:bucket/key` refs are not http — skip (API should have signed these).
        if url.scheme?.lowercased() == "r2" { return nil }
        if !MediaURLResolver.isUsablePosterURL(url), MediaURLResolver.looksLikeR2HostedURL(url) {
            return nil
        }

        if let hit = imageIfCached(for: url, maxPixelSize: maxPixelSize) {
            return hit
        }

        // Fetch the live signed URL; cache under a signature-stable identity so re-presigns hit.
        let fetchURL = Self.cacheableURL(from: url)
        let identity = Self.stableCacheIdentity(for: url)
        let key = cacheKey(forIdentity: identity, maxPixelSize: maxPixelSize)
        let want = Int(maxPixelSize)

        // Disk: exact key, then only larger-or-equal buckets (never serve a soft 420 as 1080).
        if let diskImage = await loadFromDiskAsync(key: key) {
            memoryCache.setObject(diskImage, forKey: key as NSString, cost: estimateCost(diskImage))
            return diskImage
        }
        for size in Self.sizeBuckets where Int(size) >= want && Int(size) != want {
            let altKey = cacheKey(forIdentity: identity, maxPixelSize: size)
            if let diskImage = await loadFromDiskAsync(key: altKey) {
                memoryCache.setObject(diskImage, forKey: key as NSString, cost: estimateCost(diskImage))
                return diskImage
            }
        }

        if let existing = await inflight.task(for: key) {
            return await existing.value
        }

        let cache = self
        let task = Task.detached(priority: .userInitiated) { () -> UIImage? in
            await cache.downloadGate.acquire()
            defer {
                Task { await cache.downloadGate.release() }
            }
            // Primary URL, then Archive services/img fallback when nested thumbs fail/timeout.
            let candidates = Self.fetchCandidates(for: fetchURL)
            for candidate in candidates {
                do {
                    let (data, response) = try await Self.fetchData(from: candidate, session: cache.session)
                    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                        continue
                    }
                    guard let image = Self.downsample(data: data, maxPixelSize: maxPixelSize) else {
                        continue
                    }
                    // Store under stable identity so the next signed URL for the same object hits.
                    cache.memoryCache.setObject(image, forKey: key as NSString, cost: data.count)
                    cache.saveToDiskAsync(image: image, key: key)
                    return image
                } catch {
                    continue
                }
            }
            return nil
        }

        await inflight.set(task, for: key)
        let image = await task.value
        await inflight.set(nil, for: key)
        return image
    }

    /// Primary + Archive services/img fallback (when handed a slow `.thumbs` download URL).
    private static func fetchCandidates(for url: URL) -> [URL] {
        var list: [URL] = [url]
        let raw = url.absoluteString
        if raw.contains("archive.org"),
           !raw.contains("/services/img/"),
           let id = MediaURLResolver.archiveItemIdentifier(from: raw),
           let alt = URL(string: "https://archive.org/services/img/\(id)"),
           alt != url {
            list.insert(alt, at: 0) // prefer services/img first
        }
        return list
    }

    private func estimateCost(_ image: UIImage) -> Int {
        let w = Int(image.size.width * image.scale)
        let h = Int(image.size.height * image.scale)
        return max(1, w * h * 4)
    }

    private func cacheKey(forIdentity identity: String, maxPixelSize: CGFloat) -> String {
        "\(identity)|\(Int(maxPixelSize))"
    }

    /// Public identity for FeedImageScheduler keep-sets / decode notifications.
    static func stableIdentityPublic(for url: URL) -> String {
        stableCacheIdentity(for: url)
    }

    /// Host+path without Amz/signature query — re-presigned Masquerade/R2 URLs must share one cache entry.
    private static func stableCacheIdentity(for url: URL) -> String {
        let base = cacheableURL(from: url)
        if MediaURLResolver.isPresignedObjectURL(base) || MediaURLResolver.looksLikeR2HostedURL(base),
           var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) {
            comps.query = nil
            comps.fragment = nil
            if let stable = comps.url?.absoluteString, !stable.isEmpty {
                return stable
            }
        }
        return base.absoluteString
    }

    private func diskFileURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return diskDirectory.appendingPathComponent("\(hex).jpg")
    }

    private func loadFromDiskAsync(key: String) async -> UIImage? {
        let path = diskFileURL(for: key)
        return await withCheckedContinuation { cont in
            ioQueue.async {
                guard let data = try? Data(contentsOf: path),
                      let image = UIImage(data: data)
                else {
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: image)
            }
        }
    }

    private func saveToDiskAsync(image: UIImage, key: String) {
        let path = diskFileURL(for: key)
        ioQueue.async {
            guard let data = image.jpegData(compressionQuality: 0.82) else { return }
            try? data.write(to: path, options: .atomic)
        }
    }

    private static func cacheableURL(from url: URL) -> URL {
        if SupabaseStorageAccess.isPostsBucketURL(url),
           let publicURL = SupabaseStorageAccess.publicURL(from: url) {
            return publicURL
        }
        if url.absoluteString.contains("/object/authenticated/avatars/"),
           let publicURL = url.absoluteString
            .replacingOccurrences(of: "/object/authenticated/avatars/", with: "/object/public/avatars/")
            .addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
            .flatMap(URL.init(string:)) {
            return publicURL
        }
        return url
    }

    private static func fetchData(from url: URL, session: URLSession) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataElseLoad
        // Archive.org often rate-limits anonymous clients without a UA.
        request.setValue(
            "MatteryaHubs/1.0 (iOS; +https://matterya.com)",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")

        if SupabaseStorageAccess.isPostsBucketURL(url) {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return (data, response)
            }
            if let fallback = MediaURLResolver.playbackFallbackConfiguration(for: url) {
                var fallbackRequest = URLRequest(url: fallback.url)
                fallbackRequest.cachePolicy = .returnCacheDataElseLoad
                return try await session.data(for: fallbackRequest)
            }
            return (data, response)
        }

        let host = url.host?.lowercased() ?? ""

        // Thumbnails / posters: NEVER run Archive video CDN resolution (Range GET + redirect
        // storms). That path was starving For you thumbs and janking scroll under the player.
        if MediaURLResolver.isImageURL(url)
            || host.contains("dicebear.com")
            || host.contains("gravatar.com")
            || host.contains("googleusercontent.com")
            || host.contains("cloudflare")
            || host.contains("r2.cloudflarestorage.com") {
            return try await session.data(for: request)
        }

        // Archive image hosts without extension (rare) — still fetch directly.
        if host.contains("archive.org"), !MediaURLResolver.isVideoURL(url) {
            // Prefer services/img when handed a /download/ page-ish URL.
            if let id = MediaURLResolver.archiveItemIdentifier(from: url.absoluteString),
               let imgURL = URL(string: "https://archive.org/services/img/\(id)"),
               imgURL != url {
                var imgReq = request
                imgReq.url = imgURL
                if let (data, response) = try? await session.data(for: imgReq),
                   let http = response as? HTTPURLResponse,
                   (200...299).contains(http.statusCode) {
                    return (data, response)
                }
            }
            return try await session.data(for: request)
        }

        // Remaining (signed video posters etc.): optional auth headers only — no Archive CDN.
        let configuration = await MediaURLResolver.playbackConfiguration(for: url)
        // If playback config rewrote to a video CDN, still try original for image bytes.
        if MediaURLResolver.isImageURL(configuration.url) || configuration.url == url {
            request = URLRequest(url: configuration.url)
            request.cachePolicy = .returnCacheDataElseLoad
            request.setValue(
                "MatteryaHubs/1.0 (iOS; +https://matterya.com)",
                forHTTPHeaderField: "User-Agent"
            )
            if let headers = configuration.headers {
                for (headerKey, value) in headers {
                    request.setValue(value, forHTTPHeaderField: headerKey)
                }
            }
        }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode),
           let fallback = MediaURLResolver.playbackFallbackConfiguration(for: configuration.url) {
            var fallbackRequest = URLRequest(url: fallback.url)
            fallbackRequest.cachePolicy = .returnCacheDataElseLoad
            return try await session.data(for: fallbackRequest)
        }
        return (data, response)
    }

    private static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// Async-safe map of in-flight loads (replaces NSLock for Swift 6).
private actor InflightTable {
    private var tasks: [String: Task<UIImage?, Never>] = [:]

    func task(for key: String) -> Task<UIImage?, Never>? {
        tasks[key]
    }

    func set(_ task: Task<UIImage?, Never>?, for key: String) {
        if let task {
            tasks[key] = task
        } else {
            tasks.removeValue(forKey: key)
        }
    }
}

/// Caps concurrent network image downloads so cold-scroll doesn't flood MainActor updates.
private actor DownloadGate {
    private let maxConcurrent: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func acquire() async {
        if active < maxConcurrent {
            active += 1
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            waiters.append(cont)
        }
        // Continuation resumes when a slot opens; claim it.
        active += 1
    }

    func release() {
        active = max(0, active - 1)
        guard !waiters.isEmpty else { return }
        let next = waiters.removeFirst()
        next.resume()
    }
}

struct CachedAsyncImage: View {
    let url: URL?
    var maxPixelSize: CGFloat = 720
    var contentMode: ContentMode = .fill
    var placeholder: AnyView?
    /// Skip fling debounce — Masquerade space images must paint immediately.
    var urgent: Bool = false
    /// Called when the URL is blocked or the download/decode returns nil — parents can try the next poster.
    var onLoadFailed: ((URL) -> Void)? = nil
    /// Pixel size of the decoded bitmap (for aspect-matched feed frames — no letterbox).
    var onImageSize: ((CGSize) -> Void)? = nil
    @State private var image: UIImage?
    @State private var loadedURL: String?
    @State private var reportedSizeKey: String?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    // Must claim the full proposed box — without this, .fill/.fit can
                    // sit at intrinsic size and leave Theme.canvasMuted letterbox gaps.
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .clipped()
            } else if let placeholder {
                placeholder
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            } else {
                Theme.canvasMuted
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            }
        }
        .onAppear {
            ScrollBudget.noteCellAppear()
            // Memory only — never hit disk/network synchronously during scroll.
            guard let url else { return }
            if image != nil, loadedURL == url.absoluteString {
                reportSizeIfNeeded(image)
                return
            }
            if let cached = ImageCache.shared.imageIfCached(for: url, maxPixelSize: maxPixelSize) {
                image = cached
                loadedURL = url.absoluteString
                reportSizeIfNeeded(cached)
            }
        }
        .onChange(of: image) { _, newImage in
            reportSizeIfNeeded(newImage)
        }
        .task(id: taskID) {
            guard let url else {
                image = nil
                loadedURL = nil
                return
            }
            // Dead pub-*.r2.dev / expired R2 embeds / unresolved r2: keys — skip fetch.
            if url.scheme?.lowercased() == "r2"
                || MediaURLResolver.isBlockedR2PublicURL(url)
                || (!MediaURLResolver.isUsablePosterURL(url) && MediaURLResolver.looksLikeR2HostedURL(url)) {
                image = nil
                loadedURL = nil
                onLoadFailed?(url)
                return
            }
            // Keep prior frame while a new URL loads (reduces flash on recycle).
            if loadedURL != url.absoluteString {
                if let cached = ImageCache.shared.imageIfCached(for: url, maxPixelSize: maxPixelSize) {
                    image = cached
                    loadedURL = url.absoluteString
                    return
                }
            } else if image != nil {
                return
            }
            if !urgent {
                // Non-feed (Hubs strips etc.): brief settle so fling doesn't start downloads.
                // Feed Media Plane always passes urgent=true — paint as soon as bytes exist.
                let delayNs: UInt64 = ScrollBudget.isFlinging ? 80_000_000 : 16_000_000
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled else { return }
            }
            if let cached = ImageCache.shared.imageIfCached(for: url, maxPixelSize: maxPixelSize) {
                image = cached
                loadedURL = url.absoluteString
                reportSizeIfNeeded(cached)
                return
            }
            let loaded = await ImageCache.shared.image(for: url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return }
            if let loaded {
                // Soft reveal — looks intentional vs hard pop on empty void.
                if image == nil {
                    withAnimation(.easeOut(duration: 0.14)) {
                        image = loaded
                        loadedURL = url.absoluteString
                    }
                } else {
                    image = loaded
                    loadedURL = url.absoluteString
                }
                reportSizeIfNeeded(loaded)
            } else {
                onLoadFailed?(url)
            }
        }
    }

    private var taskID: String {
        guard let url else { return "nil" }
        // Signature-stable id so a re-presign does not cancel an in-flight paint.
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if MediaURLResolver.isPresignedObjectURL(url) {
            comps?.query = nil
            comps?.fragment = nil
        }
        let id = comps?.url?.absoluteString ?? url.absoluteString
        return "\(id)|\(Int(maxPixelSize))|\(urgent ? "u" : "n")"
    }

    private func reportSizeIfNeeded(_ img: UIImage?) {
        guard let img, let onImageSize else { return }
        let key = "\(loadedURL ?? "")|\(Int(img.size.width))x\(Int(img.size.height))"
        guard reportedSizeKey != key else { return }
        reportedSizeKey = key
        let px = CGSize(
            width: img.size.width * img.scale,
            height: img.size.height * img.scale
        )
        guard px.width > 1, px.height > 1 else { return }
        onImageSize(px)
    }
}

/// Locks Home feed scrolling while a photo is pinched (Instagram-style).
@MainActor
@Observable
final class FeedPhotoZoomGate {
    static let shared = FeedPhotoZoomGate()
    private(set) var isZooming = false
    private var depth = 0

    func begin() {
        depth += 1
        isZooming = true
    }

    func end() {
        depth = max(0, depth - 1)
        if depth == 0 { isZooming = false }
    }
}

/// Pinch-zoom any media (video player, custom chrome). Same UIKit 2-finger path as photos.
/// Content keeps hit-testing so player controls still receive taps.
struct FeedPinchZoomContainer<Content: View>: View {
    var maxScale: CGFloat = 4
    var onZoomingChanged: ((Bool) -> Void)? = nil
    @ViewBuilder var content: () -> Content

    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var announcedZooming = false

    private var isZooming: Bool { scale > 1.01 || announcedZooming }

    var body: some View {
        Color.clear
            .overlay {
                content()
                    .scaleEffect(scale)
                    .offset(offset)
            }
            .overlay {
                if isZooming {
                    Color.black.opacity(min(0.45, Double(max(scale, 1.15) - 1) * 0.28))
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                FeedPhotoPinchOverlay(
                    onBegan: { setZooming(true) },
                    onChanged: { next, pan in
                        let clamped = min(max(next, 1), maxScale)
                        setZooming(true)
                        scale = clamped
                        offset = pan
                    },
                    onEnded: {
                        withAnimation(.interpolatingSpring(stiffness: 260, damping: 28)) {
                            scale = 1
                            offset = .zero
                        } completion: {
                            setZooming(false)
                        }
                    }
                )
                // Must stay false — a hit-testing overlay ate pause/timeline taps.
                .allowsHitTesting(false)
            }
            .clipped()
            .contentShape(Rectangle())
            .onDisappear {
                if announcedZooming {
                    announcedZooming = false
                    onZoomingChanged?(false)
                    FeedPhotoZoomGate.shared.end()
                }
                scale = 1
                offset = .zero
            }
    }

    private func setZooming(_ zooming: Bool) {
        guard zooming != announcedZooming else { return }
        announcedZooming = zooming
        onZoomingChanged?(zooming)
        if zooming {
            FeedPhotoZoomGate.shared.begin()
        } else {
            FeedPhotoZoomGate.shared.end()
        }
    }
}

/// Feed photo: UIKit pinch (ScrollView swallows SwiftUI MagnificationGesture).
/// Zooms under the fingers; release springs back to 1×.
struct FeedPinchZoomPhoto: View {
    let url: URL
    /// Feed-width memes: 540 keeps scroll light; pinch still looks sharp on phone widths.
    var maxPixelSize: CGFloat = 540
    /// Prefer `.fill` inside an aspect-matched parent — `.fit` letterboxes (ugly margins).
    var contentMode: ContentMode = .fill
    var placeholder: AnyView = AnyView(Theme.canvasMuted)
    /// Masquerade spaces: paint immediately (no fling debounce).
    var urgent: Bool = false
    var onZoomingChanged: ((Bool) -> Void)? = nil
    var onTap: (() -> Void)? = nil
    var onImageSize: ((CGSize) -> Void)? = nil

    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var announcedZooming = false

    private var isZooming: Bool { scale > 1.01 || announcedZooming }

    var body: some View {
        // Overlay layout: photo paints into the parent’s exact box. A ZStack + Color
        // background was showing Matterya paper letterbox when the bitmap lagged layout.
        Color.clear
            .overlay {
                CachedAsyncImage(
                    url: url,
                    maxPixelSize: maxPixelSize,
                    contentMode: contentMode,
                    placeholder: placeholder,
                    urgent: urgent,
                    onImageSize: onImageSize
                )
                .scaleEffect(scale)
                .offset(offset)
                .allowsHitTesting(false)
            }
            .overlay {
                if isZooming {
                    Color.black.opacity(min(0.55, Double(max(scale, 1.15) - 1) * 0.35))
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                // Recognizers attach to the overlay parent — this view must not steal
                // 1-finger scroll or taps (photos + Masquerade video chrome).
                FeedPhotoPinchOverlay(
                    onBegan: {
                        setZooming(true)
                    },
                    onChanged: { next, pan in
                        let clamped = min(max(next, 1), 4)
                        setZooming(true)
                        scale = clamped
                        offset = pan
                    },
                    onEnded: {
                        withAnimation(.interpolatingSpring(stiffness: 260, damping: 28)) {
                            scale = 1
                            offset = .zero
                        } completion: {
                            setZooming(false)
                        }
                    }
                )
                .allowsHitTesting(false)
            }
            .clipped()
            .contentShape(Rectangle())
            // Tap lives in SwiftUI so 1-finger scroll is never owned by the UIKit overlay.
            .onTapGesture {
                guard !isZooming else { return }
                onTap?()
            }
            .onDisappear {
                if announcedZooming {
                    announcedZooming = false
                    onZoomingChanged?(false)
                    FeedPhotoZoomGate.shared.end()
                }
                scale = 1
                offset = .zero
            }
    }

    private func setZooming(_ zooming: Bool) {
        guard zooming != announcedZooming else { return }
        announcedZooming = zooming
        onZoomingChanged?(zooming)
        if zooming {
            FeedPhotoZoomGate.shared.begin()
        } else {
            FeedPhotoZoomGate.shared.end()
        }
    }
}

/// UIPinchGestureRecognizer host — two-finger pinch only; 1-finger scroll passes through.
private struct FeedPhotoPinchOverlay: UIViewRepresentable {
    var onBegan: () -> Void
    var onChanged: (_ scale: CGFloat, _ pan: CGSize) -> Void
    var onEnded: () -> Void

    func makeUIView(context: Context) -> FeedPhotoPinchView {
        let view = FeedPhotoPinchView()
        // Interaction stays off — recognizers live on the overlay parent so
        // video timeline / pause / mute keep receiving single-finger taps.
        view.isUserInteractionEnabled = false
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .clear
        view.isOpaque = false
        view.onBegan = onBegan
        view.onChanged = onChanged
        view.onEnded = onEnded
        return view
    }

    func updateUIView(_ uiView: FeedPhotoPinchView, context: Context) {
        uiView.onBegan = onBegan
        uiView.onChanged = onChanged
        uiView.onEnded = onEnded
    }
}

private final class FeedPhotoPinchView: UIView, UIGestureRecognizerDelegate {
    var onBegan: (() -> Void)?
    var onChanged: ((CGFloat, CGSize) -> Void)?
    var onEnded: (() -> Void)?

    private var pinch: UIPinchGestureRecognizer!
    private var pan: UIPanGestureRecognizer!
    private var baseScale: CGFloat = 1
    private var liveScale: CGFloat = 1
    private var panTranslation: CGSize = .zero
    private var pinchActive = false
    /// Host that owns the recognizers — ancestor of both film + chrome so 1-finger
    /// taps reach player controls while 2-finger pinch still fires.
    private weak var gestureHost: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Do NOT sit in the hit-test path — that stole timeline / pause taps when
        // FeedPinchZoomContainer wrapped MatteryaHubPlayerView. Recognizers attach
        // to the SwiftUI overlay parent (ancestor of the player) instead.
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = false
        isOpaque = false

        pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        pinch.cancelsTouchesInView = true
        pinch.delaysTouchesBegan = false
        pinch.delaysTouchesEnded = false

        pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        attachRecognizers(to: superview)
    }

    override func removeFromSuperview() {
        attachRecognizers(to: nil)
        super.removeFromSuperview()
    }

    private func attachRecognizers(to host: UIView?) {
        if let old = gestureHost {
            old.removeGestureRecognizer(pinch)
            old.removeGestureRecognizer(pan)
        }
        gestureHost = host
        guard let host else { return }
        if pinch.view !== host { host.addGestureRecognizer(pinch) }
        if pan.view !== host { host.addGestureRecognizer(pan) }
    }

    /// Never claim hits — player chrome / scroll must receive 1-finger touches.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    @objc private func handlePinch(_ gr: UIPinchGestureRecognizer) {
        switch gr.state {
        case .began:
            pinchActive = true
            baseScale = max(liveScale, 1)
            panTranslation = .zero
            // Lock feed scroll immediately — before scale exceeds 1×.
            onBegan?()
            liveScale = min(max(baseScale * gr.scale, 1), 4)
            onChanged?(liveScale, panTranslation)
        case .changed:
            liveScale = min(max(baseScale * gr.scale, 1), 4)
            onChanged?(liveScale, panTranslation)
        case .ended, .cancelled, .failed:
            pinchActive = false
            liveScale = 1
            baseScale = 1
            panTranslation = .zero
            onEnded?()
        default:
            break
        }
    }

    @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
        guard pinchActive || liveScale > 1.05 else { return }
        let t = gr.translation(in: gr.view)
        panTranslation = CGSize(width: t.x, height: t.y)
        onChanged?(max(liveScale, 1.05), panTranslation)
        if gr.state == .ended || gr.state == .cancelled {
            panTranslation = .zero
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        if gestureRecognizer === pinch && other === pan { return true }
        if gestureRecognizer === pan && other === pinch { return true }
        // Until a real pinch starts, let the feed UIScrollView pan run freely.
        // Blocking it made image cards feel frozen while Sparks/Hubs stayed smooth.
        if !pinchActive, other is UIPanGestureRecognizer, other !== pan {
            return true
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        // Never make the feed scroll wait on our pinch/pan.
        false
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === pinch {
            return gestureRecognizer.numberOfTouches >= 2
        }
        if gestureRecognizer === pan {
            return pinchActive || liveScale > 1.05
        }
        return true
    }
}

/// Tracks rapid cell churn so we can treat a fling differently from a settled scroll.
enum ScrollBudget: Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastAppear = Date.distantPast
    nonisolated(unsafe) private static var burst = 0
    nonisolated(unsafe) private static var flingUntil = Date.distantPast
    /// True after settle was posted for the current fling window (avoid spam).
    nonisolated(unsafe) private static var settleArmed = false

    /// Call from feed/hubs row or image `onAppear`.
    nonisolated static func noteCellAppear() {
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        if now.timeIntervalSince(lastAppear) < 0.07 {
            burst += 1
        } else {
            burst = max(0, burst - 1)
        }
        lastAppear = now
        // 3+ cells in quick succession ≈ finger fling / deceleration.
        if burst >= 3 {
            flingUntil = now.addingTimeInterval(0.45)
            settleArmed = true
        }
    }

    /// Sparks / UIScrollView: mark fling from **velocity** so warm/prefetch stay light.
    /// Finger-down browsing (dragging with near-zero velocity) must NOT count as fling —
    /// that kept `isFlinging` true forever under the finger and blocked Feed autoplay election
    /// (device: scroll for minutes, pool grows, zero videos play).
    nonisolated static func noteScrollActivity(velocityY: CGFloat = 0, dragging: Bool = false) {
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        // pts/ms from FeedScrollWarmBridge (`velocityY / 1000`); Sparks may pass similar scale.
        if abs(velocityY) > 0.35 {
            // Hold through deceleration only — settle handlers call `noteSettled()` to clear.
            flingUntil = now.addingTimeInterval(0.55)
            burst = max(burst, 3)
            settleArmed = true
        } else if dragging, abs(velocityY) <= 0.35 {
            // Slow / paused drag: clear fling so the visible card can elect and play.
            flingUntil = .distantPast
        }
    }

    /// Call from Sparks DidEndDecelerating / DidEndDragging(no decelerate) before refill warm.
    /// Without this, `burst >= 3` kept `isFlinging` true forever after the first swipe
    /// (Sparks never decays burst via noteCellAppear) → every next clip cold-started.
    nonisolated static func noteSettled() {
        lock.lock()
        flingUntil = .distantPast
        burst = 0
        settleArmed = false
        lock.unlock()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .scrollBudgetDidSettle, object: nil)
        }
    }

    /// Feed→Sparks open: clear fling so expand/top-up can mutate the pager immediately.
    /// Without this, a mid-scroll Feed tap left `isFlinging` true and Sparks stayed on 1 reel.
    nonisolated static func forceSettleForSparksOpen() {
        noteSettled()
    }

    nonisolated static var isFlinging: Bool {
        lock.lock()
        let now = Date()
        let flinging = now < flingUntil
        // Feed has no DidEndDecelerating — when the fling window expires, fire settle
        // once so AV/photo windows refill like Sparks.
        var shouldPostSettle = false
        if !flinging, settleArmed {
            settleArmed = false
            burst = 0
            shouldPostSettle = true
        }
        lock.unlock()
        if shouldPostSettle {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .scrollBudgetDidSettle, object: nil)
            }
        }
        return flinging
    }
}
