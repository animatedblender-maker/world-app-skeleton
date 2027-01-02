import AVFoundation
import Foundation

/// Sole film pool for Feed + Sparks + Hubs (matterya-video-spec §4).
/// Progressive Bunny MP4 only. Tip + neighbors warm to paused frame 0; claim is ready-only.
@MainActor
final class BunnyFilmEngine {
    static let shared = BunnyFilmEngine()

    struct PostRef: Hashable {
        let postID: String
        let url: URL
    }

    private struct Slot {
        let player: AVPlayer
        var parkedAt: Date
    }

    private var slots: [String: Slot] = [:]
    private var claimed: [String: AVPlayer] = [:]
    private var warming = Set<String>()
    /// Known Bunny misses / hard-deny — never re-warm (prepare loops used to spam).
    private var warmDeniedIDs = Set<String>()
    /// Log longformProbe / gate once per id (DEBUG).
    private var warmSkipLogged = Set<String>()
    private var keepIDs = Set<String>()
    private var priorityIDs = Set<String>()
    private var activeWarms = 0
    private var warmWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeSurface: BunnyFilmBudget.Surface = .feed

    private init() {}

    /// True when warm will no-op (CDN miss). Callers must stop retry loops.
    func isWarmBlocked(postID: String, url: URL? = nil) -> Bool {
        if warmDeniedIDs.contains(postID) { return true }
        if BunnyHotPathGate.shared.isMissing(postID: postID) { return true }
        if let url {
            let play = MediaURLResolver.bunnyCDNURL(rewriting: url) ?? url
            if BunnyHotPathGate.shared.isMissing(url: play) { return true }
        }
        return false
    }

    func noteWarmDenied(postID: String) {
        guard !postID.isEmpty else { return }
        warmDeniedIDs.insert(postID)
    }

    // MARK: - Window

    func prepare(posts: [PostRef], tipIndex: Int, surface: BunnyFilmBudget.Surface) {
        guard BunnyFilmBudget.engineEnabled else { return }
        guard !posts.isEmpty else { return }
        let surfaceChanged = activeSurface != surface
        activeSurface = surface
        let tip = max(0, min(tipIndex, posts.count - 1))
        let ahead = BunnyFilmBudget.ahead(for: surface)
        let behind = BunnyFilmBudget.behind
        let deepTip = BunnyFilmBudget.deepTip(for: surface)

        var keep = Set<String>()
        let lo = max(0, tip - behind)
        let hi = min(posts.count - 1, tip + ahead)
        for i in lo...hi { keep.insert(posts[i].postID) }
        keepIDs = keep
        priorityIDs = Set(posts[tip...min(posts.count - 1, tip + deepTip)].map(\.postID))

        // Same surface: keep ready first-frames (Feed scroll-back). Surface change
        // (Feed→Sparks): free the pool so Sparks swipe is instant — holding Feed ready
        // slots starved Sparks warm and froze the pager for seconds.
        for id in Array(slots.keys) where !keep.contains(id) && claimed[id] == nil {
            if priorityIDs.contains(id) { continue }
            if !surfaceChanged, let p = slots[id]?.player, itemReady(p) { continue }
            evict(id)
        }
        // Over cap: soft slots first, then stale claimed outside keep (Feed/Sparks
        // cells used to leave claimed forever → slots=0 claimed=cap → black + crash).
        let cap = BunnyFilmBudget.maxSlots(for: surface)
        while slots.count + claimed.count > cap {
            if let victim = oldestEvictablePreferSoft() {
                evict(victim)
                continue
            }
            if let stale = oldestStaleClaim(except: posts[tip].postID) {
                disposeClaim(stale)
                continue
            }
            break
        }

        // Tip deep first, then neighbors.
        for offset in 0...ahead {
            let i = tip + offset
            guard posts.indices.contains(i) else { break }
            let ref = posts[i]
            let deep = offset <= deepTip
            warm(postID: ref.postID, url: ref.url, deep: deep, prioritize: offset == 0)
        }
        if tip - 1 >= 0 {
            let ref = posts[tip - 1]
            warm(postID: ref.postID, url: ref.url, deep: false, prioritize: false)
        }
    }

