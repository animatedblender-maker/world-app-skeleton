import AVFoundation
import SwiftUI
import UIKit

enum YouTubeTheme {
    static let accent = Theme.accentBright
    static let surface = Theme.surface
    static let divider = Theme.divider
}

struct PlayBrandMark: View {
    var ringSize: CGFloat = 24
    var compact: Bool = false

    private var wordmark: Text {
        Text(AppConfig.appName)
            .font(.system(size: compact ? 16 : 19, weight: .regular, design: .serif))
            .tracking(0.35)
        + Text("\u{00A0}Hubs")
            .font(compact ? .headline.weight(.bold) : .title3.weight(.bold))
    }

    var body: some View {
        HStack(spacing: compact ? 5 : 6) {
            // Hand-drawn TV with Matterya logo on the screen.
            MatteryaHubsLogoView(size: ringSize + (compact ? 4 : 6))
            wordmark
                .foregroundStyle(Theme.ink)
                .matteryaBrandLine(minScale: compact ? 0.82 : 0.88)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(MatteryaCopy.matteryaHubs)
    }
}

struct YouTubeAppHeader: View {
    @Environment(AppState.self) private var appState

    var onSearch: () -> Void
    /// Trailing Library control — replaces the redundant second “Matterya Hubs” title row.
    var onLibrary: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            MenuToolbarButton()
                .frame(width: 44, alignment: .leading)

            PlayBrandMark(compact: true)
                .frame(maxWidth: .infinity)
                .layoutPriority(-1)

            HStack(spacing: 4) {
                Button(action: onSearch) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Search")

                if let onLibrary {
                    Button(action: onLibrary) {
                        Image(systemName: "rectangle.stack.fill")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Library")
                }

                Button {
                    toggleNotifications()
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "bell")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(Theme.ink)
                        if appState.effectiveNotificationsUnreadCount > 0 {
                            Circle()
                                .fill(Theme.danger)
                                .frame(width: 7, height: 7)
                                .offset(x: 4, y: -2)
                        }
                    }
                    .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Notifications")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, Theme.pagePadding)
        .padding(.vertical, 8)
    }

    private func toggleNotifications() {
        if appState.globePanel == .notifications {
            appState.globePanel = nil
        } else {
            appState.globePanel = .notifications
            Task { await appState.refreshNotifications() }
        }
    }
}

struct YouTubeFilterChips: View {
    @Binding var selected: YouTubeHomeFilter
    var onLibrary: (() -> Void)? = nil

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                if let onLibrary {
                    Button(action: onLibrary) {
                        Label("Library", systemImage: "books.vertical")
                    }
                    .pillTab(isSelected: false)
                }

                ForEach(YouTubeHomeFilter.allCases) { filter in
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            selected = filter
                        }
                    } label: {
                        Text(filter.title)
                    }
                    .pillTab(isSelected: selected == filter)
                }
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.vertical, 12)
        }
        .overlay(alignment: .bottom) {
            Theme.divider.frame(height: 0.5)
        }
    }
}

struct YouTubeSubscribeButton: View {
    @Environment(AppState.self) private var appState

    let authorID: String
    /// When set (or resolvable via owner), this is Hubs channel Subscribe — not profile Follow.
    var channelID: String? = nil
    var compact = false
    var onSubscriptionChange: ((Int, Bool) -> Void)? = nil

    @State private var subscribed = false
    @State private var subscriberCount: Int?
    @State private var busy = false
    @State private var resolvedChannelID: String?

    private var isOwnChannel: Bool {
        authorID == appState.currentProfile?.userID
    }

    private var isOn: Bool { subscribed }

