import Foundation
import UIKit

/// Where an autoplay card lives. Feed stays mounted under other tabs (opacity 0),
/// so cards must only report focus while their surface is actually on screen.
enum FeedAutoplaySurface: String, Equatable, Sendable {
    case home
    case profile
    /// Pushed post detail (e.g. Search → Post) — autoplay the card video when visible.
    case postDetail
    /// Masquerade For you / Space list — in-feed video, mask/veil chrome.
    case masquerade

    /// Whether this surface should elect an autoplay winner right now.
    @MainActor
    func isLive(appState: AppState) -> Bool {
        guard appState.reelsViewerContext == nil else { return false }
        // Media session 09: any continuous Hubs (mini or expanded) owns AV — feed autoplay off.
        if appState.hubPlaybackPost != nil { return false }

        switch self {
        case .home:
            // Home feed only when its tab is selected and nothing is pushed over it.
            return appState.selectedTab == .feed && appState.navigationPath.isEmpty
        case .profile:
            // Own Profile tab (root).
            if appState.selectedTab == .profile, appState.navigationPath.isEmpty {
                return true
            }
            // Public profile pushed from feed / people / etc.
            return appState.navigationPath.contains { destination in
                switch destination {
                case .publicProfile, .publicProfileByUserID:
                    return true
                default:
                    return false
                }
            }
        case .postDetail:
            // Post pushed on Feed (Search / deep link) — path must include .post.
            guard appState.selectedTab == .feed else { return false }
            return appState.navigationPath.contains { destination in
                if case .post = destination { return true }
                return false
            }
        case .masquerade:
            // Masquerade root feed / Space list — not under a pushed thread overlay.
            return appState.selectedTab == .anonymous && !appState.masqueradeHidesTabBar
        }
    }
}

/// Exactly **one** feed video plays at a time — the card with the most height
/// inside the viewport. Two Hubs equally "fully visible" (ratio≈1) must still
/// resolve to a single winner (more absolute px, then closer to screen center).
@MainActor
final class FeedVideoFocus {
    static let shared = FeedVideoFocus()

    private struct Candidate {
        var ratio: CGFloat
        /// Absolute intersection height in points — primary election score.
        var visibleHeight: CGFloat
        /// Global midY — tie-break toward viewport center.
        var midY: CGFloat
    }

    /// Currently elected autoplay post id (or stable fallback key).
    private(set) var activeID: String?
    /// Token bumped whenever the winner changes so SwiftUI views can observe cheaply.
    private(set) var generation: Int = 0
    /// Cold open: shell mounts under splash and elects a winner before UI settles —
    /// AV audio kept playing while the main thread was frozen. Hold until unlock.
    private(set) var autoplayUnlocked = false
    /// Silent AV pool fill as soon as feed inventory exists (never audible until unlock).
    private(set) var silentPrewarmAllowed = false
    /// True while Matterya splash still covers Feed (deep warm / no audible kick).
    private(set) var launchSplashVisible = true
    /// Under-splash: attach ready paused AVPlayerLayers so dismiss never flashes void.
    private(set) var splashLayerPaintArmed = false
    /// Sparks full-screen overlay owns Bunny — Feed must not warm/late-paint against it.
    private(set) var sparksOverlayOpen = false
    private var unlockTask: Task<Void, Never>?
    /// Tip force-elected under playThreshold after unlock — hold until settle or scroll-away.
    private var forceElectedID: String?

    private var candidates: [String: Candidate] = [:]
    /// Last non-zero candidate — ignore single-frame 0 glitches from GeometryReader.
    private var sticky: [String: Candidate] = [:]
    private var zeroStreak: [String: Int] = [:]
    /// Debounced silence when no winner — layout flaps used to kill in-frame hubs audio.
    private var silenceWhenEmptyTask: Task<Void, Never>?

    /// Elect / start when ~⅓ of the card height is on-screen (was 0.55 — felt late).
    static let playThreshold: CGFloat = 0.30
    /// Keep current winner until it drops below this (hysteresis under playThreshold).
    static let keepThreshold: CGFloat = 0.18
    /// Peek ratio: silent first-frame warm on approach (Hubs stay poster until play).
    /// Ahead deep-warm is owned by `prepareFeedWindow`.
    static let preloadThreshold: CGFloat = 0.06
    private var minVisibleToPlay: CGFloat { Self.playThreshold }
    private var minVisibleToKeep: CGFloat { Self.keepThreshold }
    /// Challenger must beat winner by this many points of visible height to steal.
    private let stealHeightEpsilon: CGFloat = 8
    /// When heights are within epsilon, steal if clearly closer to viewport center.
    private let stealCenterEpsilon: CGFloat = 28
    /// Ignore this many consecutive near-zero layout reports before clearing a candidate.
    private let zeroGlitchTolerance = 4

