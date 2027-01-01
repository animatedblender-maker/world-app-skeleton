import AVFoundation
import SwiftUI
import UIKit

/// Instagram-class film surface — decoded frame 0 on the layer before enter.
/// Never clear `contents` on player swap — that flashed black on every Sparks swipe.
struct BunnyFilmSurface: UIViewRepresentable {
    let player: AVPlayer?
    var fillsFrame: Bool = true
    var isActive: Bool = false
    var isMuted: Bool = true
    var loops: Bool = true
    var onReadyForDisplay: (() -> Void)? = nil

    func makeUIView(context: Context) -> BunnyFilmUIView {
        let view = BunnyFilmUIView()
        view.fillsFrame = fillsFrame
        view.loops = loops
        view.onReadyForDisplay = onReadyForDisplay
        view.apply(player: player, active: isActive, muted: isMuted)
        return view
    }

    func updateUIView(_ uiView: BunnyFilmUIView, context: Context) {
        uiView.fillsFrame = fillsFrame
        uiView.loops = loops
        uiView.onReadyForDisplay = onReadyForDisplay
        uiView.apply(player: player, active: isActive, muted: isMuted)
    }

    static func dismantleUIView(_ uiView: BunnyFilmUIView, coordinator: ()) {
        uiView.apply(player: nil, active: false, muted: true)
    }
}

