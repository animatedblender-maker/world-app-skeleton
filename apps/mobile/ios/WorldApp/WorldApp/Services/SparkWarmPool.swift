import AVFoundation
import Foundation

/// Shared Media Engine name — Feed + Sparks/Reels + Hubs.
/// Implementation: **BunnyFilmEngine only**. Legacy AV warm maze deleted.
typealias ReelsPlayerManager = SparkWarmPool
typealias SharedMediaEngine = SparkWarmPool

/// Thin facade over `BunnyFilmEngine`. Keeps call-site API; owns no AVPlayers itself.
@MainActor
final class SparkWarmPool {
    static let shared = SparkWarmPool()

    /// Device RAM budget — caps concurrent AVPlayers (used by Feed/Hubs window sizing).
    enum MediaBudget {
        static var physicalGB: Double {
            Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        }
        static var isConstrained: Bool { physicalGB < 3.6 }
        static var isMid: Bool { physicalGB < 5.6 }

        static var playerAhead: Int { playerAheadSparks }
        private static var coldOpen: Bool { ColdOpenGate.isActive }
        static var playerAheadFeed: Int { playerAheadSparks }
        static var playerAheadSparks: Int {
            // Cold open settle only: tip + 1. Splash preload uses full ahead (ColdOpenGate clear).
            if coldOpen { return 1 }
            if isConstrained { return 8 }
            if isMid { return 12 }
            return 15
        }
        static var playerAheadHubs: Int {
            if coldOpen { return 1 }
            if isConstrained { return 3 }
            return 4
        }
        static var thumbAhead: Int { isConstrained ? 8 : 14 }
        static var thumbAheadFeed: Int { isConstrained ? 10 : 18 }
        static var deepPrerollFeed: Int { deepPrerollSparks }
        static var deepPrerollSparks: Int {
            if coldOpen { return 1 }
            if isConstrained { return 2 }
            if isMid { return 3 }
            return 4
        }
        static var deepPrerollHubs: Int {
            if coldOpen || isConstrained { return 1 }
            return min(4, playerAheadHubs)
        }
        static var maxSlots: Int {
            if coldOpen { return 4 }
            if isConstrained { return 5 }
            if isMid { return 6 }
            return 7
        }
        static var playerBehind: Int { 1 }
        static var maxConcurrentWarms: Int {
            if coldOpen { return 1 }
            if isConstrained { return 2 }
            return 3
        }
        static var flingAhead: Int { isConstrained ? 1 : 2 }

        // Bitrate / buffer knobs still referenced by archive + legacy VideoPlayerView paths.
        static var peakBitRateDeep: Double { isConstrained ? 2_000_000 : 3_500_000 }
        static var peakBitRateLight: Double { isConstrained ? 600_000 : 900_000 }
        static var forwardBufferDeep: Double { isConstrained ? 6.0 : 10.0 }
        static var forwardBufferLight: Double { isConstrained ? 0.45 : 0.7 }
    }

    enum PreparePolicy {
        case settled
        case flingProtect
        case landing
    }

    // Continuing handoff flags (Feed→Sparks/Hubs mid-clip). No AV ownership.
    private var continuingIDs = Set<String>()
    private(set) var lastClaimWasContinuing = false
    private var liveExportCandidates: [String: AVPlayer] = [:]

    private init() {}

    // MARK: - Prepare windows → BunnyFilmEngine

    func preparePlayerWindow(
        posts: [CountryPost],
        around index: Int,
        policy: PreparePolicy? = nil
    ) {
        _ = policy
        enginePrepare(posts: posts, tip: index, surface: .sparks)
    }

    func prepareFeedWindow(
        posts: [CountryPost],
        around index: Int,
        ahead: Int? = nil,
        behind: Int? = nil
    ) {
        _ = ahead
        _ = behind
        guard !posts.isEmpty else { return }
        guard FeedVideoFocus.shared.allowsFeedAVWarm else { return }
        enginePrepare(posts: posts, tip: index, surface: .feed)
    }

    func prepareHubsWindow(posts: [CountryPost], around index: Int) {
        enginePrepare(posts: posts, tip: index, surface: .hubs)
        // Tip deep + prioritize — Hubs watch must not cold-open after Sparks-class preload.
        guard posts.indices.contains(index),
              let url = posts[index].playableVideoURL ?? MediaURLResolver.videoURL(for: posts[index])
        else { return }
        BunnyFilmEngine.shared.warm(
            postID: posts[index].id,
            url: url,
            deep: true,
            prioritize: true
        )
    }