    private init() {}

    /// Call at process start / before splash dismiss — no audible feed autoplay yet.
    func lockAutoplayForColdOpen() {
        unlockTask?.cancel()
        unlockTask = nil
        autoplayUnlocked = false
        silentPrewarmAllowed = false
        launchSplashVisible = true
        splashLayerPaintArmed = false
        ColdOpenGate.clear()
        SplashPreloadGate.begin()
        // Always hard-silence — warm-pool players can exist before any election.
        publish(winner: nil, previous: activeID, silenceImmediately: true)
        MediaPlaybackCoordinator.shared.silenceAllOffScreenAudio()
    }

    /// Mirror `AppState.isLaunchSplashVisible` for non-UI warm gates.
    /// Dismiss must **not** clear SplashPreloadGate — immediate budget cut (ahead/slots)
    /// evicts splash-ready neighbors and blacks the tip on enter. Unlock settles the gate.
    func setLaunchSplashVisible(_ visible: Bool) {
        launchSplashVisible = visible
        if visible {
            SplashPreloadGate.begin()
        }
    }

    /// Under glow: allow ready pool buffers to attach as paused layers (no audible kick).
    func armSplashLayerPaint(_ armed: Bool) {
        splashLayerPaintArmed = armed
    }

    /// Sparks overlay open/close — Feed AV warm must yield while Sparks owns Bunny.
    /// Close does **not** auto-recompute: `closeReelsViewer` remounts Feed tip only when
    /// returning to Feed (`resumeHubs`); Chat dismiss must not elect tip under Messages.
    func setSparksOverlayOpen(_ open: Bool) {
        sparksOverlayOpen = open
        if open {
            silentPrewarmAllowed = false
        } else {
            silentPrewarmAllowed = true
        }
    }

    /// Wake Feed election after Sparks dismiss (same-second tip claim).
    func recomputeAfterSparksReturn() {
        scheduleRecompute(immediate: true)
    }

    /// Feed page landed — start muted pool fill before unlock (Instagram open path).
    func allowSilentPrewarm() {
        silentPrewarmAllowed = true
    }

