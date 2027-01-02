import AVFoundation
import SwiftUI

/// Universal film host for Feed + Sparks + Hubs — BunnyFilmEngine only.
struct BunnyFilmPlayer: View {
    let url: URL
    let postID: String
    var posterURL: URL? = nil
    var isActive: Bool = false
    var isMuted: Bool = true
    var loops: Bool = true
    var fillsFrame: Bool = true
    var startTime: Double? = nil
    var onFramesReady: (() -> Void)? = nil
    var onProgress: ((Double, Double) -> Void)? = nil
    var onVideoSize: ((CGSize) -> Void)? = nil
    var isPausedByUser: Bool = false
    /// Sparks timeline scrub — seek once, then clear via `onSeekConsumed`.
    var seekToSeconds: Double? = nil
    var onSeekConsumed: (() -> Void)? = nil

    @State private var player: AVPlayer?
    @State private var claimedID: String?
    @State private var timeObserver: Any?
    @State private var sizeObserver: NSKeyValueObservation?
    /// Keep poster visible until AV has a decoded frame — never flash black over the poster.
    @State private var surfaceReady = false

    private var shouldPlay: Bool { isActive && !isPausedByUser }

    private static func resolveStillURL(posterURL: URL?, postID: String) -> URL? {
        if let posterURL, MediaURLResolver.isUsablePosterURL(posterURL) { return posterURL }
        if let cached = Frame0PosterCache.url(for: postID),
           MediaURLResolver.isUsablePosterURL(cached) {
            return cached
        }
        return nil
    }

