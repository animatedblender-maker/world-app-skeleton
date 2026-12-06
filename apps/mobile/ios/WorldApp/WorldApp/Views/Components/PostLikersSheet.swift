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
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(Theme.ink)
                }
            }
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
            likes = try await PostsService.shared.listLikes(postID: postID, limit: 80)
        } catch {
            errorMessage = error.localizedDescription
        }
        loading = false
    }
}

struct PostLike: Identifiable, Hashable, Sendable {
    var id: String { userID }
    let userID: String
    let createdAt: String?
    let user: PostAuthor?
}
