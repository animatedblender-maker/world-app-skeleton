import Foundation

/// Resolves a **currently playable** URL for R2 video posts **when needed**.
///
/// Call only when a Bunny URL failed / presign expired — not on every warm.
/// Hard concurrency cap: cell cannot absorb N parallel `/v1/playback` (device logs:
/// dozens of -1001 while Feed stays black).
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

    /// Max simultaneous REST resolves — focus + one neighbor. Queue the rest.
    private let maxConcurrentFetches = 2
    private var activeFetches = 0
    private var fetchWaiters: [CheckedContinuation<Void, Never>] = []

    /// Live play URL for a post. Prefer `fallback` path when API is slow/fails.
    func playURL(postID: String, fallback: URL? = nil) async -> URL? {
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
        if let existing = inflight[key] {
            return await existing.value ?? fallback
        }

        let task = Task { () -> URL? in
            await self.fetchAndCache(postID: key, fallback: fallback)
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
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

    private func fetchAndCache(postID: String, fallback: URL?) async -> URL? {
        await acquireFetchSlot()
        defer { releaseFetchSlot() }
        do {
            let media = try await fetchPlaybackMedia(postID: postID)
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
