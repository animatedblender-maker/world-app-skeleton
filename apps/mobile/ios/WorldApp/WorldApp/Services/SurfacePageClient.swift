import Foundation

/// Thin-page client for **whole app** surfaces (feed / sparks / hubs).
/// Same card shape as Hubs slug shelves — never download fat GraphQL catalogs for first paint.
enum SurfacePageClient {
    struct Page: Sendable {
        var items: [CountryPost]
        var nextCursor: String?
        var surface: String
        /// Server App Review thin catalog — do not refill from local cache/top-ups.
        var reviewThin: Bool = false
    }

    // MARK: - Surfaces

    static func fetchHomeFeed(
        limit: Int = 24,
        cursor: String? = nil,
        idempotencyKey: String? = nil,
        session: String? = nil,
        excludeIds: [String] = []
    ) async -> Page? {
        var q: [String: String?] = [
            // API caps at 64 — walk the full R2-backed library newest-first.
            "limit": "\(min(max(limit, 1), 64))",
            "cursor": cursor,
        ]
        // Architecture §5 — retry the same key after timeout; never double-consume ledger.
        if let idempotencyKey, !idempotencyKey.isEmpty {
            q["idempotencyKey"] = idempotencyKey
        }
        // Session rotates first-page mix so each open isn't identical newest-first.
        if let session, !session.isEmpty {
            q["session"] = session
        }
        // NEVER append the viewed ledger here. That was the web photo-pile / tiny-pool
        // bug: excluding dozens of watched UUIDs collapsed `/v1/feed` to leftovers.
        // Delivery ledger (session) already avoids re-serve; client demotes viewed locally.
        if let compact = compactExcludeQuery(excludeIds, maxIds: 32, maxChars: 900),
           !compact.isEmpty {
            q["exclude"] = compact
        }
        return await get(
            path: "/v1/feed",
            query: q.compactMapValues { $0 },
            allowMissingMedia: true
        )
    }

    /// Coalesce identical in-flight `/v1/sparks` — scroll+top-up stampeded the radio vs Bunny.
    private static let sparksFlightLock = NSLock()
    private static var sparksInflight: [String: Task<Page?, Never>] = [:]

    static func fetchSparks(
        limit: Int = 24,
        cursor: String? = nil,
        slug: String? = nil,
        excludeIds: [String] = []
    ) async -> Page? {
        var q: [String: String?] = [
            // API caps at 48 — endless Sparks pages by feed_at.
            "limit": "\(min(max(limit, 1), 48))",
            "cursor": cursor,
        ]
        if let slug, !slug.isEmpty { q["slug"] = slug }
        // Tight exclude — long UUID lists + Bunny warm saturated cellular → -1001.
        if let exclude = compactExcludeQuery(excludeIds, maxIds: 12, maxChars: 480),
           !exclude.isEmpty {
            q["exclude"] = exclude
        }
        let query = q.compactMapValues { $0 }
        // Key without exclude noise — same cursor/limit shares one HTTP round-trip.
        let flightKey = "\(cursor ?? "")|\(query["limit"] ?? "")|\(slug ?? "")"
        sparksFlightLock.lock()
        if let existing = sparksInflight[flightKey] {
            sparksFlightLock.unlock()
            return await existing.value
        }
        let task = Task<Page?, Never> {
            await get(path: "/v1/sparks", query: query, allowMissingMedia: false)
        }
        sparksInflight[flightKey] = task
        sparksFlightLock.unlock()
        let page = await task.value
        sparksFlightLock.lock()
        sparksInflight[flightKey] = nil
        sparksFlightLock.unlock()
        return page
    }

