import SwiftUI
import UIKit

@main
struct WorldAppApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    /// Created after first splash frame — never block cold open on hydrate.
    @State private var appState: AppState?
    @State private var showsLaunchSplash = true

    var body: some Scene {
        WindowGroup {
            // Read here so Observation invalidates this scene when Sparks/menu toggles.
            let needsLightStatusBar = appState?.reelsViewerContext != nil
                || appState?.showAppMenu == true
            ZStack {
                // Shell mounts under the splash as soon as AppState exists so bootstrap
                // and first paint happen while Matterya still glows (no white hang).
                if let appState {
                    RootView()
                        .environment(appState)
                }

                if showsLaunchSplash {
                    MatteryaSplashView(showsProgress: true)
                        .transition(.opacity)
                        .zIndex(1_000)
                }
            }
            // Dark while Sparks / side menu are up → white notch clock & battery on black.
            // Nested `.preferredColorScheme(.dark)` alone loses to a hard-coded root `.light`.
            .preferredColorScheme(needsLightStatusBar ? .dark : .light)
            .tint(Theme.ink)
            .animation(.easeOut(duration: 0.28), value: showsLaunchSplash)
            .task {
                await runLaunchSequence()
            }
            .onOpenURL { url in
                appState?.handleDeepLink(url)
            }
            .onChange(of: scenePhase) { _, phase in
                // Background only. Inactive (sheets / Control Center) must stay soft —
                // hard hush there stalled Sparks/Feed on every overlay.
                if phase == .background {
                    Task { @MainActor in
                        MediaPlaybackCoordinator.shared.noteResignActiveFromScene()
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                Task { @MainActor in
                    CallSessionManager.shared.handleAppWillResignActive()
                    // Persist feed head for next-open demote (same posts every launch).
                    HomeFeedStore.shared.noteSessionPaused()
                    // Sparks/warm-pool audio pause is owned by MediaPlaybackCoordinator
                    // (willResignActive / didEnterBackground observers).
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                Task { @MainActor in
                    guard let appState else { return }
                    Keyboard.installDismissOnOutsideTap()
                    CallSessionManager.shared.handleAppDidBecomeActive()
                    // Re-assert white glyphs if Sparks/menu survived backgrounding.
                    MatteryaStatusBar.setLightContent(
                        appState.reelsViewerContext != nil || appState.showAppMenu
                    )
                    // Defer push/VoIP re-sync — force:true on every become-active stacked with cold open.
                    if appState.isAuthenticated {
                        Task(priority: .utility) {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            VoIPPushService.shared.bootstrap()
                            CallSessionManager.shared.bootstrap()
                            await PushNotificationService.shared.syncWithServer(force: false)
                        }
                    }
                    await appState.handleBecameActive()
                }
            }
        }
    }

    /// Splash until Feed videos are first-frame ready (product: preload under glow, then enter).
    /// Audible autoplay stays locked until dismiss + unlock.
    @MainActor
    private func runLaunchSequence() async {
        PerformanceTelemetry.markIfAbsent("process_start")
        FeedVideoFocus.shared.lockAutoplayForColdOpen()

        // Let the CA glow mount and paint before any sync hydrate.
        await Task.yield()
        try? await Task.sleep(nanoseconds: 32_000_000)

        PerformanceTelemetry.markIfAbsent("shell_first_frame")
        PerformanceTelemetry.milestoneFromLaunch("app_start_to_shell", surface: "app")

        let splashStarted = Date()

        // Sync hydrate after glow is already looping on the render server.
        let state = AppState()
        state.isLaunchSplashVisible = true
        appState = state
        Keyboard.installDismissOnOutsideTap()

        // Bootstrap in parallel — Feed mounts under splash and beginFreshSession seeds AV.
        let boot = Task { @MainActor in
            await state.bootstrap()
            PerformanceTelemetry.milestoneFromLaunch(
                "app_bootstrap_complete",
                surface: "app",
                meta: [
                    "authed": state.isAuthenticated ? "1" : "0",
                    "ready": state.isSessionReady ? "1" : "0",
                ]
            )
        }

        await waitForSplashReady(state: state, started: splashStarted)

        // Attach paused ready layers UNDER the glow — splash lift must never flash void.
        await paintFeedHeadUnderSplash()

        withAnimation(.easeOut(duration: 0.22)) {
            showsLaunchSplash = false
            state.isLaunchSplashVisible = false
        }
        // Keep SplashPreloadGate + splashLayerPaintArmed until unlock — clearing here
        // left shouldMountPlayer false for a tick (black tip) and collapsed warm budgets.
        FeedVideoFocus.shared.setLaunchSplashVisible(false)
        // WhisperKit competes with Feed AV for RAM/CPU at unlock — wait until settle.
        Task(priority: .background) {
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            TranscriptService.warmModelInBackground()
        }
        PerformanceTelemetry.milestoneFromLaunch(
            "splash_dismiss",
            surface: "app",
            meta: [
                "didPaint": HomeFeedStore.shared.didPaint ? "1" : "0",
                "posts": "\(HomeFeedStore.shared.displayedPosts.count)",
                "ready": "\(BunnyFilmEngine.shared.readyCount())",
            ]
        )

        // Unlock audible play — layers already show frame 0 from under-splash mount.
        // Unlock path disarms splash paint after autoplayUnlocked and settles SplashPreloadGate.
        FeedVideoFocus.shared.unlockAutoplayAfterFirstPaint(delayMs: 0)
        _ = boot
    }

    /// Mount the full first viewport as paused frame-0 while Matterya glow still covers Feed.
    @MainActor
    private func paintFeedHeadUnderSplash() async {
        let videos = HomeFeedStore.feedWarmVideoQueue(from: HomeFeedStore.shared.displayedPosts)
        guard !videos.isEmpty else { return }

        FeedVideoFocus.shared.armSplashLayerPaint(true)
        HomeFeedStore.shared.warmVideosAfterAutoplayUnlock()

        let paintCount = min(
            BunnyFilmBudget.splashViewportPaintCount,
            videos.count,
            BunnyFilmBudget.maxSlots(for: .feed)
        )
        let headIDs = Array(videos.prefix(paintCount).map(\.id))
        await BunnyFilmEngine.shared.awaitReady(postIDs: headIDs, timeout: 1.4)

        // Force decoder paint on every ready head buffer (layer attach follows in SwiftUI).
        // Also seed SparkFeedAspectCache so Feed cards lock final height before first paint.
        for id in headIDs {
            if let p = BunnyFilmEngine.shared.playerIfReady(id) {
                BunnyFilmEngine.forcePausedLayerPaint(p)
                if let item = p.currentItem {
                    let size = item.presentationSize
                    if size.width > 2, size.height > 2 {
                        SparkFeedAspectCache.storePresentationSize(id, size: size)
                    }
                }
            }
        }
        NotificationCenter.default.post(name: .feedSplashLayerPaint, object: nil)

        let need = min(paintCount, max(3, paintCount - 1))
        for _ in 0..<12 {
            let ready = headIDs.filter { BunnyFilmEngine.shared.isReady($0) }.count
            if ready >= need {
                try? await Task.sleep(nanoseconds: 70_000_000)
                break
            }
            HomeFeedStore.shared.warmVideosAfterAutoplayUnlock()
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        // Settle so AVPlayerLayer contents are non-nil before glow lifts.
        try? await Task.sleep(nanoseconds: 100_000_000)
        PerformanceTelemetry.milestoneFromLaunch(
            "splash_layers_painted",
            surface: "feed",
            meta: [
                "ready": "\(BunnyFilmEngine.shared.readyCount())",
                "viewport": "\(paintCount)",
            ]
        )
    }

    /// Floor ~0.4s brand → inventory → warm full first viewport under glow → enter.
    @MainActor
    private func waitForSplashReady(state: AppState, started: Date) async {
        let floor: TimeInterval = 0.40
        let inventoryBudget: TimeInterval = 3.0
        let softReadyAt: TimeInterval = 3.2
        let hardCap: TimeInterval = 8.5

        // Brand floor first so the glow always reads once.
        let elapsedFloor = Date().timeIntervalSince(started)
        if elapsedFloor < floor {
            try? await Task.sleep(nanoseconds: UInt64((floor - elapsedFloor) * 1_000_000_000))
        }

        // Logged out / profile setup: no Feed paint to wait on.
        if !state.isAuthenticated || state.needsProfileSetup {
            return
        }

        // 1) Wait for Feed row inventory (needed before video warm).
        while Date().timeIntervalSince(started) < inventoryBudget {
            if HomeFeedStore.shared.didPaint || !HomeFeedStore.shared.displayedPosts.isEmpty {
                PerformanceTelemetry.milestoneFromLaunch("feed_did_paint", surface: "feed")
                break
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        let feed = HomeFeedStore.shared.displayedPosts
        let videos = HomeFeedStore.feedWarmVideoQueue(from: feed)
        guard !videos.isEmpty else {
            try? await Task.sleep(nanoseconds: 80_000_000)
            return
        }

        // 2) Tip-first silent AV under Matterya glow (full viewport ahead in parallel).
        FeedVideoFocus.shared.allowSilentPrewarm()
        HomeFeedStore.shared.warmVideosAfterAutoplayUnlock()

        let tipID = videos[0].id
        let target = min(
            BunnyFilmBudget.splashReadyTarget,
            videos.count,
            BunnyFilmBudget.maxSlots(for: .feed)
        )
        // Soft path still wants most of the viewport (not tip-only).
        let softTarget = min(max(3, target - 1), target)
        let headIDs = Array(videos.prefix(target).map(\.id))
        var lastReseed = Date()

        // 3) Hold until contiguous first-viewport is frame-0 ready.
        while Date().timeIntervalSince(started) < hardCap {
            let tipOK = BunnyFilmEngine.shared.isReady(tipID)
            let headReady = headIDs.reduce(0) { $0 + (BunnyFilmEngine.shared.isReady($1) ? 1 : 0) }
            let poolReady = BunnyFilmEngine.shared.readyCount()
            let elapsed = Date().timeIntervalSince(started)

            if tipOK, headReady >= target {
                await BunnyFilmEngine.shared.awaitReady(postIDs: headIDs, timeout: 0.45)
                PerformanceTelemetry.milestoneFromLaunch(
                    "splash_videos_ready",
                    surface: "feed",
                    meta: [
                        "head": "\(headReady)",
                        "pool": "\(poolReady)",
                        "target": "\(target)",
                    ]
                )
                try? await Task.sleep(nanoseconds: 40_000_000)
                return
            }
            // Soft: tip + most of viewport after ~3.2s (weak network).
            if elapsed >= softReadyAt, tipOK, headReady >= softTarget {
                await BunnyFilmEngine.shared.awaitReady(
                    postIDs: Array(headIDs.prefix(softTarget)),
                    timeout: 0.35
                )
                PerformanceTelemetry.milestoneFromLaunch(
                    "splash_videos_soft",
                    surface: "feed",
                    meta: [
                        "head": "\(headReady)",
                        "pool": "\(poolReady)",
                        "target": "\(target)",
                    ]
                )
                return
            }
            if headReady < target, Date().timeIntervalSince(lastReseed) >= 0.45 {
                lastReseed = Date()
                HomeFeedStore.shared.warmVideosAfterAutoplayUnlock()
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        PerformanceTelemetry.milestoneFromLaunch(
            "splash_videos_timeout",
            surface: "feed",
            meta: ["ready": "\(BunnyFilmEngine.shared.readyCount())"]
        )
    }
}
