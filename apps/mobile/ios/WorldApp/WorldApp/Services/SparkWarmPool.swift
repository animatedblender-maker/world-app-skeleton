import AVFoundation
import Foundation

/// Shared Media Engine name — Feed + Sparks/Reels + Hubs all use one player pool.
/// Do not invent a second preload system; handoff reuses the same `AVPlayer`.
typealias ReelsPlayerManager = SparkWarmPool
typealias SharedMediaEngine = SparkWarmPool

/// # Shared Media Engine (Feed + Reels + Hubs)
///
/// One pool for Home Feed cards and Sparks/Reels. A video warmed on Feed is the same
/// `AVPlayer` claimed when the user opens Reels (`parkLiveExportCandidates` → claim).
///
/// Pipeline (Instagram-class):
/// 1. Resolve Bunny CDN URL (`media.matterya.com` direct; no `/v1/playback` when bunny-only)
/// 2. Sliding-window warm **before** viewport (`prepareFeedWindow` / `preparePlayerWindow`)
/// 3. Decode first frame via `preroll` — paused at t≈0 (no separate Frame0 image)
/// 4. Mount / claim the **existing** player — never remount a ready buffer
/// 5. On focus: `safePlayImmediately` — resume, do not recreate
///
/// Cards **claim** when visible and **park** (item intact) when they leave — scroll-back
/// and Feed→Reels reuse the same buffer.
@MainActor
final class SparkWarmPool {
    static let shared = SparkWarmPool()

    /// Device RAM budget — caps concurrent AVPlayers so low devices never thrash.
    enum MediaBudget {
        static var physicalGB: Double {
            Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        }
        /// ~3GB class (older phones)
        static var isConstrained: Bool { physicalGB < 3.6 }
        static var isMid: Bool { physicalGB < 5.6 }

        /// Rolling keep window (next N video ids). Light-warm fills this as slots free.
        /// Tip deep-preroll is separate — only those are paused on first frame before enter.
        static var playerAhead: Int { playerAheadSparks }
        private static var coldOpen: Bool { ColdOpenGate.isActive }
        /// Feed matches Sparks rolling window — refill next 15 as the finger advances.
        static var playerAheadFeed: Int { playerAheadSparks }
        static var playerAheadSparks: Int {
            // Rolling band: queue next ~15; only tip deep gets full first-frame before enter.
            if coldOpen { return isConstrained ? 6 : 10 }
            if isConstrained { return 8 }
            if isMid { return 12 }
            return 15
        }
        static var playerAheadHubs: Int {
            if coldOpen { return 2 }
            if isConstrained { return 3 }
            return 4
        }
        static var thumbAhead: Int { isConstrained ? 8 : 14 }
        /// Feed Instagram stills: decode thumbs this far ahead of the finger.
        static var thumbAheadFeed: Int { isConstrained ? 10 : 18 }
        /// Tip-deep: paused first-frame ready *before* enter (not the whole rolling 15).
        static var deepPrerollFeed: Int { deepPrerollSparks }
        static var deepPrerollSparks: Int {
            if coldOpen { return 2 }
            if isConstrained { return 2 }
            if isMid { return 3 }
            return 4
        }
        static var deepPrerollHubs: Int {
            if coldOpen || isConstrained { return 2 }
            return min(4, playerAheadHubs)
        }
        /// Parked AV cap — tip deep + a few light. Full 15 players jetsams (signal 9).
        static var maxSlots: Int {
            if coldOpen { return 4 }
            if isConstrained { return 5 }
            if isMid { return 6 }
            return 7
        }
        /// Bidirectional keep — previous reel stays claimable for instant reverse swipe.
        static var playerBehind: Int { 1 }
        /// Tip-first serial-ish: tip finishes readyToPlay before far-ahead steals Bunny QUIC.
        static var maxConcurrentWarms: Int {
            if coldOpen { return 1 }
            if isConstrained { return 1 }
            return 2
        }
        // First-frame only — tiny buffer + ultra-low peak so readyToPlay lands in one Range RTT.
        // Deepen on claim/play (see deepenForwardBufferIfNeeded).
        static var forwardBufferDeep: Double { isConstrained ? 0.18 : 0.28 }
        static var forwardBufferLight: Double { isConstrained ? 0.10 : 0.18 }
        /// Warm first-frame ladder (AV upshifts after play). High Mbps was the multi-second wait.
        static var peakBitRateDeep: Double { isConstrained ? 450_000 : 700_000 }
        static var peakBitRateLight: Double { isConstrained ? 350_000 : 500_000 }
        /// Mid-fling destination stretch — still rolls toward the 15-band, tip stays deep.
        static var flingAhead: Int {
            if isConstrained { return 6 }
            if isMid { return 10 }
            return 15
        }
    }

    /// How aggressively to warm the Sparks sliding window.
    enum PreparePolicy {
        /// Full ahead + deep preroll (settle / open).
        case settled
        /// Protect keep-set; still warm next 1–2 so landing is instant (mid-drag).
        case flingProtect
        /// Force-warm landing ± deep regardless of ScrollBudget fling gate.
        case landing
    }

    /// Default Sparks / hubs player window (adaptive).
    static var playerAhead: Int { MediaBudget.playerAheadSparks }
    static var playerBehind: Int { MediaBudget.playerBehind }
    /// Full preroll (first-frame ready) for this many neighbors ahead of focus.
    static var deepPrerollAhead: Int { MediaBudget.deepPrerollSparks }
    /// Feed shared hubs/sparks deep preroll (same depth as Sparks).
    static var deepPrerollFeed: Int { MediaBudget.deepPrerollFeed }

    private struct Slot {
        let postID: String
        let player: AVPlayer
        let parkedAt: Date
        /// Retains GET-only R2 resource loader while the warm slot lives.
        let r2ResourceLoader: R2PresignedResourceLoader?
    }

    private var slots: [String: Slot] = [:]
    private var warming = Set<String>()
    /// Visible owners currently holding a claimed player — never re-warm these.
    private var inUse = Set<String>()
    /// Claimed players removed from `slots` but still playing in a cell — must be
    /// hard-silenced on Chat/Sparks dismiss (slot-only silence missed them).
    private var claimedPlayers: [String: AVPlayer] = [:]
    /// Loaders handed off on claim — install must take them or AV Range proxy dies.
    private var pendingClaimLoaders: [ObjectIdentifier: R2PresignedResourceLoader] = [:]
    private var maxSlots: Int { MediaBudget.maxSlots }
    private var forwardBufferSeconds: Double { MediaBudget.forwardBufferDeep }
    /// Serialize warm starts so we fill the ahead window without opening N R2 pipes at once.
    private var activeWarms = 0
    private struct WarmWaiter {
        let postID: String
        let cont: CheckedContinuation<Void, Never>
    }
    private var warmWaiters: [WarmWaiter] = []
    /// Tip / focus ids that must jump the concurrent-warm queue.
    private var pendingPriorityWarms = Set<String>()
    /// Coalesce prepare storms from willDisplay + prefetch + commit during one swipe.
    private var lastPrepareIndex: Int = .min
    private var lastPrepareAt: Date = .distantPast
    private var lastPreparePostCount: Int = 0
    /// Last prepare keep-set — warm() must never evict these (that killed Feed Hubs preload).
    private var lastKeepIDs: Set<String> = []
    /// Live feed/hubs players keyed by post id — sync park on Sparks open (no NC hop).
    private var liveExportCandidates: [String: AVPlayer] = [:]

