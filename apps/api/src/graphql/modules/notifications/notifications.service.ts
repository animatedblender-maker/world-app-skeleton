import { pool } from '../../../db.js';
import { PushService } from '../../../push/push.service.js';
import { ApnsService } from '../../../push/apns.service.js';
import { PresenceService } from '../presence/presence.service.js';

type NotificationRow = {
  id: string;
  user_id: string;
  actor_id: string | null;
  type: string;
  entity_type: string | null;
  entity_id: string | null;
  read_at: string | null;
  created_at: string;
  actor: {
    user_id: string;
    display_name: string | null;
    username: string | null;
    avatar_url: string | null;
  } | null;
};

export class NotificationsService {
  private push = new PushService();
  private apns = new ApnsService();
  private presence = new PresenceService();
  async listForUser(userId: string, limit: number, before?: string | null): Promise<NotificationRow[]> {
    const safeLimit = Math.max(1, Math.min(100, limit || 40));
    const params: Array<string | number> = [userId, safeLimit];
    const beforeClause = before ? `and n.created_at < $3::timestamptz` : '';
    if (before) params.push(before);

    const { rows } = await pool.query(
      `
      select
        n.*,
        case
          when pr.user_id is null then null
          else jsonb_build_object(
            'user_id', pr.user_id,
            'display_name', pr.display_name,
            'username', pr.username,
            'avatar_url', pr.avatar_url
          )
        end as actor
      from public.notifications n
      left join public.profiles pr on pr.user_id = n.actor_id
      where n.user_id = $1
        ${beforeClause}
      order by n.created_at desc
      limit $2
      `,
      params
    );

    // Normalize timestamps to ISO strings — pg Date objects can break clients that expect String.
    return (rows as any[]).map((row) => ({
      ...row,
      id: String(row.id),
      user_id: String(row.user_id),
      actor_id: row.actor_id != null ? String(row.actor_id) : null,
      entity_id: row.entity_id != null ? String(row.entity_id) : null,
      read_at:
        row.read_at instanceof Date
          ? row.read_at.toISOString()
          : row.read_at != null
            ? String(row.read_at)
            : null,
      created_at:
        row.created_at instanceof Date
          ? row.created_at.toISOString()
          : String(row.created_at ?? ''),
      actor: row.actor && row.actor.user_id ? row.actor : null,
    })) as NotificationRow[];
  }

  async unreadCount(userId: string): Promise<number> {
    const { rows } = await pool.query(
      `
      select count(*)::int as total
      from public.notifications
      where user_id = $1
        and read_at is null
        and type <> 'message'
      `,
      [userId]
    );
    return rows[0]?.total ?? 0;
  }

  async markRead(userId: string, id: string): Promise<boolean> {
    const { rows } = await pool.query(
      `
      update public.notifications
      set read_at = coalesce(read_at, now())
      where id = $1 and user_id = $2
      returning id
      `,
      [id, userId]
    );
    return !!rows[0]?.id;
  }

  async markConversationMessageNotificationsRead(
    userId: string,
    conversationId: string
  ): Promise<number> {
    const wantUser = String(userId || '').trim();
    const wantConversation = String(conversationId || '').trim();
    if (!wantUser || !wantConversation) return 0;

    const { rowCount } = await pool.query(
      `
      update public.notifications
      set read_at = coalesce(read_at, now())
      where user_id = $1
        and read_at is null
        and type = 'message'
        and entity_type = 'conversation'
        and entity_id = $2
      `,
      [wantUser, wantConversation]
    );
    return rowCount ?? 0;
  }

  async markAllRead(userId: string): Promise<number> {
    const { rowCount } = await pool.query(
      `
      update public.notifications
      set read_at = now()
      where user_id = $1 and read_at is null
      `,
      [userId]
    );
    return rowCount ?? 0;
  }

