import Foundation
import os

/// Thread-safe mirror of Frame0 signed URLs so SwiftUI / ImageCache / MediaURLResolver
/// can paint first frames after `Frame0PosterResolver.prefetch` from any isolation.
/// (Lives in this file so Xcode target membership matches — do not split out.)
enum Frame0PosterCache: Sendable {
    private static let state = OSAllocatedUnfairLock(initialState: [String: URL]())
    /// Known missing frame0 keys — skip GET storms from VideoThumbnailView / Hubs rails.
    private static let misses = OSAllocatedUnfairLock(initialState: Set<String>())

    nonisolated static func url(for postID: String) -> URL? {
        let key = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        return state.withLock { $0[key] }
    }

    nonisolated static func isKnownMiss(_ postID: String) -> Bool {
        let key = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        return misses.withLock { $0.contains(key) }
    }

    nonisolated static func rememberMiss(_ postID: String) {
        let key = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        misses.withLock { set in
            set.insert(key)
            if set.count > 8000, let first = set.first {
                set.remove(first)
            }
        }
    }

    /// Drop a cached URL that 404'd / failed decode (Sparks For you strip was painting black).
    nonisolated static func forgetBroken(_ postID: String) {
        let key = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        state.withLock { $0.removeValue(forKey: key) }
        rememberMiss(key)
    }

    nonisolated static func store(_ postID: String, _ url: URL) {
        let key = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        misses.withLock { $0.remove(key) }
        state.withLock { map in
            map[key] = url
            if map.count > 4000, let first = map.keys.first {
                map.removeValue(forKey: first)
            }
        }
    }