    private init() {}

    /// Register a playing feed/hubs player so Feed→Sparks can park it on the tap frame.
    func noteLiveExportCandidate(postID: String, player: AVPlayer) {
        let id = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, player.currentItem != nil else { return }
        liveExportCandidates[id] = player
    }

    /// Drop a live export candidate (teardown / remount).
    func clearLiveExportCandidate(postID: String, player: AVPlayer? = nil) {
        let id = postID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        if let player {
            if liveExportCandidates[id] === player {
                liveExportCandidates.removeValue(forKey: id)
            }
        } else {
            liveExportCandidates.removeValue(forKey: id)
        }
    }

    /// Park matching live feed/hubs players into the warm pool **synchronously**.
    /// NotificationCenter Combine delivery is async — without this, open looks for
    /// parkedPlayer before the export observer runs and misses the handoff.
    @discardableResult
    func parkLiveExportCandidates(matching ids: [String]) -> [String] {
        var parked: [String] = []
        for raw in ids {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            guard let player = liveExportCandidates.removeValue(forKey: id),
                  player.currentItem != nil,
                  player.status != .failed,
                  player.currentItem?.status != .failed
            else { continue }
            let t = player.currentTime().seconds
            if t.isFinite, t > 0.45 {
                parkContinuing(postID: id, player: player)
            } else {
                park(postID: id, player: player)
            }
            parked.append(id)
        }
        return parked
    }

    /// Convenience for Sparks player — sliding AV window (device-adaptive ahead).
    /// - Parameter policy: `.landing` / `.settled` ignore a stale fling gate so the next
    ///   clip is already decoding when the finger lands.
    func preparePlayerWindow(
        posts: [CountryPost],
        around index: Int,
        policy: PreparePolicy? = nil
    ) {
        let resolved: PreparePolicy
        if let policy {
            resolved = policy
        } else {
            resolved = ScrollBudget.isFlinging ? .flingProtect : .settled
        }
        switch resolved {
        case .settled:
            // Force: never let willDisplay/prefetch coalesce eat the settle refill.
            // Sparks is video-only — skip ImageCache/thumb storms so AV decode owns the pipe.
            prepare(
                posts: posts,
                around: index,
                ahead: MediaBudget.playerAheadSparks,
                behind: MediaBudget.playerBehind,
                deepPrerollLimit: MediaBudget.deepPrerollSparks,
                skipThumbWarm: true,
                allowNewWarms: true,
                force: true
            )
        case .flingProtect:
            // Next clips must be frame-0 ready before they enter — deep, forced, no thumbs.
            // Keep 1 behind so reverse flick reclaims the just-watched buffer.
            let ahead = max(2, MediaBudget.flingAhead)
            prepare(
                posts: posts,
                around: index,
                ahead: ahead,
                behind: MediaBudget.playerBehind,
                deepPrerollLimit: ahead,
                skipThumbWarm: true,
                allowNewWarms: true,
                force: true
            )
        case .landing:
            // Snap target: force deep warm even if fling coalesce window is open.
            // No thumb prefetch — open/swipe first-frame competes with ImageCache otherwise.
            prepare(
                posts: posts,
                around: index,
                ahead: MediaBudget.playerAheadSparks,
                behind: MediaBudget.playerBehind,
                deepPrerollLimit: MediaBudget.deepPrerollSparks,
                skipThumbWarm: true,
                allowNewWarms: true,
                force: true
            )
        }
    }

    /// Home feed sliding AV window (Meta Newsfeed pattern): current + ahead/behind.
    /// Uses MediaBudget.playerAheadFeed / deepPrerollFeed — never the old hardcoded ahead=2.
    func prepareFeedWindow(
        posts: [CountryPost],
        around index: Int,
        ahead: Int? = nil,
        behind: Int? = nil
    ) {
        guard !posts.isEmpty else { return }
        // Cold open / splash: never spin AV under a frozen MainActor (ghost audio).
        guard FeedVideoFocus.shared.allowsFeedAVWarm else { return }
        let aheadN = ahead ?? (
            ScrollBudget.isFlinging
                ? max(MediaBudget.deepPrerollFeed, MediaBudget.flingAhead)
                : MediaBudget.playerAheadFeed
        )
        // Bidirectional like Sparks — reverse scroll reclaims the just-watched buffer.
        let behindN = behind ?? MediaBudget.playerBehind
        // Tip-deep only — rolling ahead-15 fills light as slots free (not 15 deep AV).
        let deep = MediaBudget.deepPrerollFeed
        prepare(
            posts: posts,
            around: index,
            ahead: aheadN,
            behind: behindN,
            deepPrerollLimit: deep,
            // Photos handled by FeedMediaPreloadManager — AV path stays video-only.
            skipThumbWarm: true,
            allowNewWarms: true,
            // Coalesce used to skip mid-fling refills → next card cold until settle/play.
            force: true
        )
    }

    /// Masquerade For you / Space list — heavy media; warm video first-frames ahead.
    /// Ids must be `masq:<anonPostId>` so they never hit Hubs `/v1/playback`.
    func prepareMasqueradeWindow(videos: [(id: String, url: URL)], around index: Int) {
        guard !videos.isEmpty else { return }
        guard FeedVideoFocus.shared.allowsFeedAVWarm else { return }
        let ahead = ScrollBudget.isFlinging
            ? max(1, MediaBudget.flingAhead)
            : max(MediaBudget.playerAheadFeed, 3)
        let behind = ScrollBudget.isFlinging ? 0 : 1
        let deep = min(ahead, MediaBudget.deepPrerollFeed)
        let lo = max(0, index - behind)
        let hi = min(videos.count, index + ahead + 1)
        guard lo < hi else { return }
        let window = Array(videos[lo..<hi])
        let keep = Set(window.map(\.id)).union(inUse)
        lastKeepIDs = keep
        // Evict far tails outside keep (same as prepareFeedWindow).
        let victims = slots.keys.filter { !keep.contains($0) }
        for id in victims {
            guard let slot = slots.removeValue(forKey: id) else { continue }
            continuingIDs.remove(id)
            slot.player.pause()
            slot.player.replaceCurrentItem(with: nil)
            MediaPlaybackCoordinator.shared.unregister(slot.player)
        }
        let deepIDs = Set(window.prefix(deep).map(\.id))
        for item in window {
            guard slots[item.id] == nil, !inUse.contains(item.id), !warming.contains(item.id) else {
                continue
            }
            let deepPreroll = deepIDs.contains(item.id)
            Task { await warm(postID: item.id, sourceURL: item.url, deepPreroll: deepPreroll) }
        }
    }

    /// Hubs For you shelf + related / up-next while watching.
    /// Mid-fling: next-1 only (slug shelves stay poster-light; AV stays focus-tight).
    func prepareHubsWindow(posts: [CountryPost], around index: Int) {
        if ScrollBudget.isFlinging {
            prepare(
                posts: posts,
                around: index,
                ahead: 1,
                behind: 0,
                deepPrerollLimit: 1,
                skipThumbWarm: true,
                allowNewWarms: true
            )
            return
        }
        prepare(
            posts: posts,
            around: index,
            ahead: MediaBudget.playerAheadHubs,
            behind: 0,
            deepPrerollLimit: MediaBudget.deepPrerollHubs,
            skipThumbWarm: true,
            allowNewWarms: true
        )
    }

