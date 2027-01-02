import AVFoundation
import Foundation
import Observation
import SwiftUI
import UIKit
import UserNotifications

@MainActor
@Observable
final class AppState {
    /// True when a persisted Auth session exists (Keychain/disk). Set **synchronously**
    /// in `init` so cold launch never paints AuthView for a returning user.
    var isAuthenticated = false
    /// True when the main shell may appear. Returning users get this in `init`
    /// so they land on Feed immediately; bootstrap only warms data in background.
    var isSessionReady = false
    /// Outer Matterya splash still covering the shell — suppress RootView's second splash.
    var isLaunchSplashVisible = true
    /// Masquerade pushed a Space/thread — hide the custom BottomTabBar so composers aren't covered.
    var masqueradeHidesTabBar = false
    /// Masquerade DMs: handle-only bubbles (no avatars) except the official @matterya account.
    /// Set when opening chat from Masquerade Inbox; cleared for normal Messages opens.
    var masqueradeChatChrome = false
    var contentLoadGeneration = 0
    var needsProfileSetup = false
    var currentProfile: Profile?
    var selectedTab: AppTab = .feed
    /// Bumped when feed should reshuffle strips (app open / 5+ min away).
    var feedFreshSessionToken: Int = 0
    /// Bumped when Hubs For you should reshuffle (app open / open Hubs tab).
    var hubsFreshSessionToken: Int = 0
    /// When user left the feed tab (nil = currently on feed or never left).
    private var feedLeftAt: Date?
    /// Away from feed longer than this → reload a new mix on return (hide watched).
    private let feedStaleAwayInterval: TimeInterval = 5 * 60
    private var hubsLeftAt: Date?
    /// Away from Hubs longer than this → reshuffle For you. Match Feed (5m) so tab hops
    /// and short leaves never kick thin-reload + Frame0 storms.
    private let hubsStaleAwayInterval: TimeInterval = 5 * 60
    var selectedCountry: Country?
    var countryTab: CountryTab = .posts
    var globePanel: GlobePanel?
    var globalStats: GlobalStats?
    var countryStats: CountryStats?
    var messagesUnreadCount = 0
    var notificationsUnreadCount = 0
    var notifications: [NotificationItem] = []
    var notificationsLoading = false
    /// Masquerade alerts + Masquerade Inbox DMs — drives the Masquerade tab red dot.
    var masqueradeUnreadCount = 0

    /// Bell / letters badge — social only (like/comment/follow). Never DMs.
    /// `notifications` is already message-filtered; API `notificationsUnreadCount` also excludes `type=message`.
    var effectiveNotificationsUnreadCount: Int {
        let socialUnread = notifications.filter { !$0.isMessageType && $0.isUnread }.count
        if !notifications.isEmpty {
            return socialUnread
        }
        // List empty (cold start or only DMs filtered out) — trust social-only server count.
        return notificationsUnreadCount
    }
    var followingIDs: Set<String> = []
    /// Optimistic follower-count deltas (authorID → ±n) so Hubs channel counts update instantly on Follow.
    /// Cleared for an author when a fresh server/local count is loaded for them.
    var followFollowerDeltas: [String: Int] = [:]
    var savedPostIDs: Set<String> = []
    var savedPosts: [CountryPost] = []
    var reelPresentationSavedIDs: Set<String> = []
    var profileLibrarySection: ProfileLibrarySection = .posts
    var searchPrefersCountries = false
    var openComposerOnCountryFeed = false
    var showCreateMenu = false
    /// Masquerade (Anonymous mode) create sheet — Spaces / posts, separate from Matterya create.
    var showMasqueradeCreateMenu = false
    var showMasqueradeCreateSpace = false
    /// Pick a Space, join if needed, then open the post composer.
    var showMasqueradeCreatePost = false
    var activeCreateSheet: CreateContentSheet?
    var composerCountry: Country?
    var storyGroups: [StoryGroup] = []
    var storyViewerContext: StoryViewerContext?
    var reelsViewerContext: ReelsViewerContext?
    /// Live Sparks focus id (updated on swipe) — used to park buffer back into Feed on dismiss.
    var reelsFocusPostID: String?
    private let reelSavedDefaultsKey = "saved_reel_presentation_ids"
    private let localSavedPostIDsKey = "local_saved_post_ids"
    private let viewedStoriesDefaultsKey = "viewed_story_post_ids"
    var navigationPath: [AppDestination] = []
    var pendingConversationID: String?
    var isPlayPresented = false
    /// Deep-link / feed → open this video on the Hubs tab (watch route).
    var pendingLivingVideoID: String?
    /// Full post when available so Hubs can open watch immediately without a re-fetch race.
    var pendingLivingVideo: CountryPost?
    var pendingPlayTab: YouTubeMainTab?
    var pendingPlayChannelAuthorID: String?
    var pendingPlayChannelUsername: String?

    /// Post ids that should hand off mid-clip into Sparks/Hubs (feed → full player).
    private var continuePlaybackIDs: Set<String> = []

    func markContinuePlayback(for postIDs: [String]) {
        for id in postIDs where !id.isEmpty {
            continuePlaybackIDs.insert(id)
        }
    }

    func shouldContinuePlayback(for postID: String) -> Bool {
        continuePlaybackIDs.contains(postID)
    }

    func clearContinuePlayback(for postID: String) {
        continuePlaybackIDs.remove(postID)
        SparkWarmPool.shared.clearContinueFlag(postID: postID)
    }

    /// Copy feed playhead onto the destination id Sparks/Hubs will claim.
    private func syncPlaybackPosition(from oldID: String, to newID: String) {
        guard oldID != newID else { return }
        let t = YouTubeCatalogService.shared.playbackPosition(for: oldID)
        guard t > 0.05 else { return }
        YouTubeCatalogService.shared.notePlaybackPosition(t, for: newID, duration: nil)
        markContinuePlayback(for: [newID])
    }

    // MARK: - Global hub continuous playback (survives tabs + minimize)
    /// Active long-form hubs video. Owned by `GlobalHubPlaybackLayer` (single AVPlayer).
    var hubPlaybackPost: CountryPost?
    /// Continue watching: absolute seconds to seek once the continuous player is ready.
    /// Cleared after a successful resume seek. Survives warm-pool claim races.
    var hubPlaybackForcedResumeSeconds: Double = 0
    /// `true` = full watch stage on Hubs; `false` = mini player above the tab bar (any tab).
    var hubPlaybackExpanded = false
    var hubPlaybackPlaying = true
    var hubPlaybackMuted = false
    /// YouTube-style playback speed for the continuous Hubs player (0.5x…2x).
    var hubPlaybackRate: Float = 1.0
    /// 0…1 while user is pulling the continuous player down to mini.
    /// Watch page chrome (title, comments, related) hides instantly when > 0.
    var hubPlaybackPullProgress: CGFloat = 0
    /// Bumped to request landscape fullscreen on the continuous Hubs player
    /// (meta drag-below-video, external chrome). GlobalHubPlaybackLayer observes.
    var hubPlaybackFullscreenToken: Int = 0
    /// YouTube-style landscape fullscreen on the **same** continuous AVPlayer (no remount).
    /// When true, GlobalHubPlaybackLayer fills the window + locks landscape + aspect-fit.
    var hubPlaybackLandscapeFullscreen = false
    /// 0…1 live pull-to-fullscreen morph (meta grab). Layer expands stage toward full screen.
    var hubFullscreenPullProgress: CGFloat = 0
    /// Bumped when mini → expand should re-run even if already expanded.
    var hubExpandToken: Int = 0
    /// Bumped to request mini morph on the continuous layer **before** flipping
    /// `hubPlaybackExpanded` (avoids white mini hole while video is still full-stage).
    var hubMinimizeMorphToken: Int = 0
    /// Consumed by the layer when finishing a morph-minimize.
    var hubMinimizeReturnToChat: Bool = true
    /// 0…1 YouTube-style collapse while scrolling meta/comments under the video.
    /// 0 = full stage; 1 = sticky compact height at the top.
    var hubWatchScrollCollapse: CGFloat = 0
    /// Active hubs clip aspect as **width / height** (default 16:9).
    /// Stage height = width / aspect so the picture is never cropped (aspectFit).
    var hubPlaybackVideoAspect: CGFloat = 16.0 / 9.0
    /// Shared mute for **all** in-feed videos (hub cards, spark cards, autoplay).
    /// Muting one video mutes every feed video; unmuting one unmutes all.
    var feedVideosMuted = false
    /// When a conversation is open, mini player docks under the chat composer (not floating).
    var hubPlaybackDockInChat: Bool {
        guard hubPlaybackPost != nil, !hubPlaybackExpanded else { return false }
        return currentConversationIDOnPath() != nil
    }
    /// If set, minimize returns to this chat (opened/expanded from that conversation).
    private(set) var hubPlaybackReturnConversationID: String?
    var showAppMenu = false
    var floatingPosts: [CountryPost] = []
    var errorMessage: String?
    var toastMessage: String?
    var toastStyle: ToastBanner.ToastStyle = .info
    var sharePostSheet: CountryPost?
    var quotedSharePostID: String?
    var pendingSearchQuery: String?
    /// Bumped to scroll the home feed to the top (after post / share video).
    var feedScrollToTopToken: Int = 0

    /// Queued when a push / in-app notification is tapped before MainTabView is ready.
    private var pendingPushRoute: PendingPushRoute?

    private let auth = AuthService.shared
    private let profileService = ProfileService.shared
    private let notificationsService = NotificationsService.shared
    private let presenceService = PresenceService.shared
    private let followService = FollowService.shared
    private var pollTask: Task<Void, Never>?

    private struct PendingPushRoute: Equatable {
        var type: String
        var conversationID: String?
        var postID: String?
        var username: String?
    }

    init() {
        // Cold launch: restore session **before** first RootView body so login never flashes.
        hydrateFromPersistedSession()
    }

    /// Sync restore from disk/Keychain. Must stay free of network / permissions.
    private func hydrateFromPersistedSession() {
        if ScreenshotMode.isActive {
            // Screenshot path is applied fully in bootstrap.
            return
        }
        reelPresentationSavedIDs = loadReelPresentationSavedIDs()
        isAuthenticated = auth.isAuthenticated
        guard isAuthenticated else {
            // Logged out / new install → Auth is the correct first screen.
            isSessionReady = true
            needsProfileSetup = false
            currentProfile = nil
            return
        }
        // Returning user: enter the app shell immediately.
        YouTubeCatalogService.shared.bindToUser(auth.currentUser?.id)
        restoreCachedProfile()
        // Stamp open generation **before** Feed/Hubs mount so `.task(id:)` never
        // starts at 0 then gets cancelled when warmup bumps the token.
        stampLaunchGenerationIfNeeded()
        isSessionReady = true
    }

