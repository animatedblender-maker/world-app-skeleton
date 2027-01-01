import SwiftUI

struct AnonymousFeedView: View {
    @State private var store = AnonymousStore.shared
    @Bindable private var photoZoomGate = FeedPhotoZoomGate.shared

    var body: some View {
        content
            .toolbar(.hidden, for: .navigationBar)
            // Paint cache instantly, then reshuffle For you so each open differs.
            .task {
                // Cache paint first — then ranked For you + full viewport media prime.
                if store.feed.isEmpty {
                    await store.loadFeed(force: true)
                } else {
                    store.primeMasqueradeForYouViewport()
                    await store.reshuffleFeedOnOpen()
                }
                store.primeMasqueradeForYouViewport()
                // Endless headroom — never wait until the last cards.
                if store.feed.count < 40 {
                    Task { await store.loadMoreFeed() }
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if store.feedLoading && store.feed.isEmpty {
            AnonymousLoadingSkeleton()
        } else if store.feed.isEmpty {
            let wakeHint = (store.lastError ?? "").localizedCaseInsensitiveContains("time")
                || (store.lastError ?? "").localizedCaseInsensitiveContains("timed out")
                || (store.lastError ?? "").localizedCaseInsensitiveContains("network")
            AnonymousEmptyState(
                title: wakeHint
                    ? MatteryaCopy.anonymousFeedWakeTitle
                    : MatteryaCopy.anonymousFeedEmptyTitle,
                message: wakeHint
                    ? MatteryaCopy.anonymousFeedWakeBody
                    : MatteryaCopy.anonymousFeedEmptyBody,
                systemImage: wakeHint ? "icloud.and.arrow.down" : "text.bubble"
            )
            .refreshable { await store.refreshFeed() }
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    // Avoid Array(enumerated()) every body pass — that copied the feed on scroll.
                    ForEach(store.feed) { post in
                        AnonymousPostCard(
                            post: post,
                            style: .feed,
                            onOpenSpace: {
                                if let slug = post.spaceSlug, !slug.isEmpty {
                                    store.pushSpace(slug: slug)
                                }
                            },
                            onVote: { value in
                                Task { await store.vote(post: post, value: value) }
                            }
                        ) {
                            store.pushPost(post)
                        }
                        .onAppear {
                            if let index = store.feed.firstIndex(where: { $0.id == post.id }) {
                                if index < 8 || index >= store.feed.count - 4 {
                                    AnonymousCommentsWarmCache.shared.warm(post.id)
                                }
                                // Image + video first-frames ahead of the finger (Feed-class).
                                store.warmMasqueradeMediaWindow(posts: store.feed, around: index)
                                let remaining = store.feed.count - index
                                if remaining <= AnonymousService.feedPrefetchRemaining {
                                    Task { await store.loadMoreFeed() }
                                }
                            }
                            store.markFeedPostSeen(post.id)
                        }
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollDisabled(photoZoomGate.isZooming)
            .background(Theme.canvas)
            .refreshable { await store.refreshFeed() }
        }
    }
}
