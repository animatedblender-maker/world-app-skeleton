import Foundation

extension Notification.Name {
    /// Bunny-only: media key hard-missed (404). userInfo: `postID` (String?), `key` (String).
    static let bunnyHotPathUnavailable = Notification.Name("matterya.bunnyHotPath.unavailable")
}

/// Fire Range GETs so Bunny edge caches moov + first GOPs before AVPlayer connects.
/// AVPlayer does not share URLCache — this warms the CDN edge (TTFB often halves on hit).
enum BunnyEdgePrefetch {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 10
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()
    private static let lock = NSLock()
    private static var inflight = Set<String>()

    /// Prefetch first ~384KB (faststart moov + early frames) for up to `limit` Bunny URLs.
    static func prefetch(urls: [URL], limit: Int = 12, bytes: Int = 393_216) {
        var queued: [URL] = []
        lock.lock()
        for url in urls {
            guard MediaURLResolver.looksLikeBunnyCDNURL(url) else { continue }
            let key = MediaURLResolver.playbackAssetIdentity(for: url)
            guard !key.isEmpty, inflight.insert(key).inserted else { continue }
            queued.append(url)
            if queued.count >= limit { break }
        }
        lock.unlock()
        for url in queued {
            let key = MediaURLResolver.playbackAssetIdentity(for: url)
            Task.detached(priority: .utility) {
                defer {
                    lock.lock()
                    inflight.remove(key)
                    lock.unlock()
                }
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.setValue("bytes=0-\(max(64_000, bytes) - 1)", forHTTPHeaderField: "Range")
                req.timeoutInterval = 6
                _ = try? await session.data(for: req)
            }
        }
    }
}

/// Bunny-only Feed gate: remember CDN misses so unsynced LongForm never sits white forever.
/// Probes ahead URLs with a cheap Range GET; known-missing video posts are skipped from Home Feed.
final class BunnyHotPathGate: @unchecked Sendable {
    static let shared = BunnyHotPathGate()

    private let lock = NSLock()
    private var missingKeys = Set<String>()
    private var missingPostIDs = Set<String>()
    private var okKeys = Set<String>()
    private var inflightKeys = Set<String>()
    private let maxInflightProbes = 3

    func isMissingKey(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return missingKeys.contains(key)
    }

    func isMissing(url: URL) -> Bool {
        isMissingKey(MediaURLResolver.playbackAssetIdentity(for: url))
    }

    func isMissing(postID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return missingPostIDs.contains(postID)
    }

    /// Hide from Home Feed when bunny-only and this video is a known CDN miss.
    func shouldHideFromFeed(_ post: CountryPost) -> Bool {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return false }
        if isMissing(postID: post.id) { return true }
        if let shared = post.sharedPostID, isMissing(postID: shared) { return true }
        guard let raw = MediaURLResolver.videoURL(for: post, applyHotPathGate: false) else {
            return false
        }
        let play = MediaURLResolver.bunnyCDNURL(rewriting: raw) ?? raw
        guard MediaURLResolver.looksLikeBunnyCDNURL(play) else { return false }
        return isMissing(url: play)
    }

    func markMissing(url: URL, postID: String?) {
        let key = MediaURLResolver.playbackAssetIdentity(for: url)
        var changed = false
        lock.lock()
        if !key.isEmpty, missingKeys.insert(key).inserted {
            okKeys.remove(key)
            changed = true
        }
        if let postID, !postID.isEmpty, missingPostIDs.insert(postID).inserted {
            changed = true
        }
        lock.unlock()
        guard changed else { return }
        #if DEBUG
        print("[BunnyGate] miss=\(key.prefix(48)) post=\(postID?.prefix(8) ?? "-")")
        #endif
        var info: [String: Any] = ["key": key]
        if let postID { info["postID"] = postID }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .bunnyHotPathUnavailable, object: nil, userInfo: info)
        }
    }

    func markOK(url: URL) {
        let key = MediaURLResolver.playbackAssetIdentity(for: url)
        guard !key.isEmpty else { return }
        lock.lock()
        missingKeys.remove(key)
        okKeys.insert(key)
        lock.unlock()
    }

    /// Drop known-missing video posts (bunny-only). Non-video / unprobed stay.
    func filterFeedPosts(_ posts: [CountryPost]) -> [CountryPost] {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return posts }
        return posts.filter { !shouldHideFromFeed($0) }
    }

    /// Cheap Range probe for LongForm (and other) Bunny URLs ahead of the finger.
    func probeFeedVideos(_ posts: [CountryPost], limit: Int = 8) {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return }
        var queued: [(String?, URL)] = []
        for post in posts {
            guard let raw = MediaURLResolver.videoURL(for: post, applyHotPathGate: false) else { continue }
            let play = MediaURLResolver.bunnyCDNURL(rewriting: raw) ?? raw
            guard MediaURLResolver.looksLikeBunnyCDNURL(play) else { continue }
            let key = MediaURLResolver.playbackAssetIdentity(for: play)
            lock.lock()
            let skip = key.isEmpty || okKeys.contains(key) || missingKeys.contains(key) || inflightKeys.contains(key)
            lock.unlock()
            if skip { continue }
            if MediaURLResolver.isLongFormPlaybackURL(play) || queued.count < 2 {
                queued.append((post.id, play))
            }
            if queued.count >= limit { break }
        }
        for (postID, url) in queued {
            Task.detached(priority: .utility) {
                await self.probe(url: url, postID: postID)
            }
        }
    }

    private func probe(url: URL, postID: String?) async {
        let key = MediaURLResolver.playbackAssetIdentity(for: url)
        guard !key.isEmpty else { return }
        lock.lock()
        if okKeys.contains(key) || missingKeys.contains(key) {
            lock.unlock()
            return
        }
        if inflightKeys.count >= maxInflightProbes || !inflightKeys.insert(key).inserted {
            lock.unlock()
            return
        }
        lock.unlock()
        defer {
            lock.lock()
            inflightKeys.remove(key)
            lock.unlock()
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        req.timeoutInterval = 4
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 || code == 403 {
                markMissing(url: url, postID: postID)
            } else if (200..<400).contains(code) {
                markOK(url: url)
            }
        } catch {
            // Transient network — do not mark missing.
        }
    }
}