    func warm(postID: String, url: URL, deep: Bool = true, prioritize: Bool = false) {
        guard BunnyFilmBudget.engineEnabled else { return }
        guard !postID.isEmpty else { return }
        if warmDeniedIDs.contains(postID) { return }
        if prioritize { priorityIDs.insert(postID) }
        if slots[postID] != nil || claimed[postID] != nil || warming.contains(postID) {
            return
        }
        let play = MediaURLResolver.bunnyCDNURL(rewriting: url) ?? url
        if BunnyHotPathGate.shared.isMissing(postID: postID)
            || BunnyHotPathGate.shared.isMissing(url: play) {
            warmDeniedIDs.insert(postID)
            #if DEBUG
            if warmSkipLogged.insert(postID).inserted {
                print("[BunnyFilm] warmSkip=\(postID.prefix(8)) reason=gate")
            }
            #endif
            return
        }
        // LongForm Bunny 404s stole splash/scroll slots. Tip + prioritized neighbors
        // still warm (Hubs-on-Feed was cold until probe finished → "takes a while").
        if BunnyHotPathGate.shared.shouldDeferWarm(url: play) {
            BunnyHotPathGate.shared.probeURL(play, postID: postID)
            let isTip = FeedVideoFocus.shared.matchesPostID(postID)
            if !isTip, !prioritize {
                #if DEBUG
                if warmSkipLogged.insert("probe:\(postID)").inserted {
                    print("[BunnyFilm] warmSkip=\(postID.prefix(8)) reason=longformProbe")
                }
                #endif
                return
            }
        }
        // Accept Bunny CDN + matterya hosts + any https progressive (Feed URLs vary).
        let host = play.host?.lowercased() ?? ""
        let okHost = MediaURLResolver.looksLikeBunnyCDNURL(play)
            || host.contains("matterya.com")
            || host.contains("b-cdn.net")
            || play.scheme?.hasPrefix("http") == true
        guard okHost else {
            warmDeniedIDs.insert(postID)
            #if DEBUG
            if warmSkipLogged.insert(postID).inserted {
                print("[BunnyFilm] warmSkip=\(postID.prefix(8)) reason=notBunny host=\(play.host ?? "?")")
            }
            #endif
            return
        }
        warming.insert(postID)
        Task { await self.runWarm(postID: postID, playURL: play, deep: deep, prioritize: prioritize) }
    }

    func hasPlayer(_ postID: String) -> Bool {
        slots[postID] != nil || claimed[postID] != nil || warming.contains(postID)
    }

    func isWarming(_ postID: String) -> Bool {
        warming.contains(postID)
    }

    func isReady(_ postID: String) -> Bool {
        playerIfReady(postID) != nil
    }

    /// Parked or claimed players that already have frame 0 (`readyToPlay`).
    func readyCount() -> Int {
        var seen = Set<String>()
        var n = 0
        for (id, slot) in slots where seen.insert(id).inserted && itemReady(slot.player) {
            n += 1
        }
        for (id, player) in claimed where seen.insert(id).inserted && itemReady(player) {
            n += 1
        }
        return n
    }

