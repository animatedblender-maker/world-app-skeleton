import AVFoundation
import PhotosUI
import SwiftUI
import UIKit

struct ConversationView: View {
    @Environment(AppState.self) private var appState

    let conversation: Conversation

    @State private var messages: [Message]
    @State private var draft = ""
    @State private var isLoading: Bool
    @State private var isSending = false
    @State private var errorMessage: String?
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var pendingMediaData: Data?
    @State private var pendingMediaImage: UIImage?
    @State private var scrollToBottomToken = 0
    @State private var replyingTo: Message?
    /// Peer's `last_read_at` — drives Read receipts on my messages.
    @State private var peerLastReadAt: String?
    @State private var pendingRequest: Bool

    init(conversation: Conversation) {
        self.conversation = conversation
        // Paint from warm cache immediately — no spinner flash on re-open.
        let cached = MessagesService.shared.cachedMessages(for: conversation.id) ?? []
        _messages = State(initialValue: cached)
        _isLoading = State(initialValue: cached.isEmpty)
        let peerCached = MessagesService.shared.cachedPeerRead(for: conversation.id)
            ?? conversation.otherMember(currentUserID: AuthService.shared.currentUser?.id ?? "")?.lastReadAt
        _peerLastReadAt = State(initialValue: peerCached)
        _pendingRequest = State(initialValue: conversation.isPendingRequest)
    }
    /// Fixed chat miniplayer (under composer) — long-form / hub shares only.
    @State private var chatMiniShare: Message.ShareInfo?
    @State private var chatMiniPlaying = false
    @State private var chatMiniExpanded = false
    @FocusState private var composerFocused: Bool

    @Bindable private var callManager = CallSessionManager.shared

    private var visibleMessages: [Message] {
        messages
            .filter(\.isRenderableInChat)
            .filter { !HiddenMessagesStore.isHidden(conversationID: conversation.id, messageID: $0.id) }
    }

    /// Latest of my messages the recipient has read (show the "Read" label only here).
    private var lastReadOwnMessageID: String? {
        guard let me = currentUserID,
              let peerLastReadAt,
              let readDate = RelativeTime.parseDate(peerLastReadAt)
        else { return nil }

        return visibleMessages
            .filter { $0.senderID == me && !$0.isCallLog && !$0.id.hasPrefix("pending-") }
            .filter { message in
                guard let created = RelativeTime.parseDate(message.createdAt) else { return false }
                // Small skew so near-simultaneous send/open still counts as read.
                return readDate.timeIntervalSince(created) >= -2
            }
            .last?
            .id
    }

    private var reactionSummaries: [String: MessageReactionSummary] {
        MessageReactionIndex.build(from: messages, currentUserID: currentUserID)
    }

    private var currentUserID: String? {
        AuthService.shared.currentUser?.id
    }

    private var otherMember: PostAuthor? {
        guard let userID = currentUserID else { return nil }
        return conversation.otherMember(currentUserID: userID)
    }

    private var title: String {
        otherMember?.displayName ?? otherMember?.username ?? "Chat"
    }

