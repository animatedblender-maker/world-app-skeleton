import AVFoundation
import SwiftUI
import UIKit

/// Hubs / long-form pre-roll overlay. Standalone Sparks ads use `SparkAdStandaloneCard`.
struct AdPrerollView: View {
    let placement: String
    var countryCode: String?
    var contentCountryCode: String?
    var postID: String?
    let onComplete: () -> Void

    @State private var adSlot: AdSlot?
    @State private var player: AVPlayer?
    @State private var isLoading = true
    @State private var skipAfterSeconds = 5
    @State private var skipReady = false
    @State private var skipSecondsLeft = 0
    @State private var impressionLogged = false
    @State private var timeObserver: Any?
    @State private var endObserver: NSObjectProtocol?

    private let countdownTimer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let player {
                AdFillPlayerView(player: player)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            } else if isLoading {
                ProgressView()
                    .tint(Theme.matte)
            }

            // Soft vignette — never a hard black letterbox band over the film.
            LinearGradient(
                colors: [.black.opacity(0.28), .clear, .black.opacity(0.5)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                HStack {
                    Text("Sponsored")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Theme.matte.opacity(0.92), in: Capsule())
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)

                Spacer(minLength: 0)

                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 10) {
                        if let title = adSlot?.creative.title, !title.isEmpty {
                            Text(title)
                                .font(.headline.weight(.bold))
                                .foregroundStyle(Theme.matte)
                        }
                        if let body = adSlot?.creative.body, !body.isEmpty {
                            Text(body)
                                .font(.subheadline)
                                .foregroundStyle(Theme.matte.opacity(0.92))
                                .lineLimit(3)
                        }
                        if let clickURL = adSlot?.creative.clickURL, !clickURL.isEmpty {
                            Button {
                                openAdLink(clickURL)
                            } label: {
                                Text(adSlot?.creative.ctaLabel ?? "Learn more")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Theme.ink)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .background(Theme.matte, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    skipControl
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .task { await prepareAd() }
        .onDisappear { cleanupPlayer() }
        .onReceive(countdownTimer) { _ in
            updateSkipState()
        }
    }

    @ViewBuilder
    private var skipControl: some View {
        if skipReady {
            Button("Skip") { finishAd() }
                .font(.caption.weight(.bold))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Theme.matte.opacity(0.95), in: Capsule())
                .buttonStyle(.plain)
        } else if skipSecondsLeft > 0, player != nil {
            Text("Skip in \(skipSecondsLeft)s")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.ink.opacity(0.85))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Theme.matte.opacity(0.75), in: Capsule())
        }
    }

    private func prepareAd() async {
        guard AdDeliveryPolicy.adsEnabled else {
            onComplete()
            return
        }

        // Instant path: any warm placement (video ↔ reel share cache).
        if let cached = AdServeCache.peek(placement: placement)
            ?? AdServeCache.peek(placement: placement == "reel" ? "video" : "reel"),
           AdURL.media(cached.creative.mediaURL) != nil {
            isLoading = false
            mount(slot: cached)
            Task { await refreshServeInBackground() }
            return
        }

        // No spinner flash — skip to film if serve is slow; never block Hubs/Feed.
        isLoading = false
        do {
            let slot = try await fetchSlot()
            guard let slot, AdURL.media(slot.creative.mediaURL) != nil else {
                onComplete()
                return
            }
            AdServeCache.store(slot, placement: placement)
            mount(slot: slot)
        } catch {
            onComplete()
        }
    }

    private func refreshServeInBackground() async {
        do {
            if let slot = try await fetchSlot() {
                AdServeCache.store(slot, placement: placement)
            }
        } catch {
            // Keep playing the cached creative.
        }
    }

    private func fetchSlot() async throws -> AdSlot? {
        var slot = try await withTimeout(seconds: AdDeliveryPolicy.serveTimeoutSeconds) {
            try await AdsService.shared.serveVideoAd(
                placement: placement,
                countryCode: countryCode,
                contentCountryCode: contentCountryCode,
                postID: postID
            )
        }
        if slot == nil, placement == "reel" {
            slot = try await AdsService.shared.serveVideoAd(
                placement: "video",
                countryCode: countryCode,
                contentCountryCode: contentCountryCode,
                postID: postID
            )
        }
        return slot
    }

    private func mount(slot: AdSlot) {
        cleanupPlayer()
        adSlot = slot
        let clamp = AdDeliveryPolicy.skipAfterSecondsClamp
        skipAfterSeconds = min(max(slot.skipAfterSeconds, clamp.lowerBound), clamp.upperBound)
        skipSecondsLeft = skipAfterSeconds
        skipReady = false
        impressionLogged = false

        // Prefer warmed AVURLAsset so the first frame is not a cold CDN stall.
        guard let item = AdServeCache.playerItem(for: slot.creative.mediaURL) else {
            onComplete()
            return
        }
        // Also tip-warm BunnyFilm so Sparks/Feed ad pages share the same pool.
        if let url = AdURL.media(slot.creative.mediaURL) {
            BunnyFilmEngine.shared.warm(
                postID: "ad:\(slot.creative.id)",
                url: url,
                deep: true,
                prioritize: true
            )
        }
        // Short forward buffer — ad skip is near; leave bandwidth for the hub film underneath.
        item.preferredForwardBufferDuration = 1.2
        item.preferredPeakBitRate = BunnyFilmBudget.peakBitRatePlaying
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        player = avPlayer
        isLoading = false

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            finishAd()
        }

        timeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { _ in
            if avPlayer.rate > 0 {
                markImpression()
            }
        }

        // Play NOW — warmed assets are usually ready; brief poll only if still unknown.
        if item.status == .readyToPlay {
            avPlayer.safePlayImmediately(atRate: 1.0)
            markImpression()
        } else {
            avPlayer.play()
            markImpression()
            Task { @MainActor in
                await Self.awaitPlayable(item, timeoutMs: 400)
                guard player === avPlayer else { return }
                if avPlayer.rate < 0.05 {
                    avPlayer.safePlayImmediately(atRate: 1.0)
                }
            }
        }
    }

    /// Wait until AVPlayerItem is playable (or timeout) so first paint is film, not black.
    private static func awaitPlayable(_ item: AVPlayerItem, timeoutMs: Int) async {
        if item.status == .readyToPlay { return }
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if item.status == .readyToPlay || item.status == .failed { return }
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
    }

    private func updateSkipState() {
        guard let player else { return }
        let current = player.currentTime().seconds
        guard current.isFinite else { return }
        skipSecondsLeft = max(0, Int(ceil(Double(skipAfterSeconds) - current)))
        skipReady = current >= Double(skipAfterSeconds)
    }

    private func markImpression() {
        guard let token = adSlot?.impressionToken, !impressionLogged else { return }
        impressionLogged = true
        Task {
            try? await AdsService.shared.logImpression(impressionToken: token)
        }
    }

    private func openAdLink(_ urlString: String) {
        let token = adSlot?.impressionToken
        Task {
            if let token {
                try? await AdsService.shared.logClick(impressionToken: token)
            }
        }
        guard let url = AdURL.normalized(urlString) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private func finishAd() {
        cleanupPlayer()
        adSlot = nil
        onComplete()
    }

    private func withTimeout<T: Sendable>(
        seconds: Double,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw CancellationError()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func cleanupPlayer() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        timeObserver = nil
        endObserver = nil
        player?.pause()
        player = nil
    }
}