    /// Cap exclude list by count + raw byte size.
    /// Server `/v1/feed` and `/v1/sparks` only match post UUIDs (`p.id <> all(...::uuid[])`
    /// / `/^[0-9a-f-]{36}$/i`). R2 paths (`egypt/…/video.mp4`), `r2:`/`pack:`/`clip:`
    /// keys, and content hashes are ignored server-side but used to win a
    /// shortest-first pack and bloat the query into NSURLError -1001.
    /// Keep input order (newest watches first from `viewedIDList`).
    static func compactExcludeQuery(_ ids: [String], maxIds: Int = 32, maxChars: Int = 900) -> String? {
        var out: [String] = []
        var seen = Set<String>()
        var chars = 0
        for raw in ids {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let id = serverExcludeUUID(trimmed), seen.insert(id).inserted else { continue }
            let add = id.count + (out.isEmpty ? 0 : 1)
            if out.count >= maxIds || chars + add > maxChars { break }
            out.append(id)
            chars += add
        }
        return out.isEmpty ? nil : out.joined(separator: ",")
    }

    /// Match API exclude filter — UUID string only (36 hex+hyphen chars).
    private static func serverExcludeUUID(_ raw: String) -> String? {
        guard raw.count == 36, UUID(uuidString: raw) != nil else { return nil }
        return raw.lowercased()
    }

    /// Walk `/v1/sparks` newest-first until `want` unviewed items or the cursor ends.
    /// Phone never holds 306k — this is the pre-KNN full-library pager.
    static func fetchSparksPages(
        want: Int,
        startingCursor: String? = nil,
        maxPages: Int = 8,
        excluding: Set<String> = [],
        skipViewed: Bool = true
    ) async -> (items: [CountryPost], nextCursor: String?, reviewThin: Bool) {
        var out: [CountryPost] = []
        var seen = excluding
        var cursor = startingCursor
        var pages = 0
        var reviewThin = false
        let pageSize = min(max(want, 24), 48)
        // In-pager IDs only on the wire. Do NOT send the viewed ledger — that starved
        // Sparks into a tiny recycle loop (same web limited-pool failure). Walk the
        // cursor through the library and filter viewed on device.
        // Tight wire exclude — long UUID lists timed out `/v1/sparks` and stalled endless.
        var serverExclude = Array(excluding.prefix(12))
        var seenEx = Set<String>()
        serverExclude = serverExclude.filter { seenEx.insert($0).inserted }
        // Walk deeper when skipping viewed so we still fill from the big library.
        let pageBudget = skipViewed ? max(maxPages, 8) : maxPages
        while out.count < want, pages < pageBudget {
            pages += 1
            guard let page = await fetchSparks(
                limit: pageSize,
                cursor: cursor,
                excludeIds: serverExclude
            ) else { break }
            if page.reviewThin {
                reviewThin = true
                return ([], nil, true)
            }
            if page.items.isEmpty {
                cursor = page.nextCursor
                // Empty page with a next cursor → keep walking (exclude filtered the head).
                if page.nextCursor == nil { break }
                continue
            }
            for post in page.items {
                guard seen.insert(post.id).inserted else { continue }
                if skipViewed, SparkDiscoveryEngine.isViewed(post) { continue }
                // Images / non-playable never belong in Sparks player.
                guard post.playableVideoURL != nil || post.hasVideo else { continue }
                out.append(post)
                if out.count >= want { break }
            }
            cursor = page.nextCursor
            if page.nextCursor == nil { break }
        }
        return (out, cursor, reviewThin)
    }

    // MARK: - HTTP