    func prepareMasqueradeWindow(videos: [(id: String, url: URL)], around index: Int) {
        guard !videos.isEmpty else { return }
        let tip = max(0, min(index, videos.count - 1))
        let refs = videos.map { BunnyFilmEngine.PostRef(postID: $0.id, url: $0.url) }
        // Same pool as Feed — tip-deep + ahead so Masquerade in-feed film matches Home speed.
        BunnyFilmEngine.shared.prepare(posts: refs, tipIndex: tip, surface: .feed)
        let tipRef = refs[tip]
        BunnyFilmEngine.shared.warm(
            postID: tipRef.postID,
            url: tipRef.url,
            deep: true,
            prioritize: true
        )
        let ahead = min(refs.count - 1, tip + BunnyFilmBudget.ahead(for: .feed))
        if tip + 1 <= ahead {
            for i in (tip + 1)...ahead {
                let deep = (i - tip) <= BunnyFilmBudget.deepTip(for: .feed)
                BunnyFilmEngine.shared.warm(
                    postID: refs[i].postID,
                    url: refs[i].url,
                    deep: deep,
                    prioritize: i == tip + 1
                )
            }
        }
    }

    func warmSingle(postID: String, url: URL, deep: Bool = false, prioritize: Bool = false) {
        let boost = prioritize || FeedVideoFocus.shared.matchesPostID(postID)
        BunnyFilmEngine.shared.warm(postID: postID, url: url, deep: deep, prioritize: boost)
    }

    func boostWarmPriority(postID: String) {
        guard !postID.isEmpty else { return }
        // Engine treats prioritize on next warm; re-warm tip.
        if let p = BunnyFilmEngine.shared.parkedPlayer(for: postID) {
            _ = p
        }
    }

    // MARK: - Claim / park

    func claim(postID: String) -> AVPlayer? {
        let continuing = continuingIDs.contains(postID)
        lastClaimWasContinuing = continuing
        guard let player = BunnyFilmEngine.shared.claim(postID) else { return nil }
        // Surface detach used to pause mid-handoff; resume so Sparks tip is never rate=0 black.
        // Soft Sparks→Feed silence can leave rate>0 while muted — still unmute continue tips.
        if continuing, player.currentItem != nil {
            if player.rate < 0.05 {
                player.isMuted = false
                player.volume = 1
                player.safePlayImmediately(atRate: 1.0)
            } else if player.isMuted || player.volume < 0.05 {
                player.isMuted = false
                player.volume = 1
            }
        }
        return player
    }

    func claimReadyOrAdopt(postID: String) -> AVPlayer? {
        claim(postID: postID)
    }

    func claimWhenReady(
        postID: String,
        sourceURL: URL? = nil,
        timeout: TimeInterval = 1.8
    ) async -> AVPlayer? {
        if let hit = claim(postID: postID) { return hit }
        if let sourceURL {
            BunnyFilmEngine.shared.warm(postID: postID, url: sourceURL, deep: true, prioritize: true)
        }
        await BunnyFilmEngine.shared.awaitReady(postIDs: [postID], timeout: timeout)
        return claim(postID: postID)
    }

    func claimFirstContinuing() -> AVPlayer? {
        for id in continuingIDs {
            if let p = BunnyFilmEngine.shared.claim(id) {
                lastClaimWasContinuing = true
                continuingIDs.remove(id)
                return p
            }
        }
        lastClaimWasContinuing = false
        return nil
    }

    var hasContinuingParked: Bool { !continuingIDs.isEmpty }

    func takeLastClaimWasContinuing() -> Bool {
        let v = lastClaimWasContinuing
        lastClaimWasContinuing = false
        return v
    }

    func park(postID: String, player: AVPlayer) {
        continuingIDs.remove(postID)
        BunnyFilmEngine.shared.park(postID, player: player, continuing: false)
    }

    func parkContinuing(postID: String, player: AVPlayer) {
        continuingIDs.insert(postID)
        BunnyFilmEngine.shared.park(postID, player: player, continuing: true)
    }

    func parkedPlayer(for postID: String) -> AVPlayer? {
        BunnyFilmEngine.shared.parkedPlayer(for: postID)
    }

    func release(postID: String) {
        continuingIDs.remove(postID)
        BunnyFilmEngine.shared.releaseClaim(postID)
    }

    func markInUse(postID: String) {
        _ = postID
    }

    func rekey(from oldID: String, to newID: String) {
        let old = oldID.trimmingCharacters(in: .whitespacesAndNewlines)
        let neu = newID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !old.isEmpty, !neu.isEmpty, old != neu else { return }
        if continuingIDs.remove(old) != nil {
            continuingIDs.insert(neu)
        }
        if let p = BunnyFilmEngine.shared.parkedPlayer(for: old) {
            BunnyFilmEngine.shared.releaseClaim(old)
            BunnyFilmEngine.shared.park(neu, player: p, continuing: continuingIDs.contains(neu))
        }
    }

    func rewindParkedForReuse(postID: String) {
        guard !continuingIDs.contains(postID) else { return }
        guard let player = BunnyFilmEngine.shared.parkedPlayer(for: postID) else { return }
        BunnyFilmEngine.shared.park(postID, player: player, continuing: false)
    }

    func shouldContinueFromCurrentTime(postID: String) -> Bool {
        continuingIDs.contains(postID)
    }

    func clearContinueFlag(postID: String) {
        continuingIDs.remove(postID)
    }