    var body: some View {
        Button {
            Task { await toggle() }
        } label: {
            HStack(spacing: compact ? 4 : 6) {
                if !isOn {
                    MatteryaHubsLogoView(size: compact ? 16 : 18)
                }
                Text(isOn ? MatteryaCopy.subscribed : MatteryaCopy.subscribe)
                    .font(compact ? .caption.weight(.bold) : .subheadline.weight(.semibold))
            }
            .foregroundStyle(isOn ? Theme.ink : Theme.paper)
            .padding(.horizontal, compact ? 12 : 16)
            .padding(.vertical, compact ? 8 : 10)
            .background(
                Capsule()
                    .fill(isOn ? Theme.canvasMuted : Theme.ink)
            )
            .overlay {
                if isOn {
                    Capsule().stroke(Theme.border, lineWidth: 0.5)
                }
            }
            .opacity(busy ? 0.7 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isOwnChannel || busy)
        .task(id: "\(channelID ?? "")|\(authorID)") {
            await refreshStatus()
        }
    }

    @MainActor
    private func refreshStatus() async {
        guard !isOwnChannel else {
            subscribed = false
            return
        }
        do {
            let status = try await ChannelsService.shared.subscriptionStatus(
                channelID: channelID,
                ownerUserID: channelID == nil ? authorID : nil
            )
            subscribed = status.subscribed
            subscriberCount = status.subscriberCount
            resolvedChannelID = status.channelId
            onSubscriptionChange?(status.subscriberCount, status.subscribed)
        } catch {
            // Channel may not exist yet — leave button off.
            subscribed = false
        }
    }

    @MainActor
    private func toggle() async {
        guard !busy, !isOwnChannel else { return }
        busy = true
        defer { busy = false }
        do {
            let status = try await ChannelsService.shared.toggleSubscribe(
                channelID: channelID ?? resolvedChannelID,
                ownerUserID: (channelID ?? resolvedChannelID) == nil ? authorID : nil
            )
            subscribed = status.subscribed
            subscriberCount = status.subscriberCount
            resolvedChannelID = status.channelId
            onSubscriptionChange?(status.subscriberCount, status.subscribed)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } catch {
            // Keep prior state; surface via haptic only.
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }
}

struct YouTubeChannelRow: View {
    @Environment(AppState.self) private var appState

    let channel: YouTubeChannel
    var subscriberCount: Int?
    var onTapChannel: () -> Void

    @State private var liveSubscriberCount: Int?

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onTapChannel) {
                AvatarView(url: channel.author?.avatarURL, seed: channel.authorID, size: 48)
            }
            .buttonStyle(.plain)

            Button(action: onTapChannel) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.title)
                        .font(.system(.subheadline, design: .serif))
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.ink)
                    Text(followerLine)
                        .font(.caption)
                        .foregroundStyle(Theme.inkMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            YouTubeSubscribeButton(
                authorID: channel.authorID,
                compact: true,
                onSubscriptionChange: { count, _ in
                    liveSubscriberCount = count
                }
            )
        }
    }

    private var followerLine: String {
        var parts: [String] = []
        let count = liveSubscriberCount ?? subscriberCount ?? 0
        parts.append("\(count.formatted()) \(MatteryaCopy.subscribers)")
        if channel.videoCount > 0 {
            parts.append("\(channel.videoCount) videos")
        }
        return parts.joined(separator: " · ")
    }
}

struct YouTubeCompactRelatedRow: View {
    let post: CountryPost
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 0) {
                YouTubeVideoThumbnail(post: post, maxPixelSize: 520, showsPlayIcon: false, frameStyle: .card)

                VStack(alignment: .leading, spacing: 4) {
                    // One caption: body when present; headline only when body empty.
                    if !post.displayExcerpt.isEmpty {
                        Text(post.displayExcerpt)
                            .font(.system(.subheadline, design: .serif))
                            .fontWeight(.medium)
                            .foregroundStyle(Theme.ink)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }

                    Text(metadataLine)
                        .font(.caption)
                        .foregroundStyle(Theme.inkMuted)
                        .lineLimit(1)
                }
                .padding(.top, 10)
            }
        }
        .buttonStyle(.plain)
    }

    private var metadataLine: String {
        var parts = [post.authorDisplayName]
        if post.viewCount > 0 { parts.append("\(post.viewCount.formatted()) views") }
        parts.append(RelativeTime.format(post.createdAt))
        return parts.joined(separator: " · ")
    }
}

struct YouTubeExpandableDescription: View {
    let text: String