    func readyPostIDs() -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for (id, slot) in slots where seen.insert(id).inserted && itemReady(slot.player) {
            out.append(id)
        }
        for (id, player) in claimed where seen.insert(id).inserted && itemReady(player) {
            out.append(id)
        }
        return out
    }

    func playerIfReady(_ postID: String) -> AVPlayer? {
        if let p = claimed[postID], itemReady(p) { return p }
        if let p = slots[postID]?.player, itemReady(p) { return p }
        return nil
    }

    /// Parked or claimed (for handoff lookups).
    func parkedPlayer(for postID: String) -> AVPlayer? {
        slots[postID]?.player ?? claimed[postID]
    }

    /// Ready-only claim. Nil while still warming.
    func claim(_ postID: String) -> AVPlayer? {
        // Auto-park other claimed tips so Sparks cells that stay mounted cannot
        // fill the pool (slots=0 claimed=cap → black + jetsam). Skip continue IDs.
        for id in Array(claimed.keys) where id != postID {
            if keepIDs.contains(id) || priorityIDs.contains(id) { continue }
            if let p = claimed.removeValue(forKey: id) {
                p.pause()
                p.isMuted = true
                p.volume = 0
                p.rate = 0
                slots[id] = Slot(player: p, parkedAt: Date())
                #if DEBUG
                print("[BunnyFilm] autoPark=\(id.prefix(8)) forClaim=\(postID.prefix(8))")
                #endif
            }
        }
        if let existing = claimed[postID] {
            guard itemReady(existing) else { return nil }
            return existing
        }
        guard let slot = slots.removeValue(forKey: postID) else { return nil }
        let player = slot.player
        guard itemReady(player) else {
            slots[postID] = slot
            return nil
        }
        let wasPlaying = player.rate >= 0.05
        claimed[postID] = player
        deepenForPlay(player)
        // Feed→Sparks handoff: keep audible if already rolling — don't mute the live tip.
        if !wasPlaying {
            player.isMuted = true
            player.volume = 0
        }
        print("[BunnyFilm] claim=\(postID.prefix(8)) ready=true playing=\(wasPlaying) t=\(String(format: "%.2f", player.currentTime().seconds))")
        return player
    }

    /// Tip must never stay black: cold open when pool is late. Skips known 404s.
    /// Never create a second AVPlayer while a soft/claimed/warming instance exists.
    func coldClaim(postID: String, url: URL) -> AVPlayer? {
        let play = MediaURLResolver.bunnyCDNURL(rewriting: url) ?? url
        if warmDeniedIDs.contains(postID)
            || BunnyHotPathGate.shared.isMissing(postID: postID)
            || BunnyHotPathGate.shared.isMissing(url: play) {
            warmDeniedIDs.insert(postID)
            return nil
        }
        if let existing = claimed[postID], existing.currentItem != nil {
            return existing
        }
        if let slot = slots.removeValue(forKey: postID) {
            claimed[postID] = slot.player
            print("[BunnyFilm] promoteSoft=\(postID.prefix(8)) ready=\(itemReady(slot.player))")
            return slot.player
        }
        // In-flight warm: wait path should awaitReady — do not spawn a twin player.
        if warming.contains(postID) {
            #if DEBUG
            if warmSkipLogged.insert("coldSkip:\(postID)").inserted {
                print("[BunnyFilm] coldSkip=\(postID.prefix(8)) reason=warming")
            }
            #endif
            return nil
        }
        // Cap hard — coldClaim used to ignore claimed count → PlayerRemoteXPC + jetsam.
        let cap = BunnyFilmBudget.maxSlots(for: activeSurface)
        while slots.count + claimed.count >= cap {
            if let victim = oldestEvictablePreferSoft() {
                evict(victim)
                continue
            }
            if let stale = oldestStaleClaim(except: postID) {
                disposeClaim(stale)
                continue
            }
            #if DEBUG
            print("[BunnyFilm] coldSkip=\(postID.prefix(8)) reason=cap slots=\(slots.count) claimed=\(claimed.count)")
            #endif
            return nil
        }
        let asset = AVURLAsset(url: play)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = BunnyFilmBudget.forwardBufferWarm
        item.preferredPeakBitRate = BunnyFilmBudget.peakBitRateWarm
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false
        player.isMuted = true
        player.volume = 0
        player.actionAtItemEnd = .none
        claimed[postID] = player
        MediaPlaybackCoordinator.shared.register(player)
        print("[BunnyFilm] coldClaim id=\(postID.prefix(8))")
        return player
    }

    func adoptReady(postID: String, player: AVPlayer) {
        guard itemReady(player) else { return }
        if claimed[postID] === player || slots[postID]?.player === player { return }
        if let old = slots.removeValue(forKey: postID), old.player !== player {
            old.player.pause()
            old.player.replaceCurrentItem(with: nil)
            MediaPlaybackCoordinator.shared.unregister(old.player)
        }
        if let old = claimed.removeValue(forKey: postID), old !== player {
            old.pause()
            old.replaceCurrentItem(with: nil)
            MediaPlaybackCoordinator.shared.unregister(old)
        }
        warming.remove(postID)
        MediaPlaybackCoordinator.shared.register(player)
        claimed[postID] = player
        deepenForPlay(player)
        player.isMuted = true
        player.volume = 0
        print("[BunnyFilm] adopt=\(postID.prefix(8))")
    }

    func park(_ postID: String, player: AVPlayer, continuing: Bool = false) {
        claimed.removeValue(forKey: postID)
        MediaPlaybackCoordinator.shared.register(player)
        if continuing {
            // Feed→Sparks: keep playhead + rate — never rewind / never pause the handoff.
            slots[postID] = Slot(player: player, parkedAt: Date())
            print("[BunnyFilm] parkContinue=\(postID.prefix(8)) t=\(String(format: "%.2f", player.currentTime().seconds)) rate=\(String(format: "%.2f", player.rate)) slots=\(slots.count) claimed=\(claimed.count)")
            return
        }
        player.pause()
        player.isMuted = true
        player.volume = 0
        player.rate = 0
        slots[postID] = Slot(player: player, parkedAt: Date())
        #if DEBUG
        print("[BunnyFilm] park=\(postID.prefix(8)) slots=\(slots.count) claimed=\(claimed.count)")
        #endif
        // Already frame-0 ready — skip seek/preroll (that re-entry logged warmSoft churn).
        if itemReady(player), Self.isAtStart(player) {
            Self.forcePausedLayerPaint(player)
            return
        }
        Task { await self.seekToStartAndPaint(postID: postID, player: player) }
    }

    /// Pull a live Feed tip into continuing park (same second, same AVPlayer).
    @discardableResult
    func handoffFromLive(postID: String, player: AVPlayer?) -> AVPlayer? {
        let live = player ?? claimed[postID] ?? slots[postID]?.player
        guard let live, live.currentItem != nil else { return nil }
        park(postID, player: live, continuing: true)
        return live
    }

    func releaseClaim(_ postID: String) {
        claimed.removeValue(forKey: postID)
    }

    func silenceAll(hard: Bool) {
        for (_, slot) in slots {
            let p = slot.player
            p.isMuted = true
            p.volume = 0
            if hard || p.rate > 0.01 {
                p.pause()
                p.rate = 0
            }
        }
        for (_, p) in claimed {
            p.isMuted = true
            p.volume = 0
            if hard || p.rate > 0.01 {
                p.pause()
                p.rate = 0
            }
        }
    }

    /// Sparks→Feed: mute all; pause only IDs outside the continue set so tip keep
    /// buffers stay at playhead (rate preserved) for unlock remount/handoff.
    func silencePreservingContinue(_ continuing: Set<String>) {
        for (id, slot) in slots {
            let p = slot.player
            p.isMuted = true
            p.volume = 0
            if !continuing.contains(id), p.rate > 0.01 {
                p.pause()
                p.rate = 0
            }
        }
        for (id, p) in claimed {
            p.isMuted = true
            p.volume = 0
            if !continuing.contains(id), p.rate > 0.01 {
                p.pause()
                p.rate = 0
            }
        }
    }

    /// Mute/pause everyone except Feed-return keep set (tip + neighbors stay claimable).
    func silenceExcept(keeping ids: Set<String>) {
        for (id, slot) in slots where !ids.contains(id) {
            let p = slot.player
            p.isMuted = true
            p.volume = 0
            if p.rate > 0.01 {
                p.pause()
                p.rate = 0
            }
        }
        for (id, p) in claimed where !ids.contains(id) {
            p.isMuted = true
            p.volume = 0
            if p.rate > 0.01 {
                p.pause()
                p.rate = 0
            }
        }
    }

    /// Sparks→Feed: switch surface, keep tip/focus slots, drop Sparks-only ahead.
    func prepareForFeedReturn(keeping ids: Set<String>) {
        activeSurface = .feed
        keepIDs = ids
        priorityIDs = ids
        for id in Array(slots.keys) where !ids.contains(id) && claimed[id] == nil {
            evict(id)
        }
        let cap = BunnyFilmBudget.maxSlots(for: .feed)
        while slots.count + claimed.count > cap, let victim = oldestEvictablePreferSoft() {
            if ids.contains(victim) { break }
            evict(victim)
        }
        print("[BunnyFilm] feedReturn keep=\(ids.count) slots=\(slots.count) claimed=\(claimed.count)")
    }

    /// Focus kick: soft-solo tip. Do not hard-pause warm slots (that starved neighbors /
    /// raced the tip back to frame 0 when election flipped).
    func makeAudibleSolo(_ keep: AVPlayer) {
        // Never unmute / solo while the app is in the switcher or background.
        if MediaPlaybackCoordinator.shared.blocksPlaybackWhileInactive {
            keep.pause()
            keep.rate = 0
            keep.isMuted = true
            keep.volume = 0
            return
        }
        MediaPlaybackCoordinator.shared.yieldContinuousHubsForSparks()
        _ = MediaPlaybackCoordinator.shared.soloSparkAudio(keeping: keep, aggressive: false)
        for (_, p) in claimed {
            guard p !== keep else { continue }
            if p.rate > 0.01 {
                p.pause()
                p.rate = 0
            }
            p.isMuted = true
            p.volume = 0
        }
        // Parked warm slots: mute only — keep decoded frame 0 for the next enter.
        for (_, slot) in slots {
            let p = slot.player
            guard p !== keep else { continue }
            p.isMuted = true
            p.volume = 0
            if p.rate > 0.01 {
                p.pause()
                p.rate = 0
            }
        }
    }

    func awaitReady(postIDs: [String], timeout: TimeInterval = 1.5) async {
        let deadline = Date().addingTimeInterval(timeout)
        for id in postIDs {
            while Date() < deadline {
                if isReady(id) { break }
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
    }

    static func forcePausedLayerPaint(
        _ player: AVPlayer,
        generation: UInt64 = 0,
        stillValid: (@MainActor (UInt64) -> Bool)? = nil
    ) {
        guard itemReadyStatic(player), player.rate < 0.01 else { return }
        player.isMuted = true
        player.volume = 0
        player.preroll(atRate: 1.0) { _ in
            DispatchQueue.main.async {
                if let stillValid, !stillValid(generation) { return }
                guard player.rate < 0.05 else { return }
                player.isMuted = true
                player.volume = 0
                player.pause()
                player.rate = 0
            }
        }
    }

    static func isAtStart(_ player: AVPlayer, epsilon: Double = 0.08) -> Bool {
        let t = player.currentTime().seconds
        return t.isFinite && t >= 0 && t < epsilon
    }

    // MARK: - Warm pipeline

    private func runWarm(postID: String, playURL: URL, deep: Bool, prioritize: Bool) async {
        defer {
            warming.remove(postID)
            releaseWarmSlot()
        }
        await acquireWarmSlot(prioritize: prioritize || priorityIDs.contains(postID))
        priorityIDs.remove(postID)

        if slots[postID] != nil || claimed[postID] != nil { return }
        if BunnyHotPathGate.shared.isMissing(url: playURL) { return }

        let asset = AVURLAsset(
            url: playURL,
            options: [
                AVURLAssetAllowsCellularAccessKey: true,
                AVURLAssetAllowsExpensiveNetworkAccessKey: true,
                AVURLAssetAllowsConstrainedNetworkAccessKey: true,
            ]
        )
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = BunnyFilmBudget.forwardBufferWarm
        item.preferredPeakBitRate = BunnyFilmBudget.peakBitRateWarm
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        if #available(iOS 15.0, *) {
            item.preferredMaximumResolution = CGSize(width: 720, height: 1280)
        }

        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.volume = 0
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .none
        player.pause()
        MediaPlaybackCoordinator.shared.register(player)

        // Cap total live players (parked + claimed). Stale claimed must be reclaimable
        // or the pool sticks at slots=0 claimed=cap and every tip goes black.
        let cap = BunnyFilmBudget.maxSlots(for: activeSurface)
        while slots.count + claimed.count >= cap {
            if let victim = oldestEvictable() {
                evict(victim)
                continue
            }
            if let stale = oldestStaleClaim(except: postID) {
                disposeClaim(stale)
                continue
            }
            break
        }
        if slots.count + claimed.count >= cap {
            player.replaceCurrentItem(with: nil)
            MediaPlaybackCoordinator.shared.unregister(player)
            if warmSkipLogged.insert("cap:\(postID)").inserted {
                print("[BunnyFilm] warmSkip=\(postID.prefix(8)) reason=cap slots=\(slots.count) claimed=\(claimed.count) cap=\(cap)")
            }
            return
        }

        slots[postID] = Slot(player: player, parkedAt: Date())
        let ok = await seekToStartAndPaint(postID: postID, player: player)
        if ok {
            BunnyHotPathGate.shared.markOK(url: playURL)
            notePresentationAspect(postID: postID, player: player)
            print("[BunnyFilm] warmOK=\(postID.prefix(8)) ready=\(itemReady(player)) deep=\(deep)")
        } else if player.status == .failed || item.status == .failed {
            BunnyHotPathGate.shared.markMissing(url: playURL, postID: postID)
            warmDeniedIDs.insert(postID)
            evict(postID)
            print("[BunnyFilm] warmFail=\(postID.prefix(8))")
        } else {
            // Soft timeout: keep slot for late readyToPlay — do not evict (that caused
            // warmOK→warmSoft→coldClaim churn). Re-paint when item becomes ready.
            #if DEBUG
            if warmSkipLogged.insert("soft:\(postID)").inserted {
                print("[BunnyFilm] warmSoft=\(postID.prefix(8)) ready=\(itemReady(player))")
            }
            #endif
            Task { @MainActor in
                for _ in 0..<40 {
                    // Sparks overlay owns Bunny — stop Feed late-paint storms that freeze swipe.
                    if FeedVideoFocus.shared.sparksOverlayOpen, self.activeSurface == .feed {
                        return
                    }
                    guard self.owns(postID, player: player) else { return }
                    if self.itemReady(player) {
                        BunnyHotPathGate.shared.markOK(url: playURL)
                        Self.forcePausedLayerPaint(player)
                        self.notePresentationAspect(postID: postID, player: player)
                        print("[BunnyFilm] warmLateOK=\(postID.prefix(8))")
                        return
                    }
                    if player.status == .failed || player.currentItem?.status == .failed {
                        BunnyHotPathGate.shared.markMissing(url: playURL, postID: postID)
                        self.evict(postID)
                        return
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                // Still soft after ~2s — free the slot so tip warms are not starved by
                // a pile of never-ready soft players (cellular warmSoft storms).
                guard self.owns(postID, player: player), !self.itemReady(player) else { return }
                if self.priorityIDs.contains(postID)
                    || FeedVideoFocus.shared.matchesPostID(postID) {
                    return
                }
                self.evict(postID)
            }
        }
    }

    @discardableResult
    private func seekToStartAndPaint(postID: String, player: AVPlayer) async -> Bool {
        for _ in 0..<60 {
            guard owns(postID, player: player) else { return itemReady(player) }
            if player.currentItem == nil || player.status == .failed
                || player.currentItem?.status == .failed {
                return false
            }
            if itemReady(player) {
                player.isMuted = true
                player.volume = 0
                player.rate = 0
                if !Self.isAtStart(player) {
                    _ = await player.seek(
                        to: .zero,
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    )
                    guard owns(postID, player: player) else { return itemReady(player) }
                }
                player.pause()
                player.rate = 0
                player.isMuted = true
                player.volume = 0
                await Self.prerollWithTimeout(player, seconds: 0.9)
                guard owns(postID, player: player) else { return itemReady(player) }
                player.pause()
                player.rate = 0
                player.isMuted = true
                player.volume = 0
                return itemReady(player)
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return itemReady(player)
    }

    private static func prerollWithTimeout(_ player: AVPlayer, seconds: Double) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var resumed = false
            let finish = {
                guard !resumed else { return }
                resumed = true
                cont.resume()
            }
            player.preroll(atRate: 1.0) { _ in
                DispatchQueue.main.async(execute: finish)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: finish)
        }
    }

    private func owns(_ postID: String, player: AVPlayer) -> Bool {
        slots[postID]?.player === player || claimed[postID] === player
    }

    private func itemReady(_ player: AVPlayer) -> Bool {
        Self.itemReadyStatic(player)
    }

    private static func itemReadyStatic(_ player: AVPlayer) -> Bool {
        guard let item = player.currentItem else { return false }
        if player.status == .failed || item.status == .failed { return false }
        return item.status == .readyToPlay || player.status == .readyToPlay
    }

    /// Seed Feed Spark card height before the cell paints (no tall→short jump).
    private func notePresentationAspect(postID: String, player: AVPlayer) {
        guard let item = player.currentItem else { return }
        let size = item.presentationSize
        guard size.width > 2, size.height > 2 else { return }
        SparkFeedAspectCache.storePresentationSize(postID, size: size)
    }

    private func deepenForPlay(_ player: AVPlayer) {
        guard let item = player.currentItem else { return }
        let url = (item.asset as? AVURLAsset)?.url
        let isLong = url.map { MediaURLResolver.isLongFormPlaybackURL($0) } ?? false
        item.preferredForwardBufferDuration = isLong
            ? BunnyFilmBudget.forwardBufferPlayingLong
            : BunnyFilmBudget.forwardBufferPlayingShort
        item.preferredPeakBitRate = BunnyFilmBudget.peakBitRatePlaying
        if #available(iOS 15.0, *) {
            item.preferredMaximumResolution = .zero
        }
        player.automaticallyWaitsToMinimizeStalling = isLong
    }

    private func oldestEvictable() -> String? {
        oldestEvictablePreferSoft()
    }

    /// Prefer dumping soft/not-ready slots before killing a ready first-frame.
    private func oldestEvictablePreferSoft() -> String? {
        let candidates = slots.filter { claimed[$0.key] == nil && !priorityIDs.contains($0.key) }
        let outsideKeep = candidates.filter { !keepIDs.contains($0.key) }
        let pool = outsideKeep.isEmpty ? candidates : outsideKeep
        let soft = pool.filter { !itemReady($0.value.player) }
        if let id = soft.min(by: { $0.value.parkedAt < $1.value.parkedAt })?.key {
            return id
        }
        return pool.min(by: { $0.value.parkedAt < $1.value.parkedAt })?.key
    }

    /// Claimed IDs outside keep/priority — safe to dispose when pool is stuck full.
    private func oldestStaleClaim(except tipID: String) -> String? {
        let stale = claimed.keys.filter {
            $0 != tipID && !keepIDs.contains($0) && !priorityIDs.contains($0)
        }
        return stale.first
    }

    private func disposeClaim(_ postID: String) {
        guard let p = claimed.removeValue(forKey: postID) else { return }
        p.pause()
        p.isMuted = true
        p.volume = 0
        p.rate = 0
        p.replaceCurrentItem(with: nil)
        MediaPlaybackCoordinator.shared.unregister(p)
        #if DEBUG
        print("[BunnyFilm] disposeClaim=\(postID.prefix(8))")
        #endif
    }

    private func evict(_ postID: String) {
        guard let slot = slots.removeValue(forKey: postID) else { return }
        let p = slot.player
        p.pause()
        p.isMuted = true
        p.volume = 0
        p.replaceCurrentItem(with: nil)
        MediaPlaybackCoordinator.shared.unregister(p)
    }

    private func acquireWarmSlot(prioritize: Bool) async {
        let cap = BunnyFilmBudget.maxConcurrentWarms(for: activeSurface)
        if activeWarms < cap {
            activeWarms += 1
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if prioritize {
                warmWaiters.insert(cont, at: 0)
            } else {
                warmWaiters.append(cont)
            }
        }
        activeWarms += 1
    }

    private func releaseWarmSlot() {
        activeWarms = max(0, activeWarms - 1)
        if !warmWaiters.isEmpty {
            warmWaiters.removeFirst().resume()
        }
    }
}
