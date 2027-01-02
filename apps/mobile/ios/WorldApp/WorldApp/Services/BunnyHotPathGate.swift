import Foundation

extension Notification.Name {
    /// Bunny-only: media key hard-missed (404). userInfo: `postID` (String?), `key` (String).
    static let bunnyHotPathUnavailable = Notification.Name("matterya.bunnyHotPath.unavailable")
    /// Bunny-only: LongForm probe confirmed object on CDN. userInfo: `postID`, `key`.
    static let bunnyHotPathAvailable = Notification.Name("matterya.bunnyHotPath.available")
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
    /// Probed once (any outcome except hard 404) — stop forever-deferring Hubs warm.
    private var probedKeys = Set<String>()
    private var inflightKeys = Set<String>()
    /// Two probes — one was a backlog that left many Hubs unwarmed on Feed.
    private let maxInflightProbes = 2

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

    /// Hide from Home Feed when bunny-only and this video is not playable on Bunny.
    /// Photos/text stay. R2-only hosts and known 404s are removed.
    /// Unconfirmed LongForm stays visible with poster + warm — probe in parallel so
    /// Hubs cards enter-frame play immediately (drop only on hard miss).
    func shouldHideFromFeed(_ post: CountryPost) -> Bool {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return false }
        if isMissing(postID: post.id) { return true }
        if let shared = post.sharedPostID, isMissing(postID: shared) { return true }
        guard let raw = MediaURLResolver.videoURL(for: post, applyHotPathGate: false) else {
            return false
        }
        let play = MediaURLResolver.bunnyCDNURL(rewriting: raw) ?? raw
        // Not rewriteable onto Bunny CDN → drop (no R2 play path).
        if !MediaURLResolver.looksLikeBunnyCDNURL(play) { return true }
        if isMissing(url: play) { return true }
        // LongForm on Bunny host: show + warm now; probe confirms or drops.
        if MediaURLResolver.isLongFormPlaybackURL(play) {
            if !isKnownOK(url: play) {
                probeURL(play, postID: post.id)
            }
            return false
        }
        return false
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
        if let postID, !postID.isEmpty {
            Task { @MainActor in
                BunnyFilmEngine.shared.noteWarmDenied(postID: postID)
            }
        }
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
        probedKeys.insert(key)
        lock.unlock()
    }

    func isKnownOK(url: URL) -> Bool {
        let key = MediaURLResolver.playbackAssetIdentity(for: url)
        guard !key.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return okKeys.contains(key)
    }

    /// LongForm: never block tip/ahead warm — enter-frame must play immediately.
    /// Hard misses still skip via isMissing / isWarmBlocked.
    func shouldDeferWarm(url: URL) -> Bool {
        guard MediaURLResolver.bunnyOnlyNoR2Backup else { return false }
        guard MediaURLResolver.isLongFormPlaybackURL(url) else { return false }
        return isMissing(url: url)
    }

    /// Drop non-Bunny / miss / unconfirmed LongForm video posts. Photos stay.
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
            probedKeys.insert(key)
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
            // Only hard 404 empties the Feed. 403/401 on Range is often CDN auth/policy —
            // treating it as miss wiped Home (bunnyMissDrop 24→6) and killed endless scroll.
            if code == 404 {
                markMissing(url: url, postID: postID)
            } else if (200..<400).contains(code) || code == 416 || code == 403 || code == 401 {
                // Object exists (or CDN policy on Range) — let AV warm; do not defer forever.
                markOK(url: url)
                if let postID, !postID.isEmpty {
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(
                            name: .bunnyHotPathAvailable,
                            object: nil,
                            userInfo: ["postID": postID, "key": key]
                        )
                    }
                }
            }
            // Other codes: probedKeys set in defer — LongForm stays hidden until OK.
        } catch {
            // Transient network — do not mark missing; LongForm stays hidden until OK.
        }
    }
}