final class BunnyFilmUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    var fillsFrame: Bool = true {
        didSet { playerLayer.videoGravity = fillsFrame ? .resizeAspectFill : .resizeAspect }
    }
    var loops: Bool = true
    var onReadyForDisplay: (() -> Void)?

    private var boundPlayer: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private var readyObserver: NSKeyValueObservation?
    private var wantsActive = false
    private var wantsMuted = true
    private var pendingAttach: AVPlayer?
    private var kickRetryWork: DispatchWorkItem?
    private var kickAttempts = 0
    /// Bumps on attach / intentional rebind only — not on every rate nudge.
    private var attachGeneration: UInt64 = 0
    /// Avoid AVAudioSession.setActive on every kick (main-thread stall warnings).
    private static var audioSessionArmed = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        layer.backgroundColor = UIColor.black.cgColor
        playerLayer.backgroundColor = UIColor.black.cgColor
        playerLayer.videoGravity = fillsFrame ? .resizeAspectFill : .resizeAspect
        playerLayer.opacity = 1
        playerLayer.isOpaque = true
        playerLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "contents": NSNull(),
            "opacity": NSNull(),
            "videoGravity": NSNull(),
        ]
        isUserInteractionEnabled = false
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width > 1, bounds.height > 1, let pending = pendingAttach {
            pendingAttach = nil
            attach(pending)
        }
    }

    func apply(player: AVPlayer?, active: Bool, muted: Bool) {
        let becameActive = active && !wantsActive
        wantsActive = active
        wantsMuted = muted
        if player !== boundPlayer {
            if let player {
                // Different AVPlayer = different clip. Clear prior pixels so Sparks
                // never leak the previous tip while the next binds.
                attach(player, clearPriorContents: boundPlayer != nil)
            } else {
                detach(clearContents: true)
            }
            return
        }
        if becameActive {
            kickAttempts = 0
        }
        syncPlayback()
    }

    private func attach(_ player: AVPlayer, clearPriorContents: Bool = false) {
        let samePlayer = boundPlayer === player
        if !samePlayer {
            attachGeneration &+= 1
            tearObserversOnly()
        }
        let generation = attachGeneration
        kickAttempts = 0
        boundPlayer = player
        MediaPlaybackCoordinator.shared.register(player)
        if loops { player.actionAtItemEnd = .none }

        // Bind once. Clear prior clip pixels only when the player identity changes.
        if playerLayer.player !== player {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if clearPriorContents {
                playerLayer.contents = nil
            }
            playerLayer.player = player
            playerLayer.opacity = 1
            CATransaction.commit()
        }

        // Inactive neighbor: paint paused frame 0 under the finger.
        if !wantsActive, player.rate < 0.05 {
            BunnyFilmEngine.forcePausedLayerPaint(player, generation: generation) { [weak self] gen in
                self?.attachGeneration == gen
            }
        }

        if readyObserver == nil {
            readyObserver = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                guard let self, layer.isReadyForDisplay else { return }
                DispatchQueue.main.async {
                    self.onReadyForDisplay?()
                    if self.wantsActive { self.kickPlay(rebindLayer: false) }
                }
            }
        }

        if endObserver == nil {
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: player.currentItem,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.loops, self.wantsActive, let p = self.boundPlayer else { return }
                p.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    DispatchQueue.main.async { self?.kickPlay(rebindLayer: false) }
                }
            }
        }
        syncPlayback()
    }

    /// Drop observers without wiping the last decoded frame on the layer.
    private func tearObserversOnly() {
        kickRetryWork?.cancel()
        kickRetryWork = nil
        kickAttempts = 0
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        readyObserver?.invalidate()
        readyObserver = nil
    }

    private func detach(clearContents: Bool) {
        tearObserversOnly()
        // Never pause here — Feed→Sparks handoff parks the SAME AVPlayer.
        pendingAttach = nil
        boundPlayer = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.player = nil
        if clearContents {
            playerLayer.contents = nil
        }
        CATransaction.commit()
    }

    private func syncPlayback() {
        guard boundPlayer != nil else { return }
        if wantsActive {
            DispatchQueue.main.async { [weak self] in
                self?.kickPlay(rebindLayer: false)
            }
        } else {
            kickRetryWork?.cancel()
            kickRetryWork = nil
            kickAttempts = 0
            // Mute only when leaving focus. Pausing kills Feed→Sparks continue.
            boundPlayer?.isMuted = true
            boundPlayer?.volume = 0
        }
    }

    /// - Parameter rebindLayer: only true after a known stale layer; never on rate retries.
    private func kickPlay(rebindLayer: Bool) {
        guard wantsActive, let player = boundPlayer else { return }
        if MediaPlaybackCoordinator.shared.blocksPlaybackWhileInactive {
            kickRetryWork?.cancel()
            kickRetryWork = nil
            kickAttempts = 0
            player.pause()
            player.rate = 0
            player.isMuted = true
            player.volume = 0
            return
        }

        let displayed = playerLayer.isReadyForDisplay
        if player.rate >= 0.95, displayed {
            kickRetryWork?.cancel()
            kickRetryWork = nil
            kickAttempts = 0
            player.isMuted = wantsMuted
            player.volume = wantsMuted ? 0 : 1
            onReadyForDisplay?()
            return
        }

        // rate=1 + disp=false forever = silent/black tip. Pause → rebind → preroll paint → play.
        let needsPaintRecovery = !displayed && kickAttempts >= 2
            && (kickAttempts == 2 || kickAttempts == 6 || kickAttempts == 12 || kickAttempts == 20)
        if needsPaintRecovery {
            player.pause()
            player.rate = 0
            player.isMuted = true
            player.volume = 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.player = nil
            playerLayer.contents = nil
            playerLayer.player = player
            playerLayer.opacity = 1
            CATransaction.commit()
            BunnyFilmEngine.forcePausedLayerPaint(player)
            #if DEBUG
            let tcs = String(describing: player.timeControlStatus.rawValue)
            print("[BunnyFilm] kickPaintRecover try=\(kickAttempts) tcs=\(tcs) bounds=\(Int(bounds.width))x\(Int(bounds.height))")
            #endif
            kickAttempts += 1
            kickRetryWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.kickPlay(rebindLayer: false)
            }
            kickRetryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
            return
        }

        armAudioSessionIfNeeded()
        MediaPlaybackCoordinator.shared.ensurePlaybackAudioSession()
        BunnyFilmEngine.shared.makeAudibleSolo(player)
        player.isMuted = wantsMuted
        player.volume = wantsMuted ? 0 : 1
        if loops { player.actionAtItemEnd = .none }

        if rebindLayer || playerLayer.player !== player {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.player = player
            playerLayer.opacity = 1
            CATransaction.commit()
        }

        // Do NOT forcePausedLayerPaint on the hot path — preroll+immediate play flickered
        // every tip. Paint recovery above handles stuck disp=false.
        player.safePlayImmediately(atRate: 1.0)
        if player.rate < 0.05 {
            player.play()
            player.rate = 1.0
        }
        #if DEBUG
        let tcs = String(describing: player.timeControlStatus.rawValue)
        print("[BunnyFilm] kick rate=\(String(format: "%.2f", player.rate)) disp=\(playerLayer.isReadyForDisplay) muted=\(player.isMuted) try=\(kickAttempts) tcs=\(tcs)")
        #endif

        if player.rate >= 0.05, playerLayer.isReadyForDisplay {
            kickRetryWork?.cancel()
            kickRetryWork = nil
            kickAttempts = 0
            onReadyForDisplay?()
            return
        }

        kickAttempts += 1
        guard kickAttempts <= 36 else {
            if player.rate >= 0.05 { onReadyForDisplay?() }
            return
        }
        let shouldRebind = kickAttempts == 8 || kickAttempts == 16 || kickAttempts == 28
        kickRetryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.kickPlay(rebindLayer: shouldRebind)
        }
        kickRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func armAudioSessionIfNeeded() {
        guard !Self.audioSessionArmed else { return }
        Self.audioSessionArmed = true
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .moviePlayback, options: [.duckOthers])
                try session.setActive(true)
            } catch {
                Self.audioSessionArmed = false
                print("[BunnyFilm] audioSession err=\(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Dual-buffer seat (no nil-player flicker)

// MARK: - Outside-the-box Sparks/Feed film seat
//
// Old path: SwiftUI `@State player?` → nil → Color.black → claim → attach → kick
//= black blink / lag on every tip.
//
// New path: one UIKit seat owns dual AVPlayerLayers. Tip paints on FRONT.
// NEXT warms on BACK. Swap only when back.isReadyForDisplay — front never clears.
// SwiftUI only passes postID + isActive (never an optional AVPlayer).

struct BunnyFilmSeat: UIViewRepresentable {
    let postID: String
    let url: URL
    var isActive: Bool = false
    var isMuted: Bool = true
    var loops: Bool = true
    var fillsFrame: Bool = true
    var startTime: Double? = nil
    var isPausedByUser: Bool = false
    var seekToSeconds: Double? = nil
    var onFramesReady: (() -> Void)? = nil
    var onProgress: ((Double, Double) -> Void)? = nil
    var onVideoSize: ((CGSize) -> Void)? = nil
    var onSeekConsumed: (() -> Void)? = nil

    func makeUIView(context: Context) -> BunnyFilmSeatView {
        let v = BunnyFilmSeatView()
        v.onFramesReady = onFramesReady
        v.onProgress = onProgress
        v.onVideoSize = onVideoSize
        v.onSeekConsumed = onSeekConsumed
        v.apply(
            postID: postID,
            url: url,
            active: isActive && !isPausedByUser,
            muted: isMuted,
            loops: loops,
            fillsFrame: fillsFrame,
            startTime: startTime,
            seekToSeconds: seekToSeconds
        )
        return v
    }

    func updateUIView(_ uiView: BunnyFilmSeatView, context: Context) {
        uiView.onFramesReady = onFramesReady
        uiView.onProgress = onProgress
        uiView.onVideoSize = onVideoSize
        uiView.onSeekConsumed = onSeekConsumed
        uiView.apply(
            postID: postID,
            url: url,
            active: isActive && !isPausedByUser,
            muted: isMuted,
            loops: loops,
            fillsFrame: fillsFrame,
            startTime: startTime,
            seekToSeconds: seekToSeconds
        )
    }

    static func dismantleUIView(_ uiView: BunnyFilmSeatView, coordinator: ()) {
        uiView.shutdown()
    }
}

final class BunnyFilmSeatView: UIView {
    var onFramesReady: (() -> Void)?
    var onProgress: ((Double, Double) -> Void)?
    var onVideoSize: ((CGSize) -> Void)?
    var onSeekConsumed: (() -> Void)?

    private let frontLayer = AVPlayerLayer()
    private let backLayer = AVPlayerLayer()
    private var frontIsA = true

    private var boundPostID: String = ""
    private var frontPlayer: AVPlayer?
    private var backPlayer: AVPlayer?
    private var pendingPostID: String?
    private var pendingURL: URL?

    private var wantsActive = false
    private var wantsMuted = true
    private var loops = true
    private var fillsFrame = true
    private var startTime: Double?

    private var readyObs: NSKeyValueObservation?
    private var endObs: NSObjectProtocol?
    private var timeObs: Any?
    private var sizeObs: NSKeyValueObservation?
    private var kickWork: DispatchWorkItem?
    private var swapWork: DispatchWorkItem?
    private var claimTask: Task<Void, Never>?
    private var kickAttempts = 0
    private static var audioArmed = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        for layer in [frontLayer, backLayer] {
            layer.backgroundColor = UIColor.black.cgColor
            layer.videoGravity = .resizeAspectFill
            layer.opacity = 1
            layer.isOpaque = true
            layer.actions = [
                "contents": NSNull(),
                "opacity": NSNull(),
                "bounds": NSNull(),
                "position": NSNull(),
            ]
            self.layer.addSublayer(layer)
        }
        backLayer.opacity = 0
        isUserInteractionEnabled = false
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    override func layoutSubviews() {
        super.layoutSubviews()
        frontLayer.frame = bounds
        backLayer.frame = bounds
    }

    func apply(
        postID: String,
        url: URL,
        active: Bool,
        muted: Bool,
        loops: Bool,
        fillsFrame: Bool,
        startTime: Double?,
        seekToSeconds: Double?
    ) {
        self.loops = loops
        self.fillsFrame = fillsFrame
        self.startTime = startTime
        wantsMuted = muted
        let gravity: AVLayerVideoGravity = fillsFrame ? .resizeAspectFill : .resizeAspect
        frontLayer.videoGravity = gravity
        backLayer.videoGravity = gravity

        let becameActive = active && !wantsActive
        wantsActive = active

        if postID != boundPostID, pendingPostID != postID {
            present(postID: postID, url: url)
        } else if pendingPostID == postID {
            // Claim in flight for this tip — do not cancel/restart (that caused rare no-start).
            if !active {
                muteAndPauseFront()
            }
        } else if becameActive {
            kickAttempts = 0
            kickFront()
        } else if !active {
            muteAndPauseFront()
        } else {
            frontPlayer?.isMuted = muted
            frontPlayer?.volume = muted ? 0 : 1
            if active, frontPlayer?.rate ?? 0 < 0.05 {
                kickAttempts = 0
                kickFront()
            }
        }

        if let seek = seekToSeconds, seek.isFinite, seek >= 0, let p = frontPlayer {
            let t = CMTime(seconds: seek, preferredTimescale: 600)
            p.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
            onSeekConsumed?()
        }
    }

    func shutdown() {
        claimTask?.cancel()
        claimTask = nil
        kickWork?.cancel()
        swapWork?.cancel()
        tearObservers()
        if let id = pendingPostID ?? (boundPostID.isEmpty ? nil : boundPostID),
           let p = frontPlayer {
            if SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: id) {
                SparkWarmPool.shared.parkContinuing(postID: id, player: p)
            } else {
                SparkWarmPool.shared.park(postID: id, player: p)
            }
        }
        frontPlayer = nil
        backPlayer = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frontLayer.player = nil
        frontLayer.contents = nil
        backLayer.player = nil
        backLayer.contents = nil
        CATransaction.commit()
        boundPostID = ""
        pendingPostID = nil
    }

    // MARK: - Present / dual buffer

    private func present(postID: String, url: URL) {
        pendingPostID = postID
        pendingURL = url
        claimTask?.cancel()
        swapWork?.cancel()
        kickWork?.cancel()
        kickAttempts = 0

        // Cell reuse / tip change: never hold the previous Spark's pixels.
        // Brief black until the next tip is ready beats leaking the last clip.
        if !boundPostID.isEmpty, boundPostID != postID {
            blankFrontToBlack(parkingID: boundPostID)
        }

        BunnyFilmEngine.shared.warm(postID: postID, url: url, deep: true, prioritize: wantsActive)
        claimTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.claimAndArmBack(postID: postID, url: url)
        }
    }

    /// Drop previous tip pixels immediately (black void under next claim).
    private func blankFrontToBlack(parkingID: String) {
        tearObservers()
        if let old = frontPlayer {
            old.isMuted = true
            old.volume = 0
            if old.rate > 0.05 {
                old.pause()
                old.rate = 0
            }
            BunnyFilmEngine.shared.park(parkingID, player: old, continuing: false)
        }
        if let oldBack = backPlayer {
            oldBack.pause()
            oldBack.rate = 0
            oldBack.isMuted = true
            oldBack.volume = 0
        }
        frontPlayer = nil
        backPlayer = nil
        boundPostID = ""
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frontLayer.player = nil
        frontLayer.contents = nil
        frontLayer.opacity = 1
        backLayer.player = nil
        backLayer.contents = nil
        backLayer.opacity = 0
        CATransaction.commit()
    }

    @MainActor
    private func claimAndArmBack(postID: String, url: URL) async {
        let deadline = Date().addingTimeInterval(wantsActive ? 2.5 : 4.0)
        var player: AVPlayer?
        while Date() < deadline {
            if Task.isCancelled { return }
            if pendingPostID != postID { return }
            if let hit = SparkWarmPool.shared.claim(postID: postID) {
                player = hit
                break
            }
            if !BunnyFilmEngine.shared.hasPlayer(postID) {
                BunnyFilmEngine.shared.warm(postID: postID, url: url, deep: true, prioritize: wantsActive)
            }
            if BunnyFilmEngine.shared.isWarming(postID) {
                await BunnyFilmEngine.shared.awaitReady(postIDs: [postID], timeout: 0.35)
                continue
            }
            if let cold = BunnyFilmEngine.shared.coldClaim(postID: postID, url: url) {
                player = cold
                break
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        guard let player, pendingPostID == postID else { return }

        // First seat paint — bind FRONT directly (no prior frame to hold).
        if boundPostID.isEmpty || frontPlayer == nil {
            bindFront(player: player, postID: postID)
            return
        }

        // Same id already front — nothing to do.
        if boundPostID == postID, frontPlayer === player {
            if wantsActive { kickFront() }
            return
        }

        armBack(player: player, postID: postID)
    }

    private func bindFront(player: AVPlayer, postID: String) {
        tearObservers()
        // Park previous front if different id.
        if let old = frontPlayer, !boundPostID.isEmpty, boundPostID != postID {
            BunnyFilmEngine.shared.park(boundPostID, player: old, continuing: false)
        }
        frontPlayer = player
        boundPostID = postID
        pendingPostID = nil
        MediaPlaybackCoordinator.shared.register(player)
        applyStartTimeIfNeeded(player)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frontLayer.contents = nil
        frontLayer.player = player
        frontLayer.opacity = 1
        backLayer.player = nil
        backLayer.contents = nil
        backLayer.opacity = 0
        CATransaction.commit()
        installObservers(on: player)
        if wantsActive {
            kickAttempts = 0
            kickFront()
        } else {
            muteAndPauseFront()
            BunnyFilmEngine.forcePausedLayerPaint(player)
        }
        SparkWarmPool.shared.noteLiveExportCandidate(postID: postID, player: player)
    }

    private func armBack(player: AVPlayer, postID: String) {
        if let oldBack = backPlayer, oldBack !== player {
            // Soft park — don't thrash.
            if let pending = pendingPostID, pending != postID {
                BunnyFilmEngine.shared.park(pending, player: oldBack, continuing: false)
            }
        }
        backPlayer = player
        MediaPlaybackCoordinator.shared.register(player)
        applyStartTimeIfNeeded(player)
        player.isMuted = true
        player.volume = 0
        if player.rate > 0.05 {
            player.pause()
            player.rate = 0
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backLayer.player = player
        backLayer.opacity = 0
        CATransaction.commit()
        BunnyFilmEngine.forcePausedLayerPaint(player)

        readyObs?.invalidate()
        readyObs = backLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard let self, layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                self.swapBackToFront(postID: postID)
            }
        }
        // Failsafe — front is already black after post change; promote as soon as claim exists.
        swapWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.swapBackToFront(postID: postID, force: true)
        }
        swapWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }

    private func swapBackToFront(postID: String, force: Bool = false) {
        guard pendingPostID == postID || boundPostID == postID || force else { return }
        guard let player = backPlayer else { return }
        if !force, !backLayer.isReadyForDisplay { return }

        let oldID = boundPostID
        let oldPlayer = frontPlayer

        tearObservers()
        frontPlayer = player
        boundPostID = postID
        pendingPostID = nil
        backPlayer = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // New tip only — clear any stale front pixels before binding.
        frontLayer.contents = nil
        frontLayer.player = player
        frontLayer.opacity = 1
        backLayer.player = nil
        backLayer.contents = nil
        backLayer.opacity = 0
        CATransaction.commit()

        if let oldPlayer, !oldID.isEmpty, oldID != postID {
            oldPlayer.pause()
            oldPlayer.rate = 0
            BunnyFilmEngine.shared.park(oldID, player: oldPlayer, continuing: false)
        }

        installObservers(on: player)
        if wantsActive {
            kickAttempts = 0
            kickFront()
        } else {
            muteAndPauseFront()
            BunnyFilmEngine.forcePausedLayerPaint(player)
        }
        onFramesReady?()
        SparkWarmPool.shared.noteLiveExportCandidate(postID: postID, player: player)
    }

    // MARK: - Playback

    private func kickFront() {
        guard wantsActive, let player = frontPlayer else { return }
        if MediaPlaybackCoordinator.shared.blocksPlaybackWhileInactive {
            player.pause()
            player.rate = 0
            player.isMuted = true
            player.volume = 0
            // App inactive — retry when we become active again via apply().
            return
        }
        Self.armAudioIfNeeded()
        BunnyFilmEngine.shared.makeAudibleSolo(player)
        player.isMuted = wantsMuted
        player.volume = wantsMuted ? 0 : 1
        if loops { player.actionAtItemEnd = .none }
        player.safePlayImmediately(atRate: 1.0)
        if player.rate < 0.05 {
            player.play()
            player.rate = 1.0
        }
        let displayed = frontLayer.isReadyForDisplay
        if player.rate >= 0.95, displayed {
            onFramesReady?()
            kickWork?.cancel()
            kickWork = nil
            kickAttempts = 0
            return
        }
        // Keep nudging until rate+display stick (rare Sparks no-start).
        kickAttempts += 1
        guard kickAttempts <= 28 else {
            if player.rate >= 0.05 { onFramesReady?() }
            return
        }
        kickWork?.cancel()
        let rebind = kickAttempts == 10 || kickAttempts == 20
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if rebind, let p = self.frontPlayer, self.frontLayer.player !== p {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.frontLayer.player = p
                CATransaction.commit()
            }
            self.kickFront()
        }
        kickWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func muteAndPauseFront() {
        kickWork?.cancel()
        kickWork = nil
        kickAttempts = 0
        guard let player = frontPlayer else { return }
        player.isMuted = true
        player.volume = 0
        if player.rate > 0.05 {
            player.pause()
            player.rate = 0
        }
    }

    private func applyStartTimeIfNeeded(_ player: AVPlayer) {
        guard let startTime, startTime > 0.25 else { return }
        let head = player.currentTime().seconds
        guard head.isFinite, abs(head - startTime) > 0.35 else { return }
        let continuing = SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: boundPostID)
            || SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: pendingPostID ?? "")
        if continuing, head > 0.05 { return }
        let t = CMTime(seconds: startTime, preferredTimescale: 600)
        player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func installObservers(on player: AVPlayer) {
        tearObservers()
        if loops {
            endObs = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: player.currentItem,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.loops, self.wantsActive else { return }
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    DispatchQueue.main.async { self?.kickFront() }
                }
            }
        }
        if onProgress != nil {
            timeObs = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
                queue: .main
            ) { [weak self] time in
                guard let self else { return }
                let cur = time.seconds
                let dur = player.currentItem?.duration.seconds ?? 0
                if cur.isFinite, dur.isFinite, dur > 0 {
                    self.onProgress?(cur, dur)
                }
            }
        }
        if let item = player.currentItem {
            sizeObs = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
                let size = item.presentationSize
                guard size.width > 1, size.height > 1 else { return }
                DispatchQueue.main.async { self?.onVideoSize?(size) }
            }
        }
        if frontLayer.isReadyForDisplay {
            onFramesReady?()
            if wantsActive { kickFront() }
        } else {
            readyObs = frontLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.onFramesReady?()
                    if self.wantsActive {
                        self.kickAttempts = 0
                        self.kickFront()
                    }
                }
            }
        }
    }

    private func tearObservers() {
        if let endObs {
            NotificationCenter.default.removeObserver(endObs)
            self.endObs = nil
        }
        if let timeObs, let p = frontPlayer {
            p.removeTimeObserver(timeObs)
        }
        timeObs = nil
        sizeObs?.invalidate()
        sizeObs = nil
        readyObs?.invalidate()
        readyObs = nil
    }

    private static func armAudioIfNeeded() {
        guard !audioArmed else { return }
        audioArmed = true
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .moviePlayback, options: [.duckOthers])
                try session.setActive(true)
            } catch {
                audioArmed = false
            }
        }
    }
}