    func bootstrap() async {
        if ScreenshotMode.isActive {
            await applyScreenshotMode()
            return
        }

        // Re-read session (init already hydrated; this re-syncs after process reuse).
        let wasAuthed = isAuthenticated
        isAuthenticated = auth.isAuthenticated

        guard isAuthenticated else {
            // Explicit logout or expired session wiped from disk.
            isSessionReady = true
            needsProfileSetup = false
            if wasAuthed {
                currentProfile = nil
            }
            return
        }

        // NEVER request mic/camera/location/push before we know who the user is.
        reelPresentationSavedIDs = loadReelPresentationSavedIDs()
        YouTubeCatalogService.shared.bindToUser(auth.currentUser?.id)
        // App Review tester: lock empty Home/Sparks/Hubs before any cache paint.
        ReviewThinCatalog.refreshFromSession()
        restoreCachedProfile()
        markSessionReady()

        // Background only — UI already on MainTab for returning users.
        // VoIP/CallKit stay off the first-paint path (AppDelegate already yields; incoming-call wake is immediate).
        Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await AppPermissionsService.shared.requestEssentialPermissionsOnLaunch()
            await Task.yield()
            VoIPPushService.shared.bootstrap()
            CallSessionManager.shared.bootstrap()
            await registerPushInBackgroundAsync()
        }
        flushPendingPushRoute()
        // Defer session warm + polling so first paint isn't fighting background storms.
        Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 800_000_000)
            await finishSessionWarmup()
        }
        Task(priority: .background) {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, isAuthenticated else { return }
            startPolling()
        }
        // Config is non-critical — delay so it never races first feed paint / auth.
        Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await RemoteConfigClient.refreshIfNeeded()
        }
    }

    func handleBecameActive() async {
        guard isAuthenticated else { return }
        if !isSessionReady {
            restoreCachedProfile()
            stampLaunchGenerationIfNeeded()
            markSessionReady()
            Task { await finishSessionWarmup() }
            Task {
                await refreshUnreadCounts()
                await syncAppIconBadge()
            }
            return
        }
        await prepareSession()
        // Badge can go stale while backgrounded (90s poll + no push wake).
        await refreshUnreadCounts()
        await syncAppIconBadge()
        // Returning from background after 5+ min off feed → new mix (watched stay gone).
        if selectedTab != .feed, let left = feedLeftAt,
           Date().timeIntervalSince(left) >= feedStaleAwayInterval {
            // Still away; keep timer. When they return to feed, noteSelectedTabChanged reloads.
        } else if selectedTab == .feed, let left = feedLeftAt,
                  Date().timeIntervalSince(left) >= feedStaleAwayInterval {
            requestFreshFeedSession(reason: "foreground_after_away")
            feedLeftAt = nil
        }
    }

    private func restoreCachedProfile() {
        guard currentProfile == nil, let cached = ContentCache.shared.cachedProfile() else { return }
        currentProfile = cached
        needsProfileSetup = !cached.isComplete
    }

    private func markSessionReady() {
        guard !isSessionReady else { return }
        isSessionReady = true
    }

    private func finishSessionWarmup() async {
        // ── Fast path: paint feed from cache/demo. Never block on hubs/GraphQL. ──
        // Disk cache already restored by ContentCache.init.
        // Demo seed fills empty cache (small JSONL; actor work, not main-thread I/O).
        if AppConfig.useDemoDataset, ContentCache.shared.posts(for: .homeFeed) == nil {
            let sample = await DemoDatasetService.shared.sampleGlobalPosts(limit: 24)
            if !sample.isEmpty {
                ContentCache.shared.setPosts(sample, for: .homeFeed)
                ImageCache.shared.prefetchFeedMedia(Array(sample.prefix(6)), maxPixelSize: 280)
            }
            #if DEBUG
            print("[DemoDataset] warmup posts=\(sample.count)")
            #endif
        } else if let cached = ContentCache.shared.posts(for: .homeFeed) {
            ImageCache.shared.prefetchFeedMedia(Array(cached.prefix(6)), maxPixelSize: 280)
        }

        // Generation already stamped in hydrate (returning user) or below (late ready).
        stampLaunchGenerationIfNeeded()

        Task(priority: .utility) {
            await prepareSession()
            await refreshProfile()
            // Social chrome after first feed paint has settled.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            await refreshAllInBackground()
        }
        // Warm Messages inbox early — disk paint + soft GraphQL so the tab is instant.
        Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled, isAuthenticated else { return }
            MessagesService.shared.warmPrimaryInboxIfNeeded()
        }
    }

    /// One open-generation bump per process. Prevents Feed/Hubs `.task(id:)` from
    /// starting a fetch then immediately cancelling it when warmup increments again.
    private var didStampLaunchGeneration = false

    private func stampLaunchGenerationIfNeeded() {
        guard !didStampLaunchGeneration else { return }
        didStampLaunchGeneration = true
        hubsFreshSessionToken += 1
        // New feed mix + strip reshuffle on every cold open.
        feedFreshSessionToken += 1
        contentLoadGeneration += 1
        SparkDiscoveryEngine.resetSession()
        PostsService.shared.invalidateSparksDiscoveryCatalog()
    }

    /// Call from MainTabView when the selected tab changes.
    /// Leave feed / return after 5+ minutes → new feed session (watched excluded).
    func noteSelectedTabChanged(from old: AppTab, to new: AppTab) {
        if old == .feed, new != .feed {
            feedLeftAt = Date()
            // Lock this open's head so the next cold reshape demotes it.
            HomeFeedStore.shared.noteSessionPaused()
        }
        if old == .hubs, new != .hubs {
            hubsLeftAt = Date()
        }
        if new == .feed, old != .feed {
            // Messages badge often updates while off Feed; refresh without waiting for 90s poll.
            Task(priority: .utility) {
                await refreshUnreadCounts()
                await syncAppIconBadge()
            }
            // Only reshuffle after a real away — quick tab hops were starving/reloading the feed.
            if let left = feedLeftAt, Date().timeIntervalSince(left) >= feedStaleAwayInterval {
                #if DEBUG
                print("[Feed] away \(Int(Date().timeIntervalSince(left)))s ≥ 5m → fresh session")
                #endif
                requestFreshFeedSession(reason: "away_5m")
            } else {
                // Soft return: drain fling-queued load-more only.
                // Skip ensureBufferedPool on quick hops — that network top-up made tab return heavy.
                ScrollBudget.noteSettled()
                HomeFeedStore.shared.drainQueuedLoadMoreIfNeeded()
                if let left = feedLeftAt, Date().timeIntervalSince(left) >= 45 {
                    Task(priority: .utility) {
                        await HomeFeedStore.shared.ensureBufferedPool()
                    }
                }
            }
            feedLeftAt = nil
        }
        // Hubs: reshuffle only after a real away — every-hop reload froze tab navigation.
        // Skip while a hubs video is open/minimized so expand/morph stays smooth.
        // nil hubsLeftAt must NOT count as "stale" (that forced a reshuffle on every first hop).
        if new == .hubs, old != .hubs {
            // Warm ad inventory on tab enter so the first video open is cache-hit, not spinner.
            let adCountry = currentProfile?.countryCode
            AdsService.shared.prefetchServe(placement: "video", countryCode: adCountry)
            AdsService.shared.prefetchServe(placement: "reel", countryCode: adCountry)
            if hubPlaybackPost == nil {
                if let left = hubsLeftAt {
                    let away = Date().timeIntervalSince(left)
                    if away >= hubsStaleAwayInterval {
                        #if DEBUG
                        print("[Hubs] away \(Int(away))s ≥ \(Int(hubsStaleAwayInterval))s → fresh session")
                        #endif
                        hubsFreshSessionToken += 1
                    }
                }
                hubsLeftAt = nil
            }
        }
    }

    /// Reshuffle feed posts + strips (5+ min off feed). App open uses contentLoadGeneration.
    func requestFreshFeedSession(reason: String) {
        feedLeftAt = nil
        feedFreshSessionToken += 1
        // Force Sparks rail / player to re-pull + re-rank — not the same 8 IDs.
        SparkDiscoveryEngine.resetSession()
        PostsService.shared.invalidateSparksDiscoveryCatalog()
        #if DEBUG
        print("[Feed] requestFreshFeedSession reason=\(reason) token=\(feedFreshSessionToken)")
        #endif
    }

    private func prepareSession() async {
        await withTimeout(seconds: 10) {
            _ = try? await self.auth.ensureValidToken()
        }
    }

    private func withTimeout(seconds: TimeInterval, operation: @escaping () async -> Void) async {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await operation()
                return true
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return false
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func registerPushInBackground() {
        Task {
            // Single pass — duplicate ensureToken/sync stampeded “Registered voip/alert” on open.
            VoIPPushService.shared.bootstrap()
            await VoIPPushService.shared.ensureToken()
            await PushNotificationService.shared.registerForRemoteNotificationsIfAuthorized()
            await PushNotificationService.shared.syncWithServer(force: false)
        }
    }

    func refreshAll() async {
        await refreshProfile()
        await refreshAllInBackground()
    }

    private func refreshAllInBackground() async {
        // Social chrome only — feed owns its own first-paint via HomeFeedStore.
        // Never loadHomeFeed / loadLivingVideos / loadPlayCatalog here (that froze sign-in).
        async let followingTask: Void = { await refreshFollowingIDs() }()
        async let notificationsTask: Void = { await refreshNotifications() }()
        _ = await (followingTask, notificationsTask)
        startPresence()
        // Everything else deferred + low priority so sign-in stays snappy.
        Task(priority: .background) {
            async let stats: Void = { await refreshGlobalStats() }()
            async let saved: Void = { await refreshSavedPosts() }()
            async let stories: Void = { await refreshStories() }()
            _ = await (stats, saved, stories)
        }
        // Hubs catalog warms only when the Hubs tab is opened — never on Feed cold open.
    }

    func refreshProfile() async {
        let previousCountry = ContentCache.shared.profileCountryCode()
        do {
            currentProfile = try await profileService.meProfile()
            ContentCache.shared.setProfile(currentProfile)
            needsProfileSetup = !(currentProfile?.isComplete ?? false)
            let newCountry = currentProfile?.countryCode?.uppercased()
            if newCountry != previousCountry, newCountry != nil {
                ContentCache.shared.invalidate(.homeFeed, .livingVideos)
                contentLoadGeneration += 1
            }
        } catch {
            let message = error.localizedDescription.lowercased()
            if message.contains("authentication required") || message.contains("unauthenticated") {
                logout()
                return
            }
            if currentProfile?.isComplete == true {
                needsProfileSetup = false
            } else {
                needsProfileSetup = true
            }
        }
    }

    func refreshGlobalStats() async {
        globalStats = try? await profileService.globalStats()
    }

    func refreshCountryStats(for country: Country) async {
        countryStats = try? await profileService.countryStats(country.iso)
    }

    func refreshFollowingIDs() async {
        followingIDs = await followService.followingIDs()
    }

    func refreshSavedPosts() async {
        // Always restore ID sets first — never let a thin server list erase local Sparks.
        let diskIDs = Set(UserDefaults.standard.stringArray(forKey: localSavedPostIDsKey) ?? [])
        savedPostIDs.formUnion(diskIDs)
        let diskReelIDs = loadReelPresentationSavedIDs()
        reelPresentationSavedIDs.formUnion(diskReelIDs)

        let previousLocal = savedPosts
        let cachedLocal = ContentCache.shared.posts(for: .savedPosts) ?? []
        if savedPosts.isEmpty, !cachedLocal.isEmpty {
            savedPosts = cachedLocal
            savedPostIDs.formUnion(cachedLocal.map(\.id))
        }

        let knownIDs = savedPostIDs
        let loaded = await PostsService.shared.loadBookmarkedPosts(localIDs: knownIDs, limit: 100)

        // Preserve every previously known save — server lists omit seed/catalog Sparks.
        let keepRows = previousLocal + cachedLocal + savedPosts
        var merged = Self.mergeSavedLists(
            serverOrResolved: loaded,
            localKeep: keepRows,
            savedIDs: knownIDs.union(Set(loaded.map(\.id))).union(Set(keepRows.map(\.id)))
        )

        // Rows we still "own" by ID but failed to re-hydrate — keep last known copy.
        let mergedIDs = Set(merged.map(\.id))
        for post in keepRows where knownIDs.contains(post.id) && !mergedIDs.contains(post.id) {
            merged.append(post.withSavedByMe(true))
        }

        var fixed: [CountryPost] = []
        for post in merged {
            let asSpark = reelPresentationSavedIDs.contains(post.id) || Self.belongsInSavedSparks(post)
            if asSpark {
                fixed.append(post.withSavedByMe(true))
                reelPresentationSavedIDs.insert(post.id)
            } else {
                fixed.append(await Self.preparePostForSave(post, asSpark: false).withSavedByMe(true))
            }
        }
        savedPosts = fixed.sorted { $0.createdAt > $1.createdAt }

        // Re-tag Spark-shaped rows so they never land in Saved Videos.
        for post in savedPosts where Self.belongsInSavedSparks(post) {
            reelPresentationSavedIDs.insert(post.id)
        }

        // Never shrink the ID set on refresh — only unsave removes IDs.
        savedPostIDs.formUnion(Set(savedPosts.map(\.id)))
        savedPostIDs.formUnion(knownIDs)
        if !savedPosts.isEmpty {
            ContentCache.shared.setPosts(savedPosts, for: .savedPosts)
        }
        persistLocalSavedPostIDs()
        persistReelPresentationSavedIDs()
    }

    func isPostSaved(_ postID: String) -> Bool {
        savedPostIDs.contains(postID)
    }

    /// Sparks (original, feed share, or opened from Sparks player) — never Saved Videos.
    static func belongsInSavedSparks(_ post: CountryPost) -> Bool {
        if post.isStory { return false }
        if post.isReel || post.isSpark { return true }
        if post.isSparkFeedShare { return true }
        if PlayPlatformBridge.isSparkFeedCard(post) { return true }
        // Do NOT use ReelsRankingEngine here — it gates Archive off and was hiding valid saves.
        if post.isHubSeedVideo, post.hasVideo {
            let type = (post.mediaType ?? "").lowercased()
            if type == "reel" || type == "spark" { return true }
            // Short catalog clips often store as video but are Sparks in the player.
            if type == "video" || type.isEmpty {
                let media = (post.mediaURL ?? "").lowercased()
                if media.contains("spark") || media.contains("/reel") { return true }
            }
        }
        // R2 short-form pack paths even if media_type was stored as plain "video".
        if post.isR2HostedMedia, post.hasVideo, !PlayPlatformBridge.isHubCatalogContent(post) {
            let media = (post.mediaURL ?? "").lowercased()
            if media.contains("spark") || media.contains("/reels") || media.contains("\"reel\"") {
                return true
            }
        }
        if post.isArchiveSparkSource { return true }
        return false
    }

    @discardableResult
    func toggleSavePost(_ post: CountryPost, reelPresentation: Bool = false) async -> String? {
        let wasSaved = savedPostIDs.contains(post.id)
        let targetSaved = !wasSaved
        // Sparks player Keep always goes to Saved Sparks (never Saved Videos).
        let asSpark = reelPresentation || Self.belongsInSavedSparks(post)
        // Store channel identity for Hubs videos — never the re-sharer's face/name.
        // Stamp reel media_type when Keep is from Sparks player so profile filters keep it.
        var prepared = await Self.preparePostForSave(post, asSpark: asSpark)
            .withSavedByMe(targetSaved)
        if asSpark, prepared.mediaType?.lowercased() != "reel", prepared.mediaType?.lowercased() != "spark" {
            prepared = prepared.withMediaTypeForSave("reel")
        }
        // Optimistic UI — always keep the rich local post (server rows often strip spark markers).
        applySavedState(for: prepared, saved: targetSaved, asSpark: asSpark)
        persistLocalSavedPostIDs()
        persistReelPresentationSavedIDs()
        if !savedPosts.isEmpty {
            ContentCache.shared.setPosts(savedPosts, for: .savedPosts)
        } else if !targetSaved {
            ContentCache.shared.invalidate(.savedPosts)
        }
        do {
            let updated = try await PostsService.shared.toggleBookmark(for: post, saved: targetSaved)
            // Always prefer rich local Spark (media + reel typing) over server shell.
            let stored = Self.preferredSavedPost(local: prepared, server: updated, asSpark: asSpark)
            let fixed = await Self.preparePostForSave(stored, asSpark: asSpark)
                .withSavedByMe(targetSaved)
            applySavedState(for: fixed, saved: targetSaved, asSpark: asSpark)
            persistLocalSavedPostIDs()
            if !savedPosts.isEmpty {
                ContentCache.shared.setPosts(savedPosts, for: .savedPosts)
            }
            return nil
        } catch {
            // Sparks (player or catalog) always succeed on-device — never roll back Keep.
            if asSpark || PostsService.mustBookmarkLocally(post) {
                applySavedState(for: prepared, saved: targetSaved, asSpark: asSpark)
                persistLocalSavedPostIDs()
                if !savedPosts.isEmpty {
                    ContentCache.shared.setPosts(savedPosts, for: .savedPosts)
                }
                return nil
            }
            applySavedState(for: post, saved: wasSaved, asSpark: asSpark)
            persistLocalSavedPostIDs()
            return error.localizedDescription
        }
    }

    /// For long-form Hubs saves: rewrite author to the **channel**, keep bookmark id.
    private static func preparePostForSave(_ post: CountryPost, asSpark: Bool) async -> CountryPost {
        if asSpark { return post }
        let needsChannel = PlayPlatformBridge.isHubOriginShare(post)
            || PlayPlatformBridge.isHubCatalogContent(post)
            || PlayPlatformBridge.isArchiveCatalogMedia(post)
            || HubOriginShareMarker.isMarked(post.body)
            || PlayPlatformBridge.isFeedOnlyShare(post)
        guard needsChannel else { return post }
        let channel = await PlayPlatformBridge.resolveHubWatchPresentation(for: post)
        // If resolve only returned the same share row with the sharer as author, still apply origin stamp.
        if let origin = HubOriginShareMarker.originPresentation(from: post) {
            return PlayPlatformBridge.withChannelIdentity(post, from: origin)
        }
        if channel.authorID != post.authorID || channel.authorID.hasPrefix("hub_") {
            return PlayPlatformBridge.withChannelIdentity(post, from: channel)
        }
        if PlayPlatformBridge.isArchiveCatalogMedia(post) {
            let archive = CountryPost(
                id: post.id,
                title: post.title,
                body: post.body,
                mediaType: post.mediaType,
                mediaURL: post.mediaURL,
                thumbURL: post.thumbURL,
                mediaCaption: post.mediaCaption,
                sharedPostID: post.sharedPostID,
                sharedPost: post.sharedPost,
                visibility: post.visibility,
                likeCount: post.likeCount,
                commentCount: post.commentCount,
                viewCount: post.viewCount,
                likedByMe: post.likedByMe,
                savedByMe: post.savedByMe,
                createdAt: post.createdAt,
                updatedAt: post.updatedAt,
                authorID: HubVideoSeedService.archiveChannelAuthorID,
                countryName: post.countryName,
                countryCode: post.countryCode,
                cityName: post.cityName,
                author: PostAuthor(
                    userID: HubVideoSeedService.archiveChannelAuthorID,
                    displayName: HubVideoSeedService.archiveChannelDisplayName,
                    username: HubVideoSeedService.archiveChannelUsername,
                    avatarURL: nil,
                    countryName: nil,
                    countryCode: nil,
                    lastReadAt: nil
                ),
                linkURL: post.linkURL,
                linkTitle: post.linkTitle,
                externalRefType: post.externalRefType,
                externalRefID: post.externalRefID
            )
            return archive
        }
        return post
    }

    private func applySavedState(for post: CountryPost, saved: Bool, asSpark: Bool) {
        if saved {
            savedPostIDs.insert(post.id)
            savedPosts.removeAll { $0.id == post.id }
            savedPosts.insert(post, at: 0)
            if asSpark || Self.belongsInSavedSparks(post) {
                reelPresentationSavedIDs.insert(post.id)
                persistReelPresentationSavedIDs()
            }
        } else {
            savedPostIDs.remove(post.id)
            savedPosts.removeAll { $0.id == post.id }
            reelPresentationSavedIDs.remove(post.id)
            persistReelPresentationSavedIDs()
        }
    }

    /// Prefer the on-device Spark metadata when the server bookmark row is thin / mis-typed.
    private static func preferredSavedPost(local: CountryPost, server: CountryPost, asSpark: Bool) -> CountryPost {
        let serverHasPlayable = server.playableVideoURL != nil
            || !(server.mediaURL ?? "").isEmpty
        let localHasPlayable = local.playableVideoURL != nil
            || !(local.mediaURL ?? "").isEmpty

        // Server row missing media — keep the rich local Spark.
        if !serverHasPlayable, localHasPlayable {
            return local
        }
        // Local is a Spark, server lost reel/spark typing → keep local (Saved Sparks bucket).
        if (asSpark || belongsInSavedSparks(local)), !belongsInSavedSparks(server) {
            return local
        }
        return server
    }

    /// Server list + local-only bookmarks (seed Sparks, offline keeps).
    private static func mergeSavedLists(
        serverOrResolved: [CountryPost],
        localKeep: [CountryPost],
        savedIDs: Set<String>
    ) -> [CountryPost] {
        var byID: [String: CountryPost] = [:]
        for post in serverOrResolved {
            byID[post.id] = post.withSavedByMe(true)
        }
        for post in localKeep where savedIDs.contains(post.id) {
            if let existing = byID[post.id] {
                byID[post.id] = preferredSavedPost(local: post, server: existing, asSpark: belongsInSavedSparks(post))
                    .withSavedByMe(true)
            } else {
                byID[post.id] = post.withSavedByMe(true)
            }
        }
        return byID.values.sorted { $0.createdAt > $1.createdAt }
    }

    private func loadLocalSavedPosts(resolvePosts: Bool = false) async {
        let ids = Set(UserDefaults.standard.stringArray(forKey: localSavedPostIDsKey) ?? [])
        guard !ids.isEmpty else { return }

        savedPostIDs = ids
        if let cached = ContentCache.shared.posts(for: .savedPosts), !cached.isEmpty {
            savedPosts = cached.filter { ids.contains($0.id) }
            if !savedPosts.isEmpty { return }
        }
        guard resolvePosts else { return }
        savedPosts = await PostsService.shared.loadBookmarkedPosts(localIDs: ids, limit: 100)
        ContentCache.shared.setPosts(savedPosts, for: .savedPosts)
    }

    private func persistLocalSavedPostIDs() {
        UserDefaults.standard.set(Array(savedPostIDs), forKey: localSavedPostIDsKey)
    }

    var savedJournalPosts: [CountryPost] {
        savedPosts.filter { !$0.hasVideo }
    }

    /// Long-form / feed videos only — **never** Sparks.
    var savedVideoPosts: [CountryPost] {
        savedPosts.filter { post in
            guard post.hasVideo else { return false }
            if reelPresentationSavedIDs.contains(post.id) { return false }
            if Self.belongsInSavedSparks(post) { return false }
            return true
        }
    }

    /// Saved Sparks only (player + feed spark cards).
    var savedReelPosts: [CountryPost] {
        savedPosts.filter { post in
            // Explicit Keep from Sparks player always belongs here.
            if reelPresentationSavedIDs.contains(post.id) {
                return post.playableVideoURL != nil
                    || !(post.mediaURL ?? "").isEmpty
                    || post.hasVideo
            }
            guard post.hasVideo || post.playableVideoURL != nil else { return false }
            return Self.belongsInSavedSparks(post)
        }
    }

    private func loadReelPresentationSavedIDs() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: reelSavedDefaultsKey) ?? [])
    }

    private func persistReelPresentationSavedIDs() {
        UserDefaults.standard.set(Array(reelPresentationSavedIDs), forKey: reelSavedDefaultsKey)
    }

    func refreshNotifications() async {
        notificationsLoading = true
        defer { notificationsLoading = false }
        async let listTask = notificationsService.list(limit: 80)
        async let notifCountTask = notificationsService.unreadCount()
        async let messagesCountTask = MessagesService.shared.messagesUnreadCount()

        let all = await listTask
        notifications = all.filter { !$0.isMessageType }
        if let notifCount = await notifCountTask {
            notificationsUnreadCount = notifCount
        }
        if let messagesCount = await messagesCountTask {
            messagesUnreadCount = messagesCount
        }
    }

    func refreshUnreadCounts() async {
        async let notificationsCount = notificationsService.unreadCount()
        async let messagesCount = MessagesService.shared.messagesUnreadCount()
        if let notificationsCount = await notificationsCount {
            notificationsUnreadCount = notificationsCount
        }
        if let messagesCount = await messagesCount {
            messagesUnreadCount = messagesCount
        }
    }

    func loadFloatingPosts() async {
        floatingPosts = await PostsService.shared.sampleGlobalPosts(limit: 10)
    }

    func onAuthenticated() async {
        isAuthenticated = true
        // Per-user watch history / resume points (never share across accounts).
        YouTubeCatalogService.shared.bindToUser(auth.currentUser?.id)
        restoreCachedProfile()
        stampLaunchGenerationIfNeeded()
        markSessionReady()
        // Defer call stack + permissions so login button returns immediately.
        Task(priority: .utility) {
            await AppPermissionsService.shared.requestEssentialPermissionsOnLaunch()
            VoIPPushService.shared.bootstrap()
            CallSessionManager.shared.bootstrap()
            await registerPushInBackgroundAsync()
        }
        startPolling()
        Task { await finishSessionWarmup() }
        // Signing in reactivates a soft-deactivated account.
        Task { await reactivateIfNeeded() }
    }

    private func registerPushInBackgroundAsync() async {
        await VoIPPushService.shared.ensureToken()
        await PushNotificationService.shared.syncWithServer(force: true)
        await PushNotificationService.shared.registerForRemoteNotificationsIfAuthorized()
        await VoIPPushService.shared.ensureToken()
        await PushNotificationService.shared.syncWithServer(force: true)
    }

    /// If the profile was deactivated, restore it on successful sign-in.
    func reactivateIfNeeded() async {
        do {
            let profile = try await profileService.meProfile()
            if profile?.isDeleted == true {
                showToast("This account was permanently deleted.", style: .error)
                logout()
                return
            }
            if profile?.isDeactivated == true {
                let result = try await profileService.reactivateAccount()
                if result.ok {
                    showToast(result.message ?? "Welcome back — account reactivated.", style: .success)
                    await refreshProfile()
                }
            }
        } catch {
            // Non-fatal: profile load may still succeed later.
        }
    }

    func deactivateAccount() async throws {
        let result = try await profileService.deactivateAccount()
        guard result.ok else {
            throw AuthError.server(result.message ?? "Could not deactivate account.")
        }
        showToast(result.message ?? "Account deactivated.", style: .info)
        logout()
    }

    func deleteAccount(confirmation: String) async throws {
        let result = try await profileService.deleteAccount(confirmation: confirmation)
        guard result.ok else {
            throw AuthError.server(result.message ?? "Could not delete account.")
        }
        showToast(result.message ?? "Account deleted.", style: .info)
        logout()
    }

    func logout() {
        stopPolling()
        Task { await PushNotificationService.shared.unregisterFromServer() }
        CallSessionManager.shared.teardown()
        CallSignalingService.shared.shutdown()
        Task { await presenceService.setOffline() }
        presenceService.stopHeartbeat()
        YouTubeCatalogService.shared.clearSessionState()
        auth.logout()
        isAuthenticated = false
        isSessionReady = true
        contentLoadGeneration = 0
        hubsFreshSessionToken = 0
        feedFreshSessionToken = 0
        didStampLaunchGeneration = false
        needsProfileSetup = false
        currentProfile = nil
        selectedCountry = nil
        selectedTab = .feed
        globePanel = nil
        navigationPath = []
        isPlayPresented = false
        pendingConversationID = nil
        clearPendingLivingVideo()
        clearPendingPlayRouting()
        stopHubPlayback()
        followingIDs = []
        followFollowerDeltas = [:]
        savedPostIDs = []
        savedPosts = []
        notifications = []
        showAppMenu = false
        toastMessage = nil
        sharePostSheet = nil
        quotedSharePostID = nil
        reelsViewerContext = nil
        storyGroups = []
        storyViewerContext = nil
    }

    func showToast(
        _ message: String,
        style: ToastBanner.ToastStyle = .success,
        durationSeconds: Double = 2.8
    ) {
        // Never surface GraphQL Yoga masked failures for engagement / missing seed rows.
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.localizedCaseInsensitiveContains("unexpected error")
            || trimmed.caseInsensitiveCompare("Unexpected error") == .orderedSame {
            return
        }
        toastMessage = message
        toastStyle = style
        let nanos = UInt64(max(1.0, durationSeconds) * 1_000_000_000)
        Task {
            try? await Task.sleep(nanoseconds: nanos)
            if toastMessage == message {
                toastMessage = nil
            }
        }
    }

    func presentShareSheet(for post: CountryPost) {
        guard !post.isStory else {
            showToast("Moments live in Globe — they aren't shared as feed posts.", style: .info)
            return
        }
        sharePostSheet = post
    }

    // MARK: - Letters (legacy destinations still linked from older UI)

    var letterComposePresented = false
    var letterFlightEvent: LetterFlightEvent?

    func presentLetterCompose() {
        letterComposePresented = true
        navigate(to: .letters)
    }

    func presentLetterFlight(_ event: LetterFlightEvent) {
        letterFlightEvent = event
    }

    func dismissLetterFlight() {
        letterFlightEvent = nil
    }

    func handleDeepLink(_ url: URL) {
        if handleInternalDeepLink(url) { return }

        guard let destination = ShareService.shared.parseDeepLink(url) else { return }
        showAppMenu = false
        globePanel = nil
        switch destination {
        case .playWatch(let id):
            Task { await openPlayVideo(id: id) }
        case .playChannel(let username):
            openPlayChannel(username: username)
        case .playChannelID(let authorID):
            openPlayChannel(authorID: authorID)
        case .people, .ads, .editProfile, .settings, .studio, .premium, .search, .letters, .letterThread:
            selectedTab = .feed
            navigationPath.removeAll()
            navigationPath.append(destination)
        case .post(let id):
            Task { await openPost(id: id) }
        case .news, .publicProfile, .publicProfileByUserID, .reels, .countryFeed:
            selectedTab = .feed
            navigationPath.removeAll()
            navigationPath.append(destination)
        case .conversation(let id):
            openConversation(id: id)
        }
    }

    func handlePushNavigation(type: String, conversationID: String?, postID: String?, username: String?) {
        // Cold start / still booting → queue and apply once the main UI is up.
        guard isAuthenticated, isSessionReady else {
            pendingPushRoute = PendingPushRoute(
                type: type,
                conversationID: conversationID,
                postID: postID,
                username: username
            )
            return
        }
        applyPushNavigation(
            type: type,
            conversationID: conversationID,
            postID: postID,
            username: username
        )
    }

    func flushPendingPushRoute() {
        guard let pending = pendingPushRoute else { return }
        guard isAuthenticated, isSessionReady else { return }
        pendingPushRoute = nil
        applyPushNavigation(
            type: pending.type,
            conversationID: pending.conversationID,
            postID: pending.postID,
            username: pending.username
        )
    }

    private func applyPushNavigation(
        type: String,
        conversationID: String?,
        postID: String?,
        username: String?
    ) {
        showAppMenu = false
        globePanel = nil
        reelsViewerContext = nil
        isPlayPresented = false
        let normalized = type.lowercased()

        if normalized == "message", let conversationID, !conversationID.isEmpty {
            openConversation(id: conversationID)
            return
        }

        if normalized == "call" || normalized == "incoming_call" {
            selectedTab = .messages
            navigationPath.removeAll()
            if CallSessionManager.shared.isIncoming {
                CallSessionManager.shared.presentInAppIncomingUI()
            }
            return
        }

        if normalized == "follow" {
            selectedTab = .feed
            navigationPath.removeAll()
            if let username, !username.isEmpty {
                openPublicProfile(username: username, userID: username)
            }
            return
        }

        // Like / comment / reply / comment_like → open the post immediately.
        if let postID, !postID.isEmpty {
            openNotificationPost(
                id: postID,
                preferComments: Self.notificationTypeOpensComments(normalized)
            )
            return
        }

        // No post id in the push — still surface the in-app list so the user isn't stranded.
        globePanel = .notifications
        Task { await refreshNotifications() }
    }

    private static func notificationTypeOpensComments(_ type: String) -> Bool {
        switch type {
        case "comment", "comment_like", "comment_reply", "reply":
            return true
        default:
            return false
        }
    }

    func selectCountry(_ country: Country) {
        selectedCountry = country
        countryTab = .posts
        Task {
            await refreshCountryStats(for: country)
            presenceService.startHeartbeat(viewingISO: country.iso)
        }
    }

    func clearCountry() {
        selectedCountry = nil
        countryStats = nil
        countryTab = .posts
        startPresence()
    }

    func resolveHomeCountry() async -> Country? {
        guard let code = currentProfile?.countryCode?.uppercased(), !code.isEmpty else { return nil }
        let countries = (try? await profileService.countries()) ?? []
        if let match = countries.first(where: { $0.iso.uppercased() == code }) {
            return match
        }
        let name = currentProfile?.countryName ?? code
        return Country(id: code, name: name, iso: code, continent: nil, centerLat: nil, centerLng: nil)
    }

    var homeCountryISO: String? {
        let code = currentProfile?.countryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return code?.isEmpty == false ? code : nil
    }

    func canPostToCountry(_ country: Country) -> Bool {
        guard let home = homeCountryISO else { return false }
        return home == country.iso.uppercased()
    }

    func navigateToHomeCountryFeed(openComposer: Bool = false) async {
        guard let home = await resolveHomeCountry() else {
            showToast("Set your home country in profile before posting.", style: .error)
            return
        }
        globePanel = nil
        showAppMenu = false
        navigationPath.removeAll()
        selectCountry(home)
        navigate(to: .countryFeed(home))
        if openComposer {
            openComposerOnCountryFeed = true
        }
    }

    func navigate(to destination: AppDestination) {
        // Country feeds are disabled — everything lives on the main feed.
        if case .countryFeed = destination {
            selectedTab = .feed
            navigationPath.removeAll()
            selectedCountry = nil
            return
        }
        navigationPath.append(destination)
    }

    /// Open a chat **instantly**. Optional `seed` avoids any network wait / "Opening chat…".
    /// Hubs mini player keeps running (only collapses expanded → mini).
    /// - Parameter masqueradeChrome: Masquerade Inbox opens — handle-only bubbles, avatar only for @matterya.
    func openConversation(id: String, seed: Conversation? = nil, masqueradeChrome: Bool = false) {
        pendingConversationID = nil
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        masqueradeChatChrome = masqueradeChrome

        // Seed cache so ConversationRouteView paints on the same frame (no spinner).
        if let seed {
            MessagesService.shared.storeConversation(seed)
        }

        // Never leave Sparks fullscreen / audio under Chat.
        // resumeHubs: false — ActiveConversationFocus is not set yet on this call, so the
        // default close path used to post resume-interrupt and re-wake Spark AVPlayers
        // into the new chat ("Sparks play on entering chat" + audio leak).
        if reelsViewerContext != nil {
            closeReelsViewer(resumeHubs: false)
        } else {
            MediaPlaybackCoordinator.shared.silenceSparksDismissPreservingHubsMini()
            SparkWarmPool.shared.hardSilenceAllBuffered()
        }

        // Keep Hubs audio going as mini while chatting (dock under composer).
        // Morph-first minimize — never snap expanded=false (white mini hole).
        if hubPlaybackPost != nil {
            hubPlaybackPlaying = true
            hubPlaybackReturnConversationID = trimmed
            if hubPlaybackExpanded {
                minimizeHubPlayback(returnToChat: false)
            }
        }

        // Already on this chat — don't rebuild the stack (feels like "closing everything").
        if case .conversation(let openID) = navigationPath.last, openID == trimmed {
            selectedTab = .messages
            return
        }

        selectedTab = .messages
        // Drop other conversation pushes only — keep settings/profile under the stack when possible.
        navigationPath.removeAll { destination in
            if case .conversation = destination { return true }
            return false
        }
        navigationPath.append(.conversation(trimmed))

        // Warm text-only if memory/disk miss — ConversationView also loads; skip duplicate clear.
        Task(priority: .userInitiated) {
            if MessagesService.shared.cachedMessages(for: trimmed) == nil {
                _ = try? await MessagesService.shared.listMessages(
                    conversationID: trimmed,
                    limit: 40,
                    hydrateMedia: false
                )
            }
        }
    }

    /// Removes Notification Center banners and marks server message notifications read for a chat.
    func clearNotifications(forConversation conversationID: String) async {
        let trimmed = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Single-flight — openConversation + RouteView used to stack 2–3 clears per open.
        if MessagesService.shared.beginNotificationClear(for: trimmed) == false { return }
        defer { MessagesService.shared.endNotificationClear(for: trimmed) }

        await PushNotificationService.shared.clearDeliveredNotifications(forConversation: trimmed)

        // listMessages (no `before`) updates conversation_members.last_read_at for this
        // thread only — must run before refreshUnreadCounts or the badge sticks.
        // Retry: a swallowed list failure left Messages tab badge sticky even when mark-read OK.
        var listed = false
        for attempt in 0..<2 {
            do {
                _ = try await MessagesService.shared.listMessages(
                    conversationID: trimmed,
                    limit: 40,
                    hydrateMedia: false
                )
                listed = true
                break
            } catch {
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
            }
        }

        // Thread-scoped notification rows only — never wipe other conversations.
        var marked = false
        for attempt in 0..<2 {
            do {
                try await notificationsService.markConversationNotificationsRead(conversationID: trimmed)
                marked = true
                break
            } catch {
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
            }
        }

        let before = messagesUnreadCount
        await refreshUnreadCounts()
        // listMessages advanced last_read_at but unread query can race — retry once if unchanged.
        if listed, before > 0, messagesUnreadCount == before {
            try? await Task.sleep(nanoseconds: 400_000_000)
            await refreshUnreadCounts()
        }
        await syncAppIconBadge()
    }

    /// Keep the home-screen badge in sync after clearing chat notifications.
    func syncAppIconBadge() async {
        let total = messagesUnreadCount + effectiveNotificationsUnreadCount + masqueradeUnreadCount
        if #available(iOS 16.0, *) {
            try? await UNUserNotificationCenter.current().setBadgeCount(total)
        } else {
            UIApplication.shared.applicationIconBadgeNumber = total
        }
    }

    func applyMasqueradeUnreadCount(_ count: Int) {
        let next = max(0, count)
        guard masqueradeUnreadCount != next else { return }
        masqueradeUnreadCount = next
        Task { await syncAppIconBadge() }
    }

    func closeConversation(id: String) {
        navigationPath.removeAll { destination in
            if case .conversation(let conversationID) = destination {
                return conversationID == id
            }
            return false
        }
    }

    func openDirectMessage(with userID: String) async {
        globePanel = nil
        showAppMenu = false
        do {
            let conversation = try await MessagesService.shared.startConversation(targetID: userID)
            openConversation(id: conversation.id, seed: conversation)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    func openPublicProfile(username: String?, userID: String) {
        // Close Sparks / Moments / expanded Hubs so the profile is visible now —
        // not stuck behind a full-screen player or comments sheet.
        if reelsViewerContext != nil {
            MediaPlaybackCoordinator.shared.stopAllPlayback()
            reelsViewerContext = nil
        }
        if storyViewerContext != nil {
            storyViewerContext = nil
        }
        if hubPlaybackExpanded {
            minimizeHubPlayback(returnToChat: false)
        }
        globePanel = nil
        showAppMenu = false
        sharePostSheet = nil
        selectedTab = .feed
        navigationPath.removeAll()
        let trimmedUsername = username?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^@+", with: "", options: .regularExpression)
        let trimmedID = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        EngagementTracker.shared.profileOpened(userID: trimmedID, username: trimmedUsername)
        // Prefer stable userID for postsByAuthor — username resolution can lag or miss,
        // which left public profiles empty on cold Mac sessions while phone cache hid it.
        if !trimmedID.isEmpty {
            navigate(to: .publicProfileByUserID(trimmedID))
        } else if let trimmedUsername, !trimmedUsername.isEmpty {
            navigate(to: .publicProfile(username: trimmedUsername))
        }
    }

    func presentPlaySurface() {
        // Never use a full-screen cover that steals the tab bar — Hubs is a real tab.
        openPlay(tab: .home)
    }

    func dismissPlay() {
        isPlayPresented = false
        clearPendingLivingVideo()
        clearPendingPlayRouting()
    }

    /// Start / switch the single global hubs player.
    /// - Parameter expanded: full Hubs watch (player + comments). Elsewhere use mini.
    func startHubPlayback(_ post: CountryPost, expanded: Bool = true) {
        // Instant: paint + play with the post we already have (no await before first frame).
        let quick = PlayPlatformBridge.hubWatchPresentation(for: post)
        applyHubPlayback(quick, expanded: expanded)
        // Background: upgrade to full catalog identity if needed (sharer → channel).
        Task { @MainActor in
            let resolved = await PlayPlatformBridge.resolveHubWatchPresentation(for: post)
            guard hubPlaybackPost?.id == quick.id || hubPlaybackPost?.id == post.id else { return }
            if resolved.authorID != hubPlaybackPost?.authorID
                || resolved.playableVideoURL != nil && hubPlaybackPost?.playableVideoURL == nil {
                applyHubPlayback(resolved, expanded: hubPlaybackExpanded)
            }
        }
    }

    @MainActor
    private func applyHubPlayback(_ watchPost: CountryPost, expanded: Bool) {
        showAppMenu = false
        globePanel = nil
        reelsViewerContext = nil
        isPlayPresented = false
        clearPendingLivingVideo()

        // Feed card → hubs: sync-export live buffer mid-clip, then claim in the same runloop.
        let presentation = PlayPlatformBridge.hubWatchPresentation(for: watchPost)
        let handoffIDs = [watchPost.id, presentation.id]
        // Ask any live surface to export. Preview players at t≈0 park normally (not
        // "continuing"), so Continue watching can still seek to the saved playhead.
        PerformanceTelemetry.mark("hubs_feed_handoff_start")
        NotificationCenter.default.post(
            name: .matteryaExportPlaybackForHandoff,
            object: nil,
            userInfo: ["postIDs": Array(Set(handoffIDs))]
        )
        // Only mark continue when a mid-clip buffer actually exists for these ids.
        let hasMidClip = handoffIDs.contains { id in
            if SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: id) { return true }
            if let parked = SparkWarmPool.shared.parkedPlayer(for: id) {
                let t = parked.currentTime().seconds
                return t.isFinite && t > 0.45
            }
            return false
        }
        if hasMidClip {
            markContinuePlayback(for: handoffIDs)
        }
        if presentation.id != watchPost.id {
            SparkWarmPool.shared.rekey(from: watchPost.id, to: presentation.id)
            syncPlaybackPosition(from: watchPost.id, to: presentation.id)
        }
        for id in handoffIDs where id != presentation.id {
            SparkWarmPool.shared.rekey(from: id, to: presentation.id)
            syncPlaybackPosition(from: id, to: presentation.id)
        }

        // Intent first — GlobalHubPlaybackLayer mounts with isActive true (no silent first frame).
        hubPlaybackPlaying = true
        hubPlaybackMuted = false

        if expanded {
            // Warm pre-roll serve + media BEFORE the overlay mounts — cold GraphQL was the ad lag.
            AdsService.shared.prefetchServe(
                placement: "video",
                countryCode: watchPost.countryCode ?? currentProfile?.countryCode
            )
            rememberHubPlaybackChatReturnIfNeeded()
            navigationPath.removeAll()
            selectedTab = .hubs
            hubPlaybackExpanded = true
        } else {
            hubPlaybackExpanded = false
        }

        // Furthest saved playhead across share/origin ids — Continue watching source of truth.
        let resumeIDs = Array(Set([
            watchPost.id,
            presentation.id,
            watchPost.sharedPostID,
            presentation.sharedPostID,
        ].compactMap { $0 }.filter { !$0.isEmpty }))
        let storedResume = resumeIDs
            .map { YouTubeCatalogService.shared.playbackPosition(for: $0) }
            .max() ?? 0
        // Stamp every related id so the player surface (keyed by whichever id mounts) finds it.
        if storedResume >= 0.5 {
            for id in resumeIDs {
                YouTubeCatalogService.shared.notePlaybackPosition(storedResume, for: id, duration: nil)
            }
            hubPlaybackForcedResumeSeconds = storedResume
        } else {
            hubPlaybackForcedResumeSeconds = 0
        }

        let switchingVideo = hubPlaybackPost?.id != watchPost.id
        if switchingVideo {
            // Soft page silence only — never pauseAll/silenceAllBuffered (wipes feed handoff).
            MediaPlaybackCoordinator.shared.silenceForSparkPageChange()
            hubPlaybackVideoAspect = 16.0 / 9.0
            hubPlaybackPost = watchPost
        } else if hubPlaybackPost?.playableVideoURL == nil, watchPost.playableVideoURL != nil {
            hubPlaybackPost = watchPost
        } else if hubPlaybackPost?.authorID != watchPost.authorID {
            // Upgrade sharer identity → catalog channel without remounting player.
            hubPlaybackPost = watchPost
        } else if hubPlaybackPost == nil {
            hubPlaybackPost = watchPost
        }

        // Same clip already mounted (mini → Continue watching): seek now.
        // Fresh / switched mounts also get hubPlaybackForcedResumeSeconds → startTime + onReady seek.
        if storedResume > 1 {
            let live = MediaPlaybackCoordinator.shared.continuousHubPlayer?.currentTime().seconds ?? 0
            if !(live.isFinite && live + 1.5 >= storedResume) {
                MediaPlaybackCoordinator.shared.continuousHubPlayer?.seek(
                    to: CMTime(seconds: storedResume, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                )
            }
        }

        // Continuous Hubs player (mini or full) owns audio — kill feed/profile autoplay.
        FeedVideoFocus.shared.resetAll()
        YouTubeCatalogService.shared.recordWatch(watchPost.id)
        NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
        // Defer neighbor warm / thumb prefetch — never block the continuing claim paint.
        Task(priority: .utility) { @MainActor in
            if let url = watchPost.playableVideoURL, ArchiveVideoPlayback.isArchiveURL(url) {
                ArchiveVideoPlayback.warmResolve(url)
            }
            self.warmHubsPlaybackWindow(around: presentation)
            ImageCache.shared.prefetchPostThumbnails([watchPost], maxPixelSize: 720)
        }
    }

    /// Focus + 1-ahead warm for Hubs continuous (slug For you shelf + session catalog).
    func warmHubsPlaybackWindow(around post: CountryPost) {
        let presentation = PlayPlatformBridge.hubWatchPresentation(for: post)
        func hubsWarmVideos(_ posts: [CountryPost]) -> [CountryPost] {
            posts.filter { candidate in
                guard candidate.playableVideoURL != nil || candidate.hasVideo else { return false }
                // Prefer long-form hubs queue; still allow sparks that open from hubs strip.
                return !candidate.isStory
            }
        }
        let forYou = hubsWarmVideos(SlugShelfStore.shared.cachedPosts(for: SlugShelfStore.forYouKey))
        let session = hubsWarmVideos(PostsService.shared.hubsSessionCatalog)
        var source = !forYou.isEmpty ? forYou : session
        if source.isEmpty {
            source = [presentation]
            if post.id != presentation.id { source.append(post) }
        }
        // Ensure the playing id is in the queue even if it came from feed share / chat.
        if !source.contains(where: { $0.id == presentation.id }) {
            source.insert(presentation, at: 0)
        }
        let index = source.firstIndex(where: {
            $0.id == presentation.id || $0.id == post.id || $0.sharedPostID == post.id
        }) ?? 0
        SparkWarmPool.shared.prepareHubsWindow(posts: source, around: index)
        let hi = min(source.count, index + SparkWarmPool.MediaBudget.playerAheadHubs + 1)
        let warmIDs = Array(source[index..<hi].map(\.id))
        if !warmIDs.isEmpty {
            Task(priority: .utility) {
                await RecommendationClient.warmPlaybackURLs(warmIDs)
            }
        }
    }

    /// Collapse to mini — **playback keeps running** (same continuous AVPlayer, only layout changes).
    /// Morph-first: clear watch chrome instantly, let `GlobalHubPlaybackLayer` shrink the film
    /// into the mini strip, then flip `hubPlaybackExpanded` so canvas/paper never flashes
    /// behind the shrinking video.
    func minimizeHubPlayback(returnToChat: Bool = true, animated: Bool = true) {
        guard hubPlaybackPost != nil else { return }
        // Already mini — tab hops must be a no-op (re-running finishMinimize was the lag storm).
        if !hubPlaybackExpanded, !hubPlaybackLandscapeFullscreen {
            if hubPlaybackPlaying != true {
                hubPlaybackPlaying = true
            }
            if returnToChat, let conversationID = hubPlaybackReturnConversationID {
                selectedTab = .messages
                navigationPath = [.conversation(conversationID)]
            }
            return
        }
        // Landscape FS → portrait before shrinking to mini.
        if hubPlaybackLandscapeFullscreen {
            exitHubLandscapeFullscreen()
        }
        // Never stop/pause mini — GlobalHubPlaybackLayer only resizes the stage.
        if !hubPlaybackPlaying {
            hubPlaybackPlaying = true
        }

        // Only bump pull if needed — avoid a redundant AppState write when the finger
        // already drove progress (each write was re-entering the Hubs tree mid-morph).
        var clearChrome = Transaction()
        clearChrome.disablesAnimations = true
        withTransaction(clearChrome) {
            if hubPlaybackPullProgress < 0.99 {
                hubPlaybackPullProgress = 1
            }
            hubFullscreenPullProgress = 0
        }

        // Tab leave uses animated:false — snap mini without morph Task (feather leave).
        if animated, hubPlaybackExpanded {
            hubMinimizeReturnToChat = returnToChat
            hubMinimizeMorphToken &+= 1
            return
        }

        finishMinimizeHubPlayback(returnToChat: returnToChat)
    }

    /// Live 0…1 pull while dragging the continuous film toward mini (finger 1:1, no animation).
    func setHubPlaybackPullProgress(_ progress: CGFloat) {
        let p = min(1, max(0, progress))
        if abs(p - hubPlaybackPullProgress) > 0.008 {
            hubPlaybackPullProgress = p
        }
    }

    /// Called by `GlobalHubPlaybackLayer` after the film has landed in the mini strip.
    func finishMinimizeHubPlayback(returnToChat: Bool) {
        guard hubPlaybackPost != nil else { return }
        if !hubPlaybackPlaying {
            hubPlaybackPlaying = true
        }
        hubWatchScrollCollapse = 0
        hubPlaybackPullProgress = 1
        // Never leave immersive FS pull stuck — that hid mini chrome (play/mute/close).
        hubFullscreenPullProgress = 0
        // Layer already at mini frame — flip with zero animation to avoid a second jump.
        if hubPlaybackExpanded {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                hubPlaybackExpanded = false
            }
        }
        // Reassert only if AV actually paused — never storm a healthy continuous player
        // on the morph-land frame (that hitch felt like a mid-screen stop).
        let continuousRate = MediaPlaybackCoordinator.shared.continuousHubPlayer?.rate ?? 0
        if continuousRate < 0.05 {
            MediaPlaybackCoordinator.shared.reassertContinuousHubsAudio(
                userMuted: hubPlaybackMuted,
                rate: hubPlaybackRate
            )
        }

        let shouldReturn = returnToChat
        let conversationID = hubPlaybackReturnConversationID
        Task { @MainActor in
            // YouTube: chrome/nav after film lands — keep this under one frame budget.
            try? await Task.sleep(nanoseconds: 40_000_000)
            if !hubPlaybackExpanded {
                hubPlaybackPullProgress = 0
            }
            // Soft-clear feed focus without pausing continuous hubs.
            FeedVideoFocus.shared.clearElectionOnly()
            syncHubPlaybackChatReturnWithPath()
            if shouldReturn, let conversationID {
                guard hubPlaybackPost != nil, !hubPlaybackExpanded else { return }
                selectedTab = .messages
                navigationPath = [.conversation(conversationID)]
            }
        }
    }

    /// Leaving Hubs always collapses to the mini player (keep watching elsewhere).
    /// Tab switches do not force a chat return — only explicit minimize does.
    func ensureHubPlaybackMinimizedIfNeeded() {
        guard hubPlaybackPost != nil, selectedTab != .hubs else { return }
        minimizeHubPlayback(returnToChat: false)
    }

    /// Tap miniplayer (from chat dock or floating bar) → full Hubs watch with comments.
    /// Same continuous player — expand only grows the stage; audio/video never restart.
    /// YouTube: animate the film frame out (ease-out), never remount AV.
    func expandHubPlayback() {
        guard hubPlaybackPost != nil else { return }
        // Prefetch so skippable pre-roll can start from cache (no GraphQL wait).
        AdsService.shared.prefetchServe(
            placement: "video",
            countryCode: hubPlaybackPost?.countryCode
        )
        rememberHubPlaybackChatReturnIfNeeded()
        hubPlaybackPlaying = true
        // Clear pull so watch chrome is fully visible during expand (no canvas flash).
        var clearPull = Transaction()
        clearPull.disablesAnimations = true
        withTransaction(clearPull) {
            hubPlaybackPullProgress = 0
            hubFullscreenPullProgress = 0
        }
        // Grow film first (ytExpand). Tab/nav after so the morph isn't fighting a tree rebuild.
        if !hubPlaybackExpanded {
            withAnimation(MatteryaMotion.ytExpand) {
                hubPlaybackExpanded = true
            }
            hubExpandToken &+= 1
        }
        if selectedTab != .hubs {
            selectedTab = .hubs
        }
        if !navigationPath.isEmpty {
            navigationPath.removeAll()
        }
        NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
    }

    /// YouTube: drag down on the meta strip / FS button → landscape fullscreen on the
    /// **same** continuous player (no second AVPlayer / fullScreenCover remount).
    func requestHubFullscreen() {
        guard hubPlaybackPost != nil else { return }
        // Ensure expanded watch first (feed handoff may call FS before expand settles).
        if !hubPlaybackExpanded {
            expandHubPlayback()
        }
        hubFullscreenPullProgress = 0
        guard !hubPlaybackLandscapeFullscreen else {
            hubPlaybackFullscreenToken &+= 1
            return
        }
        hubPlaybackLandscapeFullscreen = true
        hubPlaybackFullscreenToken &+= 1
        AppOrientation.lock(.landscape, prefer: .landscapeRight)
    }

    /// Exit landscape FS → portrait expanded watch. Same AVPlayer keeps playing.
    func exitHubLandscapeFullscreen() {
        guard hubPlaybackLandscapeFullscreen else { return }
        hubPlaybackLandscapeFullscreen = false
        hubFullscreenPullProgress = 0
        AppOrientation.lock(.portrait, prefer: .portrait)
    }

    /// Live grab progress while pulling meta toward fullscreen (0…1).
    func setHubFullscreenPullProgress(_ progress: CGFloat) {
        let p = min(1, max(0, progress))
        if abs(p - hubFullscreenPullProgress) > 0.01 {
            hubFullscreenPullProgress = p
        }
    }

    func stopHubPlayback() {
        // Persist playhead BEFORE tearing the continuous player down (Continue watching).
        if let post = hubPlaybackPost {
            let live = MediaPlaybackCoordinator.shared.continuousHubPlayer?.currentTime().seconds ?? 0
            if live.isFinite, live >= 0.5 {
                let ids = [post.id, post.sharedPostID].compactMap { $0 }
                for id in ids where !id.isEmpty {
                    YouTubeCatalogService.shared.notePlaybackPosition(live, for: id, duration: nil)
                    YouTubeCatalogService.shared.savePlaybackPosition(live, for: id, duration: nil)
                }
            }
        }
        if hubPlaybackLandscapeFullscreen {
            hubPlaybackLandscapeFullscreen = false
            AppOrientation.lock(.portrait, prefer: .portrait)
        }
        hubPlaybackPost = nil
        hubPlaybackForcedResumeSeconds = 0
        hubPlaybackExpanded = false
        hubPlaybackPlaying = false
        hubPlaybackPullProgress = 0
        hubFullscreenPullProgress = 0
        hubMinimizeMorphToken = 0
        hubPlaybackReturnConversationID = nil
        MediaPlaybackCoordinator.shared.stopAllPlayback()
        // Mini closed — feed/profile may elect autoplay again.
        FeedVideoFocus.shared.resetAll()
    }

    /// Drop a deleted post from saved / hubs session UI (feed + profile listen separately).
    func applyPostDeleted(id: String) {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        savedPosts.removeAll { $0.id == key || $0.sharedPostID == key }
        savedPostIDs.remove(key)
        reelPresentationSavedIDs.remove(key)
        if hubPlaybackPost?.id == key || hubPlaybackPost?.sharedPostID == key {
            stopHubPlayback()
        }
        if let cached = ContentCache.shared.posts(for: .savedPosts) {
            let next = cached.filter { $0.id != key && $0.sharedPostID != key }
            ContentCache.shared.setPosts(next, for: .savedPosts)
        }
    }

    /// Update stage aspect from the player’s natural size (width/height).
    func noteHubPlaybackVideoSize(_ size: CGSize) {
        guard size.width > 2, size.height > 2 else { return }
        let next = size.width / size.height
        guard next.isFinite, next > 0.3, next < 3.5 else { return }
        // Ignore tiny AR noise so layout doesn’t thrash.
        if abs(next - hubPlaybackVideoAspect) > 0.02 {
            hubPlaybackVideoAspect = next
        }
    }

    /// Conversation id currently on the nav stack (if any).
    func currentConversationIDOnPath() -> String? {
        for destination in navigationPath.reversed() {
            if case .conversation(let id) = destination { return id }
        }
        return nil
    }

    /// Remember chat only when the user is currently inside that conversation.
    private func rememberHubPlaybackChatReturnIfNeeded() {
        if let id = currentConversationIDOnPath() {
            hubPlaybackReturnConversationID = id
        }
    }

    /// If the user navigated away from the pinned chat while mini, forget return-to-chat.
    func syncHubPlaybackChatReturnWithPath() {
        guard let returnID = hubPlaybackReturnConversationID else { return }
        // While expanded on Hubs, path is cleared — keep the pin until minimize.
        if hubPlaybackExpanded { return }
        if currentConversationIDOnPath() != returnID {
            hubPlaybackReturnConversationID = nil
        }
    }

    func openLivingVideo(postID: String, tab: YouTubeMainTab? = nil, post: CountryPost? = nil) {
        // Always open real Hubs watch (player + comments). Remember chat for minimize return.
        rememberHubPlaybackChatReturnIfNeeded()
        navigationPath.removeAll()
        showAppMenu = false
        globePanel = nil
        reelsViewerContext = nil
        isPlayPresented = false
        if let tab { pendingPlayTab = tab }

        // Instant path: share/list already has media — start playing this frame.
        if let post, (post.id == postID || postID.isEmpty),
           post.hasVideo || post.playableVideoURL != nil {
            startHubPlayback(post, expanded: true)
            return
        }
        // Also accept id mismatch when post carries the real playable URL (chat share stamps).
        if let post, post.playableVideoURL != nil || post.hasVideo {
            startHubPlayback(post, expanded: true)
            return
        }

        pendingLivingVideoID = postID
        pendingLivingVideo = (post?.id == postID) ? post : nil
        selectedTab = .hubs
        hubPlaybackExpanded = true
        hubPlaybackPlaying = true
        // Silence others only — never stopAll (that delayed first Hubs frame after chat).
        MediaPlaybackCoordinator.shared.pauseAll()
    }

    func clearPendingLivingVideo() {
        pendingLivingVideoID = nil
        pendingLivingVideo = nil
    }

    func clearPendingPlayRouting() {
        pendingPlayTab = nil
        pendingPlayChannelAuthorID = nil
        pendingPlayChannelUsername = nil
    }

    func openPlay(tab: YouTubeMainTab = .home) {
        navigationPath.removeAll()
        showAppMenu = false
        globePanel = nil
        isPlayPresented = false
        pendingPlayTab = tab
        selectedTab = .hubs
    }

    func openPlayFromMenu(tab: YouTubeMainTab = .home) {
        openPlay(tab: tab)
    }

    func openPlayChannel(authorID: String, username: String? = nil) {
        navigationPath.removeAll()
        showAppMenu = false
        globePanel = nil
        isPlayPresented = false
        pendingPlayChannelAuthorID = authorID
        pendingPlayChannelUsername = username
        selectedTab = .hubs
    }

    func openPlayChannel(username: String) {
        navigationPath.removeAll()
        showAppMenu = false
        globePanel = nil
        isPlayPresented = false
        pendingPlayChannelUsername = username
        selectedTab = .hubs
    }

    func openPost(_ post: CountryPost) {
        // Sparks identity includes catalog short-form (media_type=video + ShortForm markers),
        // not only explicit reel/spark types — Search often returns those thin rows.
        if post.isReel || PlayPlatformBridge.isSparkFeedCard(post) {
            // Same handoff path as card tap — never bare openReelsViewer (skips export/warm).
            openGlobalSparksViewer(startingPost: post)
        } else if PlayPlatformBridge.isHubFeedCardVideo(post)
            || PlayPlatformBridge.isHubOriginShare(post)
            || (PlayPlatformBridge.isHubCatalogContent(post) && post.hasVideo) {
            // Shared Hubs on feed → same continuous player as Hubs tab (instant, no await).
            let quick = PlayPlatformBridge.hubWatchPresentation(for: post)
            startHubPlayback(quick, expanded: true)
            // Background: upgrade to full catalog identity (sharer → channel) without stalling first frame.
            Task { @MainActor in
                let presentation = await PlayPlatformBridge.resolveHubWatchPresentation(for: post)
                guard hubPlaybackPost?.id == quick.id
                    || hubPlaybackPost?.id == post.id
                    || hubPlaybackPost?.id == presentation.id
                else { return }
                if presentation.id != hubPlaybackPost?.id
                    || presentation.playableVideoURL != nil && hubPlaybackPost?.playableVideoURL == nil {
                    startHubPlayback(presentation, expanded: hubPlaybackExpanded)
                }
            }
        } else {
            // Plain feed videos (no channel / no hub marker) → post detail only.
            selectedTab = .feed
            navigationPath.removeAll()
            navigate(to: .post(post.id))
        }
    }

    /// Search result tap — kill orphan audio from a prior search open, resolve thin rows, then open.
    func openSearchResult(_ post: CountryPost) {
        Task { @MainActor in
            await openSearchResultAsync(post)
        }
    }

    @MainActor
    func openSearchResultAsync(_ post: CountryPost) async {
        var resolved = post
        // Thin GraphQL search rows sometimes lack a playable URL or Spark/Hub markers.
        if post.hasVideo, post.playableVideoURL == nil {
            if let full = try? await PostsService.shared.getPostByID(post.id), full.playableVideoURL != nil {
                resolved = full
            }
        } else if post.hasVideo,
                  !post.isReel,
                  !PlayPlatformBridge.isSparkFeedCard(post),
                  !PlayPlatformBridge.isHubFeedCardVideo(post),
                  !PlayPlatformBridge.isHubCatalogContent(post) {
            // Re-fetch so ShortForm / LongForm markers classify correctly.
            if let full = try? await PostsService.shared.getPostByID(post.id) {
                resolved = full
            }
        }

        // Silence after resolve so Spark vs Hubs handoff matches the row we actually open.
        preparePlaybackForSearchOpen(opening: resolved)
        PostsService.shared.seedDetailPost(resolved)
        openPost(resolved)
    }

    /// Stop leftover Sparks / feed audio before a new Search open so a failed second tap
    /// cannot leave the first clip’s sound running under the Search UI.
    @MainActor
    private func preparePlaybackForSearchOpen(opening post: CountryPost) {
        if reelsViewerContext != nil {
            closeReelsViewer()
        }
        FeedVideoFocus.shared.clearElectionOnly()
        MediaPlaybackCoordinator.shared.silenceFeedSparksAudioPreservingHubsMini()

        let opensHub = PlayPlatformBridge.isHubFeedCardVideo(post)
            || PlayPlatformBridge.isHubOriginShare(post)
            || (PlayPlatformBridge.isHubCatalogContent(post) && post.hasVideo)
        // Opening Sparks or a plain post from Search must not leave a prior Hubs mini audible.
        if !opensHub, hubPlaybackPost != nil {
            stopHubPlayback()
        }
    }

    /// Browse Search again — drop orphan Sparks / feed audio.
    /// Hubs mini stays continuous across tab hops (product policy).
    func silencePlaybackForSearchBrowse() {
        if reelsViewerContext != nil {
            closeReelsViewer()
        }
        FeedVideoFocus.shared.clearElectionOnly()
        MediaPlaybackCoordinator.shared.silenceFeedSparksAudioPreservingHubsMini()
    }

    func openPost(id: String) async {
        if let post = try? await PostsService.shared.getPostByID(id) {
            openPost(post)
        } else {
            selectedTab = .feed
            navigationPath.removeAll()
            navigate(to: .post(id))
        }
    }

    func openPlayVideo(id: String) async {
        if let post = try? await PostsService.shared.getPostByID(id) {
            openPost(post)
        } else {
            openLivingVideo(postID: id)
        }
    }

    func openPostInFeed(postID: String) {
        selectedTab = .feed
        navigationPath.removeAll()
        navigate(to: .post(postID))
    }

    func openReelsViewer(startingPost: CountryPost, seedPosts: [CountryPost] = []) {
        // Detect continue BEFORE clearing feed focus — resetAll would hard-silence the
        // mid-clip handoff buffer and force a cold Sparks open from Feed.
        let startID = startingPost.id
        let hasParked = SparkWarmPool.shared.parkedPlayer(for: startID) != nil
            || SparkWarmPool.shared.hasContinuingParked
        let continuing = shouldContinuePlayback(for: startID)
            || SparkWarmPool.shared.shouldContinueFromCurrentTime(postID: startID)
            || hasParked
        // Always clearElectionOnly — never resetAll on the open frame (silence storm hitch).
        FeedVideoFocus.shared.clearElectionOnly()
        // Fresh open mark every present (consumed on first-frame emit).
        PerformanceTelemetry.mark("sparks_open_start")
        // Soft page silence only when we have no parked buffer to claim.
        if !continuing {
            MediaPlaybackCoordinator.shared.silenceForSparkPageChange()
        }
        // Pause hubs mini only — keep the same AVPlayer + item so close resumes mid-clip.
        if hubPlaybackPost != nil {
            hubPlaybackPlaying = false
            MediaPlaybackCoordinator.shared.yieldContinuousHubsForSparks()
        }
        var seeds = seedPosts
        if seeds.isEmpty {
            // Never rank catalogs here — that blocked Feed→Sparks. Expand after paint.
            seeds = [ReelsRankingEngine.resolvePlayerStart(startingPost)]
        }
        if !seeds.contains(where: { $0.id == startingPost.id }) {
            seeds.insert(ReelsRankingEngine.resolvePlayerStart(startingPost), at: 0)
        }
        // Instant overlay (no fullScreenCover slide) — same runloop paint as hubs tab switch.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            reelsViewerContext = ReelsViewerContext(
                startingPost: startingPost,
                seedPosts: seeds,
                continueFromFeed: continuing
            )
            reelsFocusPostID = startingPost.id
        }
        FeedVideoFocus.shared.setSparksOverlayOpen(true)
    }

    /// Close Sparks overlay — mute Spark audio; park live film back into the Shared Media
    /// Engine so Feed tip + neighbors reclaim buffers (no cold white after dismiss).
    /// Never post `matteryaResumePlaybackAfterInterrupt` here — that re-woke Sparks
    /// AVPlayers into Feed (and Chat) after dismiss.
    func closeReelsViewer(resumeHubs: Bool = true) {
        guard let ctx = reelsViewerContext else { return }

        // IDs to keep warm for Feed return: focused spark (+ origin) + Home tip band.
        var keepIDs = Set<String>()
        if let focus = reelsFocusPostID, !focus.isEmpty { keepIDs.insert(focus) }
        keepIDs.insert(ctx.startingPost.id)
        if let origin = ctx.startingPost.sharedPostID, !origin.isEmpty {
            keepIDs.insert(origin)
        }
        for p in ctx.seedPosts.prefix(4) {
            keepIDs.insert(p.id)
            if let o = p.sharedPostID, !o.isEmpty { keepIDs.insert(o) }
        }
        let feedKeep = HomeFeedStore.shared.feedReturnWarmPostIDs()
        keepIDs.formUnion(feedKeep)

        // Export live Sparks players into the pool BEFORE tearing the cover down.
        let exportIDs = Array(keepIDs)
        markContinuePlayback(for: exportIDs)
        NotificationCenter.default.post(
            name: .matteryaExportPlaybackForHandoff,
            object: nil,
            userInfo: ["postIDs": exportIDs]
        )
        _ = SparkWarmPool.shared.parkLiveExportCandidates(matching: exportIDs)
        // Mark Feed tip/ahead continuing BEFORE soft-silence so silencePreservingContinue
        // does not pause the keep buffers (park alone may miss Home tip ids).
        SparkWarmPool.shared.retainForFeedReturn(keeping: keepIDs)

        // Mute/pause — keep items + continuing flags (do not hard-drain the pool).
        MediaPlaybackCoordinator.shared.silenceSparksDismissPreservingHubsMini()

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            reelsViewerContext = nil
            reelsFocusPostID = nil
        }
        FeedVideoFocus.shared.setSparksOverlayOpen(false)

        // Refill Feed tip + ahead — surface=.feed prepare keeps return buffers.
        HomeFeedStore.shared.refillMediaWindowAfterSettle()

        if resumeHubs {
            // Sparks → Feed: remount tip. Never post matteryaResumePlaybackAfterInterrupt.
            NotificationCenter.default.post(name: .feedAutoplayDidUnlock, object: nil)
            FeedVideoFocus.shared.recomputeAfterSparksReturn()

            // Hubs mini only (no global resume broadcast — that leaked Sparks audio into Feed).
            if hubPlaybackPost != nil {
                hubPlaybackPlaying = true
                MediaPlaybackCoordinator.shared.reassertContinuousHubsAudio(
                    userMuted: hubPlaybackMuted,
                    rate: hubPlaybackRate
                )
            }

            // Catch late Sparks kicks — mute leftovers only; never wipe Feed tip continue.
            let kept = keepIDs
            let silenceLeftovers = {
                SparkWarmPool.shared.silenceExcept(keeping: kept)
            }
            DispatchQueue.main.async(execute: silenceLeftovers)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: silenceLeftovers)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                silenceLeftovers()
                if self.hubPlaybackPost != nil {
                    self.hubPlaybackPlaying = true
                    MediaPlaybackCoordinator.shared.reassertContinuousHubsAudio(
                        userMuted: self.hubPlaybackMuted,
                        rate: self.hubPlaybackRate
                    )
                }
            }
        } else {
            // Sparks → Chat / non-Feed: do not remount Feed tip under Messages.
            FeedVideoFocus.shared.clearElectionOnly()
            let silenceChat = {
                SparkWarmPool.shared.hardSilenceAllBuffered()
                MediaPlaybackCoordinator.shared.silenceSparksDismissPreservingHubsMini()
            }
            silenceChat()
            DispatchQueue.main.async(execute: silenceChat)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: silenceChat)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: silenceChat)
        }
    }

    /// After Sparks full-screen closes — resume hubs mini from the paused frame (no remount / black).
    /// Does **not** broadcast `matteryaResumePlaybackAfterInterrupt` (Sparks→Feed audio leak).
    func resumeHubPlaybackAfterSparks() {
        guard hubPlaybackPost != nil else { return }
        hubPlaybackPlaying = true
        MediaPlaybackCoordinator.shared.reassertContinuousHubsAudio(userMuted: hubPlaybackMuted, rate: hubPlaybackRate)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, self.hubPlaybackPost != nil else { return }
            self.hubPlaybackPlaying = true
            MediaPlaybackCoordinator.shared.reassertContinuousHubsAudio(
                userMuted: self.hubPlaybackMuted,
                rate: self.hubPlaybackRate
            )
        }
    }

    /// Open endless Sparks from a feed card / share / chat / Hubs / strip.
    /// **One unified player** — same queue builder for every entry path.
    /// - Parameter seedPosts: Prefer strip/rail posts so open skips cold catalog/GraphQL.
    func openGlobalSparksViewer(startingPost: CountryPost, seedPosts: [CountryPost] = []) {
        // Always open the playable original (feed/chat shares resolve here).
        let start = ReelsRankingEngine.resolvePlayerStart(startingPost)
        guard start.playableVideoURL != nil else {
            Task { @MainActor in
                var resolved = start
                if let sid = SparkShareMarker.originID(from: startingPost.body)
                    ?? startingPost.sharedPostID,
                   let remote = try? await PostsService.shared.getPostByID(sid),
                   remote.playableVideoURL != nil {
                    resolved = remote
                } else if let remote = try? await PostsService.shared.getPostByID(start.id),
                          remote.playableVideoURL != nil {
                    resolved = remote
                } else if let sid = SparkShareMarker.originID(from: startingPost.body),
                          let hub = await HubVideoSeedService.shared.post(id: sid),
                          hub.playableVideoURL != nil {
                    resolved = hub
                } else if let matched = await HubVideoSeedService.shared.postMatchingMediaURL(
                    startingPost.mediaURL ?? startingPost.playableVideoURL?.absoluteString
                ), matched.playableVideoURL != nil {
                    resolved = matched
                }
                guard resolved.playableVideoURL != nil else {
                    showToast("\(MatteryaCopy.noSparksYet) — publish one to get started.", style: .info)
                    return
                }
                presentGlobalSparks(
                    starting: resolved,
                    fromFeedPost: startingPost,
                    seedPosts: seedPosts
                )
            }
            return
        }

        presentGlobalSparks(starting: start, fromFeedPost: startingPost, seedPosts: seedPosts)
    }

    /// Shared open path for feed + chat + strip: warm → solo → overlay, then expand.
    private func presentGlobalSparks(
        starting start: CountryPost,
        fromFeedPost: CountryPost? = nil,
        seedPosts: [CountryPost] = []
    ) {
        // Mark continue + sync-export live feed player into the warm pool (same runloop).
        // Ads prefetch stays AFTER overlay — GraphQL must not compete with claim/paint.
        var handoffIDs = [start.id]
        if let from = fromFeedPost { handoffIDs.append(from.id) }
        let ids = Array(Set(handoffIDs))
        markContinuePlayback(for: ids)
        PerformanceTelemetry.mark("sparks_feed_handoff_start")
        PerformanceTelemetry.mark("sparks_open_start")
        // SYNC park first — Combine onReceive for export is async and used to miss
        // the parkedPlayer lookup on this same runloop (cold open instead of handoff).
        _ = SparkWarmPool.shared.parkLiveExportCandidates(matching: ids)
        NotificationCenter.default.post(
            name: .matteryaExportPlaybackForHandoff,
            object: nil,
            userInfo: ["postIDs": ids]
        )
        if let from = fromFeedPost, from.id != start.id {
            SparkWarmPool.shared.rekey(from: from.id, to: start.id)
            syncPlaybackPosition(from: from.id, to: start.id)
        }

        // FAST PATH: strip seeds only on the tap frame — never rank catalogs here.
        let instantSeeds = Self.instantOpenSeeds(
            starting: start,
            preferred: seedPosts,
            limit: max(8, SparkWarmPool.MediaBudget.playerAheadSparks + 4)
        )

        // BEFORE overlay: tip+ahead warm. Tip handoff buffer already continuing-parked.
        Self.warmSparksOpenHandoff(seeds: instantSeeds, focusIndex: 0)
        MediaPlaybackCoordinator.shared.yieldContinuousHubsForSparks()
        // Keep the Feed tip AVPlayer playing into Sparks at the same second.
        if let parked = SparkWarmPool.shared.parkedPlayer(for: start.id)
            ?? (fromFeedPost.flatMap { SparkWarmPool.shared.parkedPlayer(for: $0.id) })
        {
            _ = MediaPlaybackCoordinator.shared.soloSparkAudio(keeping: parked, aggressive: true)
            parked.isMuted = false
            parked.volume = 1
            if parked.rate < 0.05 {
                parked.safePlayImmediately(atRate: 1.0)
            }
            print("[BunnyFilm] openHandoff id=\(start.id.prefix(8)) t=\(String(format: "%.2f", parked.currentTime().seconds)) rate=\(String(format: "%.2f", parked.rate))")
        }

        SparkDiscoveryEngine.markWatched(start)
        if let from = fromFeedPost { SparkDiscoveryEngine.markWatched(from) }

        // Paint overlay THIS runloop — buffers already warming / solo'd.
        openReelsViewer(startingPost: start, seedPosts: instantSeeds)

        // After paint: ads + view marks + expand seed queue (never on the tap frame).
        let preferred = seedPosts
        let adCountry = start.countryCode ?? currentProfile?.countryCode
        Task(priority: .userInitiated) { @MainActor in
            AdsService.shared.prefetchServe(placement: "reel", countryCode: adCountry)
            await PostsService.shared.recordView(start)
            if let from = fromFeedPost, from.id != start.id {
                await PostsService.shared.recordView(from)
            }
            let seedLimit = max(10, SparkWarmPool.MediaBudget.playerAheadSparks + 5)
            let expanded = Self.mergeSparksOpenSeeds(
                starting: start,
                preferred: preferred,
                limit: seedLimit
            )
            Self.warmSparksOpenHandoff(seeds: expanded, focusIndex: 0)
            guard expanded.count < seedLimit else { return }
            _ = await PostsService.shared.loadSparksDiscoveryCatalog(
                forceRefresh: false,
                deep: false
            )
            let richer = Self.mergeSparksOpenSeeds(
                starting: start,
                preferred: preferred,
                limit: seedLimit
            )
            if richer.count > expanded.count {
                Self.warmSparksOpenHandoff(seeds: richer, focusIndex: 0)
            }
        }
    }

    /// Tap-frame seeds — strip/rail first, then local catalog. Never open with a
    /// single clip (UICollectionView cannot swipe with 1 item).
    private static func instantOpenSeeds(
        starting start: CountryPost,
        preferred: [CountryPost],
        limit: Int
    ) -> [CountryPost] {
        let head = ReelsRankingEngine.resolvePlayerStart(start)
        var out: [CountryPost] = [head]
        var seen: Set<String> = [head.id]

        func absorb(_ posts: [CountryPost], allowViewed: Bool) {
            for post in posts {
                let resolved = ReelsRankingEngine.resolvePlayerStart(post)
                guard seen.insert(resolved.id).inserted else { continue }
                guard ReelsRankingEngine.isSparkEligible(resolved) else { continue }
                if !allowViewed, resolved.id != head.id, SparkDiscoveryEngine.isViewed(resolved) {
                    continue
                }
                // Bunny-only: skip known CDN misses so Sparks does not open onto black.
                if BunnyHotPathGate.shared.shouldHideFromFeed(resolved) { continue }
                out.append(resolved)
                if out.count >= limit { return }
            }
        }

        absorb(preferred, allowViewed: false)
        if out.count < min(limit, 8) {
            absorb(instantSparksSeedQueue(starting: start, limit: limit), allowViewed: false)
        }
        // Still thin (everything viewed) — allow viewed sparks so swipe works.
        if out.count < min(limit, 8) {
            absorb(preferred, allowViewed: true)
            absorb(instantSparksSeedQueue(starting: start, limit: limit), allowViewed: true)
        }
        // Last resort: Home Feed video cards that are spark-eligible.
        if out.count < min(limit, 6) {
            let feed = HomeFeedStore.shared.displayedPosts
            absorb(feed, allowViewed: true)
        }
        return out
    }

    /// Strip/rail first, then catalog fill — never block open on GraphQL.
    /// Unviewed only after the opened head (Sparks never re-queues watched clips).
    private static func mergeSparksOpenSeeds(
        starting start: CountryPost,
        preferred: [CountryPost],
        limit: Int
    ) -> [CountryPost] {
        let head = ReelsRankingEngine.resolvePlayerStart(start)
        var out: [CountryPost] = [head]
        var seen: Set<String> = [head.id]

        func absorb(_ posts: [CountryPost]) {
            for post in posts {
                let resolved = ReelsRankingEngine.resolvePlayerStart(post)
                guard seen.insert(resolved.id).inserted else { continue }
                guard ReelsRankingEngine.isSparkEligible(resolved) else { continue }
                // Keep the opened clip even if already watched; skip every other watched.
                if resolved.id != head.id, SparkDiscoveryEngine.isViewed(resolved) { continue }
                out.append(resolved)
                if out.count >= limit { return }
            }
        }

        absorb(preferred)
        if out.count < limit {
            absorb(Self.instantSparksSeedQueue(starting: start, limit: limit))
        }
        return out
    }

    /// Deep-warm focus + next ahead before Sparks overlay paints (Feed→player instant).
    private static func warmSparksOpenHandoff(seeds: [CountryPost], focusIndex: Int) {
        guard seeds.indices.contains(focusIndex) else { return }
        if BunnyFilmBudget.engineEnabled {
            let refs: [BunnyFilmEngine.PostRef] = seeds.compactMap { p in
                guard let u = p.playableVideoURL ?? MediaURLResolver.videoURL(for: p) else { return nil }
                return .init(postID: p.id, url: u)
            }
            let tipRef = refs.firstIndex(where: { $0.postID == seeds[focusIndex].id }) ?? 0
            BunnyFilmEngine.shared.prepare(posts: refs, tipIndex: tipRef, surface: .sparks)
            if let url = seeds[focusIndex].playableVideoURL
                ?? MediaURLResolver.videoURL(for: seeds[focusIndex]) {
                BunnyFilmEngine.shared.warm(
                    postID: seeds[focusIndex].id,
                    url: url,
                    deep: true,
                    prioritize: true
                )
            }
            return
        }
        let focus = seeds[focusIndex]
        if let url = focus.playableVideoURL ?? MediaURLResolver.videoURL(for: focus) {
            SparkWarmPool.shared.warmSingle(postID: focus.id, url: url, deep: true)
        }
        let deepLimit = SparkWarmPool.MediaBudget.deepPrerollSparks
        let ahead = SparkWarmPool.MediaBudget.playerAheadSparks
        let hi = min(seeds.count, focusIndex + ahead + 1)
        guard focusIndex + 1 < hi else { return }
        for i in (focusIndex + 1)..<hi {
            let post = seeds[i]
            guard let url = post.playableVideoURL ?? MediaURLResolver.videoURL(for: post) else {
                continue
            }
            let deep = (i - focusIndex) <= deepLimit
            SparkWarmPool.shared.warmSingle(postID: post.id, url: url, deep: deep)
        }
    }

    /// Instant swipe seed — **eligible originals only**, **unviewed only**
    /// (not a sticky shuffle of the same catalog head).
    private static func instantSparksSeedQueue(starting start: CountryPost, limit: Int = 24) -> [CountryPost] {
        let head = ReelsRankingEngine.resolvePlayerStart(start)
        var out: [CountryPost] = [head]
        var seen: Set<String> = [head.id]

        func absorb(_ posts: [CountryPost]) {
            let ranked = SparkDiscoveryEngine.rankForDiscovery(posts)
                .filter { $0.id == head.id || !SparkDiscoveryEngine.isViewed($0) }
            for post in ranked {
                guard seen.insert(post.id).inserted else { continue }
                guard ReelsRankingEngine.isSparkEligible(post) else { continue }
                if post.id != head.id, SparkDiscoveryEngine.isViewed(post) { continue }
                out.append(post)
                if out.count >= limit { return }
            }
        }

        absorb(PostsService.shared.sparksCatalogSnapshot())
        if out.count < limit {
            absorb(PostsService.shared.hubsSessionCatalog)
        }
        // Feed / home cache often holds fresh Sparks when catalog is still cold (chat open).
        if out.count < limit, let home = ContentCache.shared.posts(for: .homeFeed) {
            absorb(home)
        }
        return out
    }

    func openReelsFromMenu() async {
        // Full library shuffle every menu open — never a sticky strip.
        let reels = await PostsService.shared.beginFreshSparksSession(preferStart: nil)
        guard let first = reels.first else {
            showToast("\(MatteryaCopy.noSparksYet) — publish one to get started.", style: .info)
            openPlay()
            return
        }
        // Warm focus + 1 ahead before present — first swipe stays instant, rest stay light.
        let head = Array(reels.prefix(max(4, SparkWarmPool.MediaBudget.playerAheadSparks + 2)))
        Self.warmSparksOpenHandoff(seeds: head, focusIndex: 0)
        openReelsViewer(startingPost: first, seedPosts: reels)
    }

    func openCountryReels(_ country: Country) {
        Task {
            let posts = (try? await PostsService.shared.videoPosts(for: country)) ?? []
            let reels = posts.filter { $0.isReel && $0.playableVideoURL != nil }
            guard let first = reels.first else {
                showToast("\(MatteryaCopy.noSparksForCountry) \(country.name) yet.", style: .info)
                openPlay()
                return
            }
            let head = Array(reels.prefix(max(4, SparkWarmPool.MediaBudget.playerAheadSparks + 2)))
            Self.warmSparksOpenHandoff(seeds: head, focusIndex: 0)
            openReelsViewer(startingPost: first, seedPosts: reels)
        }
    }

    func openFromMenu(_ destination: AppDestination) {
        showAppMenu = false
        switch destination {
        case .people, .ads, .editProfile, .settings, .studio, .premium, .search:
            selectedTab = .feed
            navigationPath.removeAll()
            navigationPath.append(destination)
        default:
            navigate(to: destination)
        }
    }

    func openProfileFromMenu() {
        showAppMenu = false
        selectedTab = .profile
        navigationPath.removeAll()
    }

    func openSavedFromMenu(section: ProfileLibrarySection = .savedPosts) {
        showAppMenu = false
        profileLibrarySection = section
        selectedTab = .profile
        navigationPath.removeAll()
    }

    func inviteFriendsFromMenu() {
        showAppMenu = false
        shareAppInvite()
    }

    func shareAppInvite() {
        let items = ShareService.shared.activityItems(for: .appInvite)
        guard let root = UIApplication.shared.firstKeyWindow?.rootViewController else { return }
        root.topMostViewController().presentShareSheet(items: items)
    }

    func openNotificationsFromMenu() {
        showAppMenu = false
        globePanel = .notifications
        Task { await refreshNotifications() }
    }

    func presentCreateSheet(_ sheet: CreateContentSheet) async {
        // Instant paint: reuse cached composer country when ISO still matches profile.
        let home: Country
        if let cached = composerCountry,
           let iso = homeCountryISO,
           cached.iso.uppercased() == iso {
            home = cached
        } else if let resolved = await resolveHomeCountry() {
            home = resolved
        } else {
            showToast("Set your home country in profile before posting.", style: .error)
            return
        }
        composerCountry = home
        showCreateMenu = false
        activeCreateSheet = sheet
    }

    /// Pending hubs composer after first-time channel setup (video vs spark).
    private var pendingHubCreateSheet: CreateContentSheet?

    /// Hub long-form: only users who want to upload to Hubs get a channel.
    /// No channel yet → Channel setup, then open the hub video composer.
    func presentHubVideoCreate() async {
        showCreateMenu = false
        if LivingChannelMarker.hasChannel(profile: currentProfile) {
            await presentCreateSheet(.hubVideo)
        } else {
            pendingHubCreateSheet = .hubVideo
            // Channel setup does not require home country first; posting after will.
            activeCreateSheet = .channelSetup
        }
    }

    /// Sparks on Hubs: same channel gate as long-form.
    func presentHubSparkCreate() async {
        showCreateMenu = false
        if LivingChannelMarker.hasChannel(profile: currentProfile) {
            await presentCreateSheet(.reel)
        } else {
            pendingHubCreateSheet = .reel
            activeCreateSheet = .channelSetup
        }
    }

    /// Called when ChannelSetupView finishes — continue to hubs composer.
    func completeChannelSetupAndContinue() async {
        let next = pendingHubCreateSheet ?? .hubVideo
        pendingHubCreateSheet = nil
        // Refresh profile so hasChannel is true for subsequent opens.
        if let me = currentProfile {
            if let fresh = try? await ProfileService.shared.profileByID(me.userID) {
                currentProfile = fresh
            }
        }
        await presentCreateSheet(next)
    }

    func needsRepeatShareWarning(for post: CountryPost) -> Bool {
        guard let profile = currentProfile,
              let countryCode = homeCountryISO?.uppercased()
        else { return false }

        let originalID = post.sharedPostID ?? post.id

        if let postCountry = post.countryCode?.uppercased(),
           postCountry == countryCode,
           post.authorID == profile.userID,
           post.sharedPostID == nil {
            return true
        }

        let cachedPosts =
            (ContentCache.shared.posts(for: .homeFeed) ?? [])
            + (ContentCache.shared.posts(for: .profilePosts) ?? [])

        return cachedPosts.contains { item in
            item.authorID == profile.userID && item.sharedPostID == originalID
        }
    }

    func sharePostToCountryFeed(_ post: CountryPost, caption: String? = nil) async -> String {
        guard isAuthenticated else { return "Sign in to share." }
        guard !post.isStory else {
            return "Moments live in Globe — they can't be shared as feed posts."
        }
        if let shared = post.sharedPost, shared.asCountryPost.isStory {
            return "Moments live in Globe — they can't be shared as feed posts."
        }
        guard let profile = currentProfile,
              let countryCode = homeCountryISO,
              let countryName = profile.countryName, !countryName.isEmpty
        else {
            return "Set your home country to share."
        }

        // True Sparks only. Hub long-form / normal videos stay long-form on the feed.
        let isHubCatalogShare = PlayPlatformBridge.isHubCatalogContent(post) || post.isHubSeedVideo
        let isSparkShare = (post.isReel || PlayPlatformBridge.isReelVideo(post))
            && !(isHubCatalogShare && !post.isReel)
        // Sharing from full Sparks or expanded Hubs watch: keep watching in place.
        let stayInSparks = reelsViewerContext != nil
        let stayInHubsWatch = hubPlaybackPost != nil && hubPlaybackExpanded
        let stayInPlace = stayInSparks || stayInHubsWatch

        // Long-form video shares: shadow card on feed. Skip navigation when staying in place.
        var placeholderID: String?
        if post.hasVideo, !stayInPlace {
            placeholderID = beginFeedVideoUpload(
                caption: caption?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? caption!
                    : (post.displayHeadline ?? post.displayBody),
                previewImage: nil,
                isHub: PlayPlatformBridge.isHubCatalogContent(post) || post.isHubSeedVideo
            )
            HomeFeedStore.shared.updateVideoUpload(
                id: placeholderID!,
                progress: 0.35,
                phaseLabel: "Sharing"
            )
        }

        do {
            let created = try await PostsService.shared.sharePostToCountryFeed(
                post: post,
                countryName: countryName,
                countryCode: countryCode,
                cityName: profile.cityName,
                caption: caption
            )
            // Share is feed-only — purge Hubs cache so For you never paints the re-share.
            ContentCache.shared.invalidate(.homeFeed, .livingVideos)
            ContentCache.shared.invalidateAllFeeds()
            contentLoadGeneration += 1
            NotificationCenter.default.post(
                name: .userPostsDidChange,
                object: nil,
                userInfo: ["post": created]
            )
            // Only insert onto the home feed. Never into Hubs catalog / For you.
            HomeFeedStore.shared.insertNewPost(created)

            if stayInPlace {
                // Silent share — toast only; Sparks / Hubs keep playing expanded.
                sharePostSheet = nil
                if stayInHubsWatch {
                    hubPlaybackPlaying = true
                    NotificationCenter.default.post(name: .matteryaResumePlaybackAfterInterrupt, object: nil)
                }
            } else if let placeholderID {
                finishFeedVideoUpload(placeholderID: placeholderID, post: created)
            } else {
                goToFeedTop(scroll: true)
            }

            if isSparkShare {
                return "Spark shared to the main feed."
            }
            if let sourceCountry = post.countryName, sourceCountry != countryName {
                return "Shared from \(sourceCountry) to the main feed."
            }
            return "Shared to the main feed."
        } catch {
            if let placeholderID {
                failFeedVideoUpload(placeholderID: placeholderID, message: error.localizedDescription)
            }
            #if DEBUG
            print("[Share] sharePostToCountryFeed failed: \(error)")
            #endif
            return error.localizedDescription
        }
    }

    func reloadContent() {
        ContentCache.shared.invalidateAllFeeds()
        contentLoadGeneration += 1
    }

    /// Jump to home feed top — used after posting/sharing a video so the new card is visible.
    func goToFeedTop(scroll: Bool = true) {
        showCreateMenu = false
        activeCreateSheet = nil
        showAppMenu = false
        globePanel = nil
        navigationPath.removeAll()
        selectedTab = .feed
        if scroll {
            feedScrollToTopToken += 1
        }
    }

    /// Register an uploading video shadow under the home rails and scroll to it.
    @discardableResult
    func beginFeedVideoUpload(
        caption: String,
        previewImage: UIImage?,
        isHub: Bool
    ) -> String {
        let id = HomeFeedStore.shared.beginVideoUpload(
            caption: caption,
            previewImage: previewImage,
            isHub: isHub
        )
        // FeedView scrolls to `upload-{id}` (under Sparks / Continue / New), not feed-top.
        goToFeedTop(scroll: true)
        return id
    }

    func finishFeedVideoUpload(placeholderID: String, post: CountryPost) {
        HomeFeedStore.shared.completeVideoUpload(id: placeholderID, post: post)
        ContentCache.shared.invalidate(.homeFeed, .livingVideos, .profilePosts)
        NotificationCenter.default.post(
            name: .userPostsDidChange,
            object: nil,
            userInfo: ["post": post]
        )
        goToFeedTop(scroll: true)
        showToast(
            PlayPlatformBridge.isHubChannelUpload(post)
                ? "Published to \(MatteryaCopy.matteryaHubs)"
                : "Posted to your feed",
            style: .success
        )
    }

    func failFeedVideoUpload(placeholderID: String, message: String) {
        HomeFeedStore.shared.failVideoUpload(id: placeholderID, message: message)
        showToast(message, style: .error)
    }

    func refreshStories() async {
        storyGroups = await PostsService.shared.loadActiveStoryGroups(
            countryCode: currentProfile?.countryCode?.uppercased(),
            followingIDs: followingIDs,
            viewedStoryIDs: viewedStoryIDs,
            currentUserID: currentProfile?.userID
        )
    }

    func mergeStoryPost(_ post: CountryPost) {
        guard post.isStory, post.isStoryActive else { return }
        guard !BlockService.shared.isBlocked(post.authorID) else { return }
        guard storyRelevant(post) else { return }
        guard !storyGroups.contains(where: { $0.stories.contains(where: { $0.id == post.id }) }) else { return }

        if let index = storyGroups.firstIndex(where: { $0.authorID == post.authorID }) {
            let current = storyGroups[index]
            var stories = current.stories
            stories.append(post)
            stories.sort { ($0.createdDate ?? .distantPast) > ($1.createdDate ?? .distantPast) }
            let hasUnviewed = stories.contains { !viewedStoryIDs.contains($0.id) }
            storyGroups[index] = StoryGroup(
                authorID: current.authorID,
                author: current.author ?? post.author,
                stories: stories,
                hasUnviewed: hasUnviewed
            )
        } else {
            let hasUnviewed = !viewedStoryIDs.contains(post.id)
            storyGroups.append(
                StoryGroup(
                    authorID: post.authorID,
                    author: post.author,
                    stories: [post],
                    hasUnviewed: hasUnviewed
                )
            )
        }
        sortStoryGroups()
    }

    func removeStoryPost(id: String) {
        var changed = false
        storyGroups = storyGroups.compactMap { group in
            let remaining = group.stories.filter { $0.id != id }
            guard remaining.count != group.stories.count else { return group }
            changed = true
            guard !remaining.isEmpty else { return nil }
            return StoryGroup(
                authorID: group.authorID,
                author: group.author,
                stories: remaining,
                hasUnviewed: remaining.contains { !viewedStoryIDs.contains($0.id) }
            )
        }
        guard changed else { return }
        sortStoryGroups()
    }

    private func storyRelevant(_ post: CountryPost) -> Bool {
        if post.authorID == currentProfile?.userID { return true }
        let viewerCountry = currentProfile?.countryCode?.uppercased()
        let postCountry = post.countryCode?.uppercased()
        if let viewerCountry, let postCountry, viewerCountry == postCountry {
            return true
        }
        return followingIDs.contains(post.authorID)
    }

    private func sortStoryGroups() {
        let currentUserID = currentProfile?.userID
        storyGroups.sort { lhs, rhs in
            if lhs.authorID == currentUserID { return true }
            if rhs.authorID == currentUserID { return false }
            if lhs.hasUnviewed != rhs.hasUnviewed { return lhs.hasUnviewed }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    var viewedStoryIDs: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: viewedStoriesDefaultsKey) ?? [])
    }

    func markStoryViewed(_ postID: String) {
        var ids = viewedStoryIDs
        ids.insert(postID)
        UserDefaults.standard.set(Array(ids), forKey: viewedStoriesDefaultsKey)

        for index in storyGroups.indices {
            let group = storyGroups[index]
            guard group.stories.contains(where: { $0.id == postID }) else { continue }
            let hasUnviewed = group.stories.contains { !ids.contains($0.id) }
            guard group.hasUnviewed != hasUnviewed else { break }
            storyGroups[index] = StoryGroup(
                authorID: group.authorID,
                author: group.author,
                stories: group.stories,
                hasUnviewed: hasUnviewed
            )
            break
        }
    }

    func openStoryViewer(group: StoryGroup) {
        guard let index = storyGroups.firstIndex(where: { $0.id == group.id }) else { return }
        storyViewerContext = StoryViewerContext(groups: storyGroups, groupIndex: index, storyIndex: 0)
    }

    func openStoryComposerOrViewer() async {
        if let mine = storyGroups.first(where: { $0.authorID == currentProfile?.userID }), !mine.stories.isEmpty {
            openStoryViewer(group: mine)
        } else {
            await presentCreateSheet(.story)
        }
    }

    func isFollowing(_ userID: String) -> Bool {
        followingIDs.contains(userID)
    }

    /// Display follower count = last fetched base + any local follow/unfollow deltas.
    func resolvedFollowerCount(for userID: String, base: Int?) -> Int {
        let id = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        let delta = followFollowerDeltas[id] ?? 0
        return max(0, (base ?? 0) + delta)
    }

    /// Call after loading fresh follower counts so deltas do not double-count.
    func clearFollowerCountDeltas(for userIDs: some Sequence<String>) {
        for raw in userIDs {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            followFollowerDeltas.removeValue(forKey: id)
        }
    }

    func toggleFollow(_ userID: String) async {
        let id = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id != currentProfile?.userID else { return }

        // Optimistic UI first so hub/fake Follow feels instant.
        let wasFollowing = followingIDs.contains(id)
        if wasFollowing {
            followingIDs.remove(id)
            followFollowerDeltas[id, default: 0] -= 1
        } else {
            followingIDs.insert(id)
            followFollowerDeltas[id, default: 0] += 1
        }

        do {
            if wasFollowing {
                try await followService.unfollow(targetID: id)
            } else {
                try await followService.follow(targetID: id)
            }
            // Soft reconcile following set in the background — do NOT await a full
            // followingIDs() round-trip on the critical path, and never bump
            // contentLoadGeneration (that reloads Feed/Hubs/Profile under Sparks
            // and freezes the player when Follow is tapped).
            Task { @MainActor [weak self] in
                guard let self else { return }
                let server = await self.followService.followingIDs()
                // Keep optimistic bit if the network list is momentarily stale.
                var next = server
                if wasFollowing {
                    next.remove(id)
                } else {
                    next.insert(id)
                }
                self.followingIDs = next
            }
            if FollowService.usesLocalFollow(userID: id) {
                showToast(wasFollowing ? "Unfollowed" : "Following", style: .info)
            }
        } catch {
            // Roll back optimistic update.
            if wasFollowing {
                followingIDs.insert(id)
                followFollowerDeltas[id, default: 0] += 1
            } else {
                followingIDs.remove(id)
                followFollowerDeltas[id, default: 0] -= 1
            }
            showToast(error.localizedDescription, style: .error)
        }
    }

    func blockUser(_ userID: String, username: String? = nil, displayName: String? = nil) {
        BlockService.shared.block(userID: userID, username: username, displayName: displayName)
        if followingIDs.contains(userID) {
            followingIDs.remove(userID)
        }
        reloadContent()
        showToast("Account blocked")
    }

    func unblockUser(_ userID: String) {
        BlockService.shared.unblock(userID)
        showToast("Account unblocked")
    }

    func markNotificationRead(_ notification: NotificationItem) async {
        applyLocalNotificationRead(notification)
        try? await notificationsService.markRead(notification.id)
        await refreshUnreadCounts()
    }

    func markAllNotificationsRead() async {
        do {
            try await notificationsService.markAllRead()
        } catch {
            showToast("Could not mark notifications read", style: .error)
            return
        }
        notifications = notifications.map { $0.markedAsRead() }
        notificationsUnreadCount = 0
        await refreshUnreadCounts()
    }

    func openNotification(_ notification: NotificationItem) async {
        // Navigate first (sync). Network mark-read happens after so a slow API
        // never blocks opening the like/comment target.
        applyLocalNotificationRead(notification)
        let type = notification.type.lowercased()
        let opened = routeNotificationDestination(notification, type: type)

        Task {
            try? await notificationsService.markRead(notification.id)
            await refreshUnreadCounts()
            await refreshNotifications()
        }

        if !opened {
            showToast("Couldn’t open that notification.", style: .error)
        }
    }

    /// Returns true if a concrete destination was opened.
    @discardableResult
    private func routeNotificationDestination(_ notification: NotificationItem, type: String) -> Bool {
        showAppMenu = false
        reelsViewerContext = nil
        isPlayPresented = false

        if let conversationID = notification.conversationID {
            globePanel = nil
            openConversation(id: conversationID)
            return true
        }

        if type == "follow", let actorID = notification.actorUserID {
            globePanel = nil
            openPublicProfile(username: notification.actor?.username, userID: actorID)
            return true
        }

        // Like / comment / reply → open the post immediately (PostDetailView loads it).
        if let postID = notification.resolvedPostID {
            openNotificationPost(id: postID)
            return true
        }

        if notification.entityType?.lowercased() == "post",
           let entityID = notification.entityID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !entityID.isEmpty
        {
            openNotificationPost(id: entityID)
            return true
        }

        // Last resort: any non-empty entity_id for social types is treated as a post id.
        if ["like", "comment", "comment_like", "comment_reply", "reply", "mention", "share"].contains(type),
           let entityID = notification.entityID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !entityID.isEmpty
        {
            openNotificationPost(id: entityID)
            return true
        }

        if let actorID = notification.actorUserID {
            globePanel = nil
            openPublicProfile(username: notification.actor?.username, userID: actorID)
            return true
        }

        globePanel = nil
        return false
    }

    /// Opens the post a social notification refers to (like / comment / reply).
    /// Always pushes PostDetailView — no network wait before navigating.
    func openNotificationPost(id: String, preferComments: Bool = false) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        showAppMenu = false
        globePanel = nil
        reelsViewerContext = nil
        isPlayPresented = false
        _ = preferComments

        let destination = AppDestination.post(trimmed)
        selectedTab = .feed
        // Tab roots stay mounted across switches — NavigationStack is always live.
        navigationPath = [destination]
    }

    private func applyLocalNotificationRead(_ notification: NotificationItem) {
        guard notification.isUnread else { return }
        notifications = notifications.map { item in
            item.id == notification.id ? item.markedAsRead() : item
        }
        notificationsUnreadCount = max(0, notificationsUnreadCount - 1)
    }

    private func startPresence() {
        presenceService.startHeartbeat(viewingISO: selectedCountry?.iso ?? currentProfile?.countryCode)
    }

    private func startPolling() {
        stopPolling()
        pollTask = Task {
            while !Task.isCancelled {
                await refreshUnreadCounts()
                await refreshNotifications()
                // 90s — unread badges don't need 45s churn while browsing media.
                try? await Task.sleep(nanoseconds: 90_000_000_000)
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func handleInternalDeepLink(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "matterya" else { return false }

        let host = (url.host ?? "").lowercased()
        let pathParts = url.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/")
            .map(String.init)

        if host == "tab" {
            let tabName = pathParts.first?.lowercased() ?? ""
            guard let tab = AppTab(rawValue: tabName) else { return false }
            showAppMenu = false
            globePanel = nil
            navigationPath.removeAll()
            selectedTab = tab
            return true
        }

        if host == "search" {
            showAppMenu = false
            globePanel = nil
            selectedTab = .feed
            navigationPath = [.search]
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            pendingSearchQuery = components?
                .queryItems?
                .first(where: { $0.name == "q" })?
                .value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if pendingSearchQuery?.isEmpty == true {
                pendingSearchQuery = pathParts.first
            }
            return true
        }

        return false
    }

    private func applyScreenshotMode() async {
        isAuthenticated = true
        needsProfileSetup = false
        currentProfile = ScreenshotMode.demoProfile
        ContentCache.shared.setProfile(ScreenshotMode.demoProfile)

        let demoPosts = await DemoDatasetService.shared.sampleGlobalPosts(limit: 80)
        // Screenshot captures need a full-looking feed — do not strip Sparks/Hubs cards.
        let feedPosts = Array(demoPosts.filter { !$0.isStory }.prefix(28))
        let hubPosts = demoPosts.filter { $0.hasVideo && !$0.isStory }
        let profilePosts = Array(feedPosts.prefix(8))

        if !feedPosts.isEmpty {
            ContentCache.shared.setPosts(feedPosts, for: .homeFeed)
            // Pin into the live store so /v1/feed emptiness cannot wipe the capture.
            HomeFeedStore.shared.applyScreenshotSeed(feedPosts)
        }
        if !hubPosts.isEmpty {
            ContentCache.shared.setPosts(hubPosts, for: .livingVideos)
        }
        if !profilePosts.isEmpty {
            ContentCache.shared.setPosts(profilePosts, for: .profilePosts)
        }

        isSessionReady = true
        contentLoadGeneration += 1

        if let tab = ScreenshotMode.tab {
            selectedTab = tab
        }

        navigationPath.removeAll()
        if let route = ScreenshotMode.route {
            navigationPath.append(route)
            if case .search = route {
                pendingSearchQuery = ScreenshotMode.searchQuery
            }
        }

        // App Store Sparks capture: open fullscreen player after demo feed is ready.
        if ProcessInfo.processInfo.arguments.contains("-UIScreenshotSparks"),
           let spark = hubPosts.first(where: { $0.isSpark || $0.isReel }) ?? hubPosts.first {
            presentGlobalSparks(starting: spark, fromFeedPost: nil)
        }
    }
}