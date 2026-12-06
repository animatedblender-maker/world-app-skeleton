import SwiftUI

/// People who liked a post — Feed / Sparks / Profile / Globe / Post detail.
/// Not used on Masquerade or Hubs (anonymous / continuous theater).
struct PostLikersSheet: View {
    let postID: String
    var likeCountHint: Int = 0
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var likes: [PostLike] = []
    @State private var loading = true
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if loading && likes.isEmpty {
                    ProgressView()
                        .tint(Theme.inkMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage, likes.isEmpty {
                    VStack(spacing: 10) {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(Theme.inkMuted)
                            .multilineTextAlignment(.center)
                        Button("Try again") {
                            Task { await load() }
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.ink)
                    }
                    .padding(Theme.pagePadding)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if likes.isEmpty {
                    Text("No likes yet")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(likes) { like in
                            Button {
                                openProfile(like)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    AvatarView(
                                        url: like.user?.avatarURL,
                                        seed: like.userID,
                                        size: 40
                                    )
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(displayName(for: like))
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Theme.ink)
                                            .lineLimit(1)
                                        if let handle = handle(for: like) {
                                            Text(handle)
                                                .font(.caption)
                                                .foregroundStyle(Theme.inkMuted)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    Image(systemName: "heart.fill")
                                        .font(.caption)
                                        .foregroundStyle(Theme.like)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Theme.canvas)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.canvas)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            // Drag indicator + swipe dismiss — no Done button.
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task(id: postID) { await load() }
    }

    private var title: String {
        let n = max(likeCountHint, likes.count)
        if n <= 0 { return "Likes" }
        return n == 1 ? "1 like" : "\(n) likes"
    }

    private func displayName(for like: PostLike) -> String {
        ContentSanitizer.displayName(
            displayName: like.user?.displayName,
            username: like.user?.username,
            fallback: "Member"
        )
    }

    private func handle(for like: PostLike) -> String? {
        guard let u = like.user?.username?.trimmingCharacters(in: .whitespacesAndNewlines),
              !u.isEmpty else { return nil }
        return "@\(u)"
    }

    private func openProfile(_ like: PostLike) {
        // Synthetic seed pads use user_* ids — no public profile to open.
        if like.userID.hasPrefix("user_") { return }
        if let username = like.user?.username?.trimmingCharacters(in: .whitespacesAndNewlines),
           !username.isEmpty {
            appState.navigate(to: .publicProfile(username: username))
        } else {
            let id = (like.user?.userID ?? like.userID).trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty {
                appState.navigate(to: .publicProfileByUserID(id))
            }
        }
    }

    private func load() async {
        loading = true
        errorMessage = nil
        do {
            let remote = try await PostsService.shared.listLikes(postID: postID, limit: 80)
            likes = Self.paddedLikes(
                remote: remote,
                postID: postID,
                likeCountHint: likeCountHint,
                limit: 80
            )
        } catch {
            // Still show seeded faces when the network path fails but the card has a count.
            let padded = Self.paddedLikes(
                remote: [],
                postID: postID,
                likeCountHint: likeCountHint,
                limit: 80
            )
            if padded.isEmpty {
                errorMessage = error.localizedDescription
            } else {
                likes = padded
            }
        }
        loading = false
    }

    /// Seeded posts store `like_count` without enough `post_likes` rows.
    /// Fill the gap with deterministic DemoPerson seed accounts (same as demo dataset).
    private static func paddedLikes(
        remote: [PostLike],
        postID: String,
        likeCountHint: Int,
        limit: Int
    ) -> [PostLike] {
        let target = min(limit, max(remote.count, likeCountHint, 0))
        guard target > 0 else { return remote }
        if remote.count >= target { return Array(remote.prefix(limit)) }

        var seen = Set(remote.map(\.userID))
        var out = remote
        var i = 0
        while out.count < target, i < target + 200 {
            i += 1
            let seedID = DemoPersonNames.normalizeAuthorID(
                "user_\(stableSeedIndex(postID: postID, salt: i))"
            )
            if seen.contains(seedID) { continue }
            seen.insert(seedID)
            out.append(
                PostLike(
                    userID: seedID,
                    createdAt: nil,
                    user: DemoPersonNames.author(id: seedID)
                )
            )
        }
        return Array(out.prefix(limit))
    }

    private static func stableSeedIndex(postID: String, salt: Int) -> Int {
        var h: UInt64 = 0xcbf29ce484222325
        for b in postID.utf8 {
            h ^= UInt64(b)
            h &*= 0x100000001b3
        }
        h ^= UInt64(salt) &* 0x9e3779b97f4a7c15
        return Int(h % 50_000) + 1
    }
}

struct PostLike: Identifiable, Hashable, Sendable {
    var id: String { userID }
    let userID: String
    let createdAt: String?
    let user: PostAuthor?
}