    var body: some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            EmptyView()
        } else {
            ExpandableBodyText(
                text: trimmed,
                collapsedLineLimit: 3,
                font: .subheadline,
                color: Theme.inkSecondary,
                moreTitle: "See more",
                lessTitle: "See less",
                uiTextStyle: .subheadline,
                buttonTint: Theme.ink,
                expandedLineLimit: nil
            )
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Theme.border, lineWidth: 0.5)
            )
        }
    }
}

/// Shared Sparks chrome — thumbnail + country name + author. Sized by the parent.
private struct SparksTileChrome: View {
    let post: CountryPost
    var playIconSize: CGFloat = 28
    var maxPixelSize: CGFloat = 420
    /// When false, tile stays black (no poster). Feed Sparks for you keeps this true
    /// so first-frame Frame0 / thumbs paint.
    var showsPoster: Bool = true

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            // Black until Frame 0 first-frame webp lands — cream placeholder read as white tiles.
            Color.black
            if showsPoster {
                // Always paint a still — API poster / Frame0 / signed first-frame.
                // Black tiles on Sparks For you looked broken.
                VideoThumbnailView(
                    post: post,
                    maxPixelSize: maxPixelSize,
                    contentMode: .fill,
                    showsPlayIcon: false,
                    playIconSize: playIconSize,
                    // Prefer remote Frame0; client extract only if nothing else paints.
                    extractFrameIfNeeded: true,
                    placeholder: AnyView(Color.black)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }

            // Country name only (shared-from) — no flag emoji.
            if let countryLabel {
                Text(countryLabel)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.48), in: Capsule())
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .allowsHitTesting(false)
            }

            LinearGradient(
                colors: [.clear, .black.opacity(0.55)],
                startPoint: .center,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            Text(post.authorDisplayName)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                .padding(8)
        }
    }

    private var countryLabel: String? {
        if let name = post.countryName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let code = post.countryCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            return code.uppercased()
        }
        return nil
    }
}

/// Shared Sparks tile — fixed size for horizontal strips (Feed / Hubs home).
struct SparksStripTile: View {
    let post: CountryPost
    var width: CGFloat = 108
    var height: CGFloat = 192
    /// Feed Sparks for you: true → Frame0 / CDN first-frame (never leave black forever).
    var showsPoster: Bool = true
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            SparksTileChrome(
                post: post,
                playIconSize: 28,
                maxPixelSize: 420,
                showsPoster: showsPoster
            )
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Theme.border.opacity(0.45), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .frame(width: width, height: height)
        // Hard lock so strip cells never reflow when thumbnails load.
        .fixedSize()
    }
}

/// Uniform 9:16 grid cell for Library / channel Sparks — equal width, equal height, never jumps.
struct SparksGridTile: View {
    let post: CountryPost
    let onTap: () -> Void

    /// Portrait shorts ratio (width / height).
    private static let aspect: CGFloat = 9.0 / 16.0

    var body: some View {
        Button(action: onTap) {
            // Color.clear proposes a stable 9:16 frame from column width.
            // Thumbnail is overlaid + clipped so image load never changes cell size.
            Color.clear
                .aspectRatio(Self.aspect, contentMode: .fit)
                .overlay {
                    SparksTileChrome(post: post, playIconSize: 26, maxPixelSize: 480)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Theme.border.opacity(0.5), lineWidth: 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        // Cell fills column width; height follows 9:16 so every tile matches.
        .frame(maxWidth: .infinity)
        .aspectRatio(Self.aspect, contentMode: .fit)
    }
}

/// Horizontal Sparks rail — identical chrome on Feed and Hubs.
struct SparksHorizontalStrip: View {
    let posts: [CountryPost]
    var title: String = MatteryaCopy.sparksForYou
    var subtitle: String = "Swipe the world on Matterya"
    var showsBrandMark: Bool = true
    /// Feed Sparks for you: true → first-frame posters; false → black tiles.
    var showsPosters: Bool = true
    var onOpen: (CountryPost) -> Void
    var onBrandTap: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(Theme.ink)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Theme.inkMuted)
                }
                Spacer()
                if showsBrandMark, let onBrandTap {
                    Button(action: onBrandTap) {
                        PlayBrandMark(compact: true)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Theme.pagePadding)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(posts.enumerated()), id: \.element.id) { index, post in
                        SparksStripTile(post: post, showsPoster: showsPosters) {
                            // Deep-warm tapped + next 1–2 before open so Sparks mounts onto live buffers.
                            let start = ReelsRankingEngine.resolvePlayerStart(post)
                            if let url = start.playableVideoURL {
                                SparkWarmPool.shared.warmSingle(postID: start.id, url: url, deep: true)
                            }
                            for neighbor in posts.dropFirst(index + 1).prefix(2) {
                                let n = ReelsRankingEngine.resolvePlayerStart(neighbor)
                                if let url = n.playableVideoURL {
                                    SparkWarmPool.shared.warmSingle(postID: n.id, url: url, deep: true)
                                }
                            }
                            onOpen(post)
                        }
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
            }
        }
    }
}

