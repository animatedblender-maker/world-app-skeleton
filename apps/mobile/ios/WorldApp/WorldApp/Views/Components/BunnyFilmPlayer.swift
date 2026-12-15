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

    @State private var player: AVPlayer?
    @State private var claimedID: String?
    @State private var timeObserver: Any?
    @State private var sizeObserver: NSKeyValueObservation?

    private var shouldPlay: Bool { isActive && !isPausedByUser }

    var body: some View {
        ZStack {
            Color.black
            BunnyFilmSurface(
                player: player,
                fillsFrame: fillsFrame,
                isActive: shouldPlay,
                isMuted: isMuted,
                loops: loops,
                onReadyForDisplay: { onFramesReady?() }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black)
        .task(id: postID) {
            await bootstrap()
        }
        .onChange(of: isActive) { _, active in
            if active {
                Task { await ensureClaimed(coldAfterMs: 200) }
            }
            if let player, active {
                SparkWarmPool.shared.noteLiveExportCandidate(postID: postID, player: player)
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
        // Prefer existing mid-clip buffer (Feed→Sparks) before any new warm.
        if let existing = BunnyFilmEngine.shared.claim(postID) {
            attach(existing, preferLiveHead: true)
            return
        }
        BunnyFilmEngine.shared.warm(postID: postID, url: url, deep: true, prioritize: true)
        await ensureClaimed(coldAfterMs: isActive ? 200 : 900)
    }

    @MainActor
    private func ensureClaimed(coldAfterMs: Int = 800) async {
        if player != nil { return }
        let deadline = Date().addingTimeInterval(Double(coldAfterMs) / 1000.0)
        let continuing = SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: postID)
        for _ in 0..<600 {
            if Task.isCancelled { return }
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
                if let cold = BunnyFilmEngine.shared.coldClaim(postID: postID, url: url) {
                    attach(cold, preferLiveHead: false)
                }
                return
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        if player == nil, !continuing,
           let cold = BunnyFilmEngine.shared.coldClaim(postID: postID, url: url) {
            attach(cold, preferLiveHead: false)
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
        installObservers(claimed)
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
