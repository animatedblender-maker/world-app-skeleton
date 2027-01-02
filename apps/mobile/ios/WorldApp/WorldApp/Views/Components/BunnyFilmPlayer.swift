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

    var body: some View {
        ZStack {
            Color.black
            // First-frame stand-in — never bind the same AVPlayer to two layers (that
            // blacked Sparks full-screen after Feed peek). Poster sits until tip paints.
            if let posterURL {
                CachedAsyncImage(
                    url: posterURL,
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
        .onChange(of: isActive) { _, active in
            if active {
                Task { await ensureClaimed(coldAfterMs: 0) }
                if let player {
                    SparkWarmPool.shared.noteLiveExportCandidate(postID: postID, player: player)
                }
            } else if SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: postID) {
                // MUST detach Feed layer so Sparks can bind the same AVPlayer.
                clearObservers()
                player = nil
                claimedID = nil
                surfaceReady = false
            } else if let player, claimedID != nil {
                let id = claimedID ?? postID
                SparkWarmPool.shared.park(postID: id, player: player)
                clearObservers()
                self.player = nil
                claimedID = nil
                surfaceReady = false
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
        // Off-tip: warm only. Never attach AV to inactive cells — one AVPlayer → one
        // AVPlayerLayer or Sparks full-screen stays disp=false forever.
        if !isActive {
            BunnyFilmEngine.shared.warm(postID: postID, url: url, deep: false, prioritize: false)
            return
        }
        if let existing = BunnyFilmEngine.shared.claim(postID) {
            attach(existing, preferLiveHead: true)
            return
        }
        BunnyFilmEngine.shared.warm(postID: postID, url: url, deep: true, prioritize: true)
        await ensureClaimed(coldAfterMs: 0)
    }

    @MainActor
    private func ensureClaimed(coldAfterMs: Int = 800) async {
        if player != nil { return }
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
                attach(claimed, preferLiveHead: continuing)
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
                        attach(claimed, preferLiveHead: continuing)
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
        if player == nil, !continuing {
            if BunnyFilmEngine.shared.isWarming(postID) {
                await BunnyFilmEngine.shared.awaitReady(postIDs: [postID], timeout: 2.5)
                if let claimed = BunnyFilmEngine.shared.claim(postID) {
                    attach(claimed, preferLiveHead: false)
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
        // Feed→Sparks: keep the live second — do not seek back to a stale startTime.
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
        guard let player, let id = claimedID ?? Optional(postID) else {
            self.player = nil
            return
        }
        if park {
            let continuing = SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: id)
            if continuing {
                // Same buffer → Sparks. Never rewind.
                SparkWarmPool.shared.parkContinuing(postID: id, player: player)
            } else {
                SparkWarmPool.shared.park(postID: id, player: player)
            }
        } else {
            BunnyFilmEngine.shared.releaseClaim(id)
        }
        self.player = nil
        claimedID = nil
    }
}