    private static func get(
        path: String,
        query: [String: String],
        allowMissingMedia: Bool
    ) async -> Page? {
        var comps = URLComponents(string: "\(AppConfig.apiBaseURL)\(path)")
        if !query.isEmpty {
            comps?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = comps?.url else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // Scroll load-more must fail fast so local recycle can keep Sparks endless.
        // Cold launch still retries; a 12s hang made the player stall for ~a minute.
        req.timeoutInterval = 7
        // Cached token only — never stall first paint on token refresh.
        if let token = await MainActor.run(body: { AuthService.shared.accessToken() }) {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        do {
            // Survive SwiftUI `.task(id:)` cancellation on launch generation bumps.
            let (data, response) = try await UncancellableHTTP.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            guard
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                json["ok"] as? Bool == true,
                let rawItems = json["items"] as? [[String: Any]]
            else { return nil }

            let posts = rawItems.compactMap {
                mapThinCard($0, allowMissingMedia: allowMissingMedia)
            }
            #if DEBUG
            print("[Surface] \(path) items=\(posts.count) next=\(json["nextCursor"] != nil)")
            #endif
            let reviewThin =
                (json["reviewThin"] as? Bool) == true
                || (json["review_thin"] as? Bool) == true
            if reviewThin {
                Task { @MainActor in
                    ReviewThinCatalog.noteServerReviewThin()
                }
            }
            return Page(
                items: posts,
                nextCursor: json["nextCursor"] as? String,
                surface: (json["surface"] as? String) ?? path,
                reviewThin: reviewThin
            )
        } catch {
            #if DEBUG
            print("[Surface] fail \(path): \(error.localizedDescription)")
            #endif
            return nil
        }
    }

    /// Shared thin-card → CountryPost (Hubs / feed / sparks).
    static func mapThinCard(
        _ row: [String: Any],
        allowMissingMedia: Bool = false,
        fallbackSlug: String? = nil
    ) -> CountryPost? {
        guard let id = row["id"] as? String, !id.isEmpty else { return nil }
        let slug = ((row["slug"] as? String) ?? fallbackSlug ?? "daily").lowercased()
        let mediaType = (row["media_type"] as? String) ?? "none"
        // Progressive MP4 (R2 / Bunny) — do not prefer Cloudflare Stream HLS.
        let rawMedia = row["media_url"] as? String
        let mediaURL: String? = rawMedia
        let thumb: String? = row["thumb_url"] as? String
        if !allowMissingMedia {
            guard let mediaURL, !mediaURL.isEmpty else { return nil }
        }

        let authorID = (row["author_id"] as? String) ?? "unknown"
        let author = PostAuthor(
            userID: authorID,
            displayName: row["author_name"] as? String,
            username: row["author_username"] as? String,
            avatarURL: row["author_avatar"] as? String,
            countryName: row["country_name"] as? String,
            countryCode: row["country_code"] as? String,
            lastReadAt: nil
        )
        let created = (row["created_at"] as? String) ?? ISO8601DateFormatter().string(from: Date())
        // Never map feed_at → updatedAt (that made every bumped Spark show “Edited”).
        let updatedRaw = (row["updated_at"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = (updatedRaw?.isEmpty == false) ? updatedRaw! : created
        let body = (row["body"] as? String) ?? ""
        let isHubSurface = mediaType == "video" || mediaType == "reel" || mediaType == "spark"
        // Thin feed used to strip stamps — API now sends shared_post_id / origin_sid for comments.
        let sharedRaw = (row["shared_post_id"] as? String)
            ?? (row["origin_sid"] as? String)
        let sharedPostID: String? = {
            guard let s = sharedRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !s.isEmpty, s != id else { return nil }
            return s
        }()

        let adultFlag: Bool? = {
            if let b = row["is_adult"] as? Bool { return b }
            if let n = row["is_adult"] as? NSNumber { return n.boolValue }
            let status = (row["moderation_status"] as? String)?.lowercased()
            if status == "sensitive" { return true }
            return nil
        }()

        return CountryPost(
            id: id,
            title: row["title"] as? String,
            body: body,
            mediaType: mediaType,
            mediaURL: mediaURL,
            thumbURL: thumb,
            sharedPostID: sharedPostID,
            visibility: .public,
            likeCount: intValue(row["like_count"]),
            commentCount: intValue(row["comment_count"]),
            viewCount: 0,
            likedByMe: false,
            savedByMe: false,
            createdAt: created,
            updatedAt: updated,
            authorID: authorID,
            countryName: row["country_name"] as? String,
            countryCode: row["country_code"] as? String,
            author: author,
            externalRefType: isHubSurface ? "hub" : nil,
            externalRefID: isHubSurface ? slug : nil,
            isAdult: adultFlag
        )
    }

    private static func intValue(_ any: Any?) -> Int {
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        return 0
    }
}
