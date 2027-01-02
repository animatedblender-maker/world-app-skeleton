import AVFoundation
import SwiftUI
import UIKit

struct VideoPlayerView: View {
    @Environment(AppState.self) private var appState

    let url: URL
    let posterURL: URL?
    var placement: String? = nil
    var countryCode: String? = nil
    var contentCountryCode: String? = nil
    var postID: String? = nil
    /// Off by default — Feed/Hubs must opt in. Accidental true + placement blocked chrome.
    var adsEnabled: Bool = false
    var isActive: Bool = true
    var loops: Bool = false
    var muted: Bool = false
    var showsControls: Bool = false
    /// Feed hubs: chrome hidden until tap; auto-hides after 3s; tap again dismisses early.
    var tapToRevealControls: Bool = false
    var allowsFullscreen: Bool = false
    /// When set (Hubs feed), FS hands off to continuous player instead of remounting a cover.
    var onFullscreenRequest: (() -> Void)? = nil
    /// Hubs long-form only — never Sparks. Shows CC + caption overlay on the light AV path.
    var allowsCaptions: Bool = false
    var startTime: Double? = nil
    /// When false, teardown won't write a lower position over an existing resume point (mini player).
    var persistsPositionOnTeardown: Bool = true
    /// When true, mute/unmute updates app-wide feed mute (all feed videos stay in sync).
    var sharesFeedMute: Bool = false
    /// When true, crop to fill the card — no black bars. Always preferred for Hubs / feed video.
    var fillsFrame: Bool = true
    /// Top inset reserved for mute / badge so fill doesn’t cover controls.
    var topChromeReserve: CGFloat = 0
    /// Bottom inset reserved for timeline/transport so fill doesn’t cover controls.
    var bottomChromeReserve: CGFloat = 0
    /// When true, build/buffer a silent player even while `isActive` is false (feed Sparks).
    var preloadsWhenInactive: Bool = false
    var onViewed: (() -> Void)? = nil
    /// Progress callback for Sparks timeline scrubber: (currentSeconds, durationSeconds).
    var onProgress: ((Double, Double) -> Void)? = nil
    /// Fired once when the first painted frames replace the poster (IG/YT handoff).
    var onFramesReady: (() -> Void)? = nil
    /// Natural presentation size (for Sparks smart fill vs letterbox).
    var onVideoSize: ((CGSize) -> Void)? = nil
    /// When set to a non-nil value, seek there once then clear via `onSeekConsumed`.
    var seekToSeconds: Double? = nil
    var onSeekConsumed: (() -> Void)? = nil
    /// Sparks player: bump when the page becomes focused so playback always starts at 0
    /// (independent of pause/unpause, which only toggles `isActive`).
    var restartFromBeginningToken: UInt = 0
    /// User pause on the focused Spark — freezes the **current frame** (does not deactivate
    /// the page, seek to 0, or swap to poster/black).
    var isPausedByUser: Bool = false
    /// Feed→Sparks open only: allow claiming a continuing handoff player when share id ≠ origin id.
    /// Must stay false for swipe / preload — otherwise post B installs post A's film.
    var allowsContinuingHandoffClaim: Bool = false

    @State private var adFinished = false
    @State private var player: AVPlayer?
    @State private var didReportView = false
    @State private var loopObserver: NSObjectProtocol?
    @State private var statusObserver: NSKeyValueObservation?
    @State private var timeObserver: Any?
    @State private var timeObserverPlayer: AVPlayer?
    @State private var loadFailed = false
    @State private var didRetryWithPublicURL = false
    /// Hard cap on cold recoveries — prevents infinite fail loops on dead media.
    @State private var playbackRecoveryPasses = 0
    @State private var configuredURL: URL?
    @State private var showFullscreen = false
    @State private var isPlaying = false
    @State private var isMuted = false
    @State private var currentSeconds: Double = 0
    @State private var durationSeconds: Double = 0
    @State private var showChrome = false
    @State private var chromeTask: Task<Void, Never>?
    @State private var lastNotedPlaybackSecond: Int = -1
    /// When the user pauses via chrome, do not auto-resume until they press play or leave the slot.
    @State private var userWantsPause = false
    /// Live flags for AVPlayer observers — View `isActive` is a struct capture and goes stale
    /// when LazyVStack keeps inactive Spark cards mounted (ghost audio from 1–2 pages ago).
    @State private var liveGate = VideoPlayerLiveGate()
    /// Last Sparks page-focus restart we already applied (so unpause doesn't re-seek → black flash).
    @State private var lastHandledRestartToken: UInt = 0
    /// Hide AVPlayerLayer while seeking to t=0 so the poster underlay stays visible (no black flash).
    @State private var isRestartSeeking = false
    /// Keep poster on top until AVPlayer is actually producing frames (not just “play() called”).
    @State private var showPosterCover = true
    @State private var didReportVideoSize = false
    @State private var presentationSizeObserver: NSKeyValueObservation?
    /// Debounce loop restarts (DidPlayToEnd + near-end time observer can both fire).
    @State private var lastLoopRestartAt: Date = .distantPast
    @State private var isLoopRestarting = false
    /// Always start off — never inherit CC from a previous video / UserDefaults.
    @State private var captionsEnabled = false
    @State private var transcript: TranscriptService.Transcript?
    @State private var activeCaption: String?
    @State private var captionsHint: String?
    @State private var liveCaptionHandle: LiveCaptionHandle?
    @State private var captionClock = CaptionPlayheadClock()

    private var captionsAvailable: Bool {
        allowsCaptions && TranscriptService.isTranscriptablePostID(postID)
    }

    private var shouldShowAd: Bool {
        adsEnabled && isActive && !adFinished && placement != nil
    }

    private var shouldShowChrome: Bool {
        showsControls && showChrome && player != nil && !shouldShowAd
    }

    /// Poster only when we truly have no usable video surface.
    /// Never cover just because `!isPlaying` — that re-flashes black/poster on every swipe.
    /// User-paused keeps the live video layer visible so the frame freezes in place.
    private var shouldShowPosterCover: Bool {
        if isPausedByUser, player != nil, !isRestartSeeking { return false }
        if player == nil { return true }
        // Mid hard-seek with no ready item: keep poster. Once ready, leave layer visible.
        if isRestartSeeking, player?.currentItem?.status != .readyToPlay { return true }
        return showPosterCover
    }

    /// Letterbox / cold floor — always matte. Clear over black AVPlayerLayer was the Feed flash.
    private var softVideoFloor: some View {
        Theme.videoVoid
    }

