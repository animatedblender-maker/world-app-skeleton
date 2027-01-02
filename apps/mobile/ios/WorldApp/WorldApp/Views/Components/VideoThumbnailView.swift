import AVFoundation
import Combine
import CryptoKit
import SwiftUI
import UIKit

struct VideoThumbnailView: View {
    let post: CountryPost
    var maxPixelSize: CGFloat = 480
    var contentMode: ContentMode = .fill
    /// Center play circle — default off (clean thumbs in feed / hubs / search).
    var showsPlayIcon = false
    var playIconSize: CGFloat = 36
    var extractFrameIfNeeded = true
    var placeholder: AnyView = AnyView(Color.clear)

    @State private var frameImage: UIImage?
    /// Live Frame 0 from /v1/poster — refreshes cells after dead r2.dev thumbs are rejected.
    @State private var liveFrame0URL: URL?
    /// URLs that 403/failed decode — skip so LongForm YouTube / Frame0 can win.
    @State private var failedPosterKeys: Set<String> = []

    var body: some View {
        ZStack {
            // Black under video thumbs — cream/canvas flash reads as white tiles on Sparks strip.
            if post.hasVideo {
                Theme.videoVoid
            }

            if let frameImage {
                Image(uiImage: frameImage)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            } else if let posterURL = resolvedPosterURL {
                CachedAsyncImage(
                    url: posterURL,
                    maxPixelSize: maxPixelSize,
                    contentMode: contentMode,
                    placeholder: post.hasVideo ? AnyView(Theme.videoVoid) : placeholder,
                    onLoadFailed: { failed in
                        failedPosterKeys.insert(failed.absoluteString)
                        // API often returns frame0_512.webp that 404 on Bunny — forget + extract.
                        if MediaURLResolver.looksLikeFrame0Poster(failed) {
                            Frame0PosterCache.forgetBroken(post.id)
                            liveFrame0URL = nil
                        }
                        Task { @MainActor in
                            await extractStripStillIfNeeded(force: true)
                        }
                    }
                )
            } else if let videoURL = post.playableVideoURL ?? MediaURLResolver.videoURL(for: post) {
                // No remote still — extract a real mid-clip frame (t=0 is often black).
                FrameZeroFallbackPoster(
                    postID: post.id,
                    videoURL: videoURL,
                    fillsFrame: contentMode == .fill,
                    allowClientExtract: extractFrameIfNeeded,
                    seedPosterURL: nil
                )
            } else if post.hasVideo {
                Theme.canvasDeep
                    .overlay {
                        Image(systemName: "film")
                            .font(.title3)
                            .foregroundStyle(Theme.inkMuted.opacity(0.55))
                    }
            } else {
                placeholder
            }

            // Intentionally no center play circle by default.
            if showsPlayIcon, post.hasVideo {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: playIconSize))
                    .foregroundStyle(.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            }
        }
        .task(id: thumbnailTaskID) {
            // Race extract with Frame0 — awaiting Frame0 first left Sparks For you
            // black for seconds while media.matterya.com frame0_512.webp 404'd.
            async let frame0Work: Void = ensureFrame0Poster()
            let skipRemote = Frame0PosterCache.isKnownMiss(post.id)
                || resolvedPosterURL.map { MediaURLResolver.looksLikeFrame0Poster($0) && Frame0PosterCache.isKnownMiss(post.id) } == true
            if extractFrameIfNeeded, frameImage == nil {
                if skipRemote || resolvedPosterURL == nil {
                    await extractStripStillIfNeeded(force: true)
                } else {
                    // Start extract soon even while remote tries — first paint wins.
                    async let extractWork: Void = extractStripStillIfNeeded(force: false)
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    if frameImage == nil, liveFrame0URL == nil {
                        await extractStripStillIfNeeded(force: true)
                    }
                    await extractWork
                }
            }
            await frame0Work
        }
        // Frame0PosterCache is not Observable — batch prefetch must poke visible cells.
        .onReceive(
            NotificationCenter.default.publisher(for: .frame0PostersDidUpdate)
                .receive(on: DispatchQueue.main)
        ) { note in
            let ids = note.userInfo?["postIDs"] as? [String]
            if ScrollBudget.isFlinging {
                // Don't drop forever — Hubs list never AV-extracts, so a missed
                // Frame0 notify left cards blank until another batch.
                Task { @MainActor in
                    for _ in 0..<5 {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        if !ScrollBudget.isFlinging { break }
                    }
                    guard !ScrollBudget.isFlinging else { return }
                    applyFrame0CacheIfNeeded(postIDs: ids)
                }
                return
            }
            applyFrame0CacheIfNeeded(postIDs: ids)
        }
    }

    /// Prefer usable Frame 0, then Sparks/API thumbs, then LongForm YouTube.
    /// Dead/expired R2 must not block YouTube hqdefault or every Hubs tile stays black.
    private var resolvedPosterURL: URL? {
        let yt = MediaURLResolver.r2LongformYouTubePosterURL(for: post)
        let candidates: [URL?] = [
            liveFrame0URL,
            Frame0PosterCache.url(for: post.id),
            // Sparks For you strip: API / CDN posters must win before black void.
            MediaURLResolver.posterURL(for: post),
            post.thumbURL.flatMap { MediaURLResolver.resolve($0) },
            // Paint LongForm immediately — Frame0 can upgrade when the batch lands.
            yt,
            MediaURLResolver.hubsListPosterURL(for: post),
            post.posterImageURL,
            post.feedImageURL,
        ]
        for candidate in candidates {
            guard let url = candidate, MediaURLResolver.isUsablePosterURL(url) else { continue }
            if failedPosterKeys.contains(url.absoluteString) { continue }
            return url
        }
        return nil
    }

    private var thumbnailTaskID: String {
        [
            post.id,
            liveFrame0URL?.absoluteString ?? "",
            extractFrameIfNeeded ? "1" : "0",
        ].joined(separator: "|")
    }

    @MainActor
    private func applyFrame0CacheIfNeeded(postIDs: [String]?) {
        if let liveFrame0URL, MediaURLResolver.isUsablePosterURL(liveFrame0URL) { return }
        if let postIDs, !postIDs.isEmpty, !postIDs.contains(post.id) { return }
        if let cached = Frame0PosterCache.url(for: post.id),
           MediaURLResolver.isUsablePosterURL(cached) {
            liveFrame0URL = cached
        }
    }

    @MainActor
    private func ensureFrame0Poster() async {
        if let cached = liveFrame0URL ?? Frame0PosterCache.url(for: post.id),
           MediaURLResolver.isUsablePosterURL(cached),
           !Frame0PosterCache.isKnownMiss(post.id) {
            liveFrame0URL = cached
            return
        }
        // Missing frame0_*.webp is common — do not re-GET after a known miss.
        if Frame0PosterCache.isKnownMiss(post.id) {
            return
        }
        // Sparks For you strip: skip single /v1/poster GET (often returns 404 CDN URLs).
        // Batch prefetch + parallel AV extract own the fast path.
        if extractFrameIfNeeded {
            return
        }
        // Skip Frame0 fetch when a non-R2 usable poster already paints (e.g. IA services/img).
        if let existing = MediaURLResolver.hubsListPosterURL(for: post),
           MediaURLResolver.isUsablePosterURL(existing),
           !MediaURLResolver.hasMatteryaR2VideoKey(post) {
            return
        }
        if let signed = await Frame0PosterResolver.shared.posterURL(postID: post.id),
           MediaURLResolver.isUsablePosterURL(signed) {
            liveFrame0URL = signed
            return
        }
        // Batch may have landed while the single GET failed/timed out.
        if let cached = Frame0PosterCache.url(for: post.id),
           MediaURLResolver.isUsablePosterURL(cached) {
            liveFrame0URL = cached
        }
    }

    /// Extract a visible still from the MP4 when remote Frame0 404s (Sparks For you strip).
    @MainActor
    private func extractStripStillIfNeeded(force: Bool) async {
        guard extractFrameIfNeeded else { return }
        if frameImage != nil { return }
        if !force, resolvedPosterURL != nil, !Frame0PosterCache.isKnownMiss(post.id) { return }
        guard let videoURL = post.playableVideoURL ?? MediaURLResolver.videoURL(for: post) else {
            return
        }
        // Prefer a near-head frame for strip speed (moov-before-mdat) — mid-clip seeks are slower.
        if let image = await VideoFrameCache.shared.image(
            for: post.id,
            videoURL: videoURL,
            atFirstFrame: true
        ) {
            frameImage = image
        } else if let image = await VideoFrameCache.shared.image(
            for: post.id,
            videoURL: videoURL,
            atFirstFrame: false
        ) {
            frameImage = image
        }
    }
}

