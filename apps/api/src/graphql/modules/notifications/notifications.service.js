import { pool } from '../../../db.js';

export class NotificationsService {
  async listForUser(userId, limit, before) {
    const safeLimit = Math.max(1, Math.min(100, limit || 40));
    const params = [userId, safeLimit];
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

    // Normalize for GraphQL String! fields — pg Dates / null-filled actor objects
    // used to make the iOS decoder fail the whole list (empty Notifications panel).
    return rows.map((row) => ({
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
    }));
  }

  async unreadCount(userId) {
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

  async markRead(userId, id) {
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

  async markAllRead(userId) {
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

  async notifyFollow(targetId, followerId) {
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
  }

  async notifyPostLike(targetId, actorId, postId) {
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
  }

  async notifyPostComment(targetId, actorId, postId) {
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
  }

  async notifyCommentReply(targetId, actorId, postId) {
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
  }
}