  async notifyFollow(targetId: string, followerId: string): Promise<void> {
    if (!targetId || !followerId || targetId === followerId) return;
    await pool.query(
      `
      insert into public.notifications
        (user_id, actor_id, type, entity_type, entity_id)
      values
        ($1, $2, 'follow', 'user', $2)
      `,
      [targetId, followerId]
    );
    await Promise.all([
      this.push.sendToUser(targetId, {
        title: 'New notification',
        body: 'Someone followed you.',
        url: `/user/${followerId}`,
        tag: `follow:${followerId}`,
      }),
      this.apns.sendToUser(targetId, {
        title: 'New notification',
        body: 'Someone followed you.',
        data: { type: 'follow', entityId: followerId },
      }),
    ]);
  }

  async notifyPostLike(targetId: string, actorId: string, postId: string): Promise<void> {
    if (!targetId || !actorId || !postId || targetId === actorId) return;
    await pool.query(
      `
      insert into public.notifications
        (user_id, actor_id, type, entity_type, entity_id)
      values
        ($1, $2, 'like', 'post', $3)
      `,
      [targetId, actorId, postId]
    );
    await Promise.all([
      this.push.sendToUser(targetId, {
        title: 'New notification',
        body: 'Your post got a like.',
        url: `/?post=${postId}`,
        tag: `post:${postId}`,
      }),
      this.apns.sendToUser(targetId, {
        title: 'New notification',
        body: 'Your post got a like.',
        data: { type: 'like', postId, entityId: postId },
      }),
    ]);
  }

  async notifyPostComment(targetId: string, actorId: string, postId: string): Promise<void> {
    if (!targetId || !actorId || !postId || targetId === actorId) return;
    await pool.query(
      `
      insert into public.notifications
        (user_id, actor_id, type, entity_type, entity_id)
      values
        ($1, $2, 'comment', 'post', $3)
      `,
      [targetId, actorId, postId]
    );
    await Promise.all([
      this.push.sendToUser(targetId, {
        title: 'New notification',
        body: 'New comment on your post.',
        url: `/?post=${postId}`,
        tag: `post:${postId}`,
      }),
      this.apns.sendToUser(targetId, {
        title: 'New notification',
        body: 'New comment on your post.',
        data: { type: 'comment', postId, entityId: postId },
      }),
    ]);
  }

  async notifyCommentLike(targetId: string, actorId: string, postId: string): Promise<void> {
    if (!targetId || !actorId || !postId || targetId === actorId) return;
    await pool.query(
      `
      insert into public.notifications
        (user_id, actor_id, type, entity_type, entity_id)
      values
        ($1, $2, 'comment_like', 'post', $3)
      `,
      [targetId, actorId, postId]
    );
    await Promise.all([
      this.push.sendToUser(targetId, {
        title: 'New notification',
        body: 'Someone liked your comment.',
        url: `/?post=${postId}`,
        tag: `post:${postId}`,
      }),
      this.apns.sendToUser(targetId, {
        title: 'New notification',
        body: 'Someone liked your comment.',
        data: { type: 'comment_like', postId, entityId: postId },
      }),
    ]);
  }

  async notifyCommentReply(targetId: string, actorId: string, postId: string): Promise<void> {
    if (!targetId || !actorId || !postId || targetId === actorId) return;
    await pool.query(
      `
      insert into public.notifications
        (user_id, actor_id, type, entity_type, entity_id)
      values
        ($1, $2, 'comment_reply', 'post', $3)
      `,
      [targetId, actorId, postId]
    );
    await Promise.all([
      this.push.sendToUser(targetId, {
        title: 'New notification',
        body: 'New reply on your comment.',
        url: `/?post=${postId}`,
        tag: `post:${postId}`,
      }),
      this.apns.sendToUser(targetId, {
        title: 'New notification',
        body: 'New reply on your comment.',
        data: { type: 'comment_reply', postId, entityId: postId },
      }),
    ]);
  }

