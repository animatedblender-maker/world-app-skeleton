import SwiftUI

/// Feed photo: urgent decode + scheduler priority + decode notification refresh.
/// Uses FeedPinchZoomPhoto so pinch stays consistent with the rest of Feed.
struct FeedInstantPhoto: View {
    let url: URL
    var maxPixelSize: CGFloat = 540
    var contentMode: ContentMode = .fit
    var placeholder: AnyView = AnyView(Theme.canvasMuted)
    var onZoomingChanged: ((Bool) -> Void)? = nil
    var onTap: (() -> Void)? = nil
    var onImageSize: ((CGSize) -> Void)? = nil

    /// Bumps `.task` / identity when scheduler finishes decode for this URL.
    @State private var decodeEpoch = 0

    private var identity: String { ImageCache.stableIdentityPublic(for: url) }

    var body: some View {
        FeedPinchZoomPhoto(
            url: url,
            maxPixelSize: maxPixelSize,
            contentMode: contentMode,
            placeholder: placeholder,
            urgent: true,
            onZoomingChanged: onZoomingChanged,
            onTap: onTap,
            onImageSize: onImageSize
        )
        // Force CachedAsyncImage to re-check memory when scheduler posts decode.
        .id("\(identity)-\(decodeEpoch)")
        .onAppear {
            Task {
                await FeedImageScheduler.shared.schedule(
                    urls: [url],
                    maxPixelSize: maxPixelSize,
                    priority: .visible
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .feedImageDidDecode)) { note in
            guard let id = note.userInfo?["identity"] as? String, id == identity else { return }
            // Remount only if we still have no painted image path — epoch bump
            // re-runs onAppear memory hit inside CachedAsyncImage.
            decodeEpoch &+= 1
        }
    }
}