    var body: some View {
        // Sparks (no chrome) → BunnyFilmPlayer.
        // Hubs (showsControls / tap chrome) → playerStage: timeline scrubber + play/±10s
        // + mute/FS, tap to show, auto-hide after 3s (scheduleChromeHide).
        if usesBareBunnyFilm, let id = postID {
            BunnyFilmPlayer(
                url: bunnyFilmURL,
                postID: id,
                posterURL: posterURL,
                isActive: isActive,
                isMuted: sharesFeedMute ? appState.feedVideosMuted : isMuted,
                loops: loops,
                fillsFrame: fillsFrame,
                startTime: startTime,
                onFramesReady: {
                    onFramesReady?()
                    onViewed?()
                },
                onProgress: onProgress,
                onVideoSize: onVideoSize,
                isPausedByUser: isPausedByUser
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .background(Color.black)
        } else {
            playerStage
                .fullScreenCover(isPresented: $showFullscreen) {
                    fullscreenCover
                }
        }
    }

    /// Feed Sparks + Hubs → BunnyFilmPlayer for enter-frame instant play.
    /// Full Hubs timeline chrome lives on continuous/expanded player; feed cell stays light.
    private var usesBareBunnyFilm: Bool {
        guard BunnyFilmBudget.engineEnabled else { return false }
        guard postID != nil else { return false }
        if ArchiveVideoPlayback.isArchiveURL(url) { return false }
        // Feed cards that share mute (Home) always use BunnyFilm — even when
        // showsControls/FS flags are set for hubs chrome. Non-feed surfaces keep playerStage.
        if !sharesFeedMute, showsControls || tapToRevealControls || allowsFullscreen || allowsCaptions {
            return false
        }
        let play = bunnyFilmURL
        // Require Bunny / media.matterya hosts — bare http(s) took non-Bunny URLs into
        // claim/coldClaim and stayed black forever on miss.
        return MediaURLResolver.looksLikeBunnyCDNURL(play)
            || play.host?.contains("matterya.com") == true
    }

    /// Progressive Bunny / media.matterya.com — not archive CDN.
    private var usesBunnyFilmEngine: Bool {
        guard BunnyFilmBudget.engineEnabled else { return false }
        guard postID != nil else { return false }
        if ArchiveVideoPlayback.isArchiveURL(url) { return false }
        let play = bunnyFilmURL
        return MediaURLResolver.looksLikeBunnyCDNURL(play)
            || play.host?.contains("matterya.com") == true
    }

    private var bunnyFilmURL: URL {
        MediaURLResolver.bunnyCDNURL(rewriting: url) ?? url
    }

    private var fullscreenCover: some View {
        MatteryaFullscreenPlayer(
            url: url,
            posterURL: posterURL,
            startTime: currentSeconds,
            initialMuted: isMuted,
            onViewed: onViewed
        )
    }

    /// Split from `body` so the type checker stays under the complexity limit.
    private var playerStage: some View {
        playerLifecycleCore
            .onChange(of: isActive) { _, active in
                handleIsActiveChange(active)
            }
            .onChange(of: isPausedByUser) { _, paused in
                handleIsPausedByUserChange(paused)
            }
            .onChange(of: restartFromBeginningToken) { _, token in
                handleRestartTokenChange(token)
            }
            .onChange(of: muted) { _, newValue in
                guard !sharesFeedMute else { return }
                isMuted = newValue
                liveGate.isMuted = newValue
                player?.isMuted = newValue
            }
            .onChange(of: appState.feedVideosMuted) { _, globalMuted in
                guard sharesFeedMute else { return }
                isMuted = globalMuted
                liveGate.isMuted = globalMuted
                player?.isMuted = globalMuted
            }
            .onChange(of: userWantsPause) { _, paused in
                liveGate.userWantsPause = paused
            }
            .onChange(of: isMuted) { _, mutedNow in
                liveGate.isMuted = mutedNow
            }
            .onChange(of: adFinished) { _, finished in
                if finished {
                    Task { await ensurePlayer(forceRebuild: true) }
                }
            }
            .onChange(of: url) { oldURL, newURL in
                // Same LongForm/Sparks asset with a new signed query or Bunny↔R2 host —
                // keep the live buffer. Remount mid-play was the Feed Hubs white stall.
                if MediaURLResolver.isSamePlaybackAsset(oldURL, newURL) {
                    configuredURL = newURL
                    return
                }
                // Poster/black FIRST — never leave previous AVPlayer pixels on screen.
                // Sparks / Feed instant: keep layer open (cover was blank swipe).
                showPosterCover = (sparksSnapReveal || feedInstantFilm) ? false : true
                isRestartSeeking = false
                isPlaying = false
                teardownPlayer(park: false)
                Task { await ensurePlayer(forceRebuild: true) }
            }
            .onChange(of: postID) { _, _ in
                // New clip: cover unless Sparks/Feed instant (those keep the layer open).
                showPosterCover = !(sparksSnapReveal || feedInstantFilm)
                isRestartSeeking = false
                isPlaying = false
                // New clip → CC off (do not keep captions from the previous video).
                liveCaptionHandle?.cancel()
                liveCaptionHandle = nil
                captionsEnabled = false
                activeCaption = nil
                captionsHint = nil
                transcript = nil
                teardownPlayer(park: false)
                Task { await ensurePlayer(forceRebuild: true) }
            }
            .onChange(of: seekToSeconds) { _, target in
                handleSeekToSecondsChange(target)
            }
            .onDisappear {
                teardownPlayer()
            }
    }

    private var playerLifecycleCore: some View {
        playerRoot
            // Clear when poster exists — matte (not black) when Feed instant-film has no poster.
            .background(posterURL == nil ? Theme.videoVoid : Color.clear)
            .onAppear { handlePlayerAppear() }
            .task(id: postID) {
                // Every new post starts with CC off.
                liveCaptionHandle?.cancel()
                liveCaptionHandle = nil
                captionsEnabled = false
                activeCaption = nil
                captionsHint = nil
                guard captionsAvailable else { return }
                await loadLightPathTranscriptIfNeeded()
            }
            .task(id: "\(postID ?? url.absoluteString)-warm-claim") {
                // Focus: adopt/claim ASAP. Peek: only when first frame ready (paused film
                // before enter). Do not cold-install — dual AVPlayer → XPC black.
                guard let postID else { return }
                guard preloadsWhenInactive || feedInstantFilm || liveGate.isActive else { return }
                let focus = liveGate.isActive
                let spins = focus ? 180 : 150
                let nap: UInt64 = focus ? 16_000_000 : 32_000_000
                for _ in 0..<spins {
                    if player != nil { return }
                    if focus {
                        if SparkWarmPool.shared.isReadyAtStart(postID: postID)
                            || SparkWarmPool.shared.hasWarmOrInflight(postID: postID) {
                            SparkWarmPool.shared.boostWarmPriority(postID: postID)
                            await ensurePlayer(forceRebuild: false)
                            if player != nil { return }
                        } else if FeedVideoFocus.shared.allowsFeedAVWarm || !sharesFeedMute {
                            SparkWarmPool.shared.warmSingle(
                                postID: postID,
                                url: url,
                                deep: true,
                                prioritize: true
                            )
                        }
                    } else if SparkWarmPool.shared.isReadyAtStart(postID: postID) {
                        // Peek: paused first frame before the card enters.
                        await ensurePlayer(forceRebuild: false)
                        if player != nil { return }
                    } else if FeedVideoFocus.shared.allowsFeedAVWarm || !sharesFeedMute {
                        if !SparkWarmPool.shared.hasWarmOrInflight(postID: postID) {
                            SparkWarmPool.shared.warmSingle(
                                postID: postID,
                                url: url,
                                deep: true,
                                prioritize: false
                            )
                        }
                    }
                    try? await Task.sleep(nanoseconds: nap)
                }
            }
            .onChange(of: currentSeconds) { _, seconds in
                refreshLightPathCaption(at: seconds)
            }
            .onChange(of: captionsEnabled) { _, enabled in
                handleCaptionsEnabledChange(enabled)
            }
            .onChange(of: showsControls) { _, visible in
                handleShowsControlsChange(visible)
            }
            .onChange(of: tapToRevealControls) { _, tapToReveal in
                handleTapToRevealChange(tapToReveal)
            }
            .onReceive(NotificationCenter.default.publisher(for: .matteryaResumePlaybackAfterInterrupt)) { _ in
                handleResumeAfterInterrupt()
            }
            .onReceive(NotificationCenter.default.publisher(for: .matteryaExportPlaybackForHandoff)) { note in
                handleExportPlaybackForHandoff(note)
            }
    }

    @ViewBuilder
    private var playerRoot: some View {
        ZStack(alignment: .bottom) {
            softVideoFloor
            filmBand
            transportChromeOverlay
            filmCaptionOverlay
            captionsHintOverlay
        }
    }

    /// Top mute strip + uncropped film + bottom timeline strip.
    private var filmBand: some View {
        VStack(spacing: 0) {
            if topChromeReserve > 0 {
                Color.black
                    .frame(height: topChromeReserve)
                    .allowsHitTesting(false)
            }
            filmSurface
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if bottomChromeReserve > 0 {
                Color.black
                    .frame(height: bottomChromeReserve)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private var filmSurface: some View {
        ZStack {
            if let posterURL {
                CachedAsyncImage(
                    url: posterURL,
                    maxPixelSize: 900,
                    contentMode: fillsFrame ? .fill : .fit,
                    placeholder: AnyView(softVideoFloor)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .allowsHitTesting(false)
            }

            filmPlaybackLayer

            if shouldShowPosterCover {
                posterCoverLayer
            }
        }
    }

    @ViewBuilder
    private var filmPlaybackLayer: some View {
        if shouldShowAd, let placement {
            AdPrerollView(
                placement: placement,
                countryCode: countryCode,
                contentCountryCode: contentCountryCode,
                postID: postID,
                onComplete: { adFinished = true }
            )
        } else if let player {
            // Black void under AV until frames paint (cream matte was the white flash).
            MatteryaVideoSurface(
                player: player,
                fillsFrame: fillsFrame,
                softFloorClear: false,
                softFloorMatte: true
            )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                // Sparks + Feed instant film: keep the layer visible (opacity-0 was the
                // remaining blank gap on swipe / enter-frame while cover waited on paint).
                .opacity((sparksSnapReveal || feedInstantFilm) ? 1 : (shouldShowPosterCover ? 0 : 1))
                .contentShape(Rectangle())
                .onTapGesture {
                    guard showsControls else { return }
                    toggleChromeFromTap()
                }
        } else if loadFailed {
            unavailableState
        } else if posterURL == nil {
            // Instant-film miss: matte only — ProgressView read as a black stall on scroll.
            Theme.videoVoid
        }
    }

    private var posterCoverLayer: some View {
        ZStack {
            softVideoFloor
            if let posterURL {
                CachedAsyncImage(
                    url: posterURL,
                    maxPixelSize: 900,
                    contentMode: fillsFrame ? .fill : .fit,
                    placeholder: AnyView(Theme.videoVoid)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .allowsHitTesting(false)
            } else if let postID {
                FrameZeroFallbackPoster(
                    postID: postID,
                    videoURL: url,
                    fillsFrame: fillsFrame,
                    allowClientExtract: false,
                    seedPosterURL: Frame0PosterCache.url(for: postID)
                )
                .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var transportChromeOverlay: some View {
        // Always keep a tap catcher while transport chrome is allowed — otherwise
        // after 3s auto-hide there is nothing to tap to bring timeline/play back.
        if showsControls, !shouldShowAd, player != nil {
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        toggleChromeFromTap()
                    }
                if shouldShowChrome {
                    lightPathTransportControls
                        .transition(.opacity)
                }
            }
            .padding(.top, topChromeReserve)
            .padding(.bottom, bottomChromeReserve)
        }
    }

    private var lightPathTransportControls: some View {
        MatteryaVideoControls(
            isPlaying: isPlaying,
            isMuted: isMuted,
            currentSeconds: currentSeconds,
            durationSeconds: durationSeconds,
            showsFullscreen: allowsFullscreen,
            isFullscreen: false,
            topInset: 12,
            captionsEnabled: captionsEnabled,
            showsCaptionsToggle: captionsAvailable,
            onCaptionsToggle: { Task { await toggleLightPathCaptions() } },
            onPlayPause: { togglePlayback() },
            onMuteToggle: { toggleMute() },
            onSeek: { seek(to: $0) },
            onFullscreen: allowsFullscreen ? { handleFullscreenTap() } : nil,
            onExitFullscreen: nil
        )
    }

    private func handleFullscreenTap() {
        if let onFullscreenRequest {
            onFullscreenRequest()
        } else {
            openFullscreen()
        }
    }

    @ViewBuilder
    private var filmCaptionOverlay: some View {
        if captionsEnabled, let line = activeCaption, !line.isEmpty {
            MatteryaFilmCaption(
                text: line,
                maxWidthPadding: 36,
                bottomPadding: (shouldShowChrome ? 58 : 28) + bottomChromeReserve
            )
            .zIndex(40)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var captionsHintOverlay: some View {
        if let captionsHint, !captionsHint.isEmpty {
            VStack {
                Spacer(minLength: 0)
                Text(captionsHint)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.paper)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Theme.ink.opacity(0.7), in: Capsule())
                    .padding(.bottom, 88)
            }
            .allowsHitTesting(false)
            .zIndex(45)
            .transition(.opacity)
        }
    }

    private var unavailableState: some View {
        VStack(spacing: 10) {
            Image(systemName: "play.slash")
                .font(.title2)
                .foregroundStyle(Theme.accentBright.opacity(0.85))
            Text("Video unavailable")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
            Button("Try again") {
                loadFailed = false
                didRetryWithPublicURL = false
                playbackRecoveryPasses = 0
                Task { await ensurePlayer(forceRebuild: true) }
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(Theme.accentBright)
        }
    }

    private func openFullscreen() {
        player?.pause()
        isPlaying = false
        showFullscreen = true
    }

    private func togglePlayback() {
        guard let player else { return }
        if isPlaying {
            userWantsPause = true
            liveGate.userWantsPause = true
            player.pause()
            isPlaying = false
        } else {
            // Resume: inactive path force-mutes — restore user mute state or audio is gone.
            userWantsPause = false
            liveGate.userWantsPause = false
            kickAudiblePlayback(on: player)
        }
        scheduleChromeHide()
    }

    /// Solo + play only when this card is the live focused Spark / feed winner.
    /// - Parameter deferForLayer: wait one runloop so `MatteryaVideoSurface` can attach
    ///   at non-zero bounds before `play()` — same-turn play caused audio-on-black.
    @MainActor
    private func kickAudiblePlayback(on player: AVPlayer, deferForLayer: Bool = true) {
        // liveGate is authoritative (View `isActive` can be stale in async end-of-clip
        // callbacks — that blocked Sparks from looping after they finished).
        guard liveGate.isActive, !liveGate.userWantsPause else {
            player.pause()
            player.isMuted = true
            player.volume = 0
            player.rate = 0
            isPlaying = false
            return
        }
        // App inactive / background — never re-kick (audio background mode would leak).
        if MediaPlaybackCoordinator.shared.blocksPlaybackWhileInactive {
            player.pause()
            player.isMuted = true
            player.volume = 0
            player.rate = 0
            isPlaying = false
            return
        }
        // Cold open / splash: never audible (and skip play) until Feed autoplay unlocks.
        if sharesFeedMute, !FeedVideoFocus.shared.autoplayUnlocked {
            player.pause()
            player.isMuted = true
            player.volume = 0
            player.rate = 0
            isPlaying = false
            return
        }
        // Borrowed peek → claim on play so deepen + pool ownership match the tip.
        if let postID {
            _ = SparkWarmPool.shared.claim(postID: postID)
        }
        // Always defer one runloop so MatteryaVideoSurface can attach at non-zero
        // bounds before play(). Same-turn play on a ready tip was the audio-on-black
        // path: layer attach wiped contents and skipped forcePausedLayerPaint (rate>0).
        if deferForLayer {
            // Do NOT read `self.player` in the deferred closure — VideoPlayerView is a
            // struct; the captured copy often still sees player==nil after `@State`
            // assignment, so the identity guard aborted every ready Feed Spark kick
            // (black on Feed, but Sparks player played the same URL).
            liveGate.pendingKickPlayer = player
            DispatchQueue.main.async { [weak liveGate] in
                guard let liveGate, liveGate.isActive, !liveGate.userWantsPause else { return }
                guard liveGate.pendingKickPlayer === player else { return }
                liveGate.pendingKickPlayer = nil
                self.kickAudiblePlayback(on: player, deferForLayer: false)
            }
            return
        }
        // Re-sync epoch so feed Sparks keep looping after a prior full-screen Sparks session.
        liveGate.pageEpoch = MediaPlaybackCoordinator.shared.sparkPageEpoch
        let epoch = liveGate.pageEpoch
        guard MediaPlaybackCoordinator.shared.soloSparkAudio(keeping: player, pageEpoch: epoch) else {
            isPlaying = false
            return
        }
        guard MediaPlaybackCoordinator.shared.allowPlaybackIfSolo(player, pageEpoch: epoch) else {
            isPlaying = false
            return
        }
        // Feed cards: ALWAYS start muted. warmClaimIsPrerolled used to clear showPosterCover
        // before kick, so the old holdSilent check went false and audio started on a black layer.
        let holdSilentUntilFrames =
            showPosterCover
            || sharesFeedMute
            || !FeedVideoFocus.shared.autoplayUnlocked
        player.isMuted = holdSilentUntilFrames || liveGate.isMuted
        player.volume = (holdSilentUntilFrames || liveGate.isMuted) ? 0 : 1
        // Ensure end-of-item still notifies so loop restarts (pool may have set .pause).
        if loops {
            player.actionAtItemEnd = .none
        }
        player.play()
        player.safePlayImmediately(atRate: 1.0)
        isPlaying = true
        isRestartSeeking = false
        reportViewIfNeeded()
        // Mid-clip handoff already has painted frames — drop poster instantly (no 64ms blink).
        let t = player.currentTime().seconds
        if t.isFinite, t >= 0.25 {
            showPosterCover = false
            applyLiveMuteAfterFrames(on: player)
            onFramesReady?()
            return
        }
        // IG/YT: never unmute / lift on readyToPlay alone — black AV until first frames.
        if playerHasPaintedFrames(player) {
            markPosterCoverReady()
        } else {
            revealPlayerWhenFramesReady(player)
        }
    }

    @MainActor
    private func applyLiveMuteAfterFrames(on player: AVPlayer) {
        player.isMuted = liveGate.isMuted
        player.volume = liveGate.isMuted ? 0 : 1
        if !liveGate.isMuted {
            MediaPlaybackCoordinator.shared.ensurePlaybackAudioSession()
        }
    }

    /// Sparks fullscreen (loops, not feed-mute cards): snap poster lift like IG/Loops.
    /// Independent of fillsFrame — landscape fit clips must still lift cover on warm claim.
    private var sparksSnapReveal: Bool {
        loops && !sharesFeedMute
    }

    /// Home Feed instant film (657): no poster URL + feed mute share — never opacity-0
    /// the AV layer over `Theme.videoVoid` (that was the black flash before first frame).
    private var feedInstantFilm: Bool {
        sharesFeedMute && loops && posterURL == nil
    }

    /// Home Feed embeds: void under film — snap reveal like the old R2/slug path once warm.
    /// The long 0.12s + 64ms guard made every enter-frame wait on black even after preroll.
    private var feedSnapReveal: Bool {
        sharesFeedMute && loops
    }

    /// True only when the layer is likely painting pixels (not a black ready buffer).
    private func playerHasPaintedFrames(_ player: AVPlayer) -> Bool {
        let t = player.currentTime().seconds
        // Warm Feed/Sparks: ~1 frame past start. Cold Hub path keeps the longer band.
        let threshold = (sparksSnapReveal || feedSnapReveal) ? 0.02 : 0.12
        let advanced = t.isFinite && t >= threshold
        let moving = player.rate > 0.05
            || (player.timeControlStatus == .playing && player.rate > 0.01)
        return moving && advanced
    }

    /// Warm pool finished silentBufferFill + preroll — first frame is in the decoder.
    private func warmClaimIsPrerolled(_ player: AVPlayer, alreadyAtStart: Bool) -> Bool {
        guard alreadyAtStart else { return false }
        guard let item = player.currentItem, item.status == .readyToPlay else { return false }
        // Sparks + Feed instant film: readyToPlay at t≈0 is enough — waiting on
        // presentationSize left a black void on already-decoded warm claims.
        if sparksSnapReveal || feedInstantFilm { return true }
        let size = item.presentationSize
        if size.width > 2, size.height > 2 { return true }
        return item.isPlaybackLikelyToKeepUp
    }

    @MainActor
    private func markPosterCoverReady() {
        // Cover may already be down (warmClaimIsPrerolled) while audio is still held —
        // still run unmute + onFramesReady once paint proof exists.
        let liftCover = showPosterCover
        // Mid-clip: no settle delay.
        if let player, player.currentTime().seconds.isFinite, player.currentTime().seconds >= 0.25 {
            showPosterCover = false
            applyLiveMuteAfterFrames(on: player)
            onFramesReady?()
            return
        }
        // Feed/Sparks warm: lift this tick (old R2 speed). Cold Hub: brief settle.
        let settleNs: UInt64 = (sparksSnapReveal || feedSnapReveal) ? 0 : 64_000_000
        if settleNs == 0 {
            showPosterCover = false
            if let player {
                applyLiveMuteAfterFrames(on: player)
            }
            onFramesReady?()
            return
        }
        let player = self.player
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: settleNs)
            guard liveGate.isActive, !liveGate.userWantsPause else { return }
            if liftCover, !showPosterCover { return }
            if let player, !playerHasPaintedFrames(player) { return }
            showPosterCover = false
            if let player {
                applyLiveMuteAfterFrames(on: player)
            }
            onFramesReady?()
        }
    }

    /// Drop poster cover only after AVPlayer is producing frames (never on readyToPlay alone).
    @MainActor
    private func revealPlayerWhenFramesReady(_ player: AVPlayer) {
        Task { @MainActor in
            // ~2.5s max — stay on poster / muted the whole time (Instagram/YT).
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 40_000_000)
                guard liveGate.isActive, !liveGate.userWantsPause else { return }
                if playerHasPaintedFrames(player) {
                    isRestartSeeking = false
                    markPosterCoverReady()
                    return
                }
            }
            // Last resort: only if clearly playing AND time has advanced.
            if liveGate.isActive,
               player.currentItem?.status == .readyToPlay,
               playerHasPaintedFrames(player) {
                isRestartSeeking = false
                markPosterCoverReady()
            }
        }
    }

    /// Restart from 0 for looping Sparks (full player + feed shares).
    /// Keeps the last decoded frame on the layer during seek — never flash poster/void.
    @MainActor
    private func restartLoop(on player: AVPlayer) {
        guard loops else { return }
        guard liveGate.isActive, !liveGate.userWantsPause else { return }
        // Debounce dual end signals (notification + near-end time observer).
        let now = Date()
        if isLoopRestarting || now.timeIntervalSince(lastLoopRestartAt) < 0.35 {
            return
        }
        isLoopRestarting = true
        lastLoopRestartAt = now
        currentSeconds = 0
        liveGate.onProgress?(0, durationSeconds)
        player.actionAtItemEnd = .none
        // Freeze last frame on layer (do not cover) while seeking to head.
        player.pause()
        player.rate = 0
        showPosterCover = false
        Task { @MainActor in
            defer { self.isLoopRestarting = false }
            _ = await player.seek(
                to: .zero,
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            guard self.player === player else { return }
            guard self.liveGate.isActive, !self.liveGate.userWantsPause, self.loops else { return }
            self.currentSeconds = 0
            // Same surface — never remount or poster-cover across the loop boundary.
            self.showPosterCover = false
            self.kickAudiblePlayback(on: player)
            if player.rate < 0.01, self.liveGate.isActive, !self.liveGate.userWantsPause {
                player.isMuted = self.liveGate.isMuted
                player.volume = self.liveGate.isMuted ? 0 : 1
                player.play()
                player.safePlayImmediately(atRate: 1.0)
                self.isPlaying = true
                self.revealPlayerWhenFramesReady(player)
            }
        }
    }

    /// Activate / mount: Sparks page-focus restarts from 0 once per token; unpause resumes mid-clip.
    @MainActor
    private func handleActivationOrMount(forceRebuild: Bool) {
        let needsRestart = restartFromBeginningToken > 0
            && restartFromBeginningToken != lastHandledRestartToken
        if needsRestart {
            lastHandledRestartToken = restartFromBeginningToken
            restartPlaybackFromBeginning()
            return
        }
        resumeOrEnsurePlayer(forceRebuild: forceRebuild)
    }

    /// Prefer sync resume when a buffered player already exists; async only for cold start.
    @MainActor
    private func resumeOrEnsurePlayer(forceRebuild: Bool) {
        if !forceRebuild, let player, player.currentItem != nil {
            if liveGate.isActive, !liveGate.userWantsPause {
                kickAudiblePlayback(on: player)
                if player.status != .readyToPlay || player.currentItem?.status != .readyToPlay {
                    Task { await ensurePlayer(forceRebuild: false) }
                }
                return
            }
            if preloadsWhenInactive || liveGate.isActive {
                player.pause()
                player.isMuted = true
                player.volume = 0
                isPlaying = false
                return
            }
        }
        Task { await ensurePlayer(forceRebuild: forceRebuild || player?.currentItem == nil) }
    }

    /// Soft seek to start. When already at t≈0, play immediately — never free-play then snap.
    @MainActor
    private func softSeekToBeginning(playAfter: Bool) {
        currentSeconds = 0
        lastNotedPlaybackSecond = -1
        guard let player, player.currentItem != nil else {
            isRestartSeeking = false
            return
        }
        // Sparks / Feed instant: keep last decoded frame visible during seek (no black cover).
        showPosterCover = !(sparksSnapReveal || feedInstantFilm)
        // Warm pool parks at exact 0 — only treat true start as ready (not <1.5s mid-clip).
        if SparkWarmPool.isAtStart(player) {
            isRestartSeeking = false
            if playAfter, liveGate.isActive, !liveGate.userWantsPause {
                kickAudiblePlayback(on: player)
            }
            return
        }
        // Mid-clip → exact 0, then play. Zero tolerance so we don't land on a late keyframe.
        isRestartSeeking = true
        player.pause()
        player.rate = 0
        Task { @MainActor in
            guard self.player === player else { return }
            _ = await player.seek(
                to: .zero,
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            guard self.player === player else { return }
            self.currentSeconds = 0
            self.isRestartSeeking = false
            self.showPosterCover = !(self.sparksSnapReveal || self.feedInstantFilm)
            if playAfter, self.liveGate.isActive, !self.liveGate.userWantsPause {
                self.kickAudiblePlayback(on: player)
            }
        }
    }

    /// Sparks page focus: play from t=0 without a black flash when already parked at start.
    @MainActor
    private func restartPlaybackFromBeginning() {
        if let player, player.currentItem != nil {
            softSeekToBeginning(playAfter: true)
            return
        }
        // Cold path — ensure player (installClaimed also soft-seeks to 0).
        Task {
            await ensurePlayer(forceRebuild: player?.currentItem == nil)
            await MainActor.run {
                self.softSeekToBeginning(playAfter: true)
            }
        }
    }

    private func toggleMute() {
        isMuted.toggle()
        player?.isMuted = isMuted
        player?.volume = isMuted ? 0 : 1
        if sharesFeedMute {
            appState.feedVideosMuted = isMuted
        }
        scheduleChromeHide()
    }

    private func seek(to seconds: Double) {
        guard let player else { return }
        let sec = SafeNumeric.nonNegativeSeconds(seconds)
        let time = CMTime(seconds: sec, preferredTimescale: 600)
        player.seek(to: time)
        currentSeconds = sec
        lastNotedPlaybackSecond = -1
        trackPlaybackPositionIfNeeded()
        scheduleChromeHide()
    }

    private func applyInitialChromeVisibility() {
        if showsControls, !tapToRevealControls {
            showChrome = true
        } else {
            showChrome = false
        }
    }

    private func handlePlayerAppear() {
        liveGate.isActive = isActive
        liveGate.userWantsPause = userWantsPause
        liveGate.onProgress = onProgress
        // Feed hubs: start hidden until tap (CC rides with chrome). Other surfaces keep chrome on.
        applyInitialChromeVisibility()
        // Feed→Sparks continue: never start covered — claim already has painted frames.
        // Only this post's continue flags (never a blanket hasContinuingParked — that flashed old film).
        // Exact post id only — blanket hasContinuingParked stole earlier sparks’ film on swipe.
        let handoffContinue = allowsContinuingHandoffClaim && (postID.map {
            SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: $0)
                || appState.shouldContinuePlayback(for: $0)
        } ?? false)
        // Sparks + Feed instant film: never start covered — opacity-0 cover was the blank swipe.
        let warmReady = postID.map { SparkWarmPool.shared.isReadyAtStart(postID: $0) } ?? false
        showPosterCover = (sparksSnapReveal || feedInstantFilm) ? false : !handoffContinue
        if (sparksSnapReveal || feedInstantFilm), !warmReady {
            showPosterCover = false
        }
        // Inactive mount with an existing painted player: keep the frozen frame, never Frame-0 poster.
        if !isActive, let player, playerHasPaintedFrames(player) {
            showPosterCover = false
        }
        if isActive {
            liveGate.pageEpoch = MediaPlaybackCoordinator.shared.sparkPageEpoch
        }
        isMuted = sharesFeedMute ? appState.feedVideosMuted : muted
        liveGate.isMuted = isMuted
        configureAudioSession()
        // Buffer the moment the cell mounts (feed + Sparks) — don't wait for focus.
        handleActivationOrMount(forceRebuild: player?.currentItem == nil)
        if !handoffContinue, let player, liveGate.isActive, !liveGate.userWantsPause {
            revealPlayerWhenFramesReady(player)
        }
        reportVideoSizeIfNeeded(from: player?.currentItem)
        if captionsAvailable {
            Task { await loadLightPathTranscriptIfNeeded() }
        }
    }

    private func handleCaptionsEnabledChange(_ enabled: Bool) {
        if enabled {
            refreshLightPathCaption(at: currentSeconds)
        } else {
            activeCaption = nil
            captionsHint = nil
        }
    }

    private func handleShowsControlsChange(_ visible: Bool) {
        // Focus win must not auto-pop CC/chrome on feed hubs (tap-to-reveal only).
        if visible, !tapToRevealControls {
            showChrome = true
            scheduleChromeHide()
        } else if !visible {
            // Brief playGate blips: cancel pending hide, but keep reveal state so a
            // soft focus loss does not require a mystery re-tap after return.
            chromeTask?.cancel()
            chromeTask = nil
            if !tapToRevealControls {
                showChrome = false
            }
        }
    }

    private func handleTapToRevealChange(_ tapToReveal: Bool) {
        if tapToReveal {
            showChrome = false
            chromeTask?.cancel()
            chromeTask = nil
        } else if showsControls {
            showChrome = true
        }
    }

    private func handleResumeAfterInterrupt() {
        // App switcher / background — never re-kick (VoIP keeps UIBackgroundModes audio).
        if MediaPlaybackCoordinator.shared.blocksPlaybackWhileInactive { return }
        // liveGate + solo only — never resume an off-screen / non-solo Spark
        // (comments overlay used to wake “older” pages that still had isActive=true).
        guard liveGate.isActive, !liveGate.userWantsPause, let player, player.currentItem != nil else { return }
        // Chat / Sparks dismiss hard-mutes then may post resume for hubs mini only.
        // Never unmute a Spark that was just silenced (rate 0 + muted + vol 0).
        if player.isMuted, player.volume < 0.01, player.rate < 0.01 {
            return
        }
        // Must already be solo — do not claim solo here (that stole audio from the current Spark).
        guard MediaPlaybackCoordinator.shared.isSolo(player) else {
            player.pause()
            player.isMuted = true
            player.volume = 0
            player.rate = 0
            return
        }
        if player.rate < 0.01 {
            kickAudiblePlayback(on: player)
        }
    }

    private func handleExportPlaybackForHandoff(_ note: Notification) {
        guard let ids = note.userInfo?["postIDs"] as? [String],
              let postID,
              ids.contains(postID),
              let player,
              player.currentItem != nil,
              player.status != .failed
        else { return }
        persistPlaybackPosition()
        // Stamp the same playhead on every handoff id (share → origin).
        let sec = SafeNumeric.nonNegativeSeconds(currentSeconds)
        if sec >= 0.05 {
            for id in ids where id != postID {
                YouTubeCatalogService.shared.notePlaybackPosition(sec, for: id, duration: nil)
            }
        }
        SparkWarmPool.shared.clearLiveExportCandidate(postID: postID, player: player)
        // presentGlobalSparks may already have sync-parked this player — detach only.
        if !SparkWarmPool.shared.isParked(postID: postID, player: player) {
            if sec > 0.45 {
                SparkWarmPool.shared.parkContinuing(postID: postID, player: player)
            } else {
                SparkWarmPool.shared.park(postID: postID, player: player)
            }
        }
        // Detach without destroying the item (pool owns it now).
        removeTimeObserver()
        teardownPlayerObservers()
        self.player = nil
        isPlaying = false
        showPosterCover = true
    }

    private func handleIsActiveChange(_ active: Bool) {
        liveGate.isActive = active
        liveGate.onProgress = onProgress
        if active {
            // Bind to the current page epoch so late observers from prior pages cannot re-solo.
            liveGate.pageEpoch = MediaPlaybackCoordinator.shared.sparkPageEpoch
            // Respect user pause if they paused then we re-entered the same page.
            userWantsPause = isPausedByUser
            liveGate.userWantsPause = isPausedByUser
            if isPausedByUser {
                // Stay on frozen frame — no poster swap, no restart seek.
                player?.pause()
                isPlaying = false
                showPosterCover = false
                return
            }
            // IG/YT: readyToPlay ≠ first painted frame. Keep poster until rate/frames.
            if let player, playerHasPaintedFrames(player) {
                markPosterCoverReady()
            } else if let player {
                revealPlayerWhenFramesReady(player)
            }
            // Re-bind progress + ensure observer is alive after focus (preload path).
            if let player {
                attachTimeObserver(to: player)
                // Push one immediate tick so the rail isn't stuck at 0 until the next interval.
                let t = player.currentTime().seconds
                let cur = t.isFinite ? max(0, t) : 0
                currentSeconds = cur
                if let item = player.currentItem {
                    updateDuration(from: item)
                    reportVideoSizeIfNeeded(from: item)
                }
                liveGate.onProgress?(cur, durationSeconds)
            }
            handleActivationOrMount(forceRebuild: false)
        } else {
            // Page left the viewport — not a user pause.
            if restartFromBeginningToken == 0 {
                persistPlaybackPosition()
            }
            player?.pause()
            player?.isMuted = true
            player?.volume = 0
            isPlaying = false
            // Keep last decoded frame under the next page; don't force poster swap.
            // Never seek-to-0 while the cell may still be on-screen mid-swipe (that flashed
            // the already-watched spark’s first frame). Rewind after didEndDisplaying.
            isRestartSeeking = false
            userWantsPause = false
            liveGate.userWantsPause = false
        }
    }

    private func handleIsPausedByUserChange(_ paused: Bool) {
        liveGate.userWantsPause = paused
        userWantsPause = paused
        guard liveGate.isActive, let player, player.currentItem != nil else { return }
        if paused {
            // Freeze current frame — keep AVPlayer layer visible (no poster / black).
            player.pause()
            isPlaying = false
            showPosterCover = false
            isRestartSeeking = false
        } else {
            kickAudiblePlayback(on: player)
        }
    }

    private func handleRestartTokenChange(_ token: UInt) {
        guard token > 0, token != lastHandledRestartToken else { return }
        guard !isPausedByUser else {
            lastHandledRestartToken = token
            return
        }
        // Sparks / Feed instant: never black-cover across restart.
        showPosterCover = !(sparksSnapReveal || feedInstantFilm)
        guard isActive || liveGate.isActive else {
            softSeekToBeginning(playAfter: false)
            return
        }
        handleActivationOrMount(forceRebuild: false)
    }

    private func handleSeekToSecondsChange(_ target: Double?) {
        guard let target else { return }
        seek(to: target)
        currentSeconds = target
        if isActive, !userWantsPause {
            player?.play()
            player?.safePlayImmediately(atRate: 1.0)
            isPlaying = true
        }
        onSeekConsumed?()
    }

    private func toggleChromeFromTap() {
        guard showsControls else { return }
        let next = !showChrome
        withAnimation(.easeInOut(duration: 0.18)) {
            showChrome = next
        }
        if next {
            scheduleChromeHide()
        } else {
            chromeTask?.cancel()
            chromeTask = nil
        }
    }

    @MainActor
    private func toggleLightPathCaptions() async {
        scheduleChromeHide()
        let next = !captionsEnabled
        guard next else {
            liveCaptionHandle?.cancel()
            liveCaptionHandle = nil
            captionsEnabled = false
            activeCaption = nil
            captionsHint = nil
            return
        }
        guard let postID, TranscriptService.isTranscriptablePostID(postID) else {
            setLightPathCaptionsHint("Captions unavailable")
            return
        }
        captionsEnabled = true
        captionsHint = nil

        if let cached = TranscriptService.cached(postID), cached.isReady,
           !TranscriptService.looksTruncated(cached, videoDuration: durationSeconds) {
            transcript = cached
            refreshLightPathCaption(at: currentSeconds)
            return
        }

        liveCaptionHandle?.cancel()
        captionClock.seconds = currentSeconds
        captionClock.duration = durationSeconds
        let mediaURL = url
        let clock = captionClock
        liveCaptionHandle = LiveCaptionEngine.start(
            postID: postID,
            mediaURL: mediaURL,
            playhead: { clock.seconds },
            duration: { clock.duration }
        ) { updated in
            transcript = updated
            if updated.status == "failed" {
                captionsEnabled = false
                setLightPathCaptionsHint(lightPathCaptionsUnavailableHint(for: updated))
                liveCaptionHandle?.cancel()
                liveCaptionHandle = nil
                return
            }
            refreshLightPathCaption(at: currentSeconds)
        }
    }

    @MainActor
    private func loadLightPathTranscriptIfNeeded(force: Bool = false) async {
        guard captionsAvailable, let postID else {
            transcript = nil
            activeCaption = nil
            return
        }
        if !force, let cached = TranscriptService.cached(postID) {
            transcript = cached
            if captionsEnabled { refreshLightPathCaption(at: currentSeconds) }
            if cached.isReady { return }
        }
        if let fetched = await TranscriptService.fetch(postID: postID, force: force) {
            transcript = fetched
            if captionsEnabled { refreshLightPathCaption(at: currentSeconds) }
        }
    }

    private func refreshLightPathCaption(at seconds: Double) {
        guard captionsEnabled, let transcript else {
            activeCaption = nil
            return
        }
        let next = TranscriptService.textAt(time: seconds, in: transcript)
        if next != activeCaption {
            activeCaption = next
        }
    }

    private func lightPathCaptionsUnavailableHint(for transcript: TranscriptService.Transcript?) -> String {
        let err = transcript?.error?.lowercased() ?? ""
        if err.contains("audio_missing") || err.contains("audio_export") || err.contains("export")
            || err.contains("operation stopped") || err.contains("cannot open")
            || err.contains("audio_download") {
            return "Couldn’t extract audio — tap CC to retry"
        }
        if err.contains("captions_model_missing") || err.contains("modelsunavailable") {
            return "Captions model missing — rebuild the app"
        }
        if err.contains("empty_transcript") {
            return "No speech detected"
        }
        if let raw = transcript?.error?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let short = raw.count > 72 ? String(raw.prefix(69)) + "…" : raw
            return "Captions unavailable — \(short)"
        }
        return "Captions unavailable"
    }

    private func setLightPathCaptionsHint(_ message: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            captionsHint = message
        }
    }

    private func scheduleChromeHide() {
        guard showsControls else { return }
        chromeTask?.cancel()
        // Tap video → show; idle 3s while playing → hide.
        // While paused, keep play/scrubber visible (Archive hubs parity).
        chromeTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard isPlaying else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    showChrome = false
                }
            }
        }
    }