    /// Warm CDN resolves for a band (cheap) and buffer players for a tight window.
    /// Call early (open + every page) so the next clip is first-frame ready.
    /// - Parameter force: skip coalesce (landing / settled must always refill the window).
    func prepare(
        posts: [CountryPost],
        around index: Int,
        ahead: Int = 6,
        behind: Int = 2,
        deepPrerollLimit: Int? = nil,
        skipThumbWarm: Bool = false,
        allowNewWarms: Bool = true,
        force: Bool = false
    ) {
        guard !posts.isEmpty else { return }
        let deepLimit = deepPrerollLimit ?? MediaBudget.deepPrerollSparks

        // Coalesce willDisplay + prefetch storms for the same focus.
        // Landing / settled always run — coalesce used to eat the settle refill after
        // willEndDragging landing, leaving page+2 cold on the next swipe.
        let now = Date()
        if !force {
            // Feed/Hubs lighter-than-light: coalesce harder mid-fling (slug-shelf style).
            let coalesceWindow: TimeInterval = ScrollBudget.isFlinging ? 0.40 : 0.18
            if index == lastPrepareIndex,
               posts.count == lastPreparePostCount,
               now.timeIntervalSince(lastPrepareAt) < coalesceWindow {
                return
            }
        }
        lastPrepareIndex = index
        lastPrepareAt = now
        lastPreparePostCount = posts.count

        // Resolve + thumbs for a *slightly wider* band than full AV buffers (cheap).
        // Mid-fling: skip entirely — ImageCache/Frame0 on the swipe path froze Sparks UI
        // while AV audio kept playing on its own thread.
        let resolveLo = max(0, index - behind)
        let resolveHi = min(posts.count, index + max(ahead, deepLimit) + 3)
        if resolveLo < resolveHi, !skipThumbWarm {
            if AppConfig.archiveContentEnabled {
                for post in posts[resolveLo..<resolveHi] {
                    if let url = post.playableVideoURL, ArchiveVideoPlayback.isArchiveURL(url) {
                        ArchiveVideoPlayback.warmResolve(url)
                    }
                }
            }
            // Real photo URLs only — never Frame0 mint on the Feed warm path.
            let thumbLo = max(0, index - behind)
            let thumbHi = min(posts.count, index + MediaBudget.thumbAheadFeed + 1)
            if thumbLo < thumbHi {
                let band = Array(posts[thumbLo..<thumbHi])
                ImageCache.shared.prefetchFeedMedia(band, maxPixelSize: 540)
            }
        }

        let lo = max(0, index - behind)
        let hi = min(posts.count, index + ahead + 1)
        // Mid-fling with ahead=0: still protect current slot; skip create storm below.
        let window: [CountryPost]
        if lo < hi {
            window = Array(posts[lo..<hi])
        } else if posts.indices.contains(index) {
            window = [posts[index]]
        } else {
            return
        }
        // Never evict the deep-preroll head — only drop far tails.
        // Mid-fling: protect a wider keep set than we warm so we don't thrash evict/create.
        let protectAhead = skipThumbWarm ? MediaBudget.playerAheadSparks : max(ahead, deepLimit)
        let protectBehind = skipThumbWarm ? MediaBudget.playerBehind : behind
        let protectHi = min(posts.count, index + protectAhead + 1)
        let protectLo = max(0, index - protectBehind)
        var keep = Set(window.map(\.id)).union(inUse)
        // Never evict a mid-clip feed→Sparks/Hubs handoff — even if share id ≠ origin id.
        keep.formUnion(continuingIDs)
        if protectLo < protectHi {
            for p in posts[protectLo..<protectHi] {
                keep.insert(p.id)
            }
        }
        lastKeepIDs = keep

        for id in slots.keys where !keep.contains(id) {
            evict(id)
        }

        // Mid-fling Sparks may pass allowNewWarms=false (protect only). Feed always warms next.
        guard allowNewWarms else { return }

        // Warm next first (highest swipe priority), then previous.
        // Use window indices (already sliced) — avoid O(n) firstIndex scans per post mid-swipe.
        let ordered = window.enumerated().sorted { a, b in
            let ia = lo + a.offset
            let ib = lo + b.offset
            let da = abs(ia - index)
            let db = abs(ib - index)
            if da != db { return da < db }
            return ia > ib
        }.map(\.element)
        for post in ordered {
            let url = post.playableVideoURL
                ?? MediaURLResolver.videoURL(for: post)
                ?? {
                    guard let raw = post.mediaURL, let u = MediaURLResolver.resolve(raw),
                          !MediaURLResolver.isImageURL(u) else { return nil }
                    return u
                }()
            guard let url else { continue }
            // Sliding window: never re-warm what is already parked / claimed / in-flight.
            // Also never touch a continuing handoff buffer (would race claim / seek to 0).
            if hasWarmOrInflight(postID: post.id)
                || inUse.contains(post.id)
                || continuingIDs.contains(post.id) {
                continue
            }
            let postIndex = posts.firstIndex(where: { $0.id == post.id }) ?? index
            let distanceAhead = postIndex - index
            // Tip-deep first-frame before enter; rest of rolling window = lightReady.
            let deep = distanceAhead >= 0 && distanceAhead <= deepLimit
            // Tip + next steal the concurrent-warm queue so enter-frame never waits behind far ahead.
            let prioritize = abs(distanceAhead) <= 1
            Task {
                await warm(
                    postID: post.id,
                    sourceURL: url,
                    deepPreroll: deep,
                    prioritize: prioritize
                )
            }
        }
    }

    /// Parked player still in the pool (not claimed) — used so pauseAll can spare it.
    func parkedPlayer(for postID: String) -> AVPlayer? {
        slots[postID]?.player
    }

    /// Move a parked warm slot from one id → another (feed share id → Sparks/Hubs origin id).
    /// Lets feed→full-player open claim the **same** decoded player mid-playhead.
    func rekey(from oldID: String, to newID: String) {
        let old = oldID.trimmingCharacters(in: .whitespacesAndNewlines)
        let neu = newID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !old.isEmpty, !neu.isEmpty, old != neu else { return }

        let oldIsContinuing = continuingIDs.contains(old)

        // If both slots exist: keep the mid-clip handoff player, drop the cold warm.
        if slots[old] != nil, slots[neu] != nil {
            if oldIsContinuing {
                evict(neu)
            } else {
                evict(old)
                if inUse.remove(old) != nil { inUse.insert(neu) }
                if continuingIDs.remove(old) != nil { continuingIDs.insert(neu) }
                return
            }
        } else if slots[neu] != nil, slots[old] == nil {
            if inUse.remove(old) != nil { inUse.insert(neu) }
            if continuingIDs.remove(old) != nil { continuingIDs.insert(neu) }
            return
        }

        guard let slot = slots.removeValue(forKey: old) else {
            if inUse.remove(old) != nil { inUse.insert(neu) }
            if continuingIDs.remove(old) != nil { continuingIDs.insert(neu) }
            return
        }
        slots[neu] = Slot(
            postID: neu,
            player: slot.player,
            parkedAt: slot.parkedAt,
            r2ResourceLoader: slot.r2ResourceLoader
        )
        if inUse.remove(old) != nil { inUse.insert(neu) }
        if continuingIDs.remove(old) != nil { continuingIDs.insert(neu) }
    }