  /** Author notice when moderation removes their content. */
  async notifyModerationRemoval(
    targetId: string,
    opts: {
      entityType: string;
      entityId: string;
      rootLabel: string;
    }
  ): Promise<void> {
    if (!targetId || !opts.entityId) return;
    await pool.query(
      `
      insert into public.notifications
        (user_id, actor_id, type, entity_type, entity_id)
      values
        ($1, null, 'moderation_removal', $2, $3)
      `,
      [targetId, opts.entityType, opts.entityId]
    );
    const body = `Your post was removed for ${opts.rootLabel}.`;
    await Promise.all([
      this.push.sendToUser(targetId, {
        title: 'Matterya moderation',
        body,
        url: `/`,
        tag: `moderation_removal:${opts.entityId}`,
      }),
      this.apns.sendToUser(targetId, {
        title: 'Matterya moderation',
        body,
        data: {
          type: 'moderation_removal',
          entityId: opts.entityId,
          entityType: opts.entityType,
        },
      }),
    ]);
  }

  /** Reporter notice when we take action on something they reported. */
  async notifyReportResolved(
    targetId: string,
    opts: { entityType: string; entityId: string }
  ): Promise<void> {
    if (!targetId || !opts.entityId) return;
    await pool.query(
      `
      insert into public.notifications
        (user_id, actor_id, type, entity_type, entity_id)
      values
        ($1, null, 'moderation_report_resolved', $2, $3)
      `,
      [targetId, opts.entityType, opts.entityId]
    );
    const body = 'Thanks — we removed content you reported.';
    await Promise.all([
      this.push.sendToUser(targetId, {
        title: 'Matterya moderation',
        body,
        url: `/`,
        tag: `moderation_report_resolved:${opts.entityId}`,
      }),
      this.apns.sendToUser(targetId, {
        title: 'Matterya moderation',
        body,
        data: {
          type: 'moderation_report_resolved',
          entityId: opts.entityId,
          entityType: opts.entityType,
        },
      }),
    ]);
  }

  async notifyMessage(
    targetId: string,
    actorId: string,
    conversationId: string,
    meta?: { senderName?: string | null; preview?: string | null }
  ): Promise<void> {
    if (!targetId || !actorId || !conversationId || targetId === actorId) return;

    // Presence must never suppress DM alerts when the check itself fails
    // (missing column / pool blip). Fail open → still notify.
    let isViewingChat = false;
    try {
      isViewingChat = await this.presence.isViewingConversation(
        targetId,
        conversationId
      );
    } catch (err: any) {
      console.warn(
        '[notifyMessage] presence check failed; notifying anyway',
        err?.message ?? err
      );
    }
    if (isViewingChat) return;

    // Dedup Kafka consumer + inline sendMessage dual-path (and blast retries).
    const recent = await pool.query(
      `
      select 1
      from public.notifications
      where user_id = $1
        and type = 'message'
        and entity_type = 'conversation'
        and entity_id = $2
        and created_at > now() - interval '2 minutes'
      limit 1
      `,
      [targetId, conversationId]
    );
    if (recent.rows[0]) return;

    await pool.query(
      `
      insert into public.notifications
        (user_id, actor_id, type, entity_type, entity_id)
      values
        ($1, $2, 'message', 'conversation', $3)
      `,
      [targetId, actorId, conversationId]
    );
    const title = meta?.senderName?.trim() || 'New message';
    const preview = meta?.preview?.trim() || 'You received a new message.';
    // Push best-effort: DB notification row is the source of truth for in-app.
    await Promise.allSettled([
      this.push.sendToUser(targetId, {
        title,
        body: preview,
        url: `/messages?c=${conversationId}`,
        tag: `message:${conversationId}`,
      }),
      this.apns.sendToUser(targetId, {
        title,
        body: preview,
        data: { type: 'message', conversationId },
      }),
    ]);
  }
}