extension VideoFrameCache {
    /// Kick Sparks For you strip stills in parallel (disk/memory first, then extract).
    @MainActor
    func warmSparksStripStills(posts: [CountryPost], limit: Int = 12) {
        let band = Array(posts.prefix(limit))
        for post in band {
            guard let url = post.playableVideoURL ?? MediaURLResolver.videoURL(for: post) else {
                continue
            }
            let id = post.id
            Task(priority: .userInitiated) {
                _ = await image(for: id, videoURL: url, atFirstFrame: true)
            }
        }
    }
}

/// Sparks-style Frame 0 hold when `thumb_url` is missing (feed / hubs / hub shares).
struct FrameZeroFallbackPoster: View {
    let postID: String
    let videoURL: URL
    var fillsFrame: Bool = true
    /// When false (default), only fetch signed `frame0_*.webp` — never download the full
    /// video for AV extract. Full-video extract storms R2 and freezes Sparks/feed.
    var allowClientExtract: Bool = false
    /// Skip network if the post already has a usable remote poster URL.
    var seedPosterURL: URL? = nil

    @State private var frameImage: UIImage?
    @State private var remotePosterURL: URL?

    var body: some View {
        ZStack {
            // Video underlay must stay black — canvasDeep cream read as "white Hubs that never load".
            Theme.videoVoid
            if let frameImage {
                Image(uiImage: frameImage)
                    .resizable()
                    .aspectRatio(contentMode: fillsFrame ? .fill : .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            } else if let url = remotePosterURL ?? seedPosterURL ?? Frame0PosterCache.url(for: postID),
                      !Frame0PosterCache.isKnownMiss(postID) {
                CachedAsyncImage(
                    url: url,
                    maxPixelSize: 720,
                    contentMode: fillsFrame ? .fill : .fit,
                    placeholder: AnyView(Theme.videoVoid),
                    onLoadFailed: { _ in
                        Frame0PosterCache.forgetBroken(postID)
                        remotePosterURL = nil
                        Task { @MainActor in
                            await extractVisibleStill()
                        }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
        }
        .onAppear {
            if remotePosterURL == nil,
               !Frame0PosterCache.isKnownMiss(postID),
               let cached = seedPosterURL ?? Frame0PosterCache.url(for: postID),
               MediaURLResolver.isUsablePosterURL(cached) {
                remotePosterURL = cached
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .frame0PostersDidUpdate)
                .receive(on: DispatchQueue.main)
        ) { note in
            let ids = note.userInfo?["postIDs"] as? [String]
            if ScrollBudget.isFlinging {
                Task { @MainActor in
                    for _ in 0..<5 {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        if !ScrollBudget.isFlinging { break }
                    }
                    guard !ScrollBudget.isFlinging else { return }
                    applyFrame0Notify(postIDs: ids)
                }
                return
            }
            applyFrame0Notify(postIDs: ids)
        }
        .task(id: "\(postID)|\(videoURL.absoluteString)|\(allowClientExtract)") {
            if !Frame0PosterCache.isKnownMiss(postID),
               let seed = seedPosterURL ?? Frame0PosterCache.url(for: postID),
               MediaURLResolver.isUsablePosterURL(seed) {
                remotePosterURL = seed
                // Keep going — if this URL 404s, onLoadFailed extracts a real still.
            } else if let signed = await Frame0PosterResolver.shared.posterURL(postID: postID),
                      MediaURLResolver.isUsablePosterURL(signed),
                      !Frame0PosterCache.isKnownMiss(postID) {
                remotePosterURL = signed
            }
            guard allowClientExtract else { return }
            // If remote is missing/missed, extract now (don't wait forever on black).
            if remotePosterURL == nil || Frame0PosterCache.isKnownMiss(postID) {
                await extractVisibleStill()
            }
        }
    }

    @MainActor
    private func extractVisibleStill() async {
        if frameImage != nil { return }
        for _ in 0..<8 {
            if !ScrollBudget.isFlinging { break }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        guard !ScrollBudget.isFlinging else { return }
        // Mid-clip — avoids black t=0 posters on Sparks For you.
        frameImage = await VideoFrameCache.shared.image(
            for: postID,
            videoURL: videoURL,
            atFirstFrame: false
        )
    }

    @MainActor
    private func applyFrame0Notify(postIDs: [String]?) {
        if frameImage != nil { return }
        if Frame0PosterCache.isKnownMiss(postID) { return }
        if let remotePosterURL, MediaURLResolver.isUsablePosterURL(remotePosterURL) { return }
        if let postIDs, !postIDs.isEmpty, !postIDs.contains(postID) { return }
        if let cached = Frame0PosterCache.url(for: postID),
           MediaURLResolver.isUsablePosterURL(cached) {
            remotePosterURL = cached
        }
    }
}

@MainActor
final class VideoFrameCache {
    static let shared = VideoFrameCache()

    private var memory: [String: UIImage] = [:]
    private var memoryOrder: [String] = []
    private let memoryLimit = 40
    /// In-flight extractors — waiters join instead of returning nil (nil = black poster).
    private var inflight: [String: Task<UIImage?, Never>] = [:]
    private var activeCount = 0
    /// Sparks For you strip needs parallel stills — 1 left the rail black for seconds.
    private let maxConcurrent = 4
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    private let directoryURL: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("VideoFrameCache", isDirectory: true)
    }()

    private init() {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    private func remember(_ image: UIImage, key: String) {
        if memory[key] == nil {
            memoryOrder.append(key)
        }
        memory[key] = image
        while memoryOrder.count > memoryLimit {
            let evict = memoryOrder.removeFirst()
            memory.removeValue(forKey: evict)
        }
    }

    func image(for postID: String, videoURL: URL, atFirstFrame: Bool = false) async -> UIImage? {
        let key = cacheKey(postID: postID, videoURL: videoURL, atFirstFrame: atFirstFrame)
        if let cached = memory[key] { return cached }
        if let disk = loadFromDisk(key: key) {
            remember(disk, key: key)
            return disk
        }

        if let existing = inflight[key] {
            return await existing.value
        }

        await acquireSlot()
        if let cached = memory[key] {
            releaseSlot()
            return cached
        }
        if let existing = inflight[key] {
            releaseSlot()
            return await existing.value
        }

        let task = Task<UIImage?, Never> { @MainActor in
            defer {
                inflight[key] = nil
                releaseSlot()
            }
            let playback = await MediaURLResolver.playbackConfiguration(for: videoURL)
            let playURL = playback.url
            let headers = playback.headers
            // Stable "random" mid-clip time per post — avoids black first frames / title cards.
            // Masquerade feed posters pass atFirstFrame=true (literal t≈0).
            let sampleSeed = postID.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0x7fffffff }
            let preferFirstFrame = atFirstFrame

            // Never block MainActor with AVAssetImageGenerator (Hubs freeze root cause).
            let image: UIImage? = await Task.detached(priority: .utility) {
                let asset: AVURLAsset
                if let headers {
                    asset = AVURLAsset(
                        url: playURL,
                        options: ["AVURLAssetHTTPHeaderFieldsKey": headers]
                    )
                } else {
                    asset = AVURLAsset(url: playURL)
                }
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 480, height: 480)

                if preferFirstFrame {
                    // Literal first displayed frame — Masquerade outside thumbnail.
                    generator.requestedTimeToleranceBefore = .zero
                    generator.requestedTimeToleranceAfter = CMTime(seconds: 0.15, preferredTimescale: 600)
                    if let cgImage = try? generator.copyCGImage(at: .zero, actualTime: nil) {
                        return UIImage(cgImage: cgImage)
                    }
                    // Tiny nudge if t=0 is an empty keyframe.
                    let nudge = CMTime(seconds: 0.04, preferredTimescale: 600)
                    if let cgImage = try? generator.copyCGImage(at: nudge, actualTime: nil) {
                        return UIImage(cgImage: cgImage)
                    }
                    return nil
                }

                let duration = (try? await asset.load(.duration)) ?? .zero
                let seconds = CMTimeGetSeconds(duration)
                let targetSeconds: Double
                if seconds.isFinite, seconds > 2 {
                    // Pick ~15–55% into the clip (deterministic per post id).
                    let frac = 0.15 + (Double(sampleSeed % 400) / 1000.0)
                    targetSeconds = min(max(seconds * frac, 0.5), max(seconds - 0.25, 0.5))
                } else if seconds.isFinite, seconds > 0.4 {
                    targetSeconds = min(seconds * 0.35, seconds - 0.05)
                } else {
                    targetSeconds = 1.0
                }
                let time = CMTime(seconds: targetSeconds, preferredTimescale: 600)
                generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)
                if let cgImage = try? generator.copyCGImage(at: time, actualTime: nil) {
                    return UIImage(cgImage: cgImage)
                }
                // Fall back to t≈0 when mid-clip extract fails (short/corrupt packs).
                if let cgImage = try? generator.copyCGImage(at: .zero, actualTime: nil) {
                    return UIImage(cgImage: cgImage)
                }
                return nil
            }.value

            guard let image else { return nil }
            remember(image, key: key)
            saveToDisk(image: image, key: key)
            return image
        }
        inflight[key] = task
        return await task.value
    }

    private func acquireSlot() async {
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            gateWaiters.append(cont)
        }
        activeCount += 1
    }

    private func releaseSlot() {
        activeCount = max(0, activeCount - 1)
        if !gateWaiters.isEmpty {
            let next = gateWaiters.removeFirst()
            next.resume()
        }
    }

    private func cacheKey(postID: String, videoURL: URL, atFirstFrame: Bool = false) -> String {
        let raw = "\(postID)|\(videoURL.absoluteString)|\(atFirstFrame ? "f0" : "mid")"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func diskURL(for key: String) -> URL {
        directoryURL.appendingPathComponent("\(key).jpg")
    }

    private func loadFromDisk(key: String) -> UIImage? {
        guard let data = try? Data(contentsOf: diskURL(for: key)) else { return nil }
        return UIImage(data: data)
    }

    private func saveToDisk(image: UIImage, key: String) {
        guard let data = image.jpegData(compressionQuality: 0.82) else { return }
        try? data.write(to: diskURL(for: key), options: .atomic)
    }
}