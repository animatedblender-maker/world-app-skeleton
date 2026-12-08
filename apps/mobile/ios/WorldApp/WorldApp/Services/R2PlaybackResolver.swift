import Foundation

/// Priority for `/v1/playback` resolves.
/// - `focus`: elected Feed/Sparks card under the finger — always fetch, jump the queue.
/// - `opportunistic`: ahead-warm / background — only when idle or matching focus; never
///   stampede the API while the focus card needs radio.
enum R2PlaybackPriority: Sendable {
    case focus
    case opportunistic
}

/// Resolves a **currently playable** URL for R2 video posts **when needed**.
///
/// Call only when a Bunny URL failed / presign expired — not on every warm.
/// Hard concurrency cap + focus gate: cell cannot absorb N parallel `/v1/playback`
/// (device logs: dozens of -1001 while Feed stays black).
actor R2PlaybackResolver {
    static let shared = R2PlaybackResolver()

    private struct CacheEntry {
        let url: URL
        let mediaURLPayload: String?
        let cachedAt: Date
    }

    private var cache: [String: CacheEntry] = [:]
    private var inflight: [String: Task<URL?, Never>] = [:]
    private let cacheTTL: TimeInterval = 20 * 3600

    /// Max simultaneous REST resolves — focus + at most one neighbor.
    private let maxConcurrentFetches = 2
    private var activeFetches = 0
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []

    /// Bare CountryPost id currently elected for autoplay (`FeedVideoFocus` strips `home:`).
    /// When set, opportunistic resolves for other ids return immediately (no API).
    private var focusPostID: String?

    /// Update the focus winner. Cancels in-flight non-focus `/v1/playback` tasks so the
    /// elected card can use the radio without waiting behind a warm stampede.
    func noteFocusPostID(_ postID: String?) {
        let key = postID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
        focusPostID = key
        guard let key else { return }
        for (id, task) in inflight where id != key {
            task.cancel()
            inflight[id] = nil
        }
        #if DEBUG
        print("[R2Playback] focus=\(key.prefix(8)) cancelledNonFocus")
        #endif
    }

    /// Live play URL for a post. Prefer `fallback` path when API is slow/fails.
    /// - Parameter priority: `.focus` always hits REST (jump queue). `.opportunistic`
    ///   skips when another post is the Feed focus so warm rings cannot starve film.
    func playURL(
        postID: String,
        fallback: URL? = nil,
        priority: R2PlaybackPriority = .opportunistic
    ) async -> URL? {
        // Bunny-only hot path (Feed/Sparks/Hubs/Masquerade): never hit /v1/playback.
        // Callers rewrite R2→media.matterya.com via MediaURLResolver.bunnyCDNURL.
        if MediaURLResolver.bunnyOnlyNoR2Backup {
            if let fallback, let bunny = MediaURLResolver.bunnyCDNURL(rewriting: fallback) {
                return bunny
            }
            return fallback.flatMap { MediaURLResolver.looksLikeBunnyCDNURL($0) ? $0 : nil } ?? fallback
        }

        let key = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return fallback }

        if let hit = cache[key], Date().timeIntervalSince(hit.cachedAt) < cacheTTL {
            // Drop banned pub-*.r2.dev cache entries (CF 1010) so we re-fetch a signed URL.
            if MediaURLResolver.isBlockedR2PublicURL(hit.url) {
                cache.removeValue(forKey: key)
            } else {
                return hit.url
            }
        }

        // Opportunistic ahead-warm must never queue behind / compete with the focus card.
        if priority == .opportunistic, let focus = focusPostID, focus != key {
            return fallback
        }

        if let existing = inflight[key] {
            return await existing.value ?? fallback
        }

        let task = Task { () -> URL? in
            await self.fetchAndCache(postID: key, fallback: fallback, priority: priority)
        }
        inflight[key] = task
        let result = await task.value
        // Only clear if we still own this slot (focus cancel may have nil'd it).
        if inflight[key] == task {
            inflight[key] = nil
        }
        return result
    }

    private func acquireFetchSlot(priority: R2PlaybackPriority) async {
        // Focus may briefly exceed the cap so the finger card is never stuck behind neighbors.
        if priority == .focus {
            if activeFetches < maxConcurrentFetches + 1 {
                activeFetches += 1
                return
            }
        } else if activeFetches < maxConcurrentFetches {
            activeFetches += 1
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if priority == .focus {
                fetchWaiters.insert(cont, at: 0)
            } else {
                fetchWaiters.append(cont)
            }
        }
        activeFetches += 1
    }

    private func releaseFetchSlot() {
        activeFetches = max(0, activeFetches - 1)
        if !fetchWaiters.isEmpty {
            fetchWaiters.removeFirst().resume()
        }
    }

    private func fetchAndCache(
        postID: String,
        fallback: URL?,
        priority: R2PlaybackPriority
    ) async -> URL? {
        // Re-check after await gaps — focus may have moved off this id.
        if priority == .opportunistic, let focus = focusPostID, focus != postID {
            return fallback
        }
        if Task.isCancelled { return fallback }

        await acquireFetchSlot(priority: priority)
        defer { releaseFetchSlot() }

        if Task.isCancelled { return fallback }
        if priority == .opportunistic, let focus = focusPostID, focus != postID {
            return fallback
        }

        do {
            let media = try await fetchPlaybackMedia(postID: postID)
            if Task.isCancelled { return fallback }
            if let url = URL(string: media.url), url.scheme != nil,
               !MediaURLResolver.isBlockedR2PublicURL(url) {
                cache[postID] = CacheEntry(url: url, mediaURLPayload: media.media_url, cachedAt: Date())
                if cache.count > 4000, let first = cache.keys.first {
                    cache.removeValue(forKey: first)
                }
                return url
            }
        } catch {
            #if DEBUG
            print("[R2Playback] resolve failed \(postID.prefix(8)): \(error.localizedDescription)")
            #endif
        }
        if let fallback, !MediaURLResolver.isBlockedR2PublicURL(fallback) {
            return fallback
        }
        return nil
    }

    /// Drop cache so the next play re-fetches (after 403 / unavailable).
    func invalidate(postID: String) {
        let key = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        cache.removeValue(forKey: key)
        inflight[key]?.cancel()
        inflight[key] = nil
    }

    private struct PlaybackMediaDTO: Decodable {
        let post_id: String
        let url: String
        let media_url: String
        let r2_key: String?
    }

    private func fetchPlaybackMedia(postID: String) async throws -> PlaybackMediaDTO {
        // REST only — GraphQL fallback used the default 25s timeout and blocked Feed
        // warm for up to a minute when /v1/playback was slow or 404.
        return try await fetchPlaybackMediaREST(postID: postID)
    }

    private func fetchPlaybackMediaREST(postID: String) async throws -> PlaybackMediaDTO {
        let base = AppConfig.apiBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/v1/playback/\(postID)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        // Hard cap — Feed first-frame must never wait on a long API hang.
        // Cell + stampede: 2.5s × N parallel was the black-screen root in device logs.
        req.timeoutInterval = 1.8
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // Cached token only — ensureValidToken on every play made Hubs feel stuck.
        if let token = await MainActor.run(body: { AuthService.shared.accessToken() }) {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        struct REST: Decodable {
            let ok: Bool?
            let post_id: String?
            let url: String
            let media_url: String?
            let r2_key: String?
        }
        let body = try JSONDecoder().decode(REST.self, from: data)
        return PlaybackMediaDTO(
            post_id: body.post_id ?? postID,
            url: body.url,
            media_url: body.media_url ?? body.url,
            r2_key: body.r2_key
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