    /// Claim any parked continuing handoff player (share/origin id race).
    func claimFirstContinuing() -> AVPlayer? {
        let id = continuingIDs.first { slots[$0] != nil }
        guard let id else { return nil }
        return claim(postID: id)
    }

    /// True when a mid-clip handoff player is parked (feed→Sparks/Hubs).
    var hasContinuingParked: Bool {
        continuingIDs.contains { slots[$0] != nil }
    }

    /// Set on successful claim when the slot was a mid-clip handoff.
    /// Survives after the slot leaves `continuingIDs` / `slots` so install can still
    /// treat the player as continue (share id ≠ Sparks origin id race).
    private(set) var lastClaimWasContinuing = false

    /// Consume sticky continue-claim flag (one-shot for the install path).
    func takeLastClaimWasContinuing() -> Bool {
        let v = lastClaimWasContinuing
        lastClaimWasContinuing = false
        return v
    }

    /// Hand a fully buffered player to the visible card (removes it from the pool).
    /// Caller must treat the player as **paused at t≈0** (pool enforces that before parking).
    /// Returns nil if the parked item is missing, failed, or still soft-loading (forces cold start).
    ///
    /// Important: only mark `inUse` on a **successful** claim. Marking it when the slot
    /// is missing blocked re-warm forever → “Video unavailable” for clips that worked before.
    /// Wait for a deep warm to finish, then claim. Never mark in-use first —
    /// that raced cold installs and blocked preroll (black until settle/play).
    ///
    /// Prefer ready claim, else adopt the in-flight warm (one CDN connection).
    /// Never soft-evict a loading Bunny slot — that forced a second cold AVPlayer,
    /// PlayerRemoteXPC thrash, and black Feed under the finger.
    func claimWhenReady(
        postID: String,
        sourceURL: URL?,
        timeout: TimeInterval = 0.9
    ) async -> AVPlayer? {
        if let hit = claim(postID: postID) { return hit }
        guard !postID.isEmpty else { return nil }
        // Do not start/await if another cell already owns this id.
        if inUse.contains(postID), slots[postID] == nil { return nil }
        let focusBoost = FeedVideoFocus.shared.matchesPostID(postID)
        // Focus: short poll then adopt. Non-focus: full timeout for ahead preroll.
        let wait = focusBoost ? min(timeout, 0.45) : timeout

        // Steal warm-in-progress immediately — do not wait for readyToPlay.
        if let adopted = adoptInFlightWarm(postID: postID) {
            return adopted
        }

        if let sourceURL, !hasWarmOrInflight(postID: postID) {
            Task {
                await warm(
                    postID: postID,
                    sourceURL: sourceURL,
                    deepPreroll: true,
                    prioritize: focusBoost
                )
            }
            await awaitReady(postIDs: [postID], timeout: wait)
        } else if hasWarmOrInflight(postID: postID) {
            await awaitReady(postIDs: [postID], timeout: wait)
        } else if let sourceURL {
            Task {
                await warm(
                    postID: postID,
                    sourceURL: sourceURL,
                    deepPreroll: true,
                    prioritize: focusBoost
                )
            }
            await awaitReady(postIDs: [postID], timeout: wait)
        }
        if let hit = claim(postID: postID) { return hit }
        // Still loading — hand the same player to the cell (never evict → cold duplicate).
        if let adopted = adoptInFlightWarm(postID: postID) {
            return adopted
        }
        return nil
    }

    /// Sync claim for focus: already-claimed, ready slot, or adopt in-flight (0 await).
    /// Returning an existing claimed player prevents peek+focus dual AVPlayer (XPC -12860).
    func claimReadyOrAdopt(postID: String) -> AVPlayer? {
        if let existing = claimedPlayers[postID],
           existing.currentItem != nil,
           existing.status != .failed,
           existing.currentItem?.status != .failed {
            inUse.insert(postID)
            lastClaimWasContinuing = continuingIDs.contains(postID)
            return existing
        }
        if let hit = claim(postID: postID) { return hit }
        return adoptInFlightWarm(postID: postID)
    }

    /// Hand a still-loading warm slot to the focus cell (not failed). Cell attaches
    /// the layer immediately; readyToPlay observer kicks play — no second Range GET.
    private func adoptInFlightWarm(postID: String) -> AVPlayer? {
        // Idempotent — second adopt (peek then focus) must reuse, never spawn cold.
        if let existing = claimedPlayers[postID],
           existing.currentItem != nil,
           existing.status != .failed,
           existing.currentItem?.status != .failed {
            inUse.insert(postID)
            return existing
        }
        guard let slot = slots.removeValue(forKey: postID) else { return nil }
        let player = slot.player
        if player.currentItem == nil
            || player.status == .failed
            || player.currentItem?.status == .failed {
            player.pause()
            player.replaceCurrentItem(with: nil)
            MediaPlaybackCoordinator.shared.unregister(player)
            continuingIDs.remove(postID)
            lastClaimWasContinuing = false
            return nil
        }
        inUse.insert(postID)
        claimedPlayers[postID] = player
        lastClaimWasContinuing = continuingIDs.remove(postID) != nil
        if let loader = slot.r2ResourceLoader {
            pendingClaimLoaders[ObjectIdentifier(player)] = loader
        }
        player.isMuted = true
        player.volume = 0
        // Deepen only once ready — raising peak while still loading stressed XPC.
        let ready = player.status == .readyToPlay || player.currentItem?.status == .readyToPlay
        if ready {
            Self.deepenForwardBufferIfNeeded(for: player)
        }
        player.pause()
        player.rate = 0
        #if DEBUG
        print("[R2Playback] adoptInFlight=\(postID.prefix(8)) ready=\(ready)")
        #endif
        return player
    }

    func claim(postID: String) -> AVPlayer? {
        guard let slot = slots.removeValue(forKey: postID) else {
            lastClaimWasContinuing = false
            return nil
        }
        let player = slot.player
        // Never hand out a dead item — that became “Video unavailable” for good Sparks.
        if player.currentItem == nil
            || player.status == .failed
            || player.currentItem?.status == .failed {
            player.pause()
            player.replaceCurrentItem(with: nil)
            MediaPlaybackCoordinator.shared.unregister(player)
            continuingIDs.remove(postID)
            lastClaimWasContinuing = false
            return nil
        }
        // Soft-timeout leave: slot exists but asset not ready yet. Put it back and
        // return nil — claiming here blocked cold install forever (white Feed cards).
        let ready = player.status == .readyToPlay
            || player.currentItem?.status == .readyToPlay
        if !ready {
            slots[postID] = slot
            lastClaimWasContinuing = false
            return nil
        }
        inUse.insert(postID)
        claimedPlayers[postID] = player
        let wasContinuing = continuingIDs.remove(postID) != nil
        lastClaimWasContinuing = wasContinuing
        if let loader = slot.r2ResourceLoader {
            pendingClaimLoaders[ObjectIdentifier(player)] = loader
        }
        player.isMuted = true
        player.volume = 0
        // Warm used a short first-frame buffer so neighbors could preroll; play needs depth.
        Self.deepenForwardBufferIfNeeded(for: player)
        if wasContinuing {
            // Keep decoding mid-clip — claim installs and unmutes without a t=0 blink.
            if player.rate < 0.05 {
                player.safePlayImmediately(atRate: 1.0)
            }
        } else {
            // Freeze only — never seek here. Claim can run while a layer is still on-screen
            // (deactivate remount / preload). Off-screen rewind: `rewindParkedForReuse`.
            // Active install seeks under poster when still mid-clip after a missed rewind.
            player.pause()
            player.rate = 0
        }
        return player
    }

