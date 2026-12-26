import { Injectable } from '@angular/core';
import type { CountryPost, PostComment } from '../core/models/post.model';
import { PostsService } from '../core/services/posts.service';

type LocalEngagement = {
  likes: Record<string, boolean>;
  likeCounts: Record<string, number>;
  comments: Record<string, PostComment[]>;
};

const STORAGE_KEY = 'hub.engagement.v1';

/** Local likes/comments for seed/hub IDs (ia_*, hub_*, non-UUID) — ports HubEngagementStore. */
@Injectable({ providedIn: 'root' })
export class HubsEngagementService {
  private state: LocalEngagement = { likes: {}, likeCounts: {}, comments: {} };

  constructor(private posts: PostsService) {
    try {
      const raw = localStorage.getItem(STORAGE_KEY);
      if (raw) {
        const parsed = JSON.parse(raw) as LocalEngagement;
        this.state = {
          likes: parsed.likes || {},
          likeCounts: parsed.likeCounts || {},
          comments: parsed.comments || {},
        };
      }
    } catch {
      // ignore
    }
  }

  usesLocalEngagement(postID: string): boolean {
    if (!postID) return true;
    if (
      postID.startsWith('ia_') ||
      postID.startsWith('hub_') ||
      postID.startsWith('archive_') ||
      postID.startsWith('post_') ||
      postID.startsWith('demo_') ||
      postID.startsWith('hub_cmt_')
    ) {
      return true;
    }
    // UUID v4-ish
    return !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(
      postID
    );
  }

  applyLikeState(post: CountryPost): CountryPost {
    if (!this.usesLocalEngagement(post.id)) return post;
    const liked = this.state.likes[post.id];
    const count = this.state.likeCounts[post.id];
    if (liked == null && count == null) return post;
    return {
      ...post,
      liked_by_me: liked ?? post.liked_by_me,
      like_count: count ?? post.like_count,
    };
  }

  applyMany(posts: CountryPost[]): CountryPost[] {
    return posts.map((p) => this.applyLikeState(p));
  }

  async toggleLike(post: CountryPost): Promise<CountryPost> {
    if (this.usesLocalEngagement(post.id)) {
      const currently = this.state.likes[post.id] ?? !!post.liked_by_me;
      const next = !currently;
      this.state.likes[post.id] = next;
      const base = this.state.likeCounts[post.id] ?? post.like_count ?? 0;
      this.state.likeCounts[post.id] = Math.max(0, base + (next ? 1 : -1));
      this.persist();
      return this.applyLikeState({ ...post, liked_by_me: currently, like_count: base });
    }
    try {
      if (post.liked_by_me) {
        return await this.posts.unlikePost(post.id);
      }
      return await this.posts.likePost(post.id);
    } catch {
      return post;
    }
  }

  listComments(postID: string): PostComment[] {
    return (this.state.comments[postID] || []).slice();
  }

  /**
   * Load comments for a hub/watch post — iOS PostsService.listComments(resolveOrigin:).
   * Live UUID Hubs use real GraphQL threads (never Alex/Sam synthetic fillers).
   * Seed/archive IDs only surface on-device replies the user actually wrote.
   */
  async loadComments(post: CountryPost): Promise<PostComment[]> {
    const local = this.listComments(post.id).filter((c) => this.hasCommentBody(c));
    if (this.usesLocalEngagement(post.id)) {
      // ia_/hub_/archive — no GraphQL rows. Do not invent placeholder names.
      return local;
    }
    try {
      const ids = await this.commentThreadIds(post);
      const batches = await Promise.all(
        ids.map((id) =>
          this.posts.listComments(id, 80).catch(() => [] as PostComment[])
        )
      );
      const merged = this.mergeCommentThreads(batches).filter((c) => this.hasCommentBody(c));
      if (merged.length) return merged;
      return local;
    } catch {
      return local;
    }
  }

  /** Drop blank / whitespace-only comments — never show empty bubbles. */
  private hasCommentBody(c: PostComment | null | undefined): boolean {
    return !!String(c?.body || '').trim();
  }

  /**
   * iOS commentThreadOriginID — share id + origin (shared_post_id / hydrated post).
   */
  private async commentThreadIds(post: CountryPost): Promise<string[]> {
    const ids: string[] = [];
    const push = (raw: string | null | undefined) => {
      const id = String(raw || '').trim();
      if (!id || this.usesLocalEngagement(id)) return;
      if (!ids.includes(id)) ids.push(id);
    };
    push(post.id);
    push(post.shared_post_id);
    push((post as { shared_post?: { id?: string } }).shared_post?.id);
    // Thin Hubs cards sometimes omit shared_post_id — soft hydrate once.
    if (ids.length < 2) {
      try {
        const rich = await this.posts.getPostById(post.id);
        if (rich) {
          push(rich.shared_post_id);
          push((rich as { shared_post?: { id?: string } }).shared_post?.id);
        }
      } catch {
        // keep share-only
      }
    }
    return ids.length ? ids : [post.id];
  }

  private mergeCommentThreads(batches: PostComment[][]): PostComment[] {
    const nonEmpty = batches.filter((b) => b.length);
    if (!nonEmpty.length) return [];
    // Prefer the richest thread as primary (usually origin), then append uniques.
    nonEmpty.sort((a, b) => b.length - a.length);
    const seen = new Set<string>();
    const out: PostComment[] = [];
    for (const batch of nonEmpty) {
      for (const c of batch) {
        if (!c?.id || seen.has(c.id)) continue;
        seen.add(c.id);
        out.push(c);
      }
    }
    return out;
  }

  async addComment(
    post: CountryPost,
    body: string,
    author: {
      id: string;
      display_name?: string | null;
      username?: string | null;
      avatar_url?: string | null;
      parent_id?: string | null;
    }
  ): Promise<PostComment | null> {
    const text = body.trim();
    if (!text) return null;
    if (this.usesLocalEngagement(post.id)) {
      const comment: PostComment = {
        id: `hub_cmt_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`,
        post_id: post.id,
        parent_id: author.parent_id ?? null,
        author_id: author.id,
        body: text,
        like_count: 0,
        liked_by_me: false,
        created_at: new Date().toISOString(),
        updated_at: new Date().toISOString(),
        author: {
          user_id: author.id,
          display_name: author.display_name ?? null,
          username: author.username ?? null,
          avatar_url: author.avatar_url ?? null,
          country_name: null,
          country_code: null,
        },
      };
      const list = this.state.comments[post.id] || [];
      list.unshift(comment);
      this.state.comments[post.id] = list;
      this.persist();
      return comment;
    }
    try {
      return await this.posts.addComment(post.id, text, author.parent_id ?? null);
    } catch {
      return null;
    }
  }

  private persist(): void {
    try {
      localStorage.setItem(STORAGE_KEY, JSON.stringify(this.state));
    } catch {
      // ignore
    }
  }
}
