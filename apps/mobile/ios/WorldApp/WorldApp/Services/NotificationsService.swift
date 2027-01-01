import Foundation

@MainActor
final class NotificationsService {
    static let shared = NotificationsService()

    private let gql = GraphQLService.shared
    private init() {}

    func list(limit: Int = 40) async -> [NotificationItem] {
        struct Response: Decodable { let notifications: [FlexibleNotification]? }
        let query = """
        query Notifications($limit: Int) {
          notifications(limit: $limit) {
            id user_id actor_id type entity_type entity_id read_at created_at
            actor { user_id display_name username avatar_url }
          }
        }
        """
        do {
            let result: Response = try await gql.authenticatedRequest(
                query: query,
                variables: ["limit": limit]
            )
            return (result.notifications ?? []).compactMap(\.toModel)
        } catch {
            #if DEBUG
            print("[Notifications] list failed: \(error.localizedDescription)")
            #endif
            return []
        }
    }

    /// `nil` on network/auth failure — callers keep the previous badge value.
    func unreadCount() async -> Int? {
        struct Response: Decodable { let notificationsUnreadCount: Int }
        let query = "query { notificationsUnreadCount }"
        do {
            let result: Response = try await gql.authenticatedRequest(query: query)
            return result.notificationsUnreadCount
        } catch {
            #if DEBUG
            print("[Notifications] unreadCount failed: \(error.localizedDescription)")
            #endif
            return nil
        }
    }

    func markRead(_ id: String) async throws {
        let mutation = "mutation($id: ID!) { markNotificationRead(id: $id) }"
        let _: EmptyMutation = try await gql.authenticatedRequest(query: mutation, variables: ["id": id])
    }

    /// Marks only `type=message` rows for this conversation — does not wipe other threads.
    @discardableResult
    func markConversationNotificationsRead(conversationID: String) async throws -> Int {
        struct Response: Decodable { let markConversationNotificationsRead: Int }
        let mutation = """
        mutation MarkConversationNotificationsRead($conversationId: ID!) {
          markConversationNotificationsRead(conversationId: $conversationId)
        }
        """
        let result: Response = try await gql.authenticatedRequest(
            query: mutation,
            variables: ["conversationId": conversationID]
        )
        return result.markConversationNotificationsRead
    }

    func markAllRead() async throws {
        let mutation = "mutation { markAllNotificationsRead }"
        let _: EmptyMutation = try await gql.authenticatedRequest(query: mutation)
    }
}

/// Lenient decode — one bad actor row must not wipe the whole Notifications panel.
private struct FlexibleNotification: Decodable {
    let id: String
    let userID: String
    let actorID: String?
    let type: String
    let entityType: String?
    let entityID: String?
    let readAt: String?
    let createdAt: String
    let actor: FlexibleNotificationActor?

    enum CodingKeys: String, CodingKey {
        case id, type, actor
        case userID = "user_id"
        case actorID = "actor_id"
        case entityType = "entity_type"
        case entityID = "entity_id"
        case readAt = "read_at"
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try FlexibleNotification.decodeID(c, forKey: .id)
        userID = try FlexibleNotification.decodeID(c, forKey: .userID)
        actorID = try FlexibleNotification.decodeOptionalID(c, forKey: .actorID)
        type = (try? c.decode(String.self, forKey: .type)) ?? ""
        entityType = try? c.decodeIfPresent(String.self, forKey: .entityType)
        entityID = try FlexibleNotification.decodeOptionalID(c, forKey: .entityID)
        readAt = try FlexibleNotification.decodeOptionalTimestamp(c, forKey: .readAt)
        createdAt = (try FlexibleNotification.decodeOptionalTimestamp(c, forKey: .createdAt)) ?? ""
        actor = try? c.decodeIfPresent(FlexibleNotificationActor.self, forKey: .actor)
    }

    var toModel: NotificationItem? {
        guard !id.isEmpty, !userID.isEmpty, !type.isEmpty, !createdAt.isEmpty else { return nil }
        return NotificationItem(
            id: id,
            userID: userID,
            actorID: actorID,
            type: type,
            entityType: entityType,
            entityID: entityID,
            readAt: readAt,
            createdAt: createdAt,
            actor: actor?.toModel
        )
    }

    private static func decodeID(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) throws -> String {
        if let s = try? c.decode(String.self, forKey: key) { return s }
        if let i = try? c.decode(Int.self, forKey: key) { return String(i) }
        throw DecodingError.keyNotFound(key, .init(codingPath: c.codingPath, debugDescription: "Missing \(key.stringValue)"))
    }

    private static func decodeOptionalID(
        _ c: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> String? {
        if c.contains(key), try c.decodeNil(forKey: key) { return nil }
        if let s = try? c.decode(String.self, forKey: key) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if let i = try? c.decode(Int.self, forKey: key) { return String(i) }
        return nil
    }

    private static func decodeOptionalTimestamp(
        _ c: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> String? {
        if c.contains(key), try c.decodeNil(forKey: key) { return nil }
        if let s = try? c.decode(String.self, forKey: key) { return s }
        if let d = try? c.decode(Double.self, forKey: key) {
            return ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: d))
        }
        return nil
    }
}

private struct FlexibleNotificationActor: Decodable {
    let userID: String?
    let displayName: String?
    let username: String?
    let avatarURL: String?

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case displayName = "display_name"
        case username
        case avatarURL = "avatar_url"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let s = try? c.decode(String.self, forKey: .userID) {
            userID = s
        } else if let i = try? c.decode(Int.self, forKey: .userID) {
            userID = String(i)
        } else {
            userID = nil
        }
        displayName = try? c.decodeIfPresent(String.self, forKey: .displayName)
        username = try? c.decodeIfPresent(String.self, forKey: .username)
        avatarURL = try? c.decodeIfPresent(String.self, forKey: .avatarURL)
    }

    var toModel: PostAuthor? {
        guard let userID, !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return PostAuthor(
            userID: userID,
            displayName: displayName,
            username: username,
            avatarURL: avatarURL,
            countryName: nil,
            countryCode: nil,
            lastReadAt: nil
        )
    }
}