    @MainActor
    private func ensurePlayer(forceRebuild: Bool = false) async {
        // Always preload when we have a post id (feed Sparks / hubs shares / reels pager).
        let shouldPreload = preloadsWhenInactive || liveGate.isActive
        // Inactive + no preload → hard silence and bail.
        if !isActive, !shouldPreload {
            player?.pause()
            player?.isMuted = true
            player?.volume = 0
            isPlaying = false
            return
        }
        // Ads only when actively playing the slot.
        if isActive {
            guard adFinished || !shouldShowAd else { return }
        }

        // stopAllPlayback() can nil out currentItem while the view stays mounted (persistent feed).
        let itemMissing = player != nil && player?.currentItem == nil
        if forceRebuild || configuredURL != url || itemMissing {
            // Don't park a broken/wrong URL player — rebuild cold.
            teardownPlayer(park: false)
            configuredURL = url
            didRetryWithPublicURL = false
            playbackRecoveryPasses = 0
            userWantsPause = false
        }

        if player == nil {
            loadFailed = false
            var installedClaim = false
            if let claimed = claimHandoffPlayer() {
                installClaimedPlayer(claimed)
                installedClaim = true
            }
            // Focus: claim ready only — zero await before film attaches.
            if !installedClaim, liveGate.isActive, let postID {
                if let claimed = SparkWarmPool.shared.claimReadyOrAdopt(postID: postID) {
                    installClaimedPlayer(claimed)
                    installedClaim = true
                }
            }
            // Inactive peek: BORROW parked frame-0 — do not claim. Claiming every peek
            // drained the pool → mid-scroll coldClaim + PlayerRemoteXPC (see device logs).
            if !installedClaim, let postID, !liveGate.isActive, preloadsWhenInactive {
                if let ready = BunnyFilmEngine.shared.playerIfReady(postID) {
                    installClaimedPlayer(ready)
                    installedClaim = true
                }
            }
            if !installedClaim {
                // Peek / inactive: mount ONLY when first frame is ready (paused at t≈0).
                if !liveGate.isActive, preloadsWhenInactive {
                    if let postID {
                        if let ready = BunnyFilmEngine.shared.playerIfReady(postID) {
                            installClaimedPlayer(ready)
                            return
                        }
                        if !SparkWarmPool.shared.hasWarmOrInflight(postID: postID) {
                            SparkWarmPool.shared.warmSingle(
                                postID: postID,
                                url: url,
                                deep: true,
                                prioritize: false
                            )
                        }
                    }
                    return
                }
                // Focus miss: claim ready → promote soft slot → await in-flight → cold last.
                if let postID {
                    if let claimed = SparkWarmPool.shared.claimReadyOrAdopt(postID: postID) {
                        installClaimedPlayer(claimed)
                        return
                    }
                    let bunnyMiss = MediaURLResolver.bunnyOnlyNoR2Backup
                        && BunnyHotPathGate.shared.isMissing(postID: postID)
                    if bunnyMiss {
                        loadFailed = true
                        return
                    }
                    // Soft/in-flight: promote or await — never leave focus on void while warming.
                    SparkWarmPool.shared.boostWarmPriority(postID: postID)
                    SparkWarmPool.shared.warmSingle(
                        postID: postID,
                        url: url,
                        deep: true,
                        prioritize: true
                    )
                    if let promoted = BunnyFilmEngine.shared.coldClaim(postID: postID, url: url),
                       promoted.currentItem != nil {
                        installClaimedPlayer(promoted)
                        return
                    }
                    // coldClaim nil while warming / gate — poll for ready frame 0 (no twin player).
                    Task { @MainActor in
                        await SparkWarmPool.shared.awaitReady(postIDs: [postID], timeout: 1.4)
                        guard liveGate.isActive, self.player == nil else { return }
                        if let claimed = SparkWarmPool.shared.claimReadyOrAdopt(postID: postID) {
                            installClaimedPlayer(claimed)
                            return
                        }
                        if let cold = BunnyFilmEngine.shared.coldClaim(postID: postID, url: url) {
                            installClaimedPlayer(cold)
                            return
                        }
                        let bunnyMiss = MediaURLResolver.bunnyOnlyNoR2Backup
                            && BunnyHotPathGate.shared.isMissing(postID: postID)
                        if bunnyMiss {
                            loadFailed = true
                        }
                    }
                    return
                }
                // No postID (orphan URL): cold install only.
                let playURL = MediaURLResolver.bunnyCDNURL(rewriting: url)
                    ?? (MediaURLResolver.looksLikeBunnyCDNURL(url) ? url : nil)
                if let playURL {
                    if playURL != url { configuredURL = playURL }
                    installPlayer(using: MediaPlaybackConfiguration(url: playURL, headers: nil))
                } else {
                    let configuration = await MediaURLResolver.playbackConfiguration(
                        for: url,
                        postID: postID
                    )
                    guard liveGate.isActive || preloadsWhenInactive else {
                        if let postID { SparkWarmPool.shared.release(postID: postID) }
                        return
                    }
                    if configuration.url != url { configuredURL = configuration.url }
                    installPlayer(using: configuration)
                }
            }
        }

        // Preload / inactive: hard silence (also after slow resolve returns).
        if !isActive || !liveGate.isActive {
            player?.pause()
            player?.isMuted = true
            player?.volume = 0
            player?.rate = 0
            isPlaying = false
            return
        }

        // Solo this player — kill every other Spark / feed / warm-pool voice.
        if let player {
            if liveGate.isActive, !liveGate.userWantsPause, isActive {
                kickAudiblePlayback(on: player)
            } else {
                player.pause()
                player.isMuted = true
                player.volume = 0
                player.rate = 0
                isPlaying = false
            }
        }
    }

