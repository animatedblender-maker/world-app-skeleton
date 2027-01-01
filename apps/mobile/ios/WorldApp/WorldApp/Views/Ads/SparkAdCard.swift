import AVFoundation
import SwiftUI
import UIKit

/// Standalone Sparks ad card — its own swipe page, never an overlay on organic Sparks.
/// Film uses the same BunnyFilmEngine path as organic Sparks (warm tip+neighbors).
struct SparkAdStandaloneCard: View {
    let post: CountryPost
    let isActive: Bool
    var fillsFrame: Bool = true

    @State private var impressionLogged = false

    private var slot: AdSlot? { SparkAdRegistry.slot(forPostID: post.id) }

    private var playURL: URL? {
        if let raw = post.mediaURL, let url = AdURL.media(raw) { return url }
        return post.playableVideoURL ?? MediaURLResolver.videoURL(for: post)
    }

    /// Sit under SparksTopChrome (notch + 44pt bar) so Sponsored never covers X / ⋯.
    private var chromeClearance: CGFloat {
        Self.notchInset + 44 + 10
    }

    var body: some View {
        ZStack {
            Color.black

            if let url = playURL {
                BunnyFilmPlayer(
                    url: url,
                    postID: post.id,
                    posterURL: nil,
                    isActive: isActive,
                    isMuted: false,
                    loops: true,
                    fillsFrame: fillsFrame,
                    onFramesReady: { markImpression() }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            }

            LinearGradient(
                colors: [.black.opacity(0.28), .clear, .black.opacity(0.55)],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                HStack {
                    Text("Sponsored")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Theme.matte.opacity(0.92), in: Capsule())
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.top, chromeClearance)

                Spacer(minLength: 0)

                VStack(alignment: .leading, spacing: 10) {
                    if let title = post.title, !title.isEmpty {
                        Text(title)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(Theme.matte)
                    }
                    if !post.body.isEmpty {
                        Text(post.body)
                            .font(.subheadline)
                            .foregroundStyle(Theme.matte.opacity(0.92))
                            .lineLimit(3)
                    }
                    if let click = post.linkURL, !click.isEmpty {
                        Button {
                            openLink(click)
                        } label: {
                            Text(post.linkTitle ?? "Learn more")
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
                .padding(20)
                .padding(.bottom, 40)
            }
        }
        .onAppear {
            warmIfNeeded()
            if isActive { markImpression() }
        }
        .onChange(of: isActive) { _, active in
            if active {
                warmIfNeeded()
                markImpression()
            }
        }
    }

    /// Same pool as organic Sparks — tip deep warm before enter (always prioritize ads).
    private func warmIfNeeded() {
        guard let url = playURL else { return }
        BunnyFilmEngine.shared.warm(
            postID: post.id,
            url: url,
            deep: true,
            prioritize: true
        )
        // Also keep AVURLAsset warm for Hubs preroll reuse of the same creative.
        if let raw = post.mediaURL {
            AdServeCache.warmMedia(raw)
        }
    }

    private func markImpression() {
        guard let token = slot?.impressionToken ?? post.externalRefID, !impressionLogged else { return }
        impressionLogged = true
        Task { try? await AdsService.shared.logImpression(impressionToken: token) }
    }

    private func openLink(_ urlString: String) {
        if let token = slot?.impressionToken ?? post.externalRefID {
            Task { try? await AdsService.shared.logClick(impressionToken: token) }
        }
        guard let url = AdURL.normalized(urlString) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private static var notchInset: CGFloat {
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }),
           let top = scene.windows.first(where: \.isKeyWindow)?.safeAreaInsets.top,
           top > 20 {
            return top
        }
        return UIScreen.main.bounds.height >= 900 ? 54 : 50
    }
}
