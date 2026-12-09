import Foundation

extension Notification.Name {
    /// Bunny-only: media key hard-missed (404). userInfo: `postID` (String?), `key` (String).
    static let bunnyHotPathUnavailable = Notification.Name("matterya.bunnyHotPath.unavailable")
}

/// Was: Range-prefetch moov before AVPlayer. Disabled — on cellular those LocalDataTasks
/// raced AVPlayer for the same Bunny QUIC pipes, hit -1001, and left every adopt `ready=false`.
/// AVPlayer alone owns the tip CDN connection now.
enum BunnyEdgePrefetch {
    static func prefetch(urls: [URL], limit: Int = 12, bytes: Int = 393_216) {
        _ = urls
        _ = limit
        _ = bytes
        // no-op
    }

    static func cancelAll() {
        // no-op (session removed)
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
    /// One probe at a time — parallel probes stole Bunny QUIC from tip AV (-1001).
    private let maxInflightProbes = 1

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

    func isKnownOK(url: URL) -> Bool {
        let key = MediaURLResolver.playbackAssetIdentity(for: url)
        guard !key.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return okKeys.contains(key)
    }

    /// LongForm must be probe-OK before AV warm (many Bunny 404s). ShortForm/country always OK to warm.
    func shouldDeferWarm(url: URL) -> Bool {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return false }
        guard MediaURLResolver.isLongFormPlaybackURL(url) else { return false }
        if isMissing(url: url) { return true }
        return !isKnownOK(url: url)
    }

    /// Drop known-missing video posts (bunny-only). Non-video / unprobed stay.
    func filterFeedPosts(_ posts: [CountryPost]) -> [CountryPost] {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return posts }
        return posts.filter { !shouldHideFromFeed($0) }
    }

    /// LongForm-only Range probe (bytes=0-0). Never probe ShortForm — that raced tip AV.
    func probeFeedVideos(_ posts: [CountryPost], limit: Int = 2) {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return }
        var queued: [(String?, URL)] = []
        for post in posts {
            guard let raw = MediaURLResolver.videoURL(for: post, applyHotPathGate: false) else { continue }
            let play = MediaURLResolver.bunnyCDNURL(rewriting: raw) ?? raw
            guard MediaURLResolver.looksLikeBunnyCDNURL(play) else { continue }
            guard MediaURLResolver.isLongFormPlaybackURL(play) else { continue }
            let key = MediaURLResolver.playbackAssetIdentity(for: play)
            lock.lock()
            let skip = key.isEmpty || okKeys.contains(key) || missingKeys.contains(key) || inflightKeys.contains(key)
            lock.unlock()
            if skip { continue }
            queued.append((post.id, play))
            if queued.count >= limit { break }
        }
        for (postID, url) in queued {
            Task.detached(priority: .utility) {
                await self.probe(url: url, postID: postID)
            }
        }
    }

    /// Single LongForm URL probe (warm defer path).
    func probeURL(_ url: URL, postID: String?) {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return }
        guard MediaURLResolver.isLongFormPlaybackURL(url) else { return }
        Task.detached(priority: .utility) {
            await self.probe(url: url, postID: postID)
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
        // Fail fast — 404s must not hold a Bunny pipe for 4–6s under the finger.
        req.timeoutInterval = 2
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
