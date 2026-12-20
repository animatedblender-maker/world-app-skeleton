import AVFoundation
import SwiftUI
import UIKit

/// Instagram-class film surface — decoded frame 0 on the layer before enter.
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
            detach()
            guard let player else { return }
            if bounds.width > 1, bounds.height > 1 {
                attach(player)
            } else {
                pendingAttach = player
            }
            return
        }
        if becameActive {
            kickAttempts = 0
        }
        syncPlayback()
    }

    private func attach(_ player: AVPlayer) {
        attachGeneration &+= 1
        let generation = attachGeneration
        kickAttempts = 0
        boundPlayer = player
        MediaPlaybackCoordinator.shared.register(player)
        if loops { player.actionAtItemEnd = .none }

        let alreadyPlaying = player.rate > 0.05
            || player.timeControlStatus == .playing
            || player.timeControlStatus == .waitingToPlayAtSpecifiedRate

        // Bind once — do not rebind on every kick (that flashed black on Feed).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.opacity = 1
        playerLayer.player = player
        CATransaction.commit()

        if alreadyPlaying {
            // Nudge layer to pick up live frames after handoff.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.player = nil
            playerLayer.player = player
            CATransaction.commit()
        } else if !wantsActive {
            BunnyFilmEngine.forcePausedLayerPaint(player, generation: generation) { [weak self] gen in
                self?.attachGeneration == gen
            }
        }

        readyObserver = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard let self, layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                self.onReadyForDisplay?()
                if self.wantsActive { self.kickPlay(rebindLayer: false) }
            }
        }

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
        syncPlayback()
    }

    private func detach() {
        kickRetryWork?.cancel()
        kickRetryWork = nil
        kickAttempts = 0
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        readyObserver?.invalidate()
        readyObserver = nil
        if let p = boundPlayer {
            p.pause()
            p.rate = 0
        }
        pendingAttach = nil
        boundPlayer = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.player = nil
        playerLayer.contents = nil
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
            boundPlayer?.pause()
            boundPlayer?.rate = 0
            boundPlayer?.isMuted = true
            boundPlayer?.volume = 0
        }
    }

    /// - Parameter rebindLayer: only true after a known stale layer; never on rate retries.
    private func kickPlay(rebindLayer: Bool) {
        guard wantsActive, let player = boundPlayer else { return }
        // App switcher / background — never restart film (UIBackgroundModes audio).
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
        if player.rate >= 0.95 {
            kickRetryWork?.cancel()
            kickRetryWork = nil
            kickAttempts = 0
            player.isMuted = wantsMuted
            player.volume = wantsMuted ? 0 : 1
            if playerLayer.isReadyForDisplay {
                onReadyForDisplay?()
            }
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.duckOthers])
            try session.setActive(true)
        } catch {
            print("[BunnyFilm] audioSession err=\(error.localizedDescription)")
        }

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

        player.safePlayImmediately(atRate: 1.0)
        if player.rate < 0.05 {
            player.play()
            player.rate = 1.0
        }
        print("[BunnyFilm] kick rate=\(String(format: "%.2f", player.rate)) disp=\(playerLayer.isReadyForDisplay) muted=\(player.isMuted) try=\(kickAttempts)")

        if player.rate >= 0.05 {
            kickRetryWork?.cancel()
            kickRetryWork = nil
            kickAttempts = 0
            onReadyForDisplay?()
            return
        }

        // Stuck on frame 0: a few gentle retries — never infinite layer rebinds.
        kickAttempts += 1
        guard kickAttempts <= 10 else { return }
        kickRetryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.kickPlay(rebindLayer: false)
        }
        kickRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }
}