    /// After splash dismissed + Feed painted: allow election after a short layout settle.
    /// Keep splash-class ahead/deepTip/maxSlots until tip+neighbors are claimed; ColdOpen
    /// starve (ahead=1/deepTip=0) on this tick used to evict splash-ready buffers → black tip.
    func unlockAutoplayAfterFirstPaint(delayMs: UInt64 = 100) {
        unlockTask?.cancel()
        unlockTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard !Task.isCancelled else { return }
            autoplayUnlocked = true
            ColdOpenGate.clear()
            PerformanceTelemetry.mark("feed_autoplay_unlock_mark")
            PerformanceTelemetry.milestoneFromLaunch("feed_autoplay_unlock", surface: "app")
            #if DEBUG
            print("[FeedVideoFocus] autoplay unlocked")
            #endif
            NotificationCenter.default.post(name: .feedAutoplayDidUnlock, object: nil)
            scheduleRecompute()
            try? await Task.sleep(nanoseconds: 40_000_000)
            guard !Task.isCancelled else { return }
            // Unlock owns mount via autoplayUnlocked — safe to drop splash paint arm.
            splashLayerPaintArmed = false
            HomeFeedStore.shared.warmVideosAfterAutoplayUnlock()
            // Instant-film Feed: if playThreshold (0.55) never elects (tall cards /
            // settle lag), force the best visible tip so we never sit on void black.
            forceElectVisibleTipIfNeeded(minRatio: Self.preloadThreshold)
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            forceElectVisibleTipIfNeeded(minRatio: Self.preloadThreshold)
            // Hold splash budgets ~2.5s so tip+neighbors stay ready; then normal Feed band.
            try? await Task.sleep(nanoseconds: 2_150_000_000)
            guard !Task.isCancelled else { return }
            SplashPreloadGate.clear()
            HomeFeedStore.shared.warmVideosAfterAutoplayUnlock()
            forceElectVisibleTipIfNeeded(minRatio: minVisibleToPlay)
        }
    }

    /// When unlocked with no winner, pick the most-visible video even below playThreshold.
    func forceElectVisibleTipIfNeeded(minRatio: CGFloat) {
        guard autoplayUnlocked, !sparksOverlayOpen else { return }
        if let current = activeID,
           let cur = candidates[current],
           cur.ratio >= minVisibleToKeep {
            forceElectedID = nil
            return
        }
        if let held = forceElectedID, candidates[held] != nil {
            // Keep holding — recompute must not nil a sub-threshold tip we just forced.
            if activeID != held {
                publish(winner: held, previous: activeID)
            }
            return
        }
        let centerY = Self.viewportMidY()
        guard let best = bestCandidate(minRatio: minRatio, centerY: centerY) else {
            #if DEBUG
            print("[FeedVideoFocus] forceElect none candidates=\(candidates.count)")
            #endif
            return
        }
        forceElectedID = best.key
        #if DEBUG
        print("[FeedVideoFocus] forceElect=\(best.key) ratio=\(String(format: "%.2f", best.value.ratio))")
        #endif
        publish(winner: best.key, previous: activeID)
    }

    /// True when Feed may create/warm AVPlayers (silent prewarm and/or unlock).
    /// Play/unmute still requires `autoplayUnlocked` in VideoPlayerView kick paths.
    /// False while Sparks overlay owns Bunny radio.
    var allowsFeedAVWarm: Bool {
        guard !sparksOverlayOpen else { return false }
        return autoplayUnlocked || silentPrewarmAllowed
    }

    /// True for the soft launch window after first unlock (AV + network must stay light).
    var isColdOpenSettle: Bool { ColdOpenGate.isActive }

    private var recomputeScheduled = false

    /// Legacy ratio-only report — prefers the frame-based API below.
    func report(id: String, visibleRatio: CGFloat) {
        let clamped = max(0, min(1, visibleRatio))
        // Approximate height from ratio × a typical hubs feed stage when frame unknown.
        let approxHeight = clamped * FacebookMediaLayout.hubFeedVideoHeight()
        let midY = Self.viewportMidY()
        report(
            id: id,
            visibleRatio: clamped,
            visibleHeight: approxHeight,
            midY: midY
        )
    }

    /// Primary report: absolute visible height elects the single winner.
    func report(id: String, visibleRatio: CGFloat, visibleHeight: CGFloat, midY: CGFloat) {
        let clamped = max(0, min(1, visibleRatio))
        let height = max(0, visibleHeight)

        if clamped < 0.02 || height < 2 {
            let streak = (zeroStreak[id] ?? 0) + 1
            zeroStreak[id] = streak
            if streak < zeroGlitchTolerance,
               let held = sticky[id],
               held.ratio >= minVisibleToKeep {
                if candidates[id]?.visibleHeight != held.visibleHeight {
                    candidates[id] = held
                    scheduleRecompute()
                }
                return
            }
            candidates.removeValue(forKey: id)
            sticky.removeValue(forKey: id)
            zeroStreak.removeValue(forKey: id)
            scheduleRecompute()
            return
        }

        zeroStreak[id] = 0
        let next = Candidate(ratio: clamped, visibleHeight: height, midY: midY)
        let prev = candidates[id]
        let crossedPlay =
            (prev == nil || prev!.ratio < minVisibleToPlay) && clamped >= minVisibleToPlay
            || (prev != nil && prev!.ratio >= minVisibleToPlay && clamped < minVisibleToKeep)
        if let prev, !crossedPlay,
           abs(prev.ratio - clamped) < 0.02,
           abs(prev.visibleHeight - height) < 4,
           abs(prev.midY - midY) < 8 {
            sticky[id] = next
            return
        }
        candidates[id] = next
        sticky[id] = next
        scheduleRecompute(immediate: crossedPlay)
    }

    /// Coalesce GeometryReader storms, but never defer a play-threshold crossing.
    private func scheduleRecompute(immediate: Bool = false) {
        if immediate {
            recomputeScheduled = false
            recompute()
            return
        }
        guard !recomputeScheduled else { return }
        recomputeScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.recomputeScheduled = false
            self?.recompute()
        }
    }

    func clear(id: String) {
        candidates.removeValue(forKey: id)
        sticky.removeValue(forKey: id)
        zeroStreak.removeValue(forKey: id)
        scheduleRecompute()
    }

    /// Drop every candidate (tab switch / push). Cards re-report when their surface is live.
    func resetAll() {
        clearElectionOnly()
        MediaPlaybackCoordinator.shared.silenceAllOffScreenAudio()
    }

    /// Clear the elected feed card without touching AV (continuous Hubs mini stays untouched).
    func clearElectionOnly() {
        silenceWhenEmptyTask?.cancel()
        silenceWhenEmptyTask = nil
        let previous = activeID
        candidates.removeAll(keepingCapacity: true)
        sticky.removeAll(keepingCapacity: true)
        zeroStreak.removeAll(keepingCapacity: true)
        if previous != nil {
            activeID = nil
            generation &+= 1
            NotificationCenter.default.post(name: .feedVideoFocusDidChange, object: nil as String?)
        } else {
            activeID = nil
        }
    }

    func isActive(id: String) -> Bool {
        activeID == id
    }

    /// True when `postID` is the bare CountryPost id of the current autoplay winner
    /// (`home:uuid` / `profile:uuid` → `uuid`). Used to gate `/v1/playback` retries.
    func matchesPostID(_ postID: String) -> Bool {
        guard let active = activeID else { return false }
        if active == postID { return true }
        return Self.barePostID(from: active) == postID
    }

    /// Strip surface prefix (`home:`, `masq:`, …). Returns nil for URL-keyed focus ids.
    static func barePostID(from focusID: String) -> String? {
        guard let idx = focusID.firstIndex(of: ":") else {
            return focusID.isEmpty ? nil : focusID
        }
        let rest = String(focusID[focusID.index(after: idx)...])
        if rest.isEmpty { return nil }
        if rest.hasPrefix("http://") || rest.hasPrefix("https://") { return nil }
        return rest
    }

    private func recompute() {
        let previous = activeID

        guard autoplayUnlocked else {
            if previous != nil {
                publish(winner: nil, previous: previous, silenceImmediately: true)
            }
            return
        }

        let centerY = Self.viewportMidY()

        // Sticky hold only while still clearly on-screen AND still the best by height.
        if let current = activeID,
           let cur = candidates[current],
           cur.ratio >= minVisibleToKeep {
            forceElectedID = nil
            if let best = bestCandidate(minRatio: minVisibleToPlay, centerY: centerY),
               best.key != current,
               shouldSteal(from: cur, to: best.value, centerY: centerY) {
                publish(winner: best.key, previous: previous)
            }
            // Even with no steal, if a peer is equally tall and closer to center, take it —
            // two fully-visible Hubs must never both "feel" elected.
            else if let best = bestCandidate(minRatio: minVisibleToPlay, centerY: centerY),
                    best.key != current {
                let heightTie = abs(best.value.visibleHeight - cur.visibleHeight) < stealHeightEpsilon
                let closer =
                    abs(best.value.midY - centerY) + stealCenterEpsilon < abs(cur.midY - centerY)
                if heightTie, closer {
                    publish(winner: best.key, previous: previous)
                }
            }
            return
        }

        // Hold a post-unlock force-elect tip until a real playThreshold winner steals
        // or the card fully leaves. Never nil-flip between two ~0.2 ratio cards —
        // that claim-thrashed Feed into black.
        if let held = forceElectedID {
            if let cur = candidates[held], cur.ratio >= 0.05 {
                if let best = bestCandidate(minRatio: minVisibleToPlay, centerY: centerY),
                   best.key != held {
                    forceElectedID = nil
                    publish(winner: best.key, previous: previous)
                    return
                }
                if activeID != held {
                    publish(winner: held, previous: previous)
                }
                return
            }
            forceElectedID = nil
        }

        if let best = bestCandidate(minRatio: minVisibleToPlay, centerY: centerY) {
            publish(winner: best.key, previous: previous)
            return
        }

        // Stay on current tip if it still has any visibility — avoid winner=nil thrash.
        if let current = activeID,
           let cur = candidates[current],
           cur.ratio >= 0.05 {
            return
        }

        publish(winner: nil, previous: previous)
    }

    private func shouldSteal(from current: Candidate, to challenger: Candidate, centerY: CGFloat) -> Bool {
        // Ratio first — short 16:9 Sparks must beat a tall neighbor that is only partly on-screen.
        if challenger.ratio >= current.ratio + 0.08 {
            return true
        }
        if challenger.visibleHeight >= current.visibleHeight + stealHeightEpsilon,
           challenger.ratio + 0.04 >= current.ratio {
            return true
        }
        let ratioNearlyEqual = abs(challenger.ratio - current.ratio) < 0.08
        guard ratioNearlyEqual else { return false }
        let curDist = abs(current.midY - centerY)
        let chalDist = abs(challenger.midY - centerY)
        return chalDist + stealCenterEpsilon < curDist
    }

    private func bestCandidate(minRatio: CGFloat, centerY: CGFloat) -> (key: String, value: Candidate)? {
        let eligible = candidates.filter { $0.value.ratio >= minRatio }
        guard !eligible.isEmpty else { return nil }
        let winner = eligible.max { a, b in
            // 1) Higher visible ratio — fair across tall Sparks vs short landscape cards.
            if abs(a.value.ratio - b.value.ratio) >= 0.08 {
                return a.value.ratio < b.value.ratio
            }
            // 2) Closer to vertical center of the screen.
            let da = abs(a.value.midY - centerY)
            let db = abs(b.value.midY - centerY)
            if abs(da - db) >= 1 {
                return da > db
            }
            // 3) Absolute height tie-break (two equal-ratio Hubs).
            if abs(a.value.visibleHeight - b.value.visibleHeight) >= 1 {
                return a.value.visibleHeight < b.value.visibleHeight
            }
            // 4) Stable key — never flip-flop.
            return a.key > b.key
        }!
        return (winner.key, winner.value)
    }

    private func publish(winner: String?, previous: String?, silenceImmediately: Bool = false) {
        guard winner != previous else { return }
        activeID = winner
        generation &+= 1
        #if DEBUG
        print("[FeedVideoFocus] winner=\(winner ?? "nil") prev=\(previous ?? "nil") unlocked=\(autoplayUnlocked)")
        #endif
        // Gate R2 `/v1/playback` to this bare post id — cancel ahead-warm stampede.
        let bare = winner.flatMap { Self.barePostID(from: $0) }
        Task { await R2PlaybackResolver.shared.noteFocusPostID(bare) }
        if let winner {
            silenceWhenEmptyTask?.cancel()
            silenceWhenEmptyTask = nil
            _ = winner
        } else {
            silenceWhenEmptyTask?.cancel()
            if silenceImmediately {
                MediaPlaybackCoordinator.shared.silenceAllOffScreenAudio()
            } else {
                silenceWhenEmptyTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    guard !Task.isCancelled, self.activeID == nil else { return }
                    MediaPlaybackCoordinator.shared.silenceAllOffScreenAudio()
                }
            }
        }
        NotificationCenter.default.post(name: .feedVideoFocusDidChange, object: winner)
    }

    private static var cachedViewport: CGRect = .zero
    private static var cachedViewportAt: TimeInterval = 0

    static func viewportMidY() -> CGFloat {
        usableViewport().midY
    }

    static func usableViewport(screen: CGRect? = nil) -> CGRect {
        let now = Date().timeIntervalSinceReferenceDate
        var viewport = cachedViewport
        if screen != nil || viewport.width < 1 || now - cachedViewportAt > 0.5 {
            let full = screen ?? UIScreen.main.bounds
            if let window = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows)
                .first(where: { $0.isKeyWindow }) {
                let bounds = window.bounds
                let safe = window.safeAreaInsets
                viewport = CGRect(
                    x: bounds.minX,
                    y: bounds.minY + safe.top,
                    width: bounds.width,
                    height: max(1, bounds.height - safe.top - safe.bottom)
                )
            } else {
                viewport = full
            }
            if screen == nil {
                cachedViewport = viewport
                cachedViewportAt = now
            }
        }
        return viewport
    }

    /// Visible height of `frame` inside the usable viewport / frame height.
    static func visibleRatio(for frame: CGRect, in screen: CGRect? = nil) -> CGFloat {
        let metrics = visibilityMetrics(for: frame, in: screen)
        return metrics.ratio
    }

    /// Ratio + absolute visible height + midY for single-winner election.
    static func visibilityMetrics(for frame: CGRect, in screen: CGRect? = nil) -> (ratio: CGFloat, height: CGFloat, midY: CGFloat) {
        guard frame.height > 1, frame.width > 1 else { return (0, 0, frame.midY) }
        let viewport = usableViewport(screen: screen)
        let intersection = frame.intersection(viewport)
        guard !intersection.isNull, intersection.height > 0 else {
            return (0, 0, frame.midY)
        }
        let ratio = min(1, max(0, intersection.height / frame.height))
        return (ratio, intersection.height, frame.midY)
    }
}

extension Notification.Name {
    static let feedVideoFocusDidChange = Notification.Name("feedVideoFocusDidChange")
}