struct PlayReelTile: View {
    let post: CountryPost
    let onTap: () -> Void

    var body: some View {
        // Full-width column cell with locked 9:16 — no fixed 108×192 stretch.
        SparksGridTile(post: post, onTap: onTap)
    }
}

struct YouTubeMiniPlayerBar: View {
    let post: CountryPost
    let onExpand: () -> Void
    let onClose: () -> Void
    /// When false, parent draws a continuous player through this clear video slot (no restart).
    var embedsVideo: Bool = true
    /// When false, chrome is drawn by parent (floating mini z-order).
    var showsChrome: Bool = true
    @Binding var isPlaying: Bool
    @Binding var isMuted: Bool

    /// Screen height for sizing (key window when available).
    private static var screenHeight: CGFloat {
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) {
            let height = scene.screen.bounds.height
            if height > 1 { return height }
        }
        return UIScreen.main.bounds.height
    }

    /// Mini bar = **¼ of the screen** (clamped for short / tall phones).
    /// Full-bleed film under floating chrome chips.
    static var barHeight: CGFloat {
        let quarter = screenHeight * 0.25
        return min(max(quarter, 160), min(screenHeight * 0.28, 230))
    }

    static var layoutScale: CGFloat {
        min(2.0, max(1.35, barHeight / 100))
    }

    /// Full-bleed film size = entire mini strip.
    static var videoHeight: CGFloat { barHeight }
    static var videoWidth: CGFloat { UIScreen.main.bounds.width }
    static var controlsWidth: CGFloat { controlButtonSize * 3 + 8 * 2 + 10 }
    static var contentBottomInset: CGFloat { barHeight + Theme.tabBarHeight }
    static var barContentLeading: CGFloat { 0 }
    static var barContentTrailing: CGFloat { 0 }
    static var videoEdgeInset: CGFloat { 0 }
    static let videoBottomInset: CGFloat = 0

    static var controlButtonSize: CGFloat {
        min(42, max(32, 22 * layoutScale))
    }

    /// Continuous film docks to the **full** mini strip (under chrome).
    static func videoSize(forBarWidth totalWidth: CGFloat) -> (width: CGFloat, height: CGFloat) {
        (max(1, totalWidth), barHeight)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Full-bleed continuous hole — film fills under the chrome.
                ZStack {
                    Theme.ink
                    if embedsVideo {
                        if let url = post.playableVideoURL {
                            // Mini bar: no nested AdPreroll — continuous layer owns Hubs ads.
                            // Double preroll here stalled minimize + Feed return.
                            VideoPlayerView(
                                url: url,
                                posterURL: post.posterImageURL,
                                placement: nil,
                                postID: post.id,
                                adsEnabled: false,
                                isActive: isPlaying,
                                loops: false,
                                muted: isMuted,
                                showsControls: false,
                                startTime: YouTubeCatalogService.shared.playbackPosition(for: post.id),
                                persistsPositionOnTeardown: true,
                                fillsFrame: true
                            )
                        } else {
                            YouTubeVideoThumbnail(
                                post: post,
                                maxPixelSize: 720,
                                showsPlayIcon: false,
                                frameStyle: .card
                            )
                        }
                    } else {
                        Color.clear
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .contentShape(Rectangle())
                .onTapGesture(perform: onExpand)
                .background(
                    GeometryReader { g in
                        Color.clear.preference(
                            key: HubContinuousVideoSlotKey.self,
                            value: g.frame(in: .global)
                        )
                    }
                )
                .accessibilityLabel("Expand video")
                .accessibilityAddTraits(.isButton)

                // Chrome is drawn by `YouTubeMiniPlayerChrome` above GlobalHubPlaybackLayer
                // (z-order). Drawing it here puts buttons under the continuous film.
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.barHeight)
        // Clear when continuous film paints through; ink only for embedded (chat) mode.
        .background(embedsVideo ? Theme.ink : Color.clear)
        .shadow(color: embedsVideo ? Theme.ink.opacity(0.32) : .clear, radius: 12, y: -3)
        .overlay(alignment: .top) {
            if embedsVideo {
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 0.5)
                    .allowsHitTesting(false)
            }
        }
        .clipped()
        // Embedded-only chrome (standalone bar with its own AVPlayer).
        // Continuous mini chrome is drawn by GlobalHubPlaybackLayer on top of the film.
        .overlay {
            if showsChrome, embedsVideo {
                YouTubeMiniPlayerChrome(
                    isPlaying: $isPlaying,
                    isMuted: $isMuted,
                    onClose: onClose
                )
            }
        }
    }
}