    @MainActor
    private func installClaimedPlayer(_ claimed: AVPlayer) {
        // Same instance already mounted (peek→focus) — do not rebind / deepen / seek (XPC thrash).
        if player === claimed {
            if let postID {
                SparkWarmPool.shared.markInUse(postID: postID)
            }
            return
        }
        claimed.automaticallyWaitsToMinimizeStalling = false
        claimed.actionAtItemEnd = loops ? .none : .pause
        MediaPlaybackCoordinator.shared.register(claimed)
        // Deepen only when already ready — raising peak on a loading item stressed XPC.
        let feedHubsCard = sharesFeedMute && loops && !fillsFrame
        let ready = claimed.status == .readyToPlay || claimed.currentItem?.status == .readyToPlay
        if ready {
            SparkWarmPool.deepenForwardBufferIfNeeded(for: claimed, force: feedHubsCard)
        }

        let gate = liveGate
        // Seek-to-0 only when this page is focused. Inactive preload / deactivate must keep
        // the frozen mid-clip — seeking while the cell slides off flashed Frame 0.
        let needsExactStart = liveGate.isActive && (restartFromBeginningToken > 0 || loops)
        let alreadyAtStart = SparkWarmPool.isAtStart(claimed)

        // Feed → Sparks/Hubs handoff FIRST — never pause/poster over a live mid-clip buffer.
        // Require midClipHead so a t≈0 "continuing" park cannot skip Continue watching resume.
        let claimWasContinuing = SparkWarmPool.shared.takeLastClaimWasContinuing()
        let t0 = claimed.currentTime().seconds
        let midClipHead = t0.isFinite && t0 > 0.45
        // Mid-clip handoff only for THIS post / this claim — never any parked continuing.
        let handoffFlag = allowsContinuingHandoffClaim && (
            claimWasContinuing
            || (postID.map { SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: $0) } ?? false)
            || (postID.map { appState.shouldContinuePlayback(for: $0) } ?? false)
        )
        let resumeAt = resolvedStartTime()
        let savedAhead = resumeAt >= 0.5
            && !(t0.isFinite && abs(t0 - resumeAt) < 1.0)
            && !(t0.isFinite && t0 + 1.5 >= resumeAt)
        let continueMid = midClipHead && handoffFlag && !savedAhead
        if continueMid {
            if let postID {
                SparkWarmPool.shared.clearContinueFlag(postID: postID)
                appState.clearContinuePlayback(for: postID)
                SparkWarmPool.shared.noteLiveExportCandidate(postID: postID, player: claimed)
            }
            currentSeconds = t0.isFinite ? max(0, t0) : 0
            showPosterCover = false
            player = claimed
            if let item = claimed.currentItem {
                // deepenForwardBufferIfNeeded already ran; keep Sparks continue ≥8s.
                if item.preferredForwardBufferDuration < 8 {
                    item.preferredForwardBufferDuration = 8
                }
                updateDuration(from: item)
                reportVideoSizeIfNeeded(from: item)
                attachLoopObserver(for: item, player: claimed, gate: gate)
            }
            attachTimeObserver(to: claimed)
            if liveGate.isActive, !liveGate.userWantsPause {
                _ = MediaPlaybackCoordinator.shared.soloSparkAudio(
                    keeping: claimed,
                    pageEpoch: liveGate.pageEpoch
                )
                kickAudiblePlayback(on: claimed)
            }
            return
        }

        if let postID {
            SparkWarmPool.shared.clearContinueFlag(postID: postID)
            appState.clearContinuePlayback(for: postID)
        }