    var body: some View {
        ZStack {
            Color.black
            // Instagram: still always under film. Never lift until surfaceReady.
            if let still = Self.resolveStillURL(posterURL: posterURL, postID: postID) {
                CachedAsyncImage(
                    url: still,
                    maxPixelSize: 720,
                    contentMode: fillsFrame ? .fill : .fit,
                    placeholder: AnyView(Color.black)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .allowsHitTesting(false)
            }
            BunnyFilmSurface(
                player: player,
                fillsFrame: fillsFrame,
                isActive: shouldPlay,
                isMuted: isMuted,
                loops: loops,
                onReadyForDisplay: {
                    surfaceReady = true
                    onFramesReady?()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Player attached ≠ painted. Opacity only after isReadyForDisplay.
            .opacity(surfaceReady && player != nil ? 1 : 0)
        }
        .background(Color.black)
        .task(id: postID) {
            surfaceReady = false
            await bootstrap()
        }
        .onChange(of: seekToSeconds) { _, target in
            handleSeekToSeconds(target)
        }
        .onChange(of: isPausedByUser) { _, paused in
            // Surface treats inactive as mute-only (Feed→Sparks handoff). User pause
            // must actually freeze the tip — mute alone left audio-less motion.
            guard let player else { return }
            if paused {
                player.pause()
                player.rate = 0
            } else if isActive {
                player.isMuted = isMuted
                player.volume = isMuted ? 0 : 1
                player.safePlayImmediately(atRate: 1.0)
            }
        }
        .onChange(of: isMuted) { _, muted in
            guard let player else { return }
            player.isMuted = muted
            player.volume = muted ? 0 : 1
            if !muted, isActive, !isPausedByUser {
                MediaPlaybackCoordinator.shared.ensurePlaybackAudioSession()
            }
        }
        .onChange(of: isActive) { _, active in
            if active {
                Task { await ensureClaimed(coldAfterMs: 0) }
                if let player {
                    SparkWarmPool.shared.noteLiveExportCandidate(postID: postID, player: player)
                    player.isMuted = isMuted
                    player.volume = isMuted ? 0 : 1
                    if isPausedByUser {
                        player.pause()
                        player.rate = 0
                    }
                }
            } else if SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: postID) {
                // MUST detach Feed layer so Sparks can bind the same AVPlayer.
                clearObservers()
                player = nil
                claimedID = nil
                surfaceReady = false
            } else if let player, claimedID != nil {
                // Park claim but KEEP frame 0 on the layer — swipe away must show film,
                // never black, while the next tip peeks its own buffer.
                let id = claimedID ?? postID
                SparkWarmPool.shared.park(postID: id, player: player)
                clearObservers()
                claimedID = nil
                BunnyFilmEngine.forcePausedLayerPaint(player)
                // Keep `player` + surfaceReady so the outgoing page stays on frame.
            } else {
                Task { await attachPeekFrameIfReady() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .matteryaExportPlaybackForHandoff)) { note in
            guard let player else { return }
            let ids = (note.userInfo?["postIDs"] as? [String]) ?? []
            guard ids.isEmpty || ids.contains(postID) else { return }
            SparkWarmPool.shared.noteLiveExportCandidate(postID: postID, player: player)
        }
        .onDisappear {
            teardown(park: true)
        }
    }

    @MainActor
    private func bootstrap() async {
        // Off-tip: warm + peek frame 0 on THIS cell's layer (own postID only).
        // Do not claim — inactive Sparks claiming filled the pool → black/jetsam.
        // Peek never shares a player across two cells (each neighbor has its own post).
        if !isActive {
            BunnyFilmEngine.shared.warm(postID: postID, url: url, deep: true, prioritize: false)
            // Instagram: mid-whip keep the poster — only peek-attach when already ready.
            if ScrollBudget.isFlinging {
                if let ready = BunnyFilmEngine.shared.playerIfReady(postID) {
                    bindPeek(ready)
                }
                return
            }
            await attachPeekFrameIfReady()
            return
        }
        if let existing = BunnyFilmEngine.shared.claim(postID) {
            attach(existing, preferLiveHead: true)
            return
        }
        BunnyFilmEngine.shared.warm(postID: postID, url: url, deep: true, prioritize: true)
        await ensureClaimed(coldAfterMs: 0)
    }

    /// Show parked/warm frame 0 without claiming so swipe neighbors are never black.
    @MainActor
    private func attachPeekFrameIfReady() async {
        if player != nil { return }
        if BunnyFilmEngine.shared.isWarmBlocked(postID: postID, url: url) { return }
        if let ready = BunnyFilmEngine.shared.playerIfReady(postID) {
            bindPeek(ready)
            return
        }
        // Don't wait on AV during fling — poster covers; settle peeks when ready.
        if ScrollBudget.isFlinging { return }
        await BunnyFilmEngine.shared.awaitReady(postIDs: [postID], timeout: 2.0)
        guard !isActive, player == nil else { return }
        if let ready = BunnyFilmEngine.shared.playerIfReady(postID) {
            bindPeek(ready)
        }
    }

    @MainActor
    private func bindPeek(_ ready: AVPlayer) {
        player = ready
        claimedID = nil
        ready.isMuted = true
        ready.volume = 0
        if ready.rate > 0.05 {
            ready.pause()
            ready.rate = 0
        }
        BunnyFilmEngine.forcePausedLayerPaint(ready)
        // surfaceReady flips from BunnyFilmSurface.onReadyForDisplay after paint.
    }

    @MainActor
    private func ensureClaimed(coldAfterMs: Int = 800) async {
        // Peek already holding the buffer: promote to claim (do not early-return).
        if player != nil, claimedID != nil { return }
        // Bunny CDN miss / hard deny — do not spin warm every 40ms (console storm).
        if BunnyFilmEngine.shared.isWarmBlocked(postID: postID, url: url) {
            return
        }
        let deadline = Date().addingTimeInterval(Double(coldAfterMs) / 1000.0)
        let continuing = SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: postID)
        for _ in 0..<600 {
            if Task.isCancelled { return }
            if BunnyFilmEngine.shared.isWarmBlocked(postID: postID, url: url) {
                return
            }
            if let claimed = BunnyFilmEngine.shared.claim(postID) {
                attach(claimed, preferLiveHead: continuing || player === claimed)
                return
            }
            if !BunnyFilmEngine.shared.hasPlayer(postID) {
                BunnyFilmEngine.shared.warm(postID: postID, url: url, deep: true, prioritize: true)
            }
            if Date() >= deadline {
                // Never cold-open over a continuing handoff — keep polling briefly.
                if continuing {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    if let claimed = BunnyFilmEngine.shared.claim(postID) {
                        attach(claimed, preferLiveHead: true)
                    }
                    return
                }
                if BunnyFilmEngine.shared.isWarmBlocked(postID: postID, url: url) {
                    return
                }
                // In-flight warm: coldClaim refuses twins — keep waiting for frame 0
                // instead of coldSkip+bail (left focused cards black under warmSoft storm).
                if BunnyFilmEngine.shared.isWarming(postID)
                    || BunnyFilmEngine.shared.hasPlayer(postID) {
                    await BunnyFilmEngine.shared.awaitReady(postIDs: [postID], timeout: 2.0)
                    if let claimed = BunnyFilmEngine.shared.claim(postID) {
                        attach(claimed, preferLiveHead: continuing || player === claimed)
                        return
                    }
                    if BunnyFilmEngine.shared.isWarming(postID) {
                        try? await Task.sleep(nanoseconds: 40_000_000)
                        continue
                    }
                }
                if let cold = BunnyFilmEngine.shared.coldClaim(postID: postID, url: url) {
                    attach(cold, preferLiveHead: false)
                    return
                }
                // coldClaim nil while still warming — keep polling.
                if BunnyFilmEngine.shared.isWarming(postID) {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    continue
                }
                return
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        if claimedID == nil, !continuing {
            if BunnyFilmEngine.shared.isWarming(postID) {
                await BunnyFilmEngine.shared.awaitReady(postIDs: [postID], timeout: 2.5)
                if let claimed = BunnyFilmEngine.shared.claim(postID) {
                    attach(claimed, preferLiveHead: player === claimed)
                    return
                }
            }
            if let cold = BunnyFilmEngine.shared.coldClaim(postID: postID, url: url) {
                attach(cold, preferLiveHead: false)
            }
        }
    }

    @MainActor
    private func attach(_ claimed: AVPlayer, preferLiveHead: Bool) {
        player = claimed
        claimedID = postID
        SparkWarmPool.shared.noteLiveExportCandidate(postID: postID, player: claimed)

        let head = claimed.currentTime().seconds
        let liveOK = head.isFinite && head > 0.05
        // Feed→Sparks / peek→tip: keep the live second — do not seek back to a stale startTime.
        if preferLiveHead, liveOK {
            // no seek
        } else if let startTime, startTime > 0.25,
                  head.isFinite,
                  abs(head - startTime) > 0.35 {
            let t = CMTime(seconds: startTime, preferredTimescale: 600)
            claimed.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        // Paint frame 0 into the layer immediately — tip must never sit on void black
        // waiting for play() when the buffer is already readyToPlay.
        BunnyFilmEngine.forcePausedLayerPaint(claimed)
        installObservers(claimed)
    }

    @MainActor
    private func handleSeekToSeconds(_ target: Double?) {
        guard let target, target.isFinite, target >= 0 else { return }
        guard let player else {
            onSeekConsumed?()
            return
        }
        var seconds = max(0, target)
        let duration = player.currentItem?.duration.seconds ?? .nan
        if duration.isFinite, duration > 0.35 {
            seconds = min(seconds, max(0, duration - 0.05))
        }
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [onSeekConsumed] _ in
            DispatchQueue.main.async {
                onSeekConsumed?()
            }
        }
    }

    @MainActor
    private func installObservers(_ claimed: AVPlayer) {
        clearObservers()
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = claimed.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [onProgress] time in
            let current = time.seconds
            let duration = claimed.currentItem?.duration.seconds ?? 0
            guard current.isFinite, duration.isFinite else { return }
            onProgress?(current, duration)
        }
        sizeObserver = claimed.currentItem?.observe(\.presentationSize, options: [.new]) { [onVideoSize] item, _ in
            let size = item.presentationSize
            guard size.width > 2, size.height > 2 else { return }
            DispatchQueue.main.async { onVideoSize?(size) }
        }
        // Apply a pending scrub that arrived before claim attached.
        if let seekToSeconds {
            handleSeekToSeconds(seekToSeconds)
        }
    }

    @MainActor
    private func clearObservers() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        sizeObserver?.invalidate()
        sizeObserver = nil
    }

    @MainActor
    private func teardown(park: Bool) {
        clearObservers()
        guard let player else {
            claimedID = nil
            return
        }
        let id = claimedID ?? postID
        if park {
            let continuing = SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: id)
            if continuing {
                // Same buffer → Sparks. Never rewind.
                SparkWarmPool.shared.parkContinuing(postID: id, player: player)
            } else {
                SparkWarmPool.shared.park(postID: id, player: player)
            }
        } else if claimedID != nil {
            BunnyFilmEngine.shared.releaseClaim(id)
        }
        self.player = nil
        claimedID = nil
        surfaceReady = false
    }
}
