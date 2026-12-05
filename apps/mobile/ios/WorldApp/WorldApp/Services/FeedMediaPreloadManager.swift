import Foundation

/// Compatibility façade — Feed Media Plane v2 owns the real sliding window.
/// Call sites keep `FeedMediaPreloadManager.shared` so older wiring still compiles.
@MainActor
final class FeedMediaPreloadManager {
    static let shared = FeedMediaPreloadManager()

    private init() {}

    func noteVisible(
        post: CountryPost,
        index: Int,
        feed: [CountryPost],
        fling: Bool
    ) {
        FeedMediaPlane.shared.noteVisible(post: post, index: index, feed: feed, fling: fling)
    }

    func seedHead(feed: [CountryPost]) {
        FeedMediaPlane.shared.seedHead(feed: feed)
    }
}