        // Continue watching / saved playhead: seek before first audible frame.
        if savedAhead {
            claimed.pause()
            claimed.rate = 0
            claimed.isMuted = true
            claimed.volume = 0
            if let item = claimed.currentItem {
                if item.preferredForwardBufferDuration < 8 {
                    item.preferredForwardBufferDuration = 8
                }
                updateDuration(from: item)
                reportVideoSizeIfNeeded(from: item)
                attachLoopObserver(for: item, player: claimed, gate: gate)
            }
            attachTimeObserver(to: claimed)
            player = claimed
            claimed.actionAtItemEnd = loops ? .none : .pause
            showPosterCover = !(sparksSnapReveal || feedInstantFilm)
            currentSeconds = resumeAt
            Task { @MainActor in
                guard self.player === claimed else { return }
                _ = await claimed.seek(
                    to: CMTime(seconds: resumeAt, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                )
                guard self.player === claimed else { return }
                self.currentSeconds = resumeAt
                self.showPosterCover = !(self.sparksSnapReveal || self.feedInstantFilm)
                if self.liveGate.isActive, !self.liveGate.userWantsPause {
                    self.kickAudiblePlayback(on: claimed)
                } else {
                    claimed.pause()
                    claimed.isMuted = true
                    claimed.volume = 0
                }
            }
            return
        }

        // Warm pool at t≈0: pause until playhead confirmed, then play.
        claimed.pause()
        claimed.rate = 0

        if liveGate.isActive {
            _ = MediaPlaybackCoordinator.shared.soloSparkAudio(
                keeping: claimed,
                pageEpoch: liveGate.pageEpoch
            )
            // Stay muted until playhead is confirmed at 0.
            claimed.isMuted = true
            claimed.volume = 0
        } else {
            claimed.pause()
            claimed.isMuted = true
            claimed.volume = 0
        }

        if let item = claimed.currentItem {
            // deepenForwardBufferIfNeeded already set LongForm/Feed-Hubs to 8–14s.
            // Sparks short clips: floor at snap/deep or 8 — never shrink a deepened LongForm.
            let sparksFloor = sparksSnapReveal
                ? SparkWarmPool.MediaBudget.forwardBufferDeep + 1
                : 8.0
            if item.preferredForwardBufferDuration < sparksFloor {
                item.preferredForwardBufferDuration = sparksFloor
            }
            if sparksSnapReveal {
                item.preferredPeakBitRate = SparkWarmPool.MediaBudget.peakBitRateDeep
            }
            statusObserver = item.observe(\.status, options: [.new, .initial]) { item, _ in
                Task { @MainActor in
                    switch item.status {
                    case .readyToPlay:
                        loadFailed = false
                        updateDuration(from: item)
                        reportVideoSizeIfNeeded(from: item)
                        // Warm used a tiny peak — deepen now that first frame is claimable.
                        let feedHubsCard = self.sharesFeedMute && self.loops && !self.fillsFrame
                        SparkWarmPool.deepenForwardBufferIfNeeded(for: claimed, force: feedHubsCard)
                        // Adopted in-flight warm: kick as soon as ready (no second wait).
                        if gate.isActive, !gate.userWantsPause {
                            showPosterCover = false
                            self.kickAudiblePlayback(on: claimed)
                            self.onFramesReady?()
                        }
                    case .failed:
                        // Dump dead warm item and cold-start with a fresh resolve.
                        teardownPlayer(park: false)
                        loadFailed = false
                        didRetryWithPublicURL = false
                        playbackRecoveryPasses = 0
                        Task { await ensurePlayer(forceRebuild: true) }
                    default:
                        break
                    }
                }
            }
            attachLoopObserver(for: item, player: claimed, gate: gate)
        }
        attachTimeObserver(to: claimed)
        player = claimed
        reportVideoSizeIfNeeded(from: claimed.currentItem)
        currentSeconds = alreadyAtStart ? 0 : (claimed.currentTime().seconds.isFinite ? max(0, claimed.currentTime().seconds) : 0)
        // Claimed warm players must still loop when the Spark finishes.
        claimed.actionAtItemEnd = loops ? .none : .pause

        // 657 + preroll: snap onFramesReady when decoder holds frame 0 (Feed opacity already 1).
        // Instant-film / adopted in-flight: never hold a poster cover over clear void.
        if warmClaimIsPrerolled(claimed, alreadyAtStart: alreadyAtStart) {
            showPosterCover = false
            onFramesReady?()
        } else if sparksSnapReveal || feedInstantFilm {
            showPosterCover = false
        } else {
            showPosterCover = true
        }
        if let postID {
            SparkWarmPool.shared.noteLiveExportCandidate(postID: postID, player: claimed)
        }

        // If already at t≈0 (warm pool contract), play immediately — no seek, no jump.
        // Inactive path also returns here (needsExactStart false) — frozen frame stays.
        if alreadyAtStart || !needsExactStart {
            if liveGate.isActive, !liveGate.userWantsPause {
                kickAudiblePlayback(on: claimed)
            } else {
                // Silent preload: layer just attached — force first-frame paint while paused.
                SparkWarmPool.forcePausedLayerPaint(claimed)
            }
            return
        }

        // Rare: claim mid-fill. Seek to exact 0 *before* unmuting / play so first paint is start.
        Task { @MainActor in
            guard self.player === claimed else { return }
            _ = await claimed.seek(
                to: .zero,
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            guard self.player === claimed else { return }
            claimed.pause()
            claimed.rate = 0
            self.currentSeconds = 0
            self.showPosterCover = !(self.sparksSnapReveal || self.feedInstantFilm)
            if self.liveGate.isActive, !self.liveGate.userWantsPause {
                self.kickAudiblePlayback(on: claimed)
            } else {
                claimed.isMuted = true
                claimed.volume = 0
            }
        }
    }

    private func reportVideoSizeIfNeeded(from item: AVPlayerItem?) {
        guard let item else { return }
        let size = item.presentationSize
        if size.width > 2, size.height > 2 {
            didReportVideoSize = true
            onVideoSize?(size)
        }
        if presentationSizeObserver == nil {
            presentationSizeObserver = item.observe(\.presentationSize, options: [.new, .initial]) { item, _ in
                let s = item.presentationSize
                guard s.width > 2, s.height > 2 else { return }
                Task { @MainActor in
                    self.didReportVideoSize = true
                    self.onVideoSize?(s)
                }
            }
        }
    }

    @MainActor
    private func installPlayer(using configuration: MediaPlaybackConfiguration) {
        let item = makePlayerItem(for: configuration)
        // Sparks short clips: tight forward buffer + soft peak.
        // Feed Hubs / LongForm: much deeper buffer — short preroll rebuffered mid-clip
        // and blanked the layer (white card flash) while bytes caught up.
        // First-frame first — short preferredForward; deepen after ready/play (LongForm/Hubs).
        if MediaURLResolver.isLongFormPlaybackURL(configuration.url)
            || (sharesFeedMute && loops && !fillsFrame) {
            item.preferredForwardBufferDuration = SparkWarmPool.MediaBudget.forwardBufferDeep
            item.preferredPeakBitRate = SparkWarmPool.MediaBudget.peakBitRateDeep
        } else if sparksSnapReveal {
            item.preferredForwardBufferDuration = SparkWarmPool.MediaBudget.forwardBufferDeep
            item.preferredPeakBitRate = SparkWarmPool.MediaBudget.peakBitRateDeep
        } else if feedInstantFilm {
            item.preferredForwardBufferDuration = SparkWarmPool.MediaBudget.forwardBufferLight
            item.preferredPeakBitRate = SparkWarmPool.MediaBudget.peakBitRateLight
        } else {
            item.preferredForwardBufferDuration = (liveGate.isActive || preloadsWhenInactive) ? 2 : 1.25
        }
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.isMuted = liveGate.isActive ? liveGate.isMuted : true
        newPlayer.volume = (liveGate.isActive && !liveGate.isMuted) ? 1 : 0
        newPlayer.automaticallyWaitsToMinimizeStalling = false
        newPlayer.actionAtItemEnd = loops ? .none : .pause

        let gate = liveGate
        statusObserver = item.observe(\.status, options: [.new, .initial]) { item, _ in
            Task { @MainActor in
                switch item.status {
                case .readyToPlay:
                    loadFailed = false
                    updateDuration(from: item)
                    reportVideoSizeIfNeeded(from: item)
                    // Seek BEFORE any play — never play-from-0 then jump to click time.
                    let resumeAt = resolvedStartTime()
                    if resumeAt > 0.5 {
                        await newPlayer.seek(
                            to: CMTime(seconds: resumeAt, preferredTimescale: 600),
                            toleranceBefore: .zero,
                            toleranceAfter: .zero
                        )
                        currentSeconds = resumeAt
                        // Sparks / Feed instant: never black-cover over a cold install.
                        showPosterCover = !(sparksSnapReveal || feedInstantFilm)
                    } else if restartFromBeginningToken > 0 || loops {
                        // Cold Spark path: lock exact start before first play.
                        await newPlayer.seek(
                            to: .zero,
                            toleranceBefore: .zero,
                            toleranceAfter: .zero
                        )
                        currentSeconds = 0
                    }
                    if gate.isActive, !gate.userWantsPause {
                        kickAudiblePlayback(on: newPlayer)
                    } else {
                        // Preload path: stay paused at start (never free-play to buffer).
                        // Sparks / Feed instant: layer stays visible while bytes land.
                        newPlayer.pause()
                        newPlayer.rate = 0
                        newPlayer.isMuted = true
                        newPlayer.volume = 0
                        isPlaying = false
                        showPosterCover = !(sparksSnapReveal || feedInstantFilm)
                        if sparksSnapReveal || feedInstantFilm {
                            SparkWarmPool.forcePausedLayerPaint(newPlayer)
                        }
                    }
                case .failed:
                    await handlePlaybackFailure(for: configuration.url)
                default:
                    break
                }
            }
        }

        attachTimeObserver(to: newPlayer)

        attachLoopObserver(for: item, player: newPlayer, gate: gate)

        player = newPlayer
        if let postID {
            SparkWarmPool.shared.noteLiveExportCandidate(postID: postID, player: newPlayer)
        }
        MediaPlaybackCoordinator.shared.register(newPlayer)
        let resumeAt = resolvedStartTime()
        if resumeAt > 0.5 {
            // Never play-from-0 then jump — wait for readyToPlay seek, then kick.
            newPlayer.pause()
            newPlayer.isMuted = true
            newPlayer.volume = 0
            isPlaying = false
            showPosterCover = !(sparksSnapReveal || feedInstantFilm)
        } else if liveGate.isActive, !liveGate.userWantsPause {
            kickAudiblePlayback(on: newPlayer)
        } else {
            // Inactive preload: stay silent but keep the item warming.
            newPlayer.pause()
            newPlayer.isMuted = true
            newPlayer.volume = 0
            isPlaying = false
            if sparksSnapReveal || feedInstantFilm {
                showPosterCover = false
            }
        }
    }

    /// Claim parked player for this post. Cross-id continuing claim is Feed→Sparks open only.
    private func claimHandoffPlayer() -> AVPlayer? {
        if let postID, let claimed = SparkWarmPool.shared.claim(postID: postID) {
            return claimed
        }
        // Swipe / preload must never steal another clip's continuing buffer (old-film flash).
        guard allowsContinuingHandoffClaim, SparkWarmPool.shared.hasContinuingParked else {
            return nil
        }
        return SparkWarmPool.shared.claimFirstContinuing()
    }

    /// Observe end-of-item and restart from t=0 while this Spark is focused.
    @MainActor
    private func attachLoopObserver(for item: AVPlayerItem, player: AVPlayer, gate: VideoPlayerLiveGate) {
        if let loopObserver {
            NotificationCenter.default.removeObserver(loopObserver)
            self.loopObserver = nil
        }
        guard loops else { return }
        player.actionAtItemEnd = .none
        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                guard gate.isActive, !gate.userWantsPause else { return }
                self.restartLoop(on: player)
            }
        }
    }

    @MainActor
    private func attachTimeObserver(to player: AVPlayer) {
        removeTimeObserver()
        // Keep liveGate.onProgress current so preloaded Sparks still tick the timeline.
        liveGate.onProgress = onProgress
        // Sparks: ~20 Hz scrubber (frame-aware). Feed cards stay lighter at ~10 Hz.
        let hz = sparksSnapReveal ? 0.05 : 0.1
        let interval = CMTime(seconds: hz, preferredTimescale: 600)
        let gate = liveGate
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            Task { @MainActor in
                let cur = SafeNumeric.nonNegativeSeconds(time.seconds)
                currentSeconds = cur
                captionClock.seconds = cur
                if let item = player.currentItem {
                    updateDuration(from: item)
                }
                captionClock.duration = durationSeconds
                isPlaying = player.rate > 0.01
                // First real paint (rate + advanced time) — never drop on rate alone (blink).
                if gate.isActive, !gate.userWantsPause, showPosterCover,
                   self.playerHasPaintedFrames(player) {
                    markPosterCoverReady()
                }
                trackPlaybackPositionIfNeeded()
                // Always publish — parent decides whether to paint the rail.
                // Prefer liveGate so we never call a stale View-struct capture.
                gate.onProgress?(cur, SafeNumeric.seconds(durationSeconds))

                // Fallback loop: some R2/HLS items never fire DidPlayToEndTime.
                // When the playhead sits at/near the end, restart from 0.
                if self.loops,
                   gate.isActive,
                   !gate.userWantsPause,
                   !self.isLoopRestarting,
                   self.durationSeconds > 0.4 {
                    let atEnd = cur >= self.durationSeconds - 0.08
                    let stalledAtEnd = atEnd && player.rate < 0.01
                    if stalledAtEnd || cur >= self.durationSeconds - 0.02 {
                        self.restartLoop(on: player)
                    }
                }
            }
        }
        timeObserverPlayer = player
    }

    @MainActor
    private func removeTimeObserver() {
        if let timeObserver, let timeObserverPlayer {
            timeObserverPlayer.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        timeObserverPlayer = nil
    }

    @MainActor
    private func updateDuration(from item: AVPlayerItem) {
        let seconds = item.duration.seconds
        if seconds.isFinite, seconds > 0 {
            durationSeconds = seconds
        }
    }

    @MainActor
    private func handlePlaybackFailure(for failedURL: URL) async {
        // Drop any dead warm-pool slot so a later claim/cold start can rebuild cleanly.
        if let postID {
            SparkWarmPool.shared.release(postID: postID)
        }
        playbackRecoveryPasses += 1
        removeTimeObserver()
        teardownPlayerObservers()
        player = nil
        loadFailed = false

        // Pass 1: Bunny-only rewrite / Archive / Supabase — never /v1/playback→R2.
        if playbackRecoveryPasses == 1 {
            didRetryWithPublicURL = true
            if MediaURLResolver.bunnyOnlyNoR2Backup {
                if let bunny = MediaURLResolver.bunnyCDNURL(rewriting: url)
                    ?? MediaURLResolver.bunnyCDNURL(rewriting: failedURL),
                   bunny.absoluteString != failedURL.absoluteString {
                    configuredURL = bunny
                    installPlayer(using: MediaPlaybackConfiguration(url: bunny, headers: nil))
                    return
                }
                let primary = await MediaURLResolver.playbackConfiguration(for: url, postID: postID)
                if primary.url.absoluteString != failedURL.absoluteString {
                    installPlayer(using: primary)
                    return
                }
                // Same Bunny URL flake — one more direct attempt.
                if MediaURLResolver.looksLikeBunnyCDNURL(failedURL)
                    || MediaURLResolver.looksLikeBunnyCDNURL(url) {
                    installPlayer(using: MediaPlaybackConfiguration(url: failedURL, headers: nil))
                }
                return
            }
            if let postID {
                await R2PlaybackResolver.shared.invalidate(postID: postID)
                if let live = await R2PlaybackResolver.shared.playURL(
                    postID: postID,
                    fallback: nil,
                    priority: .focus
                ),
                   !MediaURLResolver.isBlockedR2PublicURL(live),
                   live.absoluteString != failedURL.absoluteString {
                    configuredURL = live
                    installPlayer(using: MediaPlaybackConfiguration(url: live, headers: nil))
                    return
                }
            }
            // 1b) Full resolve of the card’s original URL (Archive / Supabase / R2 public).
            let primary = await MediaURLResolver.playbackConfiguration(for: url, postID: postID)
            if primary.url != failedURL || primary.headers != nil {
                installPlayer(using: primary)
                return
            }
            // 2) Re-resolve the failed hop (Archive CDN / auth).
            let config = await MediaURLResolver.playbackConfiguration(for: failedURL, postID: postID)
            if config.url != failedURL || config.headers != nil {
                installPlayer(using: config)
                return
            }
            // 3) Supabase public bucket flip.
            if let fallback = MediaURLResolver.playbackFallbackConfiguration(for: failedURL)
                ?? MediaURLResolver.playbackFallbackConfiguration(for: url) {
                installPlayer(using: fallback)
                return
            }
            // 4) Plain original once more (skip banned pub-*.r2.dev).
            if !MediaURLResolver.isBlockedR2PublicURL(url) {
                installPlayer(using: MediaPlaybackConfiguration(url: url, headers: nil))
            }
            return
        }

        // Pass 2: brief pause + hard re-resolve (network flake).
        if playbackRecoveryPasses == 2 {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard liveGate.isActive || preloadsWhenInactive else {
                loadFailed = true
                return
            }
            if MediaURLResolver.bunnyOnlyNoR2Backup {
                // Second hard fail under bunny-only → skip card (unsynced LongForm).
                BunnyHotPathGate.shared.markMissing(url: failedURL, postID: postID)
                if let bunny = MediaURLResolver.bunnyCDNURL(rewriting: url) {
                    BunnyHotPathGate.shared.markMissing(url: bunny, postID: postID)
                }
                loadFailed = true
                player = nil
                return
            }
            if let postID {
                await R2PlaybackResolver.shared.invalidate(postID: postID)
                if let live = await R2PlaybackResolver.shared.playURL(
                    postID: postID,
                    fallback: url,
                    priority: .focus
                ),
                   !MediaURLResolver.isBlockedR2PublicURL(live) {
                    configuredURL = live
                    installPlayer(using: MediaPlaybackConfiguration(url: live, headers: nil))
                    return
                }
            }
            let lastChance = await MediaURLResolver.playbackConfiguration(for: url, postID: postID)
            installPlayer(using: lastChance)
            return
        }

        // Terminal — bunny-only: skip this Feed card (unsynced LongForm 404) instead of white forever.
        if MediaURLResolver.bunnyOnlyNoR2Backup {
            BunnyHotPathGate.shared.markMissing(url: failedURL, postID: postID)
            if let bunny = MediaURLResolver.bunnyCDNURL(rewriting: url) {
                BunnyHotPathGate.shared.markMissing(url: bunny, postID: postID)
            }
            loadFailed = true
            player = nil
            return
        }
        // Terminal — show unavailable (user can swipe; Retry button still works).
        loadFailed = true
        player = nil
    }

    private func makePlayerItem(for configuration: MediaPlaybackConfiguration) -> AVPlayerItem {
        // Never attach HTTP headers for Archive URLs — AVPlayer + Archive CDN + headers sticks on the poster.
        if let headers = configuration.headers, !headers.isEmpty,
           !ArchiveVideoPlayback.isArchiveURL(configuration.url) {
            let asset = AVURLAsset(
                url: configuration.url,
                options: ["AVURLAssetHTTPHeaderFieldsKey": headers]
            )
            return AVPlayerItem(asset: asset)
        }
        if ArchiveVideoPlayback.isArchiveURL(configuration.url) {
            let asset = AVURLAsset(
                url: configuration.url,
                options: [
                    AVURLAssetAllowsCellularAccessKey: true,
                    AVURLAssetAllowsExpensiveNetworkAccessKey: true,
                    AVURLAssetAllowsConstrainedNetworkAccessKey: true,
                ]
            )
            return AVPlayerItem(asset: asset)
        }
        return AVPlayerItem(url: configuration.url)
    }

    private func resolvedStartTime() -> Double {
        // Sparks focus token → always t=0 for instant vertical sessions (neighbors preloaded at 0).
        if restartFromBeginningToken > 0 {
            return 0
        }
        // Explicit startTime (Continue watching / hubs) wins.
        if let startTime, startTime > 0.2 {
            return startTime
        }
        guard let postID else { return 0 }
        // Always honor the furthest saved playhead for this id (and live handoff).
        let stored = YouTubeCatalogService.shared.playbackPosition(for: postID)
        if stored > 0.2 { return stored }
        return 0
    }

    private func trackPlaybackPositionIfNeeded() {
        let sec = SafeNumeric.nonNegativeSeconds(currentSeconds)
        guard let postID, sec >= 0.5 else { return }
        // Int(NaN/Inf) traps and crashes the app (feed autoplay path).
        let wholeSecond = SafeNumeric.int(sec, max: 86_400 * 24)
        guard wholeSecond != lastNotedPlaybackSecond else { return }
        lastNotedPlaybackSecond = wholeSecond
        let dur = SafeNumeric.seconds(durationSeconds)
        YouTubeCatalogService.shared.notePlaybackPosition(
            sec,
            for: postID,
            duration: dur > 0 ? dur : nil
        )
    }

    private func persistPlaybackPosition() {
        guard let postID else { return }
        guard persistsPositionOnTeardown else { return }
        let sec = SafeNumeric.nonNegativeSeconds(currentSeconds)
        let dur = SafeNumeric.seconds(durationSeconds)
        YouTubeCatalogService.shared.savePlaybackPosition(
            sec,
            for: postID,
            duration: dur > 0 ? dur : nil
        )
    }

    private func teardownPlayer(park: Bool = true) {
        persistPlaybackPosition()
        removeTimeObserver()
        teardownPlayerObservers()
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil
        didReportVideoSize = false
        if let player {
            if let postID {
                SparkWarmPool.shared.clearLiveExportCandidate(postID: postID, player: player)
            }
            player.pause()
            player.isMuted = true
            player.volume = 0
            if park, let postID, player.currentItem != nil, player.status != .failed {
                // Opening Sparks/Hubs from this card → keep playhead (seamless continue).
                if appState.shouldContinuePlayback(for: postID) {
                    SparkWarmPool.shared.parkContinuing(postID: postID, player: player)
                } else {
                    // Scroll-away: rewind to 0 for next feed autoplay claim.
                    SparkWarmPool.shared.park(postID: postID, player: player)
                }
            } else {
                if let postID {
                    SparkWarmPool.shared.release(postID: postID)
                }
                player.replaceCurrentItem(with: nil)
                MediaPlaybackCoordinator.shared.unregister(player)
            }
        } else if let postID {
            SparkWarmPool.shared.clearLiveExportCandidate(postID: postID)
            SparkWarmPool.shared.release(postID: postID)
        }
        player = nil
        configuredURL = nil
        didRetryWithPublicURL = false
        playbackRecoveryPasses = 0
        loadFailed = false
        isPlaying = false
        chromeTask?.cancel()
    }

    private func configureAudioSession() {
        // Off main + debounced — main-thread setActive freezes feed/hubs open.
        MediaPlaybackCoordinator.shared.ensurePlaybackAudioSession()
    }

    private func teardownPlayerObservers() {
        statusObserver?.invalidate()
        statusObserver = nil
        if let loopObserver {
            NotificationCenter.default.removeObserver(loopObserver)
        }
        loopObserver = nil
    }

    private func reportViewIfNeeded() {
        guard isActive, !didReportView else { return }
        didReportView = true
        onViewed?()
    }
}

// MARK: - Live gate (observer-safe)

/// Reference type so KVO / NotificationCenter closures always read the *current* active/mute state.
@MainActor
private final class VideoPlayerLiveGate {
    var isActive = false
    var userWantsPause = false
    var isMuted = false
    /// Snapshot of `MediaPlaybackCoordinator.sparkPageEpoch` when this card last became active.
    var pageEpoch: UInt64 = 0
    /// Latest progress handler — time observers must not capture a stale View struct closure.
    var onProgress: ((Double, Double) -> Void)?
    /// Deferred kick target — identity lives on the class so SwiftUI View copies cannot
    /// abort play with a stale `@State player == nil` read after claim.
    weak var pendingKickPlayer: AVPlayer?
}