/// Play / mute / close chips — must sit **above** `GlobalHubPlaybackLayer` (higher zIndex).
/// Empty film area does **not** claim hits so taps fall through to expand.
struct YouTubeMiniPlayerChrome: View {
    @Binding var isPlaying: Bool
    @Binding var isMuted: Bool
    let onClose: () -> Void

    private var btn: CGFloat { YouTubeMiniPlayerBar.controlButtonSize }

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    Button {
                        isPlaying.toggle()
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: btn * 0.38, weight: .bold))
                            // Matte glyph on dark disc — accentBright is matte now (was invisible white-on-white).
                            .foregroundStyle(Theme.matte)
                            .frame(width: btn, height: btn)
                            .background(Theme.ink.opacity(0.72), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isPlaying ? "Pause" : "Play")

                    Button {
                        isMuted.toggle()
                    } label: {
                        Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: btn * 0.36, weight: .semibold))
                            .foregroundStyle(Theme.matte)
                            .frame(width: btn, height: btn)
                            .background(Theme.ink.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isMuted ? "Unmute" : "Mute")

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: btn * 0.34, weight: .bold))
                            .foregroundStyle(Theme.matte)
                            .frame(width: btn, height: btn)
                            .background(Theme.ink.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close mini player")
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Theme.ink.opacity(0.28), in: Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Theme.matte.opacity(0.22), lineWidth: 0.5)
                )
            }
            .padding(.trailing, 12)
            .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // No full-rect contentShape — only the capsule/buttons claim hits;
        // film taps fall through to GlobalHubPlaybackLayer → expand.
    }
}

struct YouTubeChannelCard: View {
    let channel: YouTubeChannel
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 14) {
                ZStack(alignment: .bottomTrailing) {
                    AvatarView(url: channel.author?.avatarURL, seed: channel.authorID, size: 64)
                    MatteryaAppIconView(size: 18)
                        .offset(x: 4, y: 4)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(channel.title)
                        .font(.system(.headline, design: .serif))
                        .fontWeight(.regular)
                        .foregroundStyle(Theme.ink)
                        .lineLimit(2)
                    Text(channel.handle ?? MatteryaCopy.creator)
                        .font(.caption)
                        .foregroundStyle(Theme.inkMuted)
                    Text("\(channel.videoCount) videos · \(channel.totalViews.formatted()) views")
                        .font(.caption2)
                        .foregroundStyle(Theme.inkMuted)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.inkMuted)
            }
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Theme.border, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }
}