    /// Warm keeps a tiny first-frame buffer + low peak so readyToPlay is instant.
    /// Once the card owns the player, deepen so mid-clip does not rebuffer.
    /// - Parameter force: unused (kept for call-site compat); always deepens now.
    static func deepenForwardBufferIfNeeded(for player: AVPlayer, force: Bool = false) {
        guard let item = player.currentItem else { return }
        let assetURL = (item.asset as? AVURLAsset).flatMap { asset -> URL? in
            R2PresignedPlayback.httpsURL(from: asset.url) ?? asset.url
        }
        let isLong = assetURL.map { MediaURLResolver.isLongFormPlaybackURL($0) } ?? false
        // ShortForm: modest deepen (smooth + still light). LongForm: deeper.
        let target: Double
        if isLong || force {
            target = MediaBudget.isConstrained ? 6.0 : 10.0
        } else {
            target = MediaBudget.isConstrained ? 1.5 : 2.5
        }
        if item.preferredForwardBufferDuration < target - 0.15 {
            item.preferredForwardBufferDuration = target
        }
        // After first frame: richer ladder (warm used ~0.35–0.7 Mbps for speed).
        item.preferredPeakBitRate = MediaBudget.isConstrained ? 2_000_000 : 3_500_000
        if #available(iOS 15.0, *) {
            item.preferredMaximumResolution = .zero // no cap once playing
        }
        // Keep last painted frame while the next Range chunk loads (white stall fix).
        player.automaticallyWaitsToMinimizeStalling = isLong
    }

    /// Install path must retain this for the claimed player's asset lifetime.
    func takePendingResourceLoader(for player: AVPlayer) -> R2PresignedResourceLoader? {
        pendingClaimLoaders.removeValue(forKey: ObjectIdentifier(player))
    }

    /// Mark a post as on-screen even when cold-starting (no pool hit).
    func markInUse(postID: String) {
        inUse.insert(postID)
    }

    func release(postID: String) {
        inUse.remove(postID)
        claimedPlayers.removeValue(forKey: postID)
    }

    /// Return a still-buffered player so scrolling back is instant (keeps `currentItem`).
    /// **Freeze only** — never seek-to-0 while a layer may still be on-screen (that flashed
    /// the watched spark’s first frame mid-swipe). Rewind via `rewindParkedForReuse` after
    /// `didEndDisplaying`, or on the next non-continuing `claim`.
    func park(postID: String, player: AVPlayer) {
        parkInternal(postID: postID, player: player, continueFromCurrentTime: false, rewindNow: false)
    }

    /// Park without seeking to 0 — feed→Sparks/Hubs open continues mid-clip.
    func parkContinuing(postID: String, player: AVPlayer) {
        parkInternal(postID: postID, player: player, continueFromCurrentTime: true, rewindNow: false)
    }

    /// Off-screen only: snap buffer to t=0 + decode first frame for the next claim.
    /// Works for parked slots **and** claimed players still held by an off-screen cell
    /// (didEndDisplaying often fires before VideoPlayerView parks into `slots`).
    func rewindParkedForReuse(postID: String) {
        guard !continuingIDs.contains(postID) else { return }
        if let slot = slots[postID] {
            let player = slot.player
            Task { await silentBufferFill(postID: postID, player: player) }
            return
        }
        if let player = claimedPlayers[postID] {
            Task { await silentRewindInPlace(postID: postID, player: player) }
        }
    }

    private func parkInternal(
        postID: String,
        player: AVPlayer,
        continueFromCurrentTime: Bool,
        rewindNow: Bool
    ) {
        inUse.remove(postID)
        claimedPlayers.removeValue(forKey: postID)

        guard player.currentItem != nil,
              player.status != .failed,
              player.currentItem?.status != .failed
        else {
            player.pause()
            player.isMuted = true
            player.volume = 0
            player.rate = 0
            player.replaceCurrentItem(with: nil)
            MediaPlaybackCoordinator.shared.unregister(player)
            return
        }

        // Already have a fresher buffer for this id — drop the incoming one.
        if let existing = slots[postID], existing.player !== player {
            player.pause()
            player.isMuted = true
            player.volume = 0
            player.rate = 0
            player.replaceCurrentItem(with: nil)
            MediaPlaybackCoordinator.shared.unregister(player)
            return
        }

        while slots.count >= maxSlots {
            // Evict oldest parked first (not the one we're parking).
            let victim = slots
                .filter { $0.key != postID }
                .min(by: { $0.value.parkedAt < $1.value.parkedAt })?
                .key
            if let victim {
                evict(victim)
            } else {
                break
            }
        }

        MediaPlaybackCoordinator.shared.register(player)
        // Parked from a live surface — loader already retained by that controller if any.
        slots[postID] = Slot(postID: postID, player: player, parkedAt: Date(), r2ResourceLoader: nil)
        if continueFromCurrentTime {
            continuingIDs.insert(postID)
            // Butter handoff: stay muted but KEEP decoding frames while the cover opens.
            // Claim will unmute — no black/poster gap.
            player.isMuted = true
            player.volume = 0
            if player.rate < 0.05 {
                player.safePlayImmediately(atRate: 1.0)
            }
        } else {
            continuingIDs.remove(postID)
            player.pause()
            player.isMuted = true
            player.volume = 0
            player.rate = 0
            // Optional immediate rewind (off-screen callers only). Visible swipe must freeze.
            if rewindNow {
                Task { await silentBufferFill(postID: postID, player: player) }
            }
        }
    }

    /// IDs parked for mid-clip continue (do not seek to 0 on next claim).
    private var continuingIDs: Set<String> = []

    /// True when the next claim should resume mid-playhead (feed → full player).
    func shouldContinueFromCurrentTime(postID: String) -> Bool {
        continuingIDs.contains(postID)
    }

    func clearContinueFlag(postID: String) {
        continuingIDs.remove(postID)
    }

    /// True when this exact player is still sitting in the pool (not claimed).
    func isParked(postID: String, player: AVPlayer) -> Bool {
        slots[postID]?.player === player
    }

    func drain() {
        for id in Array(slots.keys) {
            evict(id)
        }
        warming.removeAll()
        inUse.removeAll()
        for (_, player) in claimedPlayers {
            player.pause()
            player.isMuted = true
            player.volume = 0
            player.rate = 0
        }
        claimedPlayers.removeAll()
    }

    /// Sparks→Feed return: keep parked buffers for these ids; evict the rest.
    /// Sync-seek to t≈0 when already readyToPlay (Sparks was decoding) so Feed claim is instant.
    func retainForFeedReturn(keeping ids: Set<String>) {
        let keep = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        for id in Array(slots.keys) where !keep.contains(id) {
            evict(id)
        }
        continuingIDs.subtract(keep)
        for id in keep {
            continuingIDs.remove(id)
            guard let slot = slots[id] else {
                rewindParkedForReuse(postID: id)
                continue
            }
            let player = slot.player
            player.pause()
            player.isMuted = true
            player.volume = 0
            player.rate = 0
            let t = player.currentTime().seconds
            let ready = player.status == .readyToPlay
                || player.currentItem?.status == .readyToPlay
            if ready, t.isFinite, t > 0.15 {
                // Sync snap — async silentBufferFill raced Feed claim and felt “seconds.”
                player.seek(
                    to: .zero,
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                )
            } else if !ready {
                rewindParkedForReuse(postID: id)
            }
        }
        #if DEBUG
        print("[R2Playback] feedReturnKeep=\(keep.count) slots=\(slots.count)")
        #endif
    }

    /// Soft-silence every buffered player. Keeps items for instant claim.
    /// Mid-clip Feed→Sparks handoff slots stay muted and keep decoding if already rolling —
    /// never restart a paused continuing (that flashed old film / leaked audio mid-session).
    /// Close / tab leave must use `hardSilenceAllBuffered` instead.
    func silenceAllBuffered() {
        for (id, slot) in slots {
            let p = slot.player
            p.isMuted = true
            p.volume = 0
            if continuingIDs.contains(id) {
                // Already decoding for open handoff — leave rate alone. Do not safePlay.
                continue
            }
            p.pause()
            p.rate = 0
        }
    }

    /// Tab leave / Search browse — pause+mute **every** warm slot, including continuing.
    /// Continuing decode is only for Feed→Sparks handoff, never while browsing another surface.
    /// Also silences claimed (in-use) players — the active Sparks page removes them from
    /// `slots`, so slot-only silence was missing the film that was actually playing.
    func hardSilenceAllBuffered() {
        continuingIDs.removeAll(keepingCapacity: true)
        for (_, slot) in slots {
            let p = slot.player
            p.pause()
            p.isMuted = true
            p.volume = 0
            p.rate = 0
        }
        for (_, player) in claimedPlayers {
            player.pause()
            player.isMuted = true
            player.volume = 0
            player.rate = 0
        }
    }

    /// Pause only warm slots that are still producing rate (page-change ghost audio).
    /// Leaves silent t≈0 buffers and mid-clip handoff slots untouched.
    func silencePlayingBuffered() {
        for (id, slot) in slots {
            if continuingIDs.contains(id) { continue }
            let p = slot.player
            if p.rate > 0.01
                || p.timeControlStatus == .playing
                || p.timeControlStatus == .waitingToPlayAtSpecifiedRate
                || (!p.isMuted && p.volume > 0.01) {
                p.pause()
                p.isMuted = true
                p.volume = 0
                p.rate = 0
            }
        }
    }

    /// Warm a single post by id+url (feed card mount / slug theater).
    /// Default **light** — deep preroll is reserved for the focus window (memory).
    /// Focus / tip jumps the concurrent-warm queue so under-finger beats ahead neighbors.
    func warmSingle(postID: String, url: URL, deep: Bool = false, prioritize: Bool = false) {
        let boost = prioritize || FeedVideoFocus.shared.matchesPostID(postID)
        if slots[postID] != nil || inUse.contains(postID) || warming.contains(postID) {
            // Already parked / claimed / queued — boost focus so it steals the next free slot.
            if boost { boostWarmPriority(postID: postID) }
            return
        }
        if boost { pendingPriorityWarms.insert(postID) }
        Task {
            await warm(postID: postID, sourceURL: url, deepPreroll: deep, prioritize: boost)
        }
    }

    /// Focus/tip: move this id to the front of the warm waiter queue (no second CDN GET).
    func boostWarmPriority(postID: String) {
        guard !postID.isEmpty else { return }
        pendingPriorityWarms.insert(postID)
        if let idx = warmWaiters.firstIndex(where: { $0.postID == postID }), idx > 0 {
            let waiter = warmWaiters.remove(at: idx)
            warmWaiters.insert(waiter, at: 0)
        }
    }

    /// True while a warm Task is still building a parked player for this id.
    func isWarming(postID: String) -> Bool {
        warming.contains(postID)
    }

    /// True if parked or actively warming (claim may succeed shortly).
    func hasWarmOrInflight(postID: String) -> Bool {
        slots[postID] != nil || warming.contains(postID)
    }

    /// True when a parked or claimed player is asset-ready (decoded / readyToPlay).
    /// Never treat bare `inUse` as ready — cold installs used to markInUse with an empty
    /// AVPlayer, which lied to Feed mount gates and painted black until settle/play.
    /// This is **not** layer-paint proof — callers still forcePausedLayerPaint after attach.
    func isReadyAtStart(postID: String) -> Bool {
        let player: AVPlayer?
        if let claimed = claimedPlayers[postID] {
            player = claimed
        } else if let slot = slots[postID] {
            player = slot.player
        } else {
            return false
        }
        guard let player, let item = player.currentItem else { return false }
        if player.status == .failed || item.status == .failed { return false }
        return item.status == .readyToPlay || player.status == .readyToPlay
    }

    /// After attaching a paused warm player to `AVPlayerLayer`, force frame 0 onto
    /// the layer while staying muted. Pool preroll runs *before* layer attach;
    /// `preroll` alone often leaves Feed black until settle/`play()`. A one-frame
    /// muted play pulse is what actually paints AVPlayerLayer on current iOS.
    static func forcePausedLayerPaint(_ player: AVPlayer) {
        guard player.currentItem?.status == .readyToPlay || player.status == .readyToPlay else {
            return
        }
        // Already playing (layer attached late) — leave rate alone; AVPlayerLayer rebind
        // in MatteryaPlayerUIView handles compositing. Do not pause a live Feed kick.
        guard player.rate < 0.01 else { return }
        player.isMuted = true
        player.volume = 0
        player.preroll(atRate: 1.0) { _ in
            DispatchQueue.main.async {
                guard player.rate < 0.05 else { return }
                player.isMuted = true
                player.volume = 0
                // One-frame pulse — preroll buffers decode; play commits pixels to the layer.
                player.play()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.032) {
                    guard player.rate < 1.05 else { return }
                    player.pause()
                    player.rate = 0
                    player.isMuted = true
                    player.volume = 0
                }
            }
        }
    }

    /// Block until parked/claimed players are asset-ready (or timeout).
    /// Does not treat bare `inUse` as success — that raced cold black mounts.
    func awaitReady(postIDs: [String], timeout: TimeInterval = 1.8) async {
        guard !postIDs.isEmpty else { return }
        let deadline = Date().addingTimeInterval(timeout)
        for id in postIDs {
            while Date() < deadline {
                if isReadyAtStart(postID: id) { break }
                // Owned by another cell with no ready player yet — stop waiting this id.
                if inUse.contains(id), claimedPlayers[id] == nil, slots[id] == nil { break }
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
    }

    // MARK: - Private

    private func acquireWarmSlot(postID: String, prioritize: Bool = false) async {
        if activeWarms < MediaBudget.maxConcurrentWarms {
            activeWarms += 1
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let waiter = WarmWaiter(postID: postID, cont: cont)
            if prioritize {
                warmWaiters.insert(waiter, at: 0)
            } else {
                warmWaiters.append(waiter)
            }
        }
        activeWarms += 1
    }

    private func releaseWarmSlot() {
        activeWarms = max(0, activeWarms - 1)
        if !warmWaiters.isEmpty {
            warmWaiters.removeFirst().cont.resume()
        }
    }

    /// True when this warm should jump the queue (tip / focus under finger).
    private func shouldPrioritizeWarm(postID: String, flag: Bool) -> Bool {
        if flag { return true }
        if pendingPriorityWarms.contains(postID) { return true }
        return FeedVideoFocus.shared.matchesPostID(postID)
    }

    private func warm(
        postID: String,
        sourceURL: URL,
        deepPreroll: Bool,
        allowPlaybackRetry: Bool = true,
        prioritize: Bool = false
    ) async {
        if slots[postID] != nil || inUse.contains(postID) { return }
        guard !warming.contains(postID) else { return }
        // Bunny-only: never warm a known CDN miss (unsynced LongForm).
        if MediaURLResolver.bunnyOnlyNoR2Backup,
           BunnyHotPathGate.shared.isMissing(url: sourceURL)
            || BunnyHotPathGate.shared.isMissing(postID: postID) {
            return
        }
        warming.insert(postID)
        // Bunny hot path: resolve sync (no await) so we grab a warm slot immediately.
        // Async playbackConfiguration was adding hops before every ahead card.
        let configuration: MediaPlaybackConfiguration
        if MediaURLResolver.looksLikeBunnyCDNURL(sourceURL) {
            configuration = MediaPlaybackConfiguration(url: sourceURL, headers: nil)
        } else if let bunny = MediaURLResolver.bunnyCDNURL(rewriting: sourceURL) {
            configuration = MediaPlaybackConfiguration(url: bunny, headers: nil)
        } else {
            configuration = await MediaURLResolver.playbackConfiguration(
                for: sourceURL,
                postID: postID
            )
        }
        let playURL = configuration.url
        if slots[postID] != nil || inUse.contains(postID) {
            warming.remove(postID)
            pendingPriorityWarms.remove(postID)
            return
        }
        if MediaURLResolver.bunnyOnlyNoR2Backup,
           BunnyHotPathGate.shared.isMissing(url: playURL) {
            warming.remove(postID)
            pendingPriorityWarms.remove(postID)
            return
        }
        // LongForm unsynced → 404 after multi-second hang. Ahead: probe only.
        // Focus/tip (prioritize): still warm — fail fast via AV .failed → markMissing.
        let jump = shouldPrioritizeWarm(postID: postID, flag: prioritize)
        if MediaURLResolver.bunnyOnlyNoR2Backup,
           !jump,
           BunnyHotPathGate.shared.shouldDeferWarm(url: playURL) {
            warming.remove(postID)
            pendingPriorityWarms.remove(postID)
            BunnyHotPathGate.shared.probeURL(playURL, postID: postID)
            return
        }
        if MediaURLResolver.isBlockedR2PublicURL(playURL) {
            warming.remove(postID)
            pendingPriorityWarms.remove(postID)
            return
        }

        await acquireWarmSlot(postID: postID, prioritize: jump)
        defer {
            warming.remove(postID)
            pendingPriorityWarms.remove(postID)
            releaseWarmSlot()
        }
        // Re-check after waiting in the warm queue — another pass may have filled the slot.
        if slots[postID] != nil || inUse.contains(postID) { return }

        // AVPlayerItem loads playable/duration itself — avoid deprecated loadValuesAsynchronously.
        // Bunny: plain HTTPS AVURLAsset (fastest). R2 presigns need matterya-r2:// proxy.
        let isStream = MediaURLResolver.isCloudflareStreamURL(playURL)
        let isBunny = MediaURLResolver.looksLikeBunnyCDNURL(playURL)
        let item: AVPlayerItem
        let retainedLoader: R2PresignedResourceLoader?
        if isStream || isBunny {
            let asset = AVURLAsset(
                url: playURL,
                options: [
                    AVURLAssetAllowsCellularAccessKey: true,
                    AVURLAssetAllowsExpensiveNetworkAccessKey: true,
                    AVURLAssetAllowsConstrainedNetworkAccessKey: true,
                ]
            )
            item = AVPlayerItem(asset: asset)
            retainedLoader = nil
        } else if let headers = configuration.headers, !headers.isEmpty,
                  !ArchiveVideoPlayback.isArchiveURL(playURL),
                  !R2PresignedPlayback.needsProxy(playURL) {
            let asset = AVURLAsset(
                url: playURL,
                options: ["AVURLAssetHTTPHeaderFieldsKey": headers]
            )
            item = AVPlayerItem(asset: asset)
            retainedLoader = nil
        } else {
            let (asset, loader) = R2PresignedPlayback.makeAsset(for: playURL)
            item = AVPlayerItem(asset: asset)
            retainedLoader = loader
        }

        if slots[postID] != nil || inUse.contains(postID) {
            return
        }
        // Stream: short forward buffer — CDN adaptive ladder starts in ~1 segment.
        // R2 MP4: deeper buffer so first frame + audio are ready before enter-frame.
        if isStream {
            item.preferredForwardBufferDuration = deepPreroll ? 1.0 : 0.6
            item.preferredPeakBitRate = deepPreroll ? 1_400_000 : 900_000
        } else {
            // FIRST-FRAME warm only — tiny buffer + low peak (one Bunny RTT).
            item.preferredForwardBufferDuration = deepPreroll
                ? MediaBudget.forwardBufferDeep
                : MediaBudget.forwardBufferLight
            item.preferredPeakBitRate = deepPreroll
                ? MediaBudget.peakBitRateDeep
                : MediaBudget.peakBitRateLight
        }
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        // Prefer early media over perfect stall-avoidance while parked.
        // 540p ladder while warm — first frame lands faster; deepen on claim.
        if #available(iOS 15.0, *) {
            item.preferredMaximumResolution = CGSize(width: 540, height: 960)
        }

        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.volume = 0
        player.automaticallyWaitsToMinimizeStalling = false
        // .none so DidPlayToEndTime still fires after claim (feed Sparks can loop).
        player.actionAtItemEnd = .none
        player.pause()

        if slots[postID] != nil || inUse.contains(postID) {
            player.replaceCurrentItem(with: nil)
            return
        }

        while slots.count >= maxSlots {
            // Prefer far tails outside keep. If the rolling 15 already fills every slot,
            // drop the oldest parked inside keep (not tip/in-use/continuing) so the window
            // can roll forward as the finger advances.
            let outsideKeep = slots
                .filter { $0.key != postID }
                .filter {
                    !lastKeepIDs.contains($0.key)
                        && !inUse.contains($0.key)
                        && !continuingIDs.contains($0.key)
                }
                .min(by: { $0.value.parkedAt < $1.value.parkedAt })?
                .key
            let victim: String?
            if let outsideKeep {
                victim = outsideKeep
            } else {
                victim = slots
                    .filter { $0.key != postID }
                    .filter {
                        !inUse.contains($0.key)
                            && !continuingIDs.contains($0.key)
                            && !pendingPriorityWarms.contains($0.key)
                    }
                    .min(by: { $0.value.parkedAt < $1.value.parkedAt })?
                    .key
            }
            if let victim {
                evict(victim)
            } else {
                break
            }
        }

        MediaPlaybackCoordinator.shared.register(player)
        slots[postID] = Slot(
            postID: postID,
            player: player,
            parkedAt: Date(),
            r2ResourceLoader: retainedLoader
        )
        // Await first-frame fill WHILE holding the concurrent warm slot.
        // Fire-and-forget freed the slot early → N AVPlayers raced Bunny QUIC,
        // every adopt stayed ready=false, tip waited until enter-frame.
        // Tip finishes paused at t≈0; then next warm starts (Instagram ahead).
        let deep = deepPreroll
        let src = playURL
        let allowLegacyR2 = allowPlaybackRetry && !MediaURLResolver.bunnyOnlyNoR2Backup
        let ok: Bool
        if deep {
            ok = await silentBufferFill(postID: postID, player: player)
        } else {
            ok = await lightReady(postID: postID, player: player)
        }
        if ok {
            BunnyHotPathGate.shared.markOK(url: src)
            return
        }

        let itemFailed =
            player.status == .failed || player.currentItem?.status == .failed
        // Soft timeout: leave the slot loading; next neighbor may still warm.
        guard itemFailed else { return }

        // Bunny-only: drop the dead slot + gate Feed so unsynced LongForm is skipped.
        if MediaURLResolver.bunnyOnlyNoR2Backup {
            BunnyHotPathGate.shared.markMissing(url: src, postID: postID)
            if let bunny = MediaURLResolver.bunnyCDNURL(rewriting: src) {
                BunnyHotPathGate.shared.markMissing(url: bunny, postID: postID)
            }
            evict(postID)
            return
        }

        let canRetryHost = MediaURLResolver.looksLikeR2HostedURL(src)
            || MediaURLResolver.looksLikeBunnyCDNURL(src)
        let isFocus = FeedVideoFocus.shared.matchesPostID(postID)
        guard allowLegacyR2, canRetryHost, isFocus else {
            evict(postID)
            return
        }

        await R2PlaybackResolver.shared.invalidate(postID: postID)
        guard let live = await R2PlaybackResolver.shared.playURL(
            postID: postID,
            fallback: nil,
            priority: .focus
        ),
              !MediaURLResolver.isBlockedR2PublicURL(live),
              live.absoluteString != src.absoluteString
        else {
            evict(postID)
            return
        }
        evict(postID)
        await warm(
            postID: postID,
            sourceURL: live,
            deepPreroll: deep,
            allowPlaybackRetry: false,
            prioritize: true
        )
    }

    /// Outer bulk ring — asset loads + seek 0, no full preroll (saves CPU for deep neighbors).
    /// Returns false when the item died (caller may one-shot /v1/playback retry).
    @discardableResult
    private func lightReady(postID: String, player: AVPlayer) async -> Bool {
        // ~2.4s — soft timeout must NOT trip R2; give Bunny Range time on cell.
        for _ in 0..<60 {
            guard isParked(postID: postID, player: player) else { return true }
            if player.currentItem == nil || player.status == .failed
                || player.currentItem?.status == .failed {
                evict(postID)
                return false
            }
            if player.status == .readyToPlay || player.currentItem?.status == .readyToPlay {
                player.isMuted = true
                player.volume = 0
                player.rate = 0
                if !Self.isAtStart(player, epsilon: 0.08) {
                    _ = await player.seek(
                        to: .zero,
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    )
                }
                player.pause()
                player.rate = 0
                return true
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        // Soft timeout — slot stays; caller must not REST-retry (Bunny still loading).
        return false
    }

    /// Decode first frame + fill forward buffer **without advancing playhead**.
    /// Previous path free-played ~0.7s then seeked back → every swipe showed mid-clip then jumped to 0.
    /// Returns false when the item died (403 / unavailable) so warm can re-resolve once.
    @discardableResult
    private func silentBufferFill(postID: String, player: AVPlayer) async -> Bool {
        await silentRewindCore(
            postID: postID,
            player: player,
            stillOwned: { self.isParked(postID: postID, player: player) },
            onDead: { self.evict(postID) }
        )
    }

    /// Same rewind for a player still claimed by an off-screen Sparks cell.
    @discardableResult
    private func silentRewindInPlace(postID: String, player: AVPlayer) async -> Bool {
        await silentRewindCore(
            postID: postID,
            player: player,
            stillOwned: { self.claimedPlayers[postID] === player || self.isParked(postID: postID, player: player) },
            onDead: { /* keep claimed — install path recovers */ }
        )
    }

    @discardableResult
    private func silentRewindCore(
        postID: String,
        player: AVPlayer,
        stillOwned: @escaping () -> Bool,
        onDead: @escaping () -> Void
    ) async -> Bool {
        // ~2.4s — soft timeout leaves the slot loading (no /v1/playback). Hard .failed
        // still returns false quickly inside the loop for focus R2.
        for _ in 0..<60 {
            guard stillOwned() else { return true }
            if player.currentItem == nil {
                onDead()
                return false
            }
            if player.status == .failed || player.currentItem?.status == .failed {
                onDead()
                return false
            }
            if player.status == .readyToPlay || player.currentItem?.status == .readyToPlay {
                player.isMuted = true
                player.volume = 0
                player.rate = 0
                // Keep a decoded first frame when already near start — re-seeking to 0
                // wipes the paint buffer and every claim flashes black until re-decode.
                if !Self.isAtStart(player, epsilon: 0.08) {
                    _ = await player.seek(
                        to: .zero,
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    )
                    guard stillOwned() else { return true }
                }

                // Claimable on readyToPlay — do NOT await preroll (that was multi-second
                // Bunny Range before any Feed card could claim). Deepen after claim/play.
                player.pause()
                player.rate = 0
                player.isMuted = true
                player.volume = 0
                // Seed Spark feed card height before the cell paints (landscape → 16:9).
                if let item = player.currentItem {
                    let size = item.presentationSize
                    if size.width > 2, size.height > 2 {
                        SparkFeedAspectCache.store(postID, aspect: size.width / size.height)
                    }
                }
                // Optional background preroll — never blocks claimWhenReady / adopt.
                let captured = player
                Task { @MainActor in
                    guard stillOwned() else { return }
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        captured.preroll(atRate: 1.0) { _ in cont.resume() }
                    }
                    captured.pause()
                    captured.rate = 0
                    captured.isMuted = true
                    captured.volume = 0
                }
                return true
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        // Soft timeout — keep loading; hard 404 hits .failed above for focus R2.
        return false
    }

    /// True when playhead is already at the start (no seek needed on claim).
    static func isAtStart(_ player: AVPlayer, epsilon: Double = 0.05) -> Bool {
        let t = player.currentTime().seconds
        return t.isFinite && t >= 0 && t < epsilon
    }

    private func evict(_ postID: String) {
        guard let slot = slots.removeValue(forKey: postID) else { return }
        slot.player.pause()
        slot.player.isMuted = true
        slot.player.volume = 0
        slot.player.replaceCurrentItem(with: nil)
        MediaPlaybackCoordinator.shared.unregister(slot.player)
    }
}