// MARK: - Fullscreen

private struct MatteryaFullscreenPlayer: View {
    @Environment(\.dismiss) private var dismiss

    let url: URL
    let posterURL: URL?
    let startTime: Double
    let initialMuted: Bool
    var onViewed: (() -> Void)?

    @State private var player: AVPlayer?
    @State private var statusObserver: NSKeyValueObservation?
    @State private var timeObserver: Any?
    @State private var timeObserverPlayer: AVPlayer?
    @State private var loadFailed = false
    @State private var isPlaying = true
    @State private var isMuted = false
    @State private var currentSeconds: Double = 0
    @State private var durationSeconds: Double = 0
    @State private var showChrome = true
    @State private var chromeTask: Task<Void, Never>?
    @State private var didReportView = false
    @State private var dismissDragOffset: CGFloat = 0
    @State private var isPullingToDismiss = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Group {
                if let player {
                    // Fullscreen = aspect-fit (never crop); letterbox/pillarbox OK.
                    MatteryaVideoSurface(player: player, fillsFrame: false)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showChrome.toggle()
                            }
                            scheduleChromeHide()
                        }
                } else if loadFailed {
                    Text("Video unavailable")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                } else if let posterURL {
                    CachedAsyncImage(
                        url: posterURL,
                        maxPixelSize: 900,
                        contentMode: .fit,
                        placeholder: AnyView(ProgressView().tint(Theme.accentBright))
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView().tint(Theme.accentBright)
                }

                if showChrome, player != nil {
                    MatteryaVideoControls(
                        isPlaying: isPlaying,
                        isMuted: isMuted,
                        currentSeconds: currentSeconds,
                        durationSeconds: durationSeconds,
                        showsFullscreen: false,
                        isFullscreen: true,
                        onPlayPause: { togglePlayback() },
                        onMuteToggle: { toggleMute() },
                        onSeek: { seek(to: $0) },
                        onFullscreen: nil,
                        onExitFullscreen: { dismiss() }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(!isPullingToDismiss)
                }
            }
            .matteryaPullDownDismissTransform(offset: dismissDragOffset)
            .matteryaPullDownToDismiss(
                offset: $dismissDragOffset,
                isDragging: $isPullingToDismiss,
                onDismiss: { dismiss() }
            )
        }
        .ignoresSafeArea()
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            isMuted = initialMuted
            AppOrientation.lock(.landscape, prefer: .landscapeRight)
            Task { await setupPlayer() }
            scheduleChromeHide()
        }
        .onDisappear {
            teardown()
            AppOrientation.lock(.portrait, prefer: .portrait)
        }
    }

    @MainActor
    private func setupPlayer() async {
        let configuration = await MediaURLResolver.playbackConfiguration(for: url)
        let item: AVPlayerItem
        if let headers = configuration.headers {
            let asset = AVURLAsset(
                url: configuration.url,
                options: ["AVURLAssetHTTPHeaderFieldsKey": headers]
            )
            item = AVPlayerItem(asset: asset)
        } else {
            item = AVPlayerItem(url: configuration.url)
        }

        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.isMuted = isMuted
        newPlayer.automaticallyWaitsToMinimizeStalling = false

        statusObserver = item.observe(\.status, options: [.new, .initial]) { item, _ in
            Task { @MainActor in
                switch item.status {
                case .readyToPlay:
                    loadFailed = false
                    updateDuration(from: item)
                    if startTime > 0 {
                        newPlayer.seek(to: CMTime(seconds: startTime, preferredTimescale: 600))
                    }
                    newPlayer.play()
                    isPlaying = true
                    if !didReportView {
                        didReportView = true
                        onViewed?()
                    }
                case .failed:
                    loadFailed = true
                default:
                    break
                }
            }
        }

        removeTimeObserver()
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            Task { @MainActor in
                currentSeconds = SafeNumeric.nonNegativeSeconds(time.seconds)
                if let current = newPlayer.currentItem {
                    updateDuration(from: current)
                }
                isPlaying = newPlayer.rate > 0.01
            }
        }
        timeObserverPlayer = newPlayer

        player = newPlayer
        currentSeconds = SafeNumeric.nonNegativeSeconds(startTime)
    }

    private func togglePlayback() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
        scheduleChromeHide()
    }

    private func toggleMute() {
        isMuted.toggle()
        player?.isMuted = isMuted
        scheduleChromeHide()
    }

    private func seek(to seconds: Double) {
        guard let player else { return }
        let sec = SafeNumeric.nonNegativeSeconds(seconds)
        player.seek(to: CMTime(seconds: sec, preferredTimescale: 600))
        currentSeconds = sec
        scheduleChromeHide()
    }

    // Note: fullscreen player keeps local mute only (not feed-wide).

    private func scheduleChromeHide() {
        chromeTask?.cancel()
        chromeTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard isPlaying else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    showChrome = false
                }
            }
        }
    }

    @MainActor
    private func updateDuration(from item: AVPlayerItem) {
        let seconds = item.duration.seconds
        if seconds.isFinite, seconds > 0 {
            durationSeconds = seconds
        }
    }

    @MainActor
    private func removeTimeObserver() {
        if let timeObserver, let timeObserverPlayer {
            timeObserverPlayer.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        timeObserverPlayer = nil
    }

    @MainActor
    private func teardown() {
        removeTimeObserver()
        statusObserver?.invalidate()
        statusObserver = nil
        player?.pause()
        player = nil
        chromeTask?.cancel()
    }
}

// MARK: - Shared UI

private struct MatteryaVideoSurface: UIViewRepresentable {
    let player: AVPlayer?
    var fillsFrame: Bool = true
    /// When true, AVPlayerLayer soft floor is clear so a poster underlay can show through
    /// instead of a black blink before the first decoded frame.
    var softFloorClear: Bool = false
    /// Feed instant film: matte floor instead of UIColor.black while decoder catches up.
    var softFloorMatte: Bool = false

    func makeUIView(context: Context) -> MatteryaPlayerUIView {
        let view = MatteryaPlayerUIView()
        // Gravity BEFORE player attach — first decoded frame already correct.
        view.lockGravity(fillsFrame: fillsFrame)
        view.setSoftFloor(clear: softFloorClear, matte: softFloorMatte)
        // Defer attach until non-zero bounds (zero-size mount → black + FigGeometry errors).
        view.setPendingPlayer(player)
        return view
    }

    func updateUIView(_ uiView: MatteryaPlayerUIView, context: Context) {
        uiView.lockGravity(fillsFrame: fillsFrame)
        uiView.setSoftFloor(clear: softFloorClear, matte: softFloorMatte)
        uiView.setPendingPlayer(player)
    }
}

private final class MatteryaPlayerUIView: UIView {
    /// AVPlayerLayer **is** the view's layer — never set `playerLayer.frame`.
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    private var lockedGravity: AVLayerVideoGravity = .resizeAspectFill
    private var gravityLocked = false
    private var pendingPlayer: AVPlayer?

    /// Letterbox / empty AV floor — black by default; clear while poster covers; matte for Feed instant film.
    private static let softFloorBlack = UIColor.black
    private static let softFloorClear = UIColor.clear
    /// Same as black — cream “matte” under AV was the white flash on Sparks/Hubs/Feed.
    private static let softFloorMatte = UIColor.black
    private var softFloorClear = false
    private var softFloorMatte = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Self.softFloorBlack
        // Default fill (FB/IG feed + Sparks); host may switch to fit for wide clips.
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.backgroundColor = Self.softFloorBlack.cgColor
        lockedGravity = .resizeAspectFill
        isUserInteractionEnabled = false
        clipsToBounds = true
        playerLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "contents": NSNull(),
            "videoGravity": NSNull(),
        ]
    }

    func setSoftFloorClear(_ clear: Bool) {
        setSoftFloor(clear: clear, matte: softFloorMatte)
    }

    func setSoftFloor(clear: Bool, matte: Bool) {
        softFloorClear = clear
        softFloorMatte = matte
        let color = currentFloorColor()
        backgroundColor = color
        playerLayer.backgroundColor = color.cgColor
    }

    private func currentFloorColor() -> UIColor {
        if softFloorClear { return Self.softFloorClear }
        if softFloorMatte { return Self.softFloorMatte }
        return Self.softFloorBlack
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Detach player + wipe layer contents so a prior clip's last frame never paints.
    func clearSurface() {
        pendingPlayer = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.player = nil
        playerLayer.contents = nil
        let floor = currentFloorColor()
        backgroundColor = floor
        playerLayer.backgroundColor = floor.cgColor
        CATransaction.commit()
    }

    /// Queue the player until layout has real size — attaching at 0×0 flashes black.
    func setPendingPlayer(_ player: AVPlayer?) {
        if player == nil {
            clearSurface()
            return
        }
        // Swap: detach old surface before binding so previous clip pixels never paint.
        if playerLayer.player != nil, playerLayer.player !== player {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.player = nil
            playerLayer.contents = nil
            CATransaction.commit()
        }
        pendingPlayer = player
        attachPlayerIfReady()
    }

    private func attachPlayerIfReady() {
        guard bounds.width > 2, bounds.height > 2 else {
            // Detach while zero-sized so FigGeometry doesn't error / paint black.
            if playerLayer.player != nil {
                playerLayer.player = nil
                playerLayer.contents = nil
            }
            return
        }
        guard let pendingPlayer else {
            if playerLayer.player != nil {
                clearSurface()
            }
            return
        }
        if playerLayer.player !== pendingPlayer {
            // Feed audio-on-black: kickAudible often runs in the same MainActor turn
            // as `player = claimed`, before SwiftUI lays out this layer. By attach
            // time the AVPlayer is already playing — wiping contents + skipping the
            // paused paint pulse left a black layer with sound.
            let alreadyPlaying = pendingPlayer.rate > 0.05
                || pendingPlayer.timeControlStatus == .playing
                || pendingPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.contents = nil
            playerLayer.player = pendingPlayer
            CATransaction.commit()
            if alreadyPlaying {
                // Rebind forces AVPlayerLayer to composite frames for a live player.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                playerLayer.player = nil
                playerLayer.player = pendingPlayer
                CATransaction.commit()
            } else {
                SparkWarmPool.forcePausedLayerPaint(pendingPlayer)
            }
        }
    }

    /// Apply gravity without CA zoom. Allows one fill↔fit switch when Sparks learns size.
    func lockGravity(fillsFrame: Bool) {
        let gravity: AVLayerVideoGravity = fillsFrame ? .resizeAspectFill : .resizeAspect
        if lockedGravity == gravity, playerLayer.videoGravity == gravity {
            return
        }
        lockedGravity = gravity
        gravityLocked = true
        let floor = currentFloorColor()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.videoGravity = gravity
        playerLayer.backgroundColor = floor.cgColor
        backgroundColor = floor
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if playerLayer.videoGravity != lockedGravity {
            playerLayer.videoGravity = lockedGravity
        }
        let floor = currentFloorColor()
        if backgroundColor != floor {
            backgroundColor = floor
            playerLayer.backgroundColor = floor.cgColor
        }
        CATransaction.commit()
        attachPlayerIfReady()
    }
}

/// Shared transport chrome: center −10s · play · +10s, scrubber bottom (matches Hubs player).
private struct MatteryaVideoControls: View {
    let isPlaying: Bool
    let isMuted: Bool
    let currentSeconds: Double
    let durationSeconds: Double
    let showsFullscreen: Bool
    let isFullscreen: Bool
    var topInset: CGFloat = 10
    var captionsEnabled: Bool = false
    var showsCaptionsToggle: Bool = false
    var onCaptionsToggle: (() -> Void)? = nil
    let onPlayPause: () -> Void
    let onMuteToggle: () -> Void
    let onSeek: (Double) -> Void
    let onFullscreen: (() -> Void)?
    let onExitFullscreen: (() -> Void)?

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    if isFullscreen, let onExitFullscreen {
                        controlIconButton(systemName: "xmark", action: onExitFullscreen)
                    }
                    Spacer(minLength: 0)
                    // Same top-trailing order as Matterya Hubs: CC · mute · fullscreen.
                    if showsCaptionsToggle, let onCaptionsToggle {
                        Button(action: onCaptionsToggle) {
                            Text("CC")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(captionsEnabled ? Theme.ink : Theme.paper)
                                .frame(width: 36, height: 36)
                                .background(
                                    captionsEnabled ? Theme.matte : Theme.ink.opacity(0.48),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(Theme.paper.opacity(captionsEnabled ? 0 : 0.12), lineWidth: 0.5)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(captionsEnabled ? "Captions on" : "Captions off")
                    }
                    controlIconButton(
                        systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                        action: onMuteToggle
                    )
                    if showsFullscreen, let onFullscreen {
                        controlIconButton(
                            systemName: "arrow.up.left.and.arrow.down.right",
                            action: onFullscreen
                        )
                    }
                }
                // Match MatteryaHubPlayerView top-trailing cluster (14pt / 12pt).
                .padding(.horizontal, 14)
                .padding(.top, isFullscreen ? 0 : max(12, topInset))
                .safeAreaPadding(.top, isFullscreen ? 6 : 0)

                Spacer(minLength: 0)

                HStack(spacing: 10) {
                    Text(formatTime(currentSeconds))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 42, alignment: .leading)

                    MatteryaScrubber(
                        value: scrubberValue,
                        onEditingChanged: { editing in
                            if !editing, durationSeconds > 0 {
                                onSeek(currentSeconds)
                            }
                        },
                        onValueChanged: { newValue in
                            if durationSeconds > 0 {
                                onSeek(newValue * durationSeconds)
                            }
                        }
                    )

                    Text(formatTime(durationSeconds))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 42, alignment: .trailing)
                }
                .padding(.horizontal, 14)
                // On-film timeline (no separate black margin under the picture).
                .padding(.bottom, isFullscreen ? 0 : 10)
                .padding(.top, 8)
                .safeAreaPadding(.bottom, isFullscreen ? 10 : 0)
                .background(
                    LinearGradient(
                        colors: [.clear, Theme.ink.opacity(0.72)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }

            // Dead-center of the film box.
            HStack(spacing: 40) {
                controlIconButton(systemName: "gobackward.10", size: 46) {
                    onSeek(max(0, currentSeconds - 10))
                }
                Button(action: onPlayPause) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(Theme.paper)
                        .frame(width: 68, height: 68)
                        .background(Theme.accentBright, in: Circle())
                        .shadow(color: Theme.ink.opacity(0.34), radius: 12, y: 4)
                }
                .buttonStyle(.plain)
                controlIconButton(systemName: "goforward.10", size: 46) {
                    let next = durationSeconds > 0
                        ? min(durationSeconds, currentSeconds + 10)
                        : currentSeconds + 10
                    onSeek(next)
                }
            }
        }
    }

    private var scrubberValue: Double {
        guard durationSeconds > 0 else { return 0 }
        return min(1, max(0, currentSeconds / durationSeconds))
    }

    private func controlIconButton(
        systemName: String,
        size: CGFloat = 34,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size > 36 ? 18 : 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Theme.ink.opacity(0.45), in: Circle())
        }
        .buttonStyle(.plain)
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = SafeNumeric.int(SafeNumeric.nonNegativeSeconds(seconds), max: 359_999)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        // Long Hubs videos: 1:01:00 not 61:00
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

private struct MatteryaScrubber: View {
    let value: Double
    let onEditingChanged: (Bool) -> Void
    let onEditingChangedValue: ((Double) -> Void)?
    let onValueChanged: (Double) -> Void

    @State private var isDragging = false
    @State private var dragValue: Double = 0

    init(
        value: Double,
        onEditingChanged: @escaping (Bool) -> Void,
        onValueChanged: @escaping (Double) -> Void
    ) {
        self.value = value
        self.onEditingChanged = onEditingChanged
        self.onEditingChangedValue = nil
        self.onValueChanged = onValueChanged
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let fill = (isDragging ? dragValue : value) * width

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: 4)

                Capsule()
                    .fill(Theme.accentBright)
                    .frame(width: fill, height: 4)