    func isParked(postID: String, player: AVPlayer) -> Bool {
        BunnyFilmEngine.shared.parkedPlayer(for: postID) === player
    }

    func isReadyAtStart(postID: String) -> Bool {
        BunnyFilmEngine.shared.isReady(postID)
    }

    func isWarming(postID: String) -> Bool {
        BunnyFilmEngine.shared.isWarming(postID)
    }

    func hasWarmOrInflight(postID: String) -> Bool {
        BunnyFilmEngine.shared.hasPlayer(postID)
    }

    func awaitReady(postIDs: [String], timeout: TimeInterval = 1.8) async {
        await BunnyFilmEngine.shared.awaitReady(postIDs: postIDs, timeout: timeout)
    }

    static func forcePausedLayerPaint(_ player: AVPlayer) {
        BunnyFilmEngine.forcePausedLayerPaint(player)
    }

    static func deepenForwardBufferIfNeeded(for player: AVPlayer, force: Bool = false) {
        _ = force
        guard let item = player.currentItem else { return }
        let url = (item.asset as? AVURLAsset)?.url
        let isLong = url.map { MediaURLResolver.isLongFormPlaybackURL($0) } ?? false
        item.preferredForwardBufferDuration = isLong
            ? BunnyFilmBudget.forwardBufferPlayingLong
            : BunnyFilmBudget.forwardBufferPlayingShort
        item.preferredPeakBitRate = BunnyFilmBudget.peakBitRatePlaying
    }

    static func isAtStart(_ player: AVPlayer, epsilon: Double = 0.05) -> Bool {
        BunnyFilmEngine.isAtStart(player, epsilon: epsilon)
    }

    func takePendingResourceLoader(for player: AVPlayer) -> R2PresignedResourceLoader? {
        _ = player
        return nil
    }

    // MARK: - Export / silence

    func noteLiveExportCandidate(postID: String, player: AVPlayer) {
        liveExportCandidates[postID] = player
    }

    func clearLiveExportCandidate(postID: String, player: AVPlayer? = nil) {
        if let player, liveExportCandidates[postID] === player {
            liveExportCandidates.removeValue(forKey: postID)
        } else if player == nil {
            liveExportCandidates.removeValue(forKey: postID)
        }
    }

    func parkLiveExportCandidates(matching ids: [String]) -> [String] {
        var parked: [String] = []
        for id in ids {
            let live = liveExportCandidates.removeValue(forKey: id)
                ?? BunnyFilmEngine.shared.parkedPlayer(for: id)
            guard let p = BunnyFilmEngine.shared.handoffFromLive(postID: id, player: live) else {
                continue
            }
            continuingIDs.insert(id)
            parked.append(id)
            let t = p.currentTime().seconds
            if t.isFinite, t > 0.05 {
                YouTubeCatalogService.shared.savePlaybackPosition(t, for: id)
            }
        }
        return parked
    }

    func silenceAllBuffered() {
        BunnyFilmEngine.shared.silenceAll(hard: false)
    }

    func hardSilenceAllBuffered() {
        continuingIDs.removeAll(keepingCapacity: true)
        // Always mute the film pool — skipping while Sparks overlay was open left
        // tip/ahead audible under Chat / other tabs / background races.
        BunnyFilmEngine.shared.silenceAll(hard: true)
    }

    /// Sparks→Feed dismiss: mute everyone; pause only non-continuing so the Feed
    /// tip keep buffer can resume without a cold remount.
    func softSilencePreservingContinue() {
        BunnyFilmEngine.shared.silencePreservingContinue(continuingIDs)
    }

    /// After dismiss: mute leftovers outside the Feed-return keep set (never wipe tip).
    func silenceExcept(keeping ids: Set<String>) {
        BunnyFilmEngine.shared.silenceExcept(keeping: ids)
    }

    func silencePlayingBuffered() {
        BunnyFilmEngine.shared.silenceAll(hard: false)
    }

    func drain() {
        continuingIDs.removeAll()
        liveExportCandidates.removeAll()
        BunnyFilmEngine.shared.silenceAll(hard: true)
    }

    /// Sparks close → Home: keep tip/focus buffers claimable at the same second.
    func retainForFeedReturn(keeping ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for id in ids { continuingIDs.insert(id) }
        BunnyFilmEngine.shared.prepareForFeedReturn(keeping: ids)
    }

    // MARK: - Engine helper

    private func enginePrepare(
        posts: [CountryPost],
        tip: Int,
        surface: BunnyFilmBudget.Surface
    ) {
        guard posts.indices.contains(tip) else { return }
        let refs: [BunnyFilmEngine.PostRef] = posts.compactMap { p in
            guard let u = p.playableVideoURL ?? MediaURLResolver.videoURL(for: p) else { return nil }
            return .init(postID: p.id, url: u)
        }
        guard !refs.isEmpty else { return }
        let tipRef = refs.firstIndex(where: { $0.postID == posts[tip].id }) ?? 0
        BunnyFilmEngine.shared.prepare(posts: refs, tipIndex: tipRef, surface: surface)
    }
}