    nonisolated static func storeBatch(_ posters: [String: URL]) {
        guard !posters.isEmpty else { return }
        misses.withLock { set in
            for id in posters.keys {
                set.remove(id.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        state.withLock { map in
            for (id, url) in posters {
                let key = id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { continue }
                map[key] = url
            }
            while map.count > 4000, let first = map.keys.first {
                map.removeValue(forKey: first)
            }
        }
    }
}

/// Instant Frame 0 posters from the R2 pack path (server signs `…/frame0_512.webp`).
/// Prefer this over AVAssetImageGenerator — no client decode wait.
actor Frame0PosterResolver {
    static let shared = Frame0PosterResolver()

    private struct CacheEntry {
        /// Nil = known miss (`poster_unavailable` / 404). Do not re-hit the API until TTL.
        let url: URL?
        let cachedAt: Date
        var isNegative: Bool { url == nil }
    }

    private var cache: [String: CacheEntry] = [:]
    private var inflight: [String: Task<URL?, Never>] = [:]
    private let cacheTTL: TimeInterval = 6 * 3600
    /// Missing frame0 webp is common for image packs / incomplete extracts — keep quiet.
    private let negativeTTL: TimeInterval = 45 * 60
    /// Cap parallel single-poster GETs — 1 so /v1/playback + feed own the radio on cell.
    private var activeFetches = 0
    private let maxConcurrentFetches = 1
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []
    /// Coalesce overlapping prefetch windows (Feed + Hubs + Sparks open-path).
    private var batchInFlight = false
    private var pendingBatchIDs: Set<String> = []
    private var consecutiveBatchFailures = 0
    private var batchCircuitOpenUntil: Date = .distantPast
    /// Longer cooldown after -1001 so poster storms cannot starve film under the finger.
    private let batchCircuitCooldown: TimeInterval = 60
    /// Debounce UI notifies — awaiting MainActor per chunk froze scroll (dual-mounted Feed+Hubs).
    private var pendingNotifyIDs: Set<String> = []
    private var notifyFlushTask: Task<Void, Never>?
    /// Soft-timeout negative TTL — stop retry storms while api.matterya.com is cold.
    private let softFailTTL: TimeInterval = 90
    /// Miss logs are silent by default — missing frame0 is normal for image packs.
    private var negativeLogBudget = 0

    private func entryStillFresh(_ entry: CacheEntry) -> Bool {
        let ttl = entry.isNegative ? negativeTTL : cacheTTL
        return Date().timeIntervalSince(entry.cachedAt) < ttl
    }

    private func rememberNegative(_ postID: String, ttl: TimeInterval? = nil) {
        cache[postID] = CacheEntry(url: nil, cachedAt: Date())
        // Soft TTL: overwrite cachedAt so entryStillFresh uses negativeTTL; for short soft fails
        // we still store nil URL — callers treat as miss until natural expiry.
        if let ttl, ttl < negativeTTL {
            // Store with an artificial older timestamp so it expires after `ttl`.
            cache[postID] = CacheEntry(
                url: nil,
                cachedAt: Date().addingTimeInterval(-(negativeTTL - ttl))
            )
        }
        Frame0PosterCache.rememberMiss(postID)
        if cache.count > 6000, let first = cache.keys.first {
            cache.removeValue(forKey: first)
        }
    }

    private func rememberPositive(_ postID: String, _ url: URL) {
        cache[postID] = CacheEntry(url: url, cachedAt: Date())
        if cache.count > 6000, let first = cache.keys.first {
            cache.removeValue(forKey: first)
        }
        Frame0PosterCache.store(postID, url)
    }

    /// Signed Frame 0 URL for a post (derived from media_path / r2_key on the server).
    func posterURL(postID: String, fallback: URL? = nil) async -> URL? {
        let key = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return fallback }

        if let hit = cache[key], entryStillFresh(hit) {
            return hit.url ?? fallback
        }
        // Process-wide miss set — VideoThumbnailView must not re-GET after batch soft-miss.
        if Frame0PosterCache.isKnownMiss(key) {
            rememberNegative(key)
            return fallback
        }
        // Batch circuit open → defer singles without poisoning. Prefetch with
        // `allowDuringFeedFilm` can still fill Frame0PosterCache after the cooldown.
        // Do not permanently defer singles while Feed film is unlocked — that left
        // Hubs/Continue/strip miss recovery black forever (batch never re-hit the id).
        if Date() < batchCircuitOpenUntil {
            return fallback
        }
        if let existing = inflight[key] {
            return await existing.value ?? fallback
        }

        await acquireFetchSlot()
        if let hit = cache[key], entryStillFresh(hit) {
            releaseFetchSlot()
            return hit.url ?? fallback
        }
        if Frame0PosterCache.isKnownMiss(key) {
            rememberNegative(key)
            releaseFetchSlot()
            return fallback
        }
        if let existing = inflight[key] {
            releaseFetchSlot()
            return await existing.value ?? fallback
        }

        let task = Task { () -> URL? in
            await self.fetchAndCache(postID: key, fallback: fallback)
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        // Back on the actor after the child task — sync release (no nested await).
        releaseFetchSlot()
        return result
    }

    private func acquireFetchSlot() async {
        if activeFetches < maxConcurrentFetches {
            activeFetches += 1
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            fetchWaiters.append(cont)
        }
        activeFetches += 1
    }

    private func releaseFetchSlot() {
        activeFetches = max(0, activeFetches - 1)
        if !fetchWaiters.isEmpty {
            fetchWaiters.removeFirst().resume()
        }
    }

    /// Warm a Sparks/Hubs window — one round-trip for many posts.
    /// Single-flight + circuit: overlapping Feed/Hubs/Sparks calls merge into one batch.
    /// - Parameter allowDuringFeedFilm: Home Sparks-for-you strip (tiny band). Default
    ///   false yields to Bunny under the finger; strip must pass true or tiles stay black
    ///   after autoplay unlock (FeedView only warms thumbs post-unlock).
    func prefetch(postIDs: [String], allowDuringFeedFilm: Bool = false) async {
        let now = Date()
        if now < batchCircuitOpenUntil { return }
        // Yield while Feed autoplay is live — unless strip/rail explicitly opts in.
        if !allowDuringFeedFilm {
            let feedFilmPriority = await MainActor.run { FeedVideoFocus.shared.autoplayUnlocked }
            if feedFilmPriority { return }
        }

        let ids = Set(
            postIDs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        guard !ids.isEmpty else { return }

        let missing = ids.filter { id in
            guard let hit = cache[id] else { return true }
            return !entryStillFresh(hit)
        }
        guard !missing.isEmpty else { return }

        pendingBatchIDs.formUnion(missing)
        if batchInFlight { return }
        batchInFlight = true

        // Chunk so a large Feed/Sparks/Hubs window does not one-shot the API.
        let chunkSize = 24
        while !pendingBatchIDs.isEmpty {
            if Date() < batchCircuitOpenUntil {
                pendingBatchIDs.removeAll()
                break
            }
            let snapshot = Array(pendingBatchIDs).prefix(chunkSize)
            pendingBatchIDs.subtract(snapshot)
            let chunk = Array(snapshot)
            guard !chunk.isEmpty else { break }
            do {
                let posters = try await fetchBatch(postIDs: chunk)
                consecutiveBatchFailures = 0
                let stamped = Date()
                var mirroredMutable: [String: URL] = [:]
                for (id, urlString) in posters {
                    guard let url = URL(string: urlString), url.scheme != nil else { continue }
                    // Never cache banned pub-*.r2.dev posters (CF 1010).
                    if MediaURLResolver.isBlockedR2PublicURL(url) { continue }
                    cache[id] = CacheEntry(url: url, cachedAt: stamped)
                    mirroredMutable[id] = url
                }
                // Batch soft-skips missing frame0 — remember negatives so cells stop GET-storming.
                for id in chunk where mirroredMutable[id] == nil {
                    rememberNegative(id)
                }
                if cache.count > 6000, let first = cache.keys.first {
                    cache.removeValue(forKey: first)
                }
                let mirrored = mirroredMutable
                if !mirrored.isEmpty {
                    Frame0PosterCache.storeBatch(mirrored)
                    let urls = Array(mirrored.values)
                    // Light CDN warm — never await main; dual-mounted lists already fight for radio.
                    ImageCache.shared.prefetch(urls, maxPixelSize: 320)
                    scheduleUINotify(ids: Array(mirrored.keys))
                }
            } catch {
                consecutiveBatchFailures += 1
                // Open after first timeout on cell — poster must yield to film + feed.
                if consecutiveBatchFailures >= 1 {
                    batchCircuitOpenUntil = Date().addingTimeInterval(batchCircuitCooldown)
                    consecutiveBatchFailures = 0
                    pendingBatchIDs.removeAll()
                    #if DEBUG
                    print("[Frame0Poster] batch circuit open \(Int(batchCircuitCooldown))s")
                    #endif
                }
                #if DEBUG
                print("[Frame0Poster] batch failed: \(error.localizedDescription)")
                #endif
                break
            }
        }

        batchInFlight = false
        // IDs queued while the last chunk ran — drain without dropping.
        if !pendingBatchIDs.isEmpty, Date() >= batchCircuitOpenUntil {
            let leftover = Array(pendingBatchIDs)
            pendingBatchIDs.removeAll()
            await prefetch(postIDs: leftover, allowDuringFeedFilm: allowDuringFeedFilm)
        }
    }

    func invalidate(postID: String) {
        let key = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        cache.removeValue(forKey: key)
        inflight[key]?.cancel()
        inflight[key] = nil
    }

    private func fetchAndCache(postID: String, fallback: URL?) async -> URL? {
        do {
            let url = try await fetchOne(postID: postID)
            // Same reject as batch — never mirror dead pub-*.r2.dev into UI cache.
            if MediaURLResolver.isBlockedR2PublicURL(url) {
                rememberNegative(postID)
                return fallback
            }
            rememberPositive(postID, url)
            scheduleUINotify(ids: [postID])
            return url
        } catch is PosterResolveError {
            rememberNegative(postID)
            return fallback
        } catch {
            let urlError = error as? URLError
            let ns = error as NSError
            let code = urlError?.code
            let isTimeout = code == .timedOut
                || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut)
            // -1011 badServerResponse / any 4xx-shaped miss: permanent-ish negative.
            if code == .badServerResponse || code == .cannotParseResponse {
                rememberNegative(postID)
                return fallback
            }
            // Timeouts under cold API — brief negative so Hubs rails don't stampede.
            if isTimeout {
                rememberNegative(postID, ttl: softFailTTL)
                return fallback
            }
            return fallback
        }
    }

    /// Fire-and-forget main post, coalesced — never `await MainActor.run` (that stalled the actor behind SwiftUI).
    private func scheduleUINotify(ids: [String]) {
        guard !ids.isEmpty else { return }
        pendingNotifyIDs.formUnion(ids)
        guard notifyFlushTask == nil else { return }
        notifyFlushTask = Task {
            // Short coalesce — do not wait forever on fling (Hubs cards stayed black).
            try? await Task.sleep(nanoseconds: 80_000_000)
            var waits = 0
            while ScrollBudget.isFlinging, waits < 4 {
                try? await Task.sleep(nanoseconds: 80_000_000)
                waits += 1
            }
            let flushIDs = Array(pendingNotifyIDs)
            pendingNotifyIDs.removeAll()
            notifyFlushTask = nil
            guard !flushIDs.isEmpty else { return }
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .frame0PostersDidUpdate,
                    object: nil,
                    userInfo: ["postIDs": flushIDs]
                )
            }
        }
    }

    private enum PosterResolveError: Error {
        case unavailable
        case badURL
        case parse

        var logLabel: String {
            switch self {
            case .unavailable: return "poster_unavailable"
            case .badURL: return "bad_url"
            case .parse: return "parse"
            }
        }
    }

    private func fetchOne(postID: String) async throws -> URL {
        let base = AppConfig.apiBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let endpoint = URL(string: "\(base)/v1/poster/\(postID)") else {
            throw PosterResolveError.badURL
        }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "GET"
        // Short — must not pin radio while focus film loads (/v1/playback stampede era).
        req.timeoutInterval = 1.8
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = await cachedBearerToken() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw PosterResolveError.unavailable
        }
        // Soft-miss: any 4xx (live still returns 404 JSON poster_unavailable).
        if (400..<500).contains(http.statusCode) {
            throw PosterResolveError.unavailable
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PosterResolveError.unavailable
        }
        struct REST: Decodable {
            let ok: Bool?
            let url: String?
            let error: String?
        }
        // Non-JSON / empty → treat as miss, never surface NSURLError -1011 to the log.
        guard let body = try? JSONDecoder().decode(REST.self, from: data) else {
            throw PosterResolveError.unavailable
        }
        if body.ok == false || body.error == "poster_unavailable" || body.url == nil {
            throw PosterResolveError.unavailable
        }
        guard let urlString = body.url, let url = URL(string: urlString), url.scheme != nil else {
            throw PosterResolveError.parse
        }
        return url
    }

    private func fetchBatch(postIDs: [String]) async throws -> [String: String] {
        let base = AppConfig.apiBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let endpoint = URL(string: "\(base)/v1/poster/batch") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        // Match Surface cold-start headroom; parallel open-path used to trip 10s.
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = await cachedBearerToken() {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: ["postIds": postIDs])
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        struct REST: Decodable {
            let ok: Bool?
            let posters: [String: String]?
        }
        let body = try JSONDecoder().decode(REST.self, from: data)
        return body.posters ?? [:]
    }

    /// One MainActor hop per burst — dozens of `await MainActor.run` for token froze UI.
    private var bearerCache: (token: String, at: Date)?
    private func cachedBearerToken() async -> String? {
        if let hit = bearerCache, Date().timeIntervalSince(hit.at) < 30 {
            return hit.token
        }
        let token = await MainActor.run { AuthService.shared.accessToken() }
        if let token {
            bearerCache = (token, Date())
        }
        return token
    }
}