                Circle()
                    .fill(Theme.paper)
                    .frame(width: 14, height: 14)
                    .shadow(color: Theme.ink.opacity(0.25), radius: 3, y: 1)
                    .offset(x: max(0, fill - 7))
            }
            .frame(height: 20)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                            onEditingChanged(true)
                        }
                        let next = min(1, max(0, gesture.location.x / width))
                        dragValue = next
                        onValueChanged(next)
                    }
                    .onEnded { _ in
                        isDragging = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 20)
        .onChange(of: value) { _, newValue in
            if !isDragging {
                dragValue = newValue
            }
        }
        .onAppear {
            dragValue = value
        }
    }
}

/// Plays video when it wins feed focus (highest on-screen ratio). Only one plays at a time.
///
/// Mounts a **silent preload** as the card approaches (~10% visible), then flips to
/// active play on FeedVideoFocus win — claims SparkWarmPool buffer for instant start.
/// In-feed chrome: scrub, pause, mute — does not navigate away.
struct InFrameVideoPlayer: View {
    @Environment(AppState.self) private var appState

    let url: URL
    let posterURL: URL?
    var placement: String? = nil
    var countryCode: String? = nil
    var contentCountryCode: String? = nil
    var postID: String? = nil
    /// Default unmuted so feed videos have sound.
    var muted: Bool = false
    var loops: Bool = true
    var preferArchivePlayer: Bool = false
    /// Full transport chrome (play/pause + scrubber + mute) while this slot is active.
    var showsControls: Bool = true
    /// Tip Hubs on Feed: skippable preroll (cell only mounts on playGate).
    var adsEnabled: Bool = false
    /// When true, only a mute chip is shown (Sparks feed) — no scrubber / play-pause.
    var muteOnlyControls: Bool = false
    /// Feed hubs: chrome hidden until tap; 3s auto-hide; tap again dismisses.
    var tapToRevealControls: Bool = false
    /// Full-bleed fill — never black bars on sides/top.
    var fillsFrame: Bool = true
    /// Top strip for mute so fill doesn’t crop the control.
    var topChromeReserve: CGFloat = 0
    /// Bottom strip reserved for timeline/buttons (hubs feed) so fill doesn’t crop chrome.
    var bottomChromeReserve: CGFloat = 0
    /// When true, mute chip drives app-wide feed mute (all feed videos stay in sync).
    var sharesFeedMute: Bool = true
    /// Home feed vs profile — prevents opacity-0 feed cards from stealing profile autoplay.
    var autoplaySurface: FeedAutoplaySurface = .home
    /// Hubs feed: show FS control and hand off to continuous landscape player.
    var allowsFullscreen: Bool = false
    var onFullscreenRequest: (() -> Void)? = nil
    /// Hubs long-form only (Home feed + Hubs). Never Sparks.
    var allowsCaptions: Bool = false
    /// When false (Home Feed instant film): no Frame0/thumb underlay — AV pixels only.
    var showsPosterUnderlay: Bool = true
    var onViewed: (() -> Void)? = nil
    /// Natural video size — Spark feed cards use this for SparksStageLayout fill vs fit.
    var onVideoSize: ((CGSize) -> Void)? = nil

    @State private var isMuted: Bool
    @State private var isFocusWinner = false
    /// Debounced play gate — brief focus blips must not hard-pause mid-clip.
    @State private var playGate = false
    /// Silent AV mount while approaching — so focus win claims a ready buffer.
    @State private var preloadGate = false
    /// Instagram/YT: keep poster until AV is producing frames (never flash black).
    @State private var framesReady = false
    /// Warm pool holds a decoded t≈0 frame for this post — safe to mount instant film.
    @State private var warmFirstFrameReady = false
    /// After a short await, allow cold mount so focus is never stuck forever.
    @State private var playGateAllowCold = false
    @State private var deactivateTask: Task<Void, Never>?
    @State private var lastReportedRatio: CGFloat = -1
    /// Last global frame for settle re-election (GeometryReader won't fire when scroll stops).
    @State private var lastGlobalFrame: CGRect = .null

    init(
        url: URL,
        posterURL: URL?,
        placement: String? = nil,
        countryCode: String? = nil,
        contentCountryCode: String? = nil,
        postID: String? = nil,
        muted: Bool = false,
        loops: Bool = true,
        preferArchivePlayer: Bool = false,
        showsControls: Bool = true,
        adsEnabled: Bool = false,
        muteOnlyControls: Bool = false,
        fillsFrame: Bool = true,
        topChromeReserve: CGFloat = 0,
        bottomChromeReserve: CGFloat = 0,
        forceSilentUntilUnmute: Bool = false,
        sharesFeedMute: Bool = true,
        autoplaySurface: FeedAutoplaySurface = .home,
        tapToRevealControls: Bool = false,
        allowsFullscreen: Bool = false,
        allowsCaptions: Bool = false,
        showsPosterUnderlay: Bool = true,
        onFullscreenRequest: (() -> Void)? = nil,
        onViewed: (() -> Void)? = nil,
        onVideoSize: ((CGSize) -> Void)? = nil
    ) {
        self.url = url
        self.posterURL = posterURL
        self.placement = placement
        self.countryCode = countryCode
        self.contentCountryCode = contentCountryCode
        self.postID = postID
        self.muted = muted
        self.loops = loops
        self.preferArchivePlayer = preferArchivePlayer
        self.showsControls = showsControls
        self.adsEnabled = adsEnabled
        self.muteOnlyControls = muteOnlyControls
        self.fillsFrame = fillsFrame
        self.topChromeReserve = topChromeReserve
        self.bottomChromeReserve = bottomChromeReserve
        self.sharesFeedMute = sharesFeedMute
        self.autoplaySurface = autoplaySurface
        self.tapToRevealControls = tapToRevealControls
        self.allowsFullscreen = allowsFullscreen
        self.allowsCaptions = allowsCaptions
        self.showsPosterUnderlay = showsPosterUnderlay
        self.onFullscreenRequest = onFullscreenRequest
        self.onViewed = onViewed
        self.onVideoSize = onVideoSize
        // Initial mute: prefer global feed mute when sharing; else constructor flag.
        _isMuted = State(initialValue: muted || forceSilentUntilUnmute)
    }

    private var focusID: String {
        // Prefix so the same post on feed + profile don't collide in the focus map.
        "\(autoplaySurface.rawValue):\(postID ?? url.absoluteString)"
    }

    private var surfaceLive: Bool {
        autoplaySurface.isLive(appState: appState)
    }

    /// Winner of FeedVideoFocus + allowed surface.
    /// Any continuous Hubs session (mini or expanded) owns media — feed autoplay stays off.
    private var shouldPlay: Bool {
        isFocusWinner
            && surfaceLive
            && appState.reelsViewerContext == nil
            && appState.hubPlaybackPost == nil
    }

    private var usesArchivePath: Bool {
        preferArchivePlayer || ArchiveVideoPlayback.isArchiveURL(url)
    }

    private var transportChrome: Bool {
        // Keep chrome capability mounted while the card is alive; gate playback with
        // playGate/isActive only. Tying chrome to playGate wiped scrubber on soft focus blips.
        showsControls && !muteOnlyControls
    }

    /// Mount AV for silent preload or active play.
    /// Under Matterya splash: mount paused ready frame-0 so dismiss reveals film (never void).
    /// Masquerade is independent of Feed splash unlock — open tab → mount ready film immediately.
    private var shouldMountPlayer: Bool {
        guard surfaceLive else { return false }
        if autoplaySurface == .home {
            if !FeedVideoFocus.shared.autoplayUnlocked {
                // Splash pre-paint: only ready pool buffers (paused). Kick stays locked.
                guard FeedVideoFocus.shared.splashLayerPaintArmed,
                      let postID,
                      SparkWarmPool.shared.isReadyAtStart(postID: postID)
                else { return false }
                return true
            }
        }
        // Instagram: hard fling = stills only. New AV mounts mid-whip flash black.
        // Keep a tip that already painted; never cold-attach during fling.
        if showsPosterUnderlay, ScrollBudget.isFlinging, !framesReady {
            return false
        }
        // Hubs: mount silent AV under poster on approach so enter is already on frame 0.
        // Peek stays poster until framesReady; playGate only unmutes/plays.
        if showsPosterUnderlay {
            return playGate || preloadGate
        }
        guard preloadGate || playGate else { return false }
        return true
    }

    /// First-frame stand-in under AV.
    /// Instant-film Feed: clear (void parent shows through). Poster path: matte + thumb.
    @ViewBuilder
    private var posterFloor: some View {
        if !showsPosterUnderlay {
            Color.clear
        } else {
            let cachedFrame0 = postID.flatMap { Frame0PosterCache.url(for: $0) }
            let usablePoster: URL? = {
                if let posterURL, MediaURLResolver.isUsablePosterURL(posterURL) { return posterURL }
                if let cachedFrame0, MediaURLResolver.isUsablePosterURL(cachedFrame0) { return cachedFrame0 }
                return nil
            }()
            ZStack {
                // Solid matte under poster — clear let black AVPlayerLayer flash through.
                Theme.videoVoid
                if let usablePoster {
                    CachedAsyncImage(
                        url: usablePoster,
                        maxPixelSize: 720,
                        contentMode: fillsFrame ? .fill : .fit,
                        placeholder: AnyView(Theme.videoVoid)
                    )
                    .id(usablePoster.absoluteString)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .allowsHitTesting(false)
                }
                // Pack-path Frame 0 when API thumb missing/unusable.
                if let postID, usablePoster == nil || posterURL.map({ !MediaURLResolver.isUsablePosterURL($0) }) == true {
                    FrameZeroFallbackPoster(
                        postID: postID,
                        videoURL: url,
                        fillsFrame: fillsFrame,
                        allowClientExtract: false,
                        seedPosterURL: cachedFrame0
                    )
                    .allowsHitTesting(false)
                }
            }
        }
    }