    private var canSend: Bool {
        pendingMediaData != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            // Always paint the thread chrome immediately — never a full-screen loader
            // that covers the hubs mini player or freezes open-chat.
            ZStack {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(visibleMessages.enumerated()), id: \.element.id) { index, message in
                                let mine = message.senderID == currentUserID
                                let prev = index > 0 ? visibleMessages[index - 1] : nil
                                let clusterStart = !message.isCallLog
                                    && (prev == nil
                                        || prev?.isCallLog == true
                                        || prev?.senderID != message.senderID)
                                // Masquerade: only @matterya gets an avatar; everyone else is @handle.
                                // Normal Messages: avatars on both sides, including mine.
                                let masqueradeChrome = usesMasqueradeChatChrome
                                let matteryaSender = !mine && isOfficialMatteryaSender(message)
                                let showAvatar = clusterStart && (
                                    masqueradeChrome ? matteryaSender : true
                                )
                                let showUsername = masqueradeChrome && clusterStart && !matteryaSender
                                MessageBubble(
                                    message: message,
                                    isMine: mine,
                                    peerLastReadAt: peerLastReadAt,
                                    isLastReadByPeer: message.id == lastReadOwnMessageID,
                                    reactionSummary: reactionSummaries[message.id],
                                    replyAuthorName: replyAuthorName(for: message),
                                    showSenderAvatar: showAvatar,
                                    showUsernameHeader: showUsername,
                                    usernameHeader: bubbleUsernameHeader(for: message, isMine: mine),
                                    avatarURL: bubbleAvatarURL(for: message, isMine: mine),
                                    avatarSeed: bubbleAvatarSeed(for: message, isMine: mine),
                                    onReply: { beginComposerReply(to: message) },
                                    onLike: { Task { await toggleMessageLike(message) } },
                                    onReact: { emoji in Task { await reactToMessage(message, emoji: emoji) } },
                                    onUnsend: { Task { await unsendMessage(message) } },
                                    onRemoveLocally: { removeMessageLocally(message) },
                                    onReport: mine ? nil : { reason in
                                        Task { await reportMessage(message, reason: reason) }
                                    },
                                    onOpenShare: { share in openShareDestination(share) },
                                    onOpenSender: { openSenderProfile(message) }
                                )
                                .id(message.id)
                            }

                            Color.clear
                                .frame(height: 1)
                                .id("chat-bottom")
                        }
                        .padding(Theme.pagePadding)
                    }
                    // iOS 17+: open at the end of the thread (WhatsApp / iMessage style).
                    .defaultScrollAnchor(.bottom)
                    .onAppear {
                        // Immediate + delayed so LazyVStack / async images still land at bottom.
                        scrollToBottom(proxy: proxy, animated: false)
                    }
                    .onChange(of: scrollToBottomToken) { _, _ in
                        scrollToBottom(proxy: proxy, animated: true)
                    }
                    .onChange(of: visibleMessages.last?.id) { _, _ in
                        // New message arrived (send or load) → stay pinned to latest.
                        scrollToBottom(proxy: proxy, animated: true)
                    }
                    .onChange(of: isLoading) { _, loading in
                        if !loading {
                            scrollToBottom(proxy: proxy, animated: false)
                        }
                    }
                }

                if isLoading && visibleMessages.isEmpty {
                    ProgressView()
                        .tint(Theme.accentBright)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxHeight: .infinity)

            if pendingRequest {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Message request")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                    Text("Accept to move this chat into your primary inbox, or delete the request.")
                        .font(.caption)
                        .foregroundStyle(Theme.inkMuted)
                    HStack(spacing: 12) {
                        Button("Delete") {
                            Task { await declinePendingRequest() }
                        }
                        .buttonStyle(.bordered)
                        Button("Accept") {
                            Task { await acceptPendingRequest() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accentBright)
                    }
                }
                .padding(Theme.pagePadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surfaceMuted)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(Theme.danger)
                    .padding(.horizontal)
            }

            // Hubs continuous mini chrome — FIXED under the thread.
            // Video itself stays in GlobalHubPlaybackLayer (embedsVideo: false) so
            // expand/minimize never restarts the AVPlayer.
            if let hubPost = appState.hubPlaybackPost, !appState.hubPlaybackExpanded {
                YouTubeMiniPlayerBar(
                    post: hubPost,
                    onExpand: {
                        appState.expandHubPlayback()
                    },
                    onClose: {
                        appState.stopHubPlayback()
                    },
                    embedsVideo: false,
                    // Continuous film + chrome come from GlobalHubPlaybackLayer.
                    showsChrome: false,
                    isPlaying: Binding(
                        get: { appState.hubPlaybackPlaying },
                        set: { appState.hubPlaybackPlaying = $0 }
                    ),
                    isMuted: Binding(
                        get: { appState.hubPlaybackMuted },
                        set: { appState.hubPlaybackMuted = $0 }
                    )
                )
                // Video hole reports HubContinuousVideoSlotKey from YouTubeMiniPlayerBar (embedsVideo: false).
                .padding(.bottom, 0)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Optional share-card mini (user-docked) — same fixed band under messages.
            if let share = chatMiniShare, appState.hubPlaybackPost == nil {
                ChatFixedMiniPlayer(
                    share: share,
                    isPlaying: $chatMiniPlaying,
                    isExpanded: $chatMiniExpanded,
                    onClose: {
                        chatMiniPlaying = false
                        chatMiniShare = nil
                        chatMiniExpanded = false
                    },
                    onOpenDestination: {
                        openShareDestination(share)
                    }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            composerBar
        }
        .animation(.easeInOut(duration: 0.22), value: appState.hubPlaybackPost?.id)
        .animation(.easeInOut(duration: 0.22), value: chatMiniShare?.postID)
        .screenBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.canvas, for: .navigationBar)
        .scrollDismissesKeyboard(.interactively)
        // Embedded Masquerade chat uses MasqueradePushChrome (Back → Inbox); hide system bar.
        .toolbar(usesMasqueradeChatChrome && appState.selectedTab == .anonymous ? .hidden : .automatic, for: .navigationBar)
        .toolbar {
            if !(usesMasqueradeChatChrome && appState.selectedTab == .anonymous) {
                ToolbarItem(placement: .principal) {
                    Button {
                        openOtherProfile()
                    } label: {
                        HStack(spacing: 8) {
                            if let other = otherMember {
                                // Masquerade toolbar: avatar only for official @matterya.
                                if !usesMasqueradeChatChrome || isOfficialMatteryaPeer(other) {
                                    AvatarView(
                                        url: other.avatarURL,
                                        seed: other.username ?? other.userID,
                                        size: 28
                                    )
                                }
                            }
                            HStack(spacing: 5) {
                                Text(masqueradeToolbarTitle)
                                    .font(.headline)
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                                if otherMember.map(isOfficialMatteryaPeer) == true {
                                    MatteryaVerifiedBadge(size: 15)
                                }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(masqueradeToolbarTitle) profile")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task { await callManager.startCall(conversationID: conversation.id, kind: .audio, peer: otherMember) }
                    } label: {
                        Image(systemName: "phone.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(callManager.canStartCall ? Theme.ink : Theme.inkMuted)
                    }
                    .disabled(!callManager.canStartCall)

                    Button {
                        Task { await callManager.startCall(conversationID: conversation.id, kind: .video, peer: otherMember) }
                    } label: {
                        Image(systemName: "video.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(callManager.canStartCall ? Theme.ink : Theme.inkMuted)
                    }
                    .disabled(!callManager.canStartCall)
                }
            }
        }
        .task(id: conversation.id) {
            // Keep hubs mini playing for the whole chat session.
            if appState.hubPlaybackPost != nil {
                appState.hubPlaybackPlaying = true
            }
            // Seed from conversation members while the network refresh loads.
            if peerLastReadAt == nil, let me = currentUserID {
                peerLastReadAt = conversation.otherMember(currentUserID: me)?.lastReadAt
            }
            // Never block chat open / send on call WebSocket — warm signaling in parallel.
            Task { await callManager.ensureSignalingReady() }
            // Sparks is an overlay over Chat — `.task` can re-enter after close.
            // Never re-block the thread with a full load when rows are already painted.
            if messages.isEmpty {
                await loadMessages()
            } else {
                Task { await silentRefreshMessages() }
            }
            // Silent receive + read receipts while this chat is open.
            await pollOpenConversation()
        }
        .alert("Call unavailable", isPresented: Binding(
            get: { callManager.errorMessage != nil && !callManager.showUI },
            set: { if !$0 { callManager.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {
                callManager.errorMessage = nil
            }
        } message: {
            Text(callManager.errorMessage ?? "Calling is unavailable right now.")
        }
        .onReceive(NotificationCenter.default.publisher(for: .conversationMessagesDidChange)) { notification in
            guard let conversationID = notification.userInfo?["conversationId"] as? String,
                  conversationID == conversation.id
            else { return }
            // Instant paint from memory (call log after hangup lands here before network).
            if let cached = MessagesService.shared.cachedMessages(for: conversationID), !cached.isEmpty {
                messages = cached
                requestScrollToBottom()
            }
            Task {
                await loadMessages()
                await refreshPeerReadReceipt()
                // Light clear only — avoid re-fetching the full notifications list every message.
                await PushNotificationService.shared.clearDeliveredNotifications(
                    forConversation: conversation.id
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .conversationMediaDidHydrate)) { notification in
            guard let conversationID = notification.userInfo?["conversationId"] as? String,
                  conversationID == conversation.id,
                  let cached = MessagesService.shared.cachedMessages(for: conversationID),
                  !cached.isEmpty
            else { return }
            // Media URLs arrived — swap in without another GraphQL round-trip.
            messages = cached
        }
        .onAppear {
            Task { await refreshPeerReadReceipt() }
        }
        .onDisappear {
            chatMiniPlaying = false
        }
    }

    // MARK: - Share routing (card tap)

    /// Card / arrow → Sparks, Hubs watch, or post. Never autoplay.
    private func openOtherProfile() {
        guard let other = otherMember else { return }
        appState.openPublicProfile(username: other.username, userID: other.userID)
    }

    /// Masquerade Inbox opens land on Messages tab — keep handle-only chrome via this flag.
    private var usesMasqueradeChatChrome: Bool {
        appState.selectedTab == .anonymous || appState.masqueradeChatChrome
    }

    private var masqueradeToolbarTitle: String {
        guard usesMasqueradeChatChrome else { return title }
        if let other = otherMember, isOfficialMatteryaPeer(other) {
            return title
        }
        if let handle = otherMember?.username?.trimmingCharacters(in: .whitespacesAndNewlines),
           !handle.isEmpty {
            return "@\(handle)"
        }
        return title
    }

    /// Official @matterya only — verified badge alone is not enough for an avatar.
    private func isOfficialMatteryaPeer(_ author: PostAuthor) -> Bool {
        let handle = (author.username ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return handle == "matterya"
    }

    /// Official Matterya — only sender that keeps an avatar inside Masquerade chrome.
    private func isOfficialMatteryaSender(_ message: Message) -> Bool {
        let handle = (message.sender?.username ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if handle == "matterya" { return true }
        if let other = otherMember, other.userID == message.senderID {
            return isOfficialMatteryaPeer(other)
        }
        // Fallback when sender payload omitted username but peer is Matterya.
        if handle.isEmpty, let other = otherMember, isOfficialMatteryaPeer(other), !message.senderID.isEmpty {
            return other.userID == message.senderID
        }
        return false
    }

    private func bubbleUsernameHeader(for message: Message, isMine: Bool) -> String {
        if isMine {
            let handle = AnonymousStore.shared.displayUsername
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !handle.isEmpty { return "@\(handle)" }
            return "You"
        }
        if let name = message.sender?.username?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return "@\(name)"
        }
        if let name = message.sender?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let other = otherMember {
            if let u = other.username, !u.isEmpty { return "@\(u)" }
            if let d = other.displayName, !d.isEmpty { return d }
        }
        return "Matterya"
    }

    private func bubbleAvatarURL(for message: Message, isMine: Bool) -> String? {
        if isMine {
            return appState.currentProfile?.avatarURL
        }
        return message.sender?.avatarURL ?? otherMember?.avatarURL
    }

    private func bubbleAvatarSeed(for message: Message, isMine: Bool) -> String {
        if isMine {
            return appState.currentProfile?.username
                ?? appState.currentProfile?.userID
                ?? currentUserID
                ?? "me"
        }
        return message.sender?.username
            ?? message.sender?.userID
            ?? otherMember?.username
            ?? message.senderID
    }

    private func openSenderProfile(_ message: Message) {
        if message.senderID == currentUserID {
            appState.openProfileFromMenu()
            return
        }
        if let sender = message.sender, !sender.userID.isEmpty {
            appState.openPublicProfile(username: sender.username, userID: sender.userID)
            return
        }
        if let other = otherMember, other.userID == message.senderID {
            openOtherProfile()
            return
        }
        let sid = message.senderID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else { return }
        appState.openPublicProfile(username: nil, userID: sid)
    }

    private func openShareDestination(_ share: Message.ShareInfo) {
        chatMiniPlaying = false
        ChatShareRouting.open(share, appState: appState)
    }

    /// Silent message + read-receipt poll while the thread is open (no spinner / error flash).
    private func pollOpenConversation() async {
        var ticks = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            // Skip while a send is in flight so pending bubbles aren't raced.
            if isSending { continue }
            await silentRefreshMessages()
            ticks += 1
            // Read receipts can be slower — every ~12s.
            if ticks % 2 == 0 {
                await refreshPeerReadReceipt()
            }
        }
    }

    private func silentRefreshMessages() async {
        do {
            let localHold = await MainActor.run { () -> [Message] in
                messages.filter {
                    $0.id.hasPrefix("pending-") || $0.id.hasPrefix("local-call-")
                }
            }
            // Text-only poll — media signing on every 6s tick was hitching Chat after Sparks.
            let loaded = try await MessagesService.shared.listMessages(
                conversationID: conversation.id,
                limit: 40,
                hydrateMedia: false
            )
            await MainActor.run {
                var next = loaded
                for local in localHold {
                    let already = next.contains(where: { $0.id == local.id })
                        || (local.isCallLog && next.contains(where: {
                            $0.isCallLog
                                && $0.body == local.body
                                && $0.senderID == local.senderID
                        }))
                    if !already {
                        next.append(local)
                    }
                }
                // Preserve already-signed media URLs from the painted thread.
                if let current = MessagesService.shared.cachedMessages(for: conversation.id) {
                    let signed = Dictionary(
                        uniqueKeysWithValues: current.compactMap { m -> (String, String)? in
                            guard let url = m.mediaURL, !url.isEmpty else { return nil }
                            return (m.id, url)
                        }
                    )
                    if !signed.isEmpty {
                        next = next.map { m in
                            guard m.mediaURL == nil || m.mediaURL?.isEmpty == true,
                                  let url = signed[m.id]
                            else { return m }
                            return Message(
                                id: m.id,
                                conversationID: m.conversationID,
                                senderID: m.senderID,
                                body: m.body,
                                mediaType: m.mediaType,
                                mediaPath: m.mediaPath,
                                mediaURL: url,
                                mediaName: m.mediaName,
                                createdAt: m.createdAt,
                                updatedAt: m.updatedAt,
                                sender: m.sender
                            )
                        }
                    }
                }
                let previousIDs = Set(messages.map(\.id))
                let grew = next.contains { !previousIDs.contains($0.id) }
                messages = next
                MessagesService.shared.storeMessages(
                    next,
                    peerReadAt: peerLastReadAt,
                    for: conversation.id
                )
                if grew {
                    requestScrollToBottom()
                }
            }
        } catch {
            // Silent — network blips must not paint thread errors.
        }
    }

    private func refreshPeerReadReceipt() async {
        guard let me = currentUserID else { return }
        guard let refreshed = try? await MessagesService.shared.getConversationById(conversation.id) else {
            return
        }
        let peerRead = refreshed.otherMember(currentUserID: me)?.lastReadAt
        await MainActor.run {
            if peerRead != peerLastReadAt {
                withAnimation(.easeInOut(duration: 0.2)) {
                    peerLastReadAt = peerRead
                }
            }
        }
    }

    /// Always pin the thread to the newest message (open + after load + after send).
    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool = true) {
        let lastID = visibleMessages.last?.id
        func perform() {
            // Prefer last message id (more reliable with LazyVStack than a trailing spacer alone).
            if let lastID {
                proxy.scrollTo(lastID, anchor: .bottom)
            }
            proxy.scrollTo("chat-bottom", anchor: .bottom)
        }
        if animated {
            withAnimation(.easeOut(duration: 0.15)) { perform() }
        } else {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { perform() }
        }
        // Layout passes after images / network replace — re-pin without animation.
        DispatchQueue.main.async {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { perform() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { perform() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { perform() }
        }
    }

    private func requestScrollToBottom() {
        scrollToBottomToken += 1
    }

    private func replyAuthorName(for message: Message) -> String? {
        guard let targetID = message.replyInfo?.targetID else { return nil }
        if let target = messages.first(where: { $0.id == targetID }) {
            return target.sender?.displayName
                ?? target.sender?.username
                ?? "Message"
        }
        return "Message"
    }

    private var composerBar: some View {
        // Tight stack — WhatsApp/IG style: reply chip sits flush above the field (no 16+10 gap).
        VStack(alignment: .leading, spacing: 6) {
            if let replyingTo {
                HStack(alignment: .center, spacing: 8) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(Theme.accent.opacity(0.55))
                        .frame(width: 2, height: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Replying to \(replyingTo.sender?.displayName ?? replyingTo.sender?.username ?? "Message")")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Text(replyingTo.previewText)
                            .font(.caption2)
                            .foregroundStyle(Theme.inkSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button {
                        self.replyingTo = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.inkMuted)
                            .frame(width: 28, height: 28)
                            .background(Theme.matteDeep, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel reply")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Theme.canvasMuted, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, Theme.pagePadding)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let pendingMediaImage {
                HStack(spacing: 12) {
                    Image(uiImage: pendingMediaImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 120, height: 80)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                    Button("Remove", role: .destructive) {
                        clearPendingMedia()
                    }
                    .font(.subheadline.weight(.semibold))

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Theme.pagePadding)
            }

            HStack(spacing: 10) {
                PhotosPicker(selection: $selectedPhoto, matching: .images) {
                    Image(systemName: "photo.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 40, height: 40)
                        .background(Theme.matteDeep, in: Circle())
                        .overlay(Circle().stroke(Theme.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add photo")
                .onChange(of: selectedPhoto) { _, item in
                    Task { await loadPendingMedia(item) }
                }

                TextField(replyingTo == nil ? "Message…" : "Write a reply…", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($composerFocused)
                    .submitLabel(.done)
                    .onSubmit {
                        composerFocused = false
                        Keyboard.dismiss()
                    }
                    .padding(12)
                    .background(Theme.canvasMuted, in: RoundedRectangle(cornerRadius: Theme.controlRadius))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.controlRadius)
                            .stroke(Theme.border, lineWidth: 0.5)
                    )

                Button {
                    Task { await sendMessage() }
                } label: {
                    Image(systemName: isSending ? "hourglass" : "paperplane.fill")
                        .foregroundStyle(Theme.paper)
                        .padding(12)
                        .background(canSend && !isSending ? Theme.ink : Theme.inkMuted, in: Circle())
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .disabled(isSending || !canSend)
            }
            .padding(.horizontal, Theme.pagePadding)
        }
        .padding(.top, replyingTo == nil ? Theme.pagePadding : 8)
        .padding(.bottom, Theme.pagePadding)
        .animation(.easeOut(duration: 0.18), value: replyingTo?.id)
        .background(Theme.surface)
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Theme.border), alignment: .top)
    }

    /// Swipe / context-menu Reply — focus the field immediately (no dead air before typing).
    private func beginComposerReply(to message: Message) {
        withAnimation(.easeOut(duration: 0.18)) {
            replyingTo = message
        }
        DispatchQueue.main.async {
            composerFocused = true
        }
    }

    private func acceptPendingRequest() async {
        do {
            _ = try await MessagesService.shared.acceptMessageRequest(conversationID: conversation.id)
            pendingRequest = false
            appState.showToast("Request accepted", style: .success)
        } catch {
            appState.showToast(error.localizedDescription, style: .error)
        }
    }

    private func declinePendingRequest() async {
        do {
            _ = try await MessagesService.shared.declineMessageRequest(conversationID: conversation.id)
            pendingRequest = false
            appState.showToast("Request deleted", style: .info)
            appState.closeConversation(id: conversation.id)
        } catch {
            appState.showToast(error.localizedDescription, style: .error)
        }
    }

    private func loadMessages() async {
        let hadLocalMessages = !messages.isEmpty
        // Only block the UI with a spinner on a cold open (no cache / no local rows).
        if !hadLocalMessages {
            await MainActor.run { isLoading = true }
        }
        do {
            // Keep optimistic call logs / pending sends while network confirms.
            let localHold = await MainActor.run { () -> [Message] in
                var hold = messages.filter {
                    $0.id.hasPrefix("pending-") || $0.id.hasPrefix("local-call-")
                }
                if let cached = MessagesService.shared.cachedMessages(for: conversation.id) {
                    for m in cached where m.id.hasPrefix("local-call-") || m.id.hasPrefix("pending-") {
                        if !hold.contains(where: { $0.id == m.id }) {
                            hold.append(m)
                        }
                    }
                }
                return hold
            }
            // Text-first: do not wait on conversation metadata or media signing.
            let loaded = try await MessagesService.shared.listMessages(
                conversationID: conversation.id,
                limit: 40,
                hydrateMedia: true
            )
            await MainActor.run {
                var next = loaded
                for local in localHold {
                    let already = next.contains(where: { $0.id == local.id })
                        || (local.isCallLog && next.contains(where: {
                            $0.isCallLog
                                && $0.body == local.body
                                && $0.senderID == local.senderID
                        }))
                    if !already {
                        next.append(local)
                    }
                }
                messages = next
                errorMessage = nil
                isLoading = false
                MessagesService.shared.storeMessages(next, for: conversation.id)
                requestScrollToBottom()
            }
            // Peer read + banners after paint — never on the open critical path.
            Task { await refreshPeerReadReceipt() }
            try? await Task.sleep(nanoseconds: 60_000_000)
            await MainActor.run { requestScrollToBottom() }
            await PushNotificationService.shared.clearDeliveredNotifications(forConversation: conversation.id)
            // listMessages advanced last_read_at — refresh Messages tab badge (clear may have raced).
            await appState.refreshUnreadCounts()
            await appState.syncAppIconBadge()
        } catch {
            await MainActor.run {
                // Keep disk/memory cache on timeout — never leave an empty forever-spinner.
                if !hadLocalMessages {
                    if let cached = MessagesService.shared.cachedMessages(for: conversation.id),
                       !cached.isEmpty {
                        messages = cached
                        errorMessage = nil
                    } else {
                        errorMessage = "Couldn't load messages. Pull to retry."
                    }
                }
                isLoading = false
            }
        }
    }

    private func loadPendingMedia(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        do {
            guard let raw = try await item.loadTransferable(type: Data.self) else {
                throw MediaError.uploadFailed("Could not read image data.")
            }
            guard let image = UIImage(data: raw), let jpeg = image.jpegData(compressionQuality: 0.86) else {
                throw MediaError.uploadFailed("Could not prepare image for upload.")
            }
            pendingMediaData = jpeg
            pendingMediaImage = UIImage(data: jpeg)
            selectedPhoto = nil
            errorMessage = nil
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            clearPendingMedia()
        }
    }

    private func clearPendingMedia() {
        pendingMediaData = nil
        pendingMediaImage = nil
        selectedPhoto = nil
    }

    private func sendMessage() async {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }

        let body: String
        if let replyingTo, !trimmed.isEmpty {
            body = Message.buildReplyBody(target: replyingTo, body: trimmed)
        } else {
            body = trimmed
        }

        isSending = true
        errorMessage = nil
        defer { isSending = false }

        let sendT0 = Date().timeIntervalSince1970
        let mediaData = pendingMediaData
        let placeholderID = "pending-\(UUID().uuidString)"
        let localMediaURL: String? = {
            guard let mediaData else { return nil }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("chat-pending-\(placeholderID).jpg")
            try? mediaData.write(to: url, options: .atomic)
            return url.absoluteString
        }()
        let now = ISO8601DateFormatter().string(from: Date())
        let placeholder = Message(
            id: placeholderID,
            conversationID: conversation.id,
            senderID: currentUserID ?? "",
            body: body,
            mediaType: mediaData == nil ? nil : "image",
            mediaPath: nil,
            mediaURL: localMediaURL,
            mediaName: mediaData == nil ? nil : "image.jpg",
            createdAt: now,
            updatedAt: now,
            sender: nil
        )
        messages.append(placeholder)
        persistMessageCache()
        requestScrollToBottom()
        // Local bubble on screen — butter-smooth target < 50 ms.
        let localMs = max(0, Int((Date().timeIntervalSince1970 - sendT0) * 1000))
        PerformanceTelemetry.record(
            name: "message_local_visible",
            surface: "messages",
            durationMs: localMs,
            t0: sendT0,
            ok: true
        )
        draft = ""
        let savedReply = replyingTo
        let savedMediaData = mediaData
        let savedMediaImage = pendingMediaImage
        clearPendingMedia()
        replyingTo = nil
        composerFocused = false
        Keyboard.dismiss()

        do {
            if let data = savedMediaData {
                let upload = try await MediaService.shared.uploadMessageMedia(
                    data: data,
                    conversationID: conversation.id,
                    fileName: "image.jpg",
                    mimeType: "image/jpeg"
                )
                let message = try await MessagesService.shared.sendMessage(
                    conversationID: conversation.id,
                    body: body,
                    mediaType: "image",
                    mediaPath: upload.path,
                    mediaName: upload.name,
                    mediaMime: upload.mime,
                    mediaSize: upload.size
                )
                replacePendingMessage(id: placeholderID, with: message)
                if let localMediaURL, let fileURL = URL(string: localMediaURL) {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            } else {
                let message = try await MessagesService.shared.sendMessage(conversationID: conversation.id, body: body)
                replacePendingMessage(id: placeholderID, with: message)
            }
            notifyConversationChanged()
            requestScrollToBottom()
            let ackMs = max(0, Int((Date().timeIntervalSince1970 - sendT0) * 1000))
            PerformanceTelemetry.record(
                name: "message_server_ack",
                surface: "messages",
                durationMs: ackMs,
                t0: sendT0,
                ok: true
            )
            if let refreshed = try? await MessagesService.shared.getConversationById(conversation.id) {
                peerLastReadAt = refreshed.otherMember(currentUserID: currentUserID ?? "")?.lastReadAt
                persistMessageCache()
            }
        } catch {
            messages.removeAll { $0.id == placeholderID }
            persistMessageCache()
            if let localMediaURL, let fileURL = URL(string: localMediaURL) {
                try? FileManager.default.removeItem(at: fileURL)
            }
            draft = body
            replyingTo = savedReply
            if let savedMediaData {
                pendingMediaData = savedMediaData
                pendingMediaImage = savedMediaImage
            }
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func replacePendingMessage(id: String, with message: Message) {
        if let index = messages.firstIndex(where: { $0.id == id }) {
            messages[index] = message
        } else {
            messages.append(message)
        }
        persistMessageCache()
    }

    private func persistMessageCache() {
        MessagesService.shared.storeMessages(
            messages,
            peerReadAt: peerLastReadAt,
            for: conversation.id
        )
    }

    private func notifyConversationChanged() {
        persistMessageCache()
        NotificationCenter.default.post(
            name: .conversationMessagesDidChange,
            object: nil,
            userInfo: ["conversationId": conversation.id]
        )
    }

    private func toggleMessageLike(_ message: Message) async {
        let liked = reactionSummaries[message.id]?.likedByMe ?? false
        await sendReaction(to: message, emoji: "❤", active: !liked)
    }

    private func reactToMessage(_ message: Message, emoji: String) async {
        let normalized = MessageReactionIndex.normalizeEmoji(emoji)
        let mine = reactionSummaries[message.id]?.myEmoji
        let active = mine != normalized
        await sendReaction(to: message, emoji: normalized, active: active)
    }

    private func sendReaction(to message: Message, emoji: String, active: Bool) async {
        guard !message.id.hasPrefix("pending-") else { return }
        let body = Message.buildReactionBody(targetID: message.id, emoji: emoji, active: active)
        do {
            let reaction = try await MessagesService.shared.sendMessage(
                conversationID: conversation.id,
                body: body
            )
            messages.append(reaction)
            notifyConversationChanged()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func unsendMessage(_ message: Message) async {
        guard message.senderID == currentUserID, !message.id.hasPrefix("pending-") else { return }
        do {
            let deleted = try await MessagesService.shared.deleteMessage(message.id)
            guard deleted else { return }
            messages.removeAll { $0.id == message.id }
            HiddenMessagesStore.unhide(conversationID: conversation.id, messageID: message.id)
            notifyConversationChanged()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func removeMessageLocally(_ message: Message) {
        HiddenMessagesStore.hide(conversationID: conversation.id, messageID: message.id)
    }

    private func reportMessage(_ message: Message, reason: String) async {
        guard !message.id.hasPrefix("pending-") else { return }
        do {
            let ok = try await MessagesService.shared.reportMessage(message.id, reason: reason)
            await MainActor.run {
                appState.showToast(
                    ok ? "Message reported. Thank you." : "Could not report message.",
                    style: ok ? .info : .error
                )
            }
        } catch {
            await MainActor.run {
                appState.showToast(
                    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                    style: .error
                )
            }
        }
    }
}

private struct MessageReactionSummary {
    var emojiCounts: [String: Int] = [:]
    var likedByMe = false
    var myEmoji: String?
}

private enum MessageReactionIndex {
    static let quickEmojis = ["❤️", "😂", "👍", "😮", "😢", "🔥"]

    static func normalizeEmoji(_ emoji: String) -> String {
        let trimmed = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "❤️" { return "❤" }
        return trimmed.isEmpty ? "❤" : trimmed
    }

    static func build(from messages: [Message], currentUserID: String?) -> [String: MessageReactionSummary] {
        var perTarget: [String: [String: (emoji: String, state: Int)]] = [:]

        for message in messages {
            guard let reaction = message.reactionInfo else { continue }
            let targetID = reaction.targetID
            let senderID = message.senderID
            guard !targetID.isEmpty, !senderID.isEmpty else { continue }
            perTarget[targetID, default: [:]][senderID] = (
                normalizeEmoji(reaction.emoji),
                reaction.isActive ? 1 : 0
            )
        }

        var result: [String: MessageReactionSummary] = [:]
        for (targetID, userReactions) in perTarget {
            var summary = MessageReactionSummary()
            for (userID, entry) in userReactions where entry.state == 1 {
                summary.emojiCounts[entry.emoji, default: 0] += 1
                if userID == currentUserID {
                    summary.myEmoji = entry.emoji
                    summary.likedByMe = entry.emoji == "❤"
                }
            }
            if !summary.emojiCounts.isEmpty {
                result[targetID] = summary
            }
        }
        return result
    }
}

@MainActor
private enum HiddenMessagesStore {
    private static var storageKey: String {
        "conversation.hiddenMessages.\(AuthService.shared.currentUser?.id ?? "anonymous")"
    }

    static func isHidden(conversationID: String, messageID: String) -> Bool {
        hiddenIDs(for: conversationID).contains(messageID)
    }

    static func hide(conversationID: String, messageID: String) {
        var bucket = load()
        var ids = bucket[conversationID] ?? []
        ids.insert(messageID)
        bucket[conversationID] = ids
        save(bucket)
    }

    static func unhide(conversationID: String, messageID: String) {
        var bucket = load()
        var ids = bucket[conversationID] ?? []
        ids.remove(messageID)
        bucket[conversationID] = ids
        save(bucket)
    }

    private static func hiddenIDs(for conversationID: String) -> Set<String> {
        load()[conversationID] ?? []
    }

    private static func load() -> [String: Set<String>] {
        guard let raw = UserDefaults.standard.dictionary(forKey: storageKey) as? [String: [String]] else {
            return [:]
        }
        return raw.mapValues(Set.init)
    }

    private static func save(_ bucket: [String: Set<String>]) {
        let raw = bucket.mapValues(Array.init)
        UserDefaults.standard.set(raw, forKey: storageKey)
    }
}

private struct MessageBubble: View {
    @Environment(AppState.self) private var appState

    let message: Message
    let isMine: Bool
    let peerLastReadAt: String?
    /// True only for the latest of my messages the recipient has read — shows "Read · time".
    var isLastReadByPeer: Bool = false
    let reactionSummary: MessageReactionSummary?
    let replyAuthorName: String?
    /// Avatar at cluster start (both sides in normal Messages).
    var showSenderAvatar: Bool = false
    /// Masquerade: light username above the bubble instead of avatars.
    var showUsernameHeader: Bool = false
    var usernameHeader: String = ""
    var avatarURL: String? = nil
    var avatarSeed: String = ""
    let onReply: () -> Void
    let onLike: () -> Void
    let onReact: (String) -> Void
    let onUnsend: () -> Void
    let onRemoveLocally: () -> Void
    var onReport: ((String) -> Void)? = nil
    var onOpenShare: ((Message.ShareInfo) -> Void)? = nil
    var onOpenSender: (() -> Void)? = nil

    @State private var resolvedImageURL: URL?
    /// Blocks share-card open right after Reply (swipe / context menu) so Sparks does not launch.
    @State private var suppressShareOpenUntil: Date = .distantPast
    @State private var showsStatusDetail = false
    @State private var swipeOffset: CGFloat = 0
    @State private var showImageLightbox = false
    @State private var showReportConfirm = false

    private let avatarSlot: CGFloat = 34

    var body: some View {
        if message.isCallLog {
            callLogBubble
        } else {
            chatBubble
        }
    }

    private var callLogBubble: some View {
        VStack(spacing: 4) {
            HStack(spacing: 10) {
                line
                HStack(spacing: 6) {
                    Image(systemName: callLogIcon)
                        .font(.system(size: 12, weight: .semibold))
                    Text(message.displayText ?? message.previewText)
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(Theme.inkMuted)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Theme.canvasMuted, in: Capsule())
                line
            }

            if !message.timestampLabel.isEmpty {
                Text(message.timestampLabel)
                    .font(.caption2)
                    .foregroundStyle(Theme.inkMuted)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private var line: some View {
        Rectangle()
            .fill(Theme.border)
            .frame(height: 0.5)
            .frame(maxWidth: .infinity)
    }

    private var callLogIcon: String {
        guard let log = Message.parseCallLog(message.body) else { return "phone.fill" }
        return log.kind == "video" ? "video.fill" : "phone.fill"
    }

    private var chatBubble: some View {
        ZStack(alignment: isMine ? .trailing : .leading) {
            if swipeOffset < -18 {
                HStack {
                    Spacer()
                    Label("Reply", systemImage: "arrowshape.turn.up.left.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.trailing, 12)
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                if !isMine {
                    if showSenderAvatar {
                        senderAvatarSlot
                    } else if !showUsernameHeader {
                        // Normal Messages: keep column aligned under a prior avatar.
                        Color.clear.frame(width: avatarSlot, height: avatarSlot)
                    }
                }
                if isMine { Spacer(minLength: 40) }
                VStack(alignment: isMine ? .trailing : .leading, spacing: 4) {
                    if showUsernameHeader, !usernameHeader.isEmpty {
                        Text(usernameHeader)
                            .font(.caption)
                            .foregroundStyle(Theme.inkMuted)
                            .padding(.horizontal, 4)
                    }
                    bubbleContent
                    reactionStrip
                    messageMeta
                        // Status detail toggle lives on the timestamp row only —
                        // never on the whole bubble (that stole share-card taps).
                        .onTapGesture {
                            showsStatusDetail.toggle()
                        }
                        .onTapGesture(count: 2) {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            onLike()
                        }
                }
                if isMine {
                    if showSenderAvatar {
                        senderAvatarSlot
                    } else if !showUsernameHeader {
                        Color.clear.frame(width: avatarSlot, height: avatarSlot)
                    }
                }
                if !isMine { Spacer(minLength: 40) }
            }
            .offset(x: swipeOffset)
        }
        .simultaneousGesture(swipeToReplyGesture)
        .contextMenu {
            // Clean WhatsApp/iMessage-style actions (theme via system menu + SF Symbols).
            Button { beginReply() } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onLike()
            } label: {
                Label("Like", systemImage: "heart")
            }
            Menu {
                ForEach(MessageReactionIndex.quickEmojis, id: \.self) { emoji in
                    Button(emoji) { onReact(emoji) }
                }
            } label: {
                Label("React", systemImage: "face.smiling")
            }
            if let text = message.displayText, !text.isEmpty {
                Button {
                    UIPasteboard.general.string = text
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
            Divider()
            if isMine {
                Button(role: .destructive) {
                    onUnsend()
                } label: {
                    Label("Unsend for Everyone", systemImage: "arrow.uturn.backward.circle")
                }
            } else if onReport != nil {
                Button(role: .destructive) {
                    showReportConfirm = true
                } label: {
                    Label("Report", systemImage: "flag")
                }
            }
            Button(role: .destructive) {
                onRemoveLocally()
            } label: {
                Label("Remove from This Device", systemImage: "trash")
            }
        }
        .matteryaReportDialog("Report message", isPresented: $showReportConfirm) { reason in
            onReport?(reason)
        }
        .task(id: message.mediaPath) {
            await resolveImageURLIfNeeded()
        }
    }

    @ViewBuilder
    private var senderAvatarSlot: some View {
        if showSenderAvatar {
            Button {
                onOpenSender?()
            } label: {
                AvatarView(
                    url: avatarURL,
                    seed: avatarSeed.isEmpty ? message.senderID : avatarSeed,
                    size: avatarSlot
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open profile")
        } else {
            Color.clear.frame(width: avatarSlot, height: avatarSlot)
        }
    }

    private var swipeToReplyGesture: some Gesture {
        DragGesture(minimumDistance: 18, coordinateSpace: .local)
            .onChanged { value in
                let horizontal = value.translation.width
                let vertical = abs(value.translation.height)
                guard abs(horizontal) > vertical else { return }
                if horizontal < 0 {
                    swipeOffset = max(horizontal, -72)
                }
            }
            .onEnded { value in
                if value.translation.width < -56 {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    beginReply()
                }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                    swipeOffset = 0
                }
            }
    }

    /// Reply wins over share-card open (Spark/Hubs) for a short window after the gesture.
    private func beginReply() {
        suppressShareOpenUntil = Date().addingTimeInterval(0.55)
        onReply()
    }

    private func openShareIfAllowed(_ share: Message.ShareInfo) {
        guard Date() >= suppressShareOpenUntil, abs(swipeOffset) < 10 else { return }
        onOpenShare?(share)
    }

    @ViewBuilder
    private var reactionStrip: some View {
        if let reactionSummary, !reactionSummary.emojiCounts.isEmpty {
            HStack(spacing: 6) {
                ForEach(reactionSummary.emojiCounts.keys.sorted(), id: \.self) { emoji in
                    let count = reactionSummary.emojiCounts[emoji] ?? 0
                    Text(count > 1 ? "\(displayEmoji(emoji)) \(count)" : displayEmoji(emoji))
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.canvasMuted, in: Capsule())
                }
            }
        }
    }

    private func displayEmoji(_ emoji: String) -> String {
        emoji == "❤" ? "❤️" : emoji
    }

    @ViewBuilder
    private var messageMeta: some View {
        VStack(alignment: isMine ? .trailing : .leading, spacing: 2) {
            HStack(spacing: 5) {
                if !message.timestampLabel.isEmpty {
                    Text(message.timestampLabel)
                }
                if message.isEdited {
                    Text("Edited")
                        .fontWeight(.semibold)
                }
            }
            .font(.caption2)
            .foregroundStyle(Theme.inkMuted)

            // Word only under the last message the recipient has read — no ticks.
            if isMine, isLastReadByPeer, isReadByPeer {
                Text("Read")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Theme.inkMuted)
                    .accessibilityLabel("Read by recipient")
            }

            if showsStatusDetail, !isMine, !RelativeTime.formatDateTime(message.createdAt).isEmpty {
                Text(RelativeTime.formatDateTime(message.createdAt))
                    .font(.caption2)
                    .foregroundStyle(Theme.inkMuted)
            }
        }
    }

    private var isPending: Bool {
        message.id.hasPrefix("pending-")
    }

    private var isReadByPeer: Bool {
        guard isMine,
              !isPending,
              let peerLastReadAt,
              let readDate = RelativeTime.parseDate(peerLastReadAt),
              let created = RelativeTime.parseDate(message.createdAt),
              readDate.timeIntervalSince(created) >= -2
        else { return false }
        return true
    }

    @ViewBuilder
    private var bubbleContent: some View {
        VStack(alignment: isMine ? .trailing : .leading, spacing: 8) {
            if let reply = message.replyInfo {
                replyPreview(reply)
            }

            // Shared hub / post / spark card — whole card opens destination (no play button).
            if let share = message.shareInfo {
                ChatShareCard(
                    share: share,
                    isMine: isMine,
                    onOpen: { openShareIfAllowed(share) }
                )
            }

            // Native video attachment — open via share routing when possible.
            if message.shareInfo == nil, message.hasVideoMedia {
                chatAttachedVideoThumb
            }

            if message.hasImage, message.shareInfo == nil {
                messageImage
            }

            if let text = message.displayText {
                // Always ink on paper — accentBright is matte/off-white, so white text was invisible.
                // `**bold**` markers render as bold (composer rich controls can come later).
                MatteryaRichText(text: text, font: .subheadline, color: Theme.ink)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(isMine ? Theme.matteDeep : Theme.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Theme.border.opacity(isMine ? 0.55 : 0.85), lineWidth: 0.5)
                    )
            }
        }
        .padding(message.hasImage && message.shareInfo == nil && !message.hasVideoMedia ? 4 : 0)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    message.hasImage && message.shareInfo == nil && !message.hasVideoMedia
                        ? (isMine ? Theme.matteDeep.opacity(0.55) : Theme.surface)
                        : Color.clear
                )
        )
        .fullScreenCover(isPresented: $showImageLightbox) {
            if let url = resolvedImageURL ?? message.mediaURL.flatMap(URL.init(string:)) {
                ChatImageLightbox(url: url)
            }
        }
    }

    /// Direct video attachment thumb — no play chrome; tap opens as a share destination.
    @ViewBuilder
    private var chatAttachedVideoThumb: some View {
        let cardW: CGFloat = YouTubeMiniPlayerBar.videoWidth
        let cardH: CGFloat = YouTubeMiniPlayerBar.videoHeight
        let rawURL = resolvedImageURL
            ?? MediaURLResolver.resolve(message.mediaURL)
            ?? message.mediaURL.flatMap(URL.init(string:))
        ZStack {
            Theme.canvasDeep
            Image(systemName: "film")
                .font(.title3)
                .foregroundStyle(Theme.inkMuted)
        }
        .frame(width: cardW, height: cardH)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture {
            guard let rawURL else { return }
            let share = Message.ShareInfo(
                kind: .post,
                postID: message.id,
                title: "Video",
                bodyText: nil,
                authorName: message.sender?.displayName,
                authorID: message.senderID,
                mediaURL: rawURL.absoluteString,
                posterURL: nil,
                mediaType: "video",
                note: ""
            )
            openShareIfAllowed(share)
        }
        .task(id: message.mediaPath) {
            guard message.mediaURL == nil, let path = message.mediaPath, !path.isEmpty else { return }
            if let signed = try? await MediaService.shared.signedMessageURL(path: path) {
                resolvedImageURL = URL(string: signed)
            }
        }
    }

    @ViewBuilder
    private var messageImage: some View {
        if let url = resolvedImageURL ?? message.mediaURL.flatMap(URL.init(string:)) {
            Button {
                showImageLightbox = true
            } label: {
                CachedAsyncImage(
                    url: url,
                    maxPixelSize: 720,
                    contentMode: .fill,
                    placeholder: AnyView(
                        ProgressView()
                            .frame(width: 180, height: 140)
                    )
                )
                .frame(maxWidth: 220, maxHeight: 280)
                .frame(minWidth: 160, minHeight: 120)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.4), in: Circle())
                        .padding(8)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("View photo full screen")
        } else {
            imagePlaceholder
        }
    }

    private func replyPreview(_ reply: Message.ReplyInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Replying to \(replyAuthorName ?? "Message")")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.inkMuted)
            Text(reply.quotedText.isEmpty ? "Message" : reply.quotedText)
                .font(.caption)
                .foregroundStyle(Theme.inkSecondary)
                .lineLimit(2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 220, alignment: .leading)
        .background(Theme.canvasMuted, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Theme.accent)
                .frame(width: 3)
                .padding(.vertical, 6)
        }
    }

    private var imagePlaceholder: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Theme.canvasMuted)
            .frame(width: 180, height: 140)
            .overlay {
                Image(systemName: "photo")
                    .foregroundStyle(Theme.inkMuted)
            }
    }

    private func resolveImageURLIfNeeded() async {
        if let urlString = message.mediaURL, let url = URL(string: urlString) {
            resolvedImageURL = url
            return
        }
        guard let path = message.mediaPath, !path.isEmpty else { return }
        if let urlString = try? await MediaService.shared.signedMessageURL(path: path) {
            resolvedImageURL = URL(string: urlString)
        }
    }
}