    /// Continue mid-clip: feed handoff flag **or** saved playhead after scroll away/back.
    private var continueStartTime: Double {
        guard let postID else { return 0 }
        let stored = YouTubeCatalogService.shared.playbackPosition(for: postID)
        if SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: postID) {
            return stored > 0.2 ? stored : 0
        }
        // Remount after scroll (playGate) — resume where we paused.
        return stored > 0.2 ? stored : 0
    }

    var body: some View {
        ZStack {
            // Always void under film.
            Theme.videoVoid

            // Poster path: Frame0/thumb underlay on top of void.
            if showsPosterUnderlay {
                posterFloor
            }

            // Approach → silent preload; focus win → active play (claims warm pool).
            if shouldMountPlayer {
                Group {
                    if usesArchivePath {
                        MatteryaHubPlayerView(
                            url: url,
                            posterURL: showsPosterUnderlay ? posterURL : nil,
                            isActive: playGate,
                            // Continue mid-clip when feed→hubs/sparks handoff parked this buffer.
                            startTime: continueStartTime,
                            postID: postID,
                            // Same as other feed videos: chrome only while this slot is the focus winner.
                            // tapToReveal keeps CC/mute/FS/scrubber hidden until the user taps.
                            showsControls: transportChrome,
                            loops: loops,
                            fillsFrame: fillsFrame,
                            topChromeReserve: topChromeReserve,
                            bottomChromeReserve: bottomChromeReserve,
                            tapToRevealControls: tapToRevealControls,
                            allowsCaptions: allowsCaptions && !muteOnlyControls,
                            isMuted: Binding(
                                get: { isMuted },
                                set: { newValue in
                                    isMuted = newValue
                                    if sharesFeedMute {
                                        appState.feedVideosMuted = newValue
                                    }
                                }
                            ),
                            allowsFullscreen: allowsFullscreen,
                            onFullscreenToggle: allowsFullscreen ? onFullscreenRequest : nil,
                            onReady: {
                                onViewed?()
                                if showsPosterUnderlay, playGate {
                                    markInFrameFramesReady()
                                }
                            },
                            onPlayingChange: { _ in
                                // Never clear framesReady on pause — that left Hubs white forever.
                            },
                            onProgress: { current, _ in
                                let threshold = showsPosterUnderlay ? 0.02 : 0.04
                                if (playGate || (!showsPosterUnderlay && preloadGate)),
                                   current >= threshold {
                                    markInFrameFramesReady()
                                }
                            },
                            onVideoSize: onVideoSize
                        )
                    } else {
                        VideoPlayerView(
                            url: url,
                            posterURL: showsPosterUnderlay ? posterURL : nil,
                            placement: placement,
                            countryCode: countryCode,
                            contentCountryCode: contentCountryCode,
                            postID: postID,
                            adsEnabled: adsEnabled && placement != nil,
                            isActive: playGate,
                            loops: loops,
                            muted: isMuted,
                            showsControls: transportChrome,
                            tapToRevealControls: tapToRevealControls,
                            allowsFullscreen: allowsFullscreen,
                            onFullscreenRequest: onFullscreenRequest,
                            // Sparks use muteOnlyControls — never forward captions there.
                            allowsCaptions: allowsCaptions && !muteOnlyControls,
                            sharesFeedMute: sharesFeedMute,
                            fillsFrame: fillsFrame,
                            topChromeReserve: topChromeReserve,
                            bottomChromeReserve: bottomChromeReserve,
                            preloadsWhenInactive: !showsPosterUnderlay,
                            onViewed: onViewed,
                            onFramesReady: {
                                if showsPosterUnderlay {
                                    guard playGate else { return }
                                } else {
                                    guard playGate || preloadGate else { return }
                                }
                                markInFrameFramesReady()
                            },
                            onVideoSize: onVideoSize
                        )
                    }
                }
                // Poster path: hide AV until frames. Instant film: opacity 1.
                .opacity(showsPosterUnderlay ? (framesReady ? 1 : 0) : 1)
                .animation(nil, value: framesReady)

                if showsPosterUnderlay, !framesReady {
                    posterFloor
                        .allowsHitTesting(false)
                }
            } else if showsPosterUnderlay {
                posterFloor
            }

            // Always show mute on Spark feed cards (not only when playGate) — badge/mute were
            // disappearing while neighbors stayed poster-only.
            if muteOnlyControls {
                VStack {
                    HStack {
                        Spacer(minLength: 0)
                        Button {
                            let next = !isMuted
                            isMuted = next
                            if sharesFeedMute {
                                appState.feedVideosMuted = next
                            }
                            if !next {
                                activatePlaybackAudioIfNeeded(unmuted: true)
                            }
                        } label: {
                            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Theme.ink.opacity(0.45), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isMuted ? "Unmute" : "Mute")
                    }
                    .padding(10)
                    Spacer(minLength: 0)
                }
                .zIndex(60)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .feedVideoFocusDidChange)) { _ in
            refreshFocusWinner()
            adoptSplashWarmFrameIfReady()
            syncPlayGate(immediate: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .feedAutoplayDidUnlock)) { _ in
            // Seamless splash→Feed + Sparks→Feed: closeReelsViewer posts unlock.
            // Soft-silence can leave playGate true while the keep tip is paused — force
            // wasOff remount so warm/unmute runs. Do NOT do this on every focus change
            // (that thrash-remounted during scroll).
            adoptSplashWarmFrameIfReady()
            refreshFocusWinner()
            if playGate, sharesFeedMute {
                playGate = false
            }
            // Soft-silence left tip muted; restore feed mute preference immediately.
            if sharesFeedMute {
                isMuted = appState.feedVideosMuted
            }
            syncPlayGate(immediate: true)
            if sharesFeedMute, !isMuted, shouldPlay || playGate {
                activatePlaybackAudioIfNeeded(unmuted: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .feedSplashLayerPaint)) { _ in
            // Under glow: attach ready paused film before splash dismiss (kills void flash).
            adoptSplashWarmFrameIfReady()
            if FeedVideoFocus.shared.splashLayerPaintArmed,
               let postID,
               SparkWarmPool.shared.isReadyAtStart(postID: postID) {
                preloadGate = true
                warmFirstFrameReady = true
                framesReady = true
            }
        }
        .background(visibilityProbe)
        .onAppear {
            if sharesFeedMute {
                // Stay silent until frames paint — cold open used to unmute under a frozen poster.
                isMuted = true
            } else {
                isMuted = muted
            }
            // 657: warm already at t≈0 → mark ready this tick (opacity already 1 for instant film).
            var instantReady = false
            if !showsPosterUnderlay,
               let postID,
               SparkWarmPool.shared.isReadyAtStart(postID: postID) {
                preloadGate = true
                warmFirstFrameReady = true
                framesReady = true
                instantReady = true
            } else {
                framesReady = false
                warmFirstFrameReady = false
            }
            // Deep AV after autoplay unlock — every-cell prefetch on cold open froze UI.
            // Instant-film Feed skips Frame0 mint (no poster underlay).
            if FeedVideoFocus.shared.autoplayUnlocked {
                if let postID {
                    if !instantReady {
                        SparkWarmPool.shared.warmSingle(
                            postID: postID,
                            url: url,
                            deep: true,
                            prioritize: playGate || preloadGate
                        )
                    }
                    if showsPosterUnderlay {
                        let needsPoster = posterURL.map { !MediaURLResolver.isUsablePosterURL($0) } ?? true
                        if needsPoster {
                            Task(priority: .utility) {
                                await Frame0PosterResolver.shared.prefetch(postIDs: [postID])
                            }
                        }
                    }
                }
                if usesArchivePath {
                    ArchiveVideoPlayback.warmResolve(url)
                }
            }
            refreshFocusWinner()
            syncPlayGate(immediate: true)
        }
        .task(id: "\(postID ?? url.absoluteString)-instant") {
            // Instant film: poll through splash warm → unlock so enter paints frame 0.
            // Do not fake framesReady — that painted enter-frame without frame 0.
            guard !showsPosterUnderlay else { return }
            for i in 0..<180 {
                if warmFirstFrameReady, framesReady, FeedVideoFocus.shared.autoplayUnlocked {
                    return
                }
                if let postID, SparkWarmPool.shared.isReadyAtStart(postID: postID) {
                    preloadGate = true
                    warmFirstFrameReady = true
                    framesReady = true
                    playGateAllowCold = false
                    if FeedVideoFocus.shared.autoplayUnlocked { return }
                    // Ready under splash — keep polling until unlock mounts the layer.
                }
                if FeedVideoFocus.shared.allowsFeedAVWarm,
                   let postID,
                   !SparkWarmPool.shared.hasWarmOrInflight(postID: postID) {
                    SparkWarmPool.shared.warmSingle(
                        postID: postID,
                        url: url,
                        deep: true,
                        prioritize: playGate || preloadGate
                    )
                }
                // Last resort only after ~0.6–0.8s under playGate (Bunny miss / warm starve).
                if playGate, i >= 20 {
                    playGateAllowCold = true
                }
                try? await Task.sleep(nanoseconds: playGate ? 16_000_000 : 40_000_000)
            }
            if playGate {
                playGateAllowCold = true
            }
        }
        .onChange(of: appState.feedVideosMuted) { _, globalMuted in
            guard sharesFeedMute else { return }
            isMuted = globalMuted
            if !globalMuted {
                activatePlaybackAudioIfNeeded(unmuted: true)
            }
        }
        .onChange(of: isMuted) { _, mutedNow in
            if !mutedNow {
                activatePlaybackAudioIfNeeded(unmuted: true)
            }
        }
        .onDisappear {
            deactivateTask?.cancel()
            deactivateTask = nil
            FeedVideoFocus.shared.clear(id: focusID)
            isFocusWinner = false
            playGate = false
            preloadGate = false
            framesReady = false
            warmFirstFrameReady = false
            playGateAllowCold = false
        }
        .onChange(of: url) { oldURL, newURL in
            // Signed URL refresh must not blank the Feed Hubs card mid-play.
            if MediaURLResolver.isSamePlaybackAsset(oldURL, newURL) { return }
            framesReady = false
            warmFirstFrameReady = false
            playGateAllowCold = false
        }
        .onChange(of: postID) { _, _ in
            framesReady = false
            warmFirstFrameReady = false
            playGateAllowCold = false
        }
        .onChange(of: appState.hubPlaybackPost?.id) { _, _ in
            // Continuous hubs owns media — hard-stop feed autoplay (mini or expanded).
            syncPlayGate(immediate: true)
        }
        .onChange(of: appState.hubPlaybackExpanded) { _, _ in
            syncPlayGate(immediate: true)
        }
        .onChange(of: appState.selectedTab) { _, _ in
            lastReportedRatio = -1
            syncPlayGate(immediate: true)
        }
        .onChange(of: appState.navigationPath.count) { _, _ in
            lastReportedRatio = -1
            syncPlayGate(immediate: true)
        }
        .onChange(of: appState.reelsViewerContext?.id) { _, ctx in
            if ctx == nil {
                lastReportedRatio = -1
                refreshFocusWinner()
                syncPlayGate(immediate: true)
                if shouldPlay, !isMuted {
                    activatePlaybackAudioIfNeeded(unmuted: true)
                }
            } else {
                syncPlayGate(immediate: true)
            }
        }
        .onChange(of: shouldPlay) { _, play in
            syncPlayGate(immediate: play)
            if play, !isMuted {
                activatePlaybackAudioIfNeeded(unmuted: true)
            }
        }
        .onChange(of: playGate) { _, active in
            if !active {
                // Leaving play: keep first-frame paint if still silently preloading.
                if !preloadGate {
                    framesReady = false
                }
                return
            }
            // Instant film: keep framesReady if preload already painted — focus only bumps rate.
            // Clearing framesReady here was a black flash; mounting cold without warm was too.
            if !(showsPosterUnderlay == false && (framesReady || warmFirstFrameReady)) {
                if showsPosterUnderlay {
                    framesReady = false
                }
            }
            if let postID {
                SparkWarmPool.shared.boostWarmPriority(postID: postID)
                SparkWarmPool.shared.warmSingle(
                    postID: postID,
                    url: url,
                    deep: true,
                    prioritize: true
                )
            }
            if usesArchivePath {
                ArchiveVideoPlayback.warmResolve(url)
            }
            if sharesFeedMute {
                isMuted = appState.feedVideosMuted
            }
            if !isMuted {
                activatePlaybackAudioIfNeeded(unmuted: true)
            }
        }
    }

    private func refreshFocusWinner() {
        let win = surfaceLive && FeedVideoFocus.shared.isActive(id: focusID)
        if win != isFocusWinner {
            isFocusWinner = win
        }
        // Win → play now. Lose → soft pause (debounced) unless surface left.
        syncPlayGate(immediate: win)
    }

    /// Lift cover after real paint — never on readyToPlay alone.
    private func markInFrameFramesReady() {
        guard !framesReady else { return }
        if !showsPosterUnderlay {
            guard playGate || preloadGate else { return }
            framesReady = true
            noteFeedVideoFirstFrameIfNeeded()
            if playGate, sharesFeedMute {
                let wantMute = appState.feedVideosMuted
                isMuted = wantMute
                if !wantMute {
                    activatePlaybackAudioIfNeeded(unmuted: true)
                }
            }
            return
        }
        guard playGate else { return }
        framesReady = true
        noteFeedVideoFirstFrameIfNeeded()
        if sharesFeedMute {
            let wantMute = appState.feedVideosMuted
            isMuted = wantMute
            if !wantMute {
                activatePlaybackAudioIfNeeded(unmuted: true)
            }
        }
    }

    /// Splash→Feed seam: if the pool already holds frame 0, open preload so the card
    /// mounts a paused film (under glow or at unlock) instead of void.
    private func adoptSplashWarmFrameIfReady() {
        guard !showsPosterUnderlay else { return }
        let armed = FeedVideoFocus.shared.autoplayUnlocked
            || FeedVideoFocus.shared.splashLayerPaintArmed
        guard armed else { return }
        guard let postID else { return }
        guard SparkWarmPool.shared.isReadyAtStart(postID: postID) else { return }
        preloadGate = true
        warmFirstFrameReady = true
        framesReady = true
        playGateAllowCold = false
    }

    /// Butter-Smooth: first decoded Feed AV frame after autoplay unlock (Grafana was n=0).
    private func noteFeedVideoFirstFrameIfNeeded() {
        guard autoplaySurface == .home || autoplaySurface == .masquerade else { return }
        let meta: [String: String] = [
            "post": String((postID ?? "").prefix(12)),
            "surface": autoplaySurface == .masquerade ? "masquerade" : "feed",
            "playGate": playGate ? "1" : "0",
        ]
        PerformanceTelemetry.milestone(
            "feed_video_first_frame",
            surface: "feed",
            from: "feed_autoplay_unlock_mark",
            meta: meta
        )
        PerformanceTelemetry.milestoneFromLaunch(
            "feed_video_first_frame_from_launch",
            surface: "feed",
            meta: meta
        )
        PerformanceTelemetry.flushSoon()
    }

    /// Instant on for play; delayed off so GeometryReader glitches don't pause full-screen cards.
    private func syncPlayGate(immediate: Bool) {
        if shouldPlay {
            deactivateTask?.cancel()
            deactivateTask = nil
            let wasOff = !playGate
            playGate = true
            if wasOff, FeedVideoFocus.shared.allowsFeedAVWarm {
                preloadGate = true
                // Instant film: if tip already prerolled, paint paused frame 0 now.
                // Never fake framesReady — cold mount only after the instant-poll timeout.
                if !showsPosterUnderlay {
                    if let postID {
                        let ready = SparkWarmPool.shared.isReadyAtStart(postID: postID)
                        warmFirstFrameReady = ready
                        if ready {
                            framesReady = true
                            playGateAllowCold = false
                        }
                        SparkWarmPool.shared.boostWarmPriority(postID: postID)
                        if !ready {
                            SparkWarmPool.shared.warmSingle(
                                postID: postID,
                                url: url,
                                deep: true,
                                prioritize: true
                            )
                        }
                    }
                } else {
                    playGateAllowCold = false
                    if let postID {
                        if SparkWarmPool.shared.isReadyAtStart(postID: postID) {
                            warmFirstFrameReady = true
                            framesReady = true
                        } else {
                            SparkWarmPool.shared.warmSingle(
                                postID: postID,
                                url: url,
                                deep: true,
                                prioritize: true
                            )
                            Task { @MainActor in
                                // Short poll — coldClaim quickly if warm is late (was 0.8s dead wait).
                                await SparkWarmPool.shared.awaitReady(postIDs: [postID], timeout: 0.28)
                                guard playGate else { return }
                                if SparkWarmPool.shared.isReadyAtStart(postID: postID) {
                                    warmFirstFrameReady = true
                                    framesReady = true
                                } else {
                                    playGateAllowCold = true
                                }
                            }
                        }
                    } else {
                        playGateAllowCold = true
                    }
                }
                if !isMuted {
                    activatePlaybackAudioIfNeeded(unmuted: true)
                }
            }
            return
        }
        // Hard stop when leaving feed surface, Sparks open, or continuous Hubs (mini/expanded).
        let leftAutoplaySurface =
            !surfaceLive
            || appState.reelsViewerContext != nil
            || appState.hubPlaybackPost != nil
        if leftAutoplaySurface {
            deactivateTask?.cancel()
            deactivateTask = nil
            playGate = false
            preloadGate = false
            framesReady = false
            warmFirstFrameReady = false
            playGateAllowCold = false
            return
        }
        // Focus lost — short hold, then pause (keep preloadGate + first frame if approaching).
        guard playGate else { return }
        deactivateTask?.cancel()
        deactivateTask = Task {
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if !shouldPlay {
                    playGate = false
                    if !preloadGate {
                        framesReady = false
                    }
                }
            }
        }
    }

    /// Reports on-screen fraction so only the most-visible video plays.
    private var visibilityProbe: some View {
        // Match parent bounds only — never let GeometryReader inflate the card off-screen.
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            Color.clear
                .onAppear { reportVisibility(proxy.frame(in: .global)) }
                // midY + minY: entering from the bottom edge updates before midY alone would.
                .onChange(of: frame.midY) { _, _ in
                    reportVisibility(proxy.frame(in: .global))
                }
                .onChange(of: frame.minY) { _, _ in
                    reportVisibility(proxy.frame(in: .global))
                }
                .onChange(of: appState.selectedTab) { _, _ in
                    reportVisibility(proxy.frame(in: .global))
                }
                // Scroll stop does not move midY — force re-elect so playGate opens.
                .onReceive(NotificationCenter.default.publisher(for: .scrollBudgetDidSettle)) { _ in
                    let f = lastGlobalFrame.isNull ? proxy.frame(in: .global) : lastGlobalFrame
                    reportVisibility(f, forceElect: true)
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func reportVisibility(_ frame: CGRect, forceElect: Bool = false) {
        lastGlobalFrame = frame
        // Hidden feed (still mounted under Profile) must not steal the autoplay winner.
        guard surfaceLive else {
            if lastReportedRatio >= 0 {
                lastReportedRatio = -1
                FeedVideoFocus.shared.clear(id: focusID)
            }
            if isFocusWinner { isFocusWinner = false }
            syncPlayGate(immediate: true)
            return
        }

        let metrics = FeedVideoFocus.visibilityMetrics(for: frame)
        let ratio = metrics.ratio
        let flinging = ScrollBudget.isFlinging && !forceElect
        let playT = FeedVideoFocus.playThreshold
        let keepT = FeedVideoFocus.keepThreshold
        let preloadT = FeedVideoFocus.preloadThreshold
        let crossedPlay =
            (lastReportedRatio < playT && ratio >= playT)
            || (lastReportedRatio >= playT && ratio < keepT)
        if ratio >= preloadT, FeedVideoFocus.shared.autoplayUnlocked {
            if let postID {
                if SparkWarmPool.shared.isReadyAtStart(postID: postID) {
                    warmFirstFrameReady = true
                    if !showsPosterUnderlay {
                        framesReady = true
                    }
                } else if !SparkWarmPool.shared.hasWarmOrInflight(postID: postID) {
                    // Prioritize as soon as the card is approaching — waiting for playT
                    // left enter-frame on a cold warm every scroll stop.
                    SparkWarmPool.shared.warmSingle(
                        postID: postID,
                        url: url,
                        deep: true,
                        prioritize: ratio >= max(preloadT, playT * 0.5)
                    )
                } else {
                    SparkWarmPool.shared.boostWarmPriority(postID: postID)
                }
            }
            if usesArchivePath {
                ArchiveVideoPlayback.warmResolve(url)
            }
            if !preloadGate {
                preloadGate = true
            }
            // Instant film: mount paused first-frame on peek only when already ready.
            // Never arm playGateAllowCold here — that let enter-frame cold-mount without frame 0.
        } else if ratio < preloadT, preloadGate, !playGate {
            preloadGate = false
        }
        // Fast fling: still elect any card at/above play threshold. Old path only reported
        // on threshold *crossings*, so a card already ≥25% visible never became winner
        // until the next midY change after settle (which often never came).
        if flinging {
            lastReportedRatio = ratio
            if ratio >= playT || crossedPlay || forceElect {
                FeedVideoFocus.shared.report(
                    id: focusID,
                    visibleRatio: ratio,
                    visibleHeight: metrics.height,
                    midY: metrics.midY
                )
                refreshFocusWinner()
            }
            return
        }
        if !forceElect, !crossedPlay, abs(ratio - lastReportedRatio) < 0.03, lastReportedRatio >= 0 {
            // Still push absolute height/midY so equal-ratio Hubs re-elect by height/center.
            FeedVideoFocus.shared.report(
                id: focusID,
                visibleRatio: ratio,
                visibleHeight: metrics.height,
                midY: metrics.midY
            )
            refreshFocusWinner()
            return
        }
        lastReportedRatio = ratio
        FeedVideoFocus.shared.report(
            id: focusID,
            visibleRatio: ratio,
            visibleHeight: metrics.height,
            midY: metrics.midY
        )
        refreshFocusWinner()
    }

    private func activatePlaybackAudioIfNeeded(unmuted: Bool) {
        guard unmuted else { return }
        MediaPlaybackCoordinator.shared.ensurePlaybackAudioSession()
    }
}