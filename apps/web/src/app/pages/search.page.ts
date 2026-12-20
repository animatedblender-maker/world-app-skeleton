
import { CommonModule } from '@angular/common';
import { Component, HostListener, OnDestroy, OnInit } from '@angular/core';
import { FormsModule } from '@angular/forms';
import { ActivatedRoute, Router } from '@angular/router';

import { CountriesService, type CountryModel } from '../data/countries.service';
import { SearchService } from '../search/search.service';
import { AuthService } from '../core/services/auth.service';
import { MessagesService } from '../core/services/messages.service';
import { PostsService } from '../core/services/posts.service';
import {
  ProfileService,
  showsVerifiedBadge,
  type Profile,
} from '../core/services/profile.service';
import { FollowService } from '../core/services/follow.service';
import { FakeDataService } from '../core/services/fake-data.service';
import { VideoPlayerComponent } from '../components/video-player.component';
import { BottomTabsComponent } from '../components/bottom-tabs.component';
import { VerifiedBadgeComponent } from '../components/verified-badge.component';
import { SUPABASE_URL } from '../config/supabase.config';
import type { CountryPost, PostComment, PostLike } from '../core/models/post.model';
import { displayText, isAdultPost } from '../core/utils/content-sanitize';
import { resolveAvatarUrl, resolveMediaUrl } from '../core/utils/media-url.util';
import { PostDetailWarmService } from '../core/services/post-detail-warm.service';
import { HubsPlaybackService } from '../hubs/hubs-playback.service';

type SearchScope = 'top' | 'people' | 'content';

@Component({
  selector: 'app-search-page',
  standalone: true,
  imports: [
    CommonModule,
    FormsModule,
    VideoPlayerComponent,
    BottomTabsComponent,
    VerifiedBadgeComponent,
  ],
  template: `
    <div class="search-shell m-social-shell">
      <div class="search-column">
      <header class="search-header">
        <div class="search-field">
          <span class="search-icon" aria-hidden="true">⌕</span>
          <input
            type="search"
            placeholder="Search"
            autocomplete="off"
            [(ngModel)]="searchTerm"
            (input)="onSearchInput(searchTerm)"
            name="searchTerm"
          />
          <button
            *ngIf="searchTerm"
            type="button"
            class="clear-btn"
            aria-label="Clear"
            (click)="clearQuery()"
          >
            ×
          </button>
        </div>
        <button class="cancel-btn" type="button" (click)="goHome()">Cancel</button>
      </header>

      <div
        class="scope-picker"
        *ngIf="normalizedQuery && (!searchBusy || peopleResults.length || postResults.length || countryResults.length)"
      >
        <button
          type="button"
          class="scope-tab"
          *ngFor="let s of scopes"
          [class.active]="scope === s.id"
          (click)="scope = s.id"
        >
          {{ s.title }}
        </button>
      </div>

      <div class="search-body">
        <div class="idle" *ngIf="!searchBusy && !normalizedQuery && !browsePeopleMode">
          <div class="idle-icon" aria-hidden="true">⌕</div>
          <div class="idle-title">Search Matterya</div>
          <div class="idle-sub">People, posts, Sparks, and videos</div>
        </div>

        <div class="search-state" *ngIf="searchBusy">Searching…</div>
        <div class="search-state error" *ngIf="!searchBusy && searchError">{{ searchError }}</div>
        <div class="search-state" *ngIf="!searchBusy && !searchTerm && browsePeopleMode">
          Browsing people across Matterya.
        </div>

        <section class="results-section" *ngIf="showCountries">
          <div class="section-title">Countries</div>
          <div class="country-list">
            <button
              type="button"
              class="country-row"
              *ngFor="let country of countryResults"
              (click)="focusCountry(country)"
            >
              <span>{{ country.name }}</span>
              <small>{{ country.code || country.name }}</small>
            </button>
          </div>
        </section>

        <section class="results-section" *ngIf="showPeople">
          <div class="section-title">{{ browsePeopleMode && !normalizedQuery ? 'People' : peopleSectionTitle }}</div>
          <div class="people-list">
            <div class="person-card" *ngFor="let person of visiblePeople">
              <button
                class="author-core clickable"
                type="button"
                (click)="openUserProfile(person); $event.stopPropagation()"
              >
                <div class="author-avatar">
                  <img *ngIf="avatarFor(person)" [src]="avatarFor(person)" alt="" />
                  <div class="author-initials" *ngIf="!avatarFor(person)">
                    {{ (person.display_name || person.username || 'User').slice(0, 2).toUpperCase() }}
                  </div>
                </div>
                <div class="author-info">
                  <div class="author-name-row">
                    <div class="author-name">{{ person.display_name || person.username || 'Member' }}</div>
                    <app-verified-badge *ngIf="isVerified(person)" [size]="14"></app-verified-badge>
                  </div>
                  <div class="author-meta">
                    @{{ person.username || 'user' }}
                  </div>
                </div>
              </button>
              <div class="person-actions" *ngIf="meId && !isAuthorSelf(person.user_id)">
                <button
                  class="msg-chip"
                  type="button"
                  (click)="messagePerson(person); $event.stopPropagation()"
                  [disabled]="messageBusyFor(person.user_id)"
                >
                  {{ messageBusyFor(person.user_id) ? '…' : 'Message' }}
                </button>
                <button
                  class="follow-chip"
                  type="button"
                  [class.following]="isFollowingAuthor(person.user_id)"
                  (click)="toggleFollowAuthor(person.user_id); $event.stopPropagation()"
                  [disabled]="followBusyFor(person.user_id)"
                >
                  {{ isFollowingAuthor(person.user_id) ? 'Following' : 'Follow' }}
                </button>
              </div>
            </div>
          </div>
          <button
            class="see-all"
            type="button"
            *ngIf="scope === 'top' && peopleResults.length > visiblePeople.length"
            (click)="scope = 'people'"
          >
            See all people
          </button>
          <button
            class="load-more-btn"
            type="button"
            *ngIf="(browsePeopleMode || scope === 'people') && hasMorePeople && !searchBusy"
            (click)="loadMorePeople()"
            [disabled]="loadingMorePeople"
          >
            {{ loadingMorePeople ? 'Loading…' : 'Load more people' }}
          </button>
        </section>

        <section class="results-section" *ngIf="showPosts">
          <div class="section-title">{{ scope === 'top' ? 'Content' : 'Posts' }}</div>
          <div class="posts-state" *ngIf="!searchBusy && searchTerm && !visiblePosts.length">
            No posts found.
          </div>
          <div class="posts-list" *ngIf="visiblePosts.length">
            <div
              class="post-card"
              [class.media]="!!post.media_url && post.media_type !== 'none'"
              *ngFor="let post of visiblePosts; trackBy: trackPostById"
              (click)="openPost(post, $event)"
            >
              <div class="post-author">
                <div
                  class="author-core clickable"
                  role="button"
                  tabindex="0"
                  (click)="openAuthorProfile(post.author, post.author_id); $event.stopPropagation()"
                  (keyup.enter)="openAuthorProfile(post.author, post.author_id); $event.stopPropagation()"
                >
                  <div class="author-avatar">
                    <img
                      *ngIf="post.author?.avatar_url"
                      [src]="normalizeAvatarUrl(post.author?.avatar_url)"
                      alt="avatar"
                    />
                    <div class="author-initials" *ngIf="!post.author?.avatar_url">
                      {{ (post.author?.display_name || post.author?.username || 'User').slice(0, 2).toUpperCase() }}
                    </div>
                  </div>
                  <div class="author-info">
                    <div class="author-name">{{ post.author?.display_name || post.author?.username || 'Member' }}</div>
                    <div class="author-meta">
                      @{{ post.author?.username || 'user' }} · {{ post.created_at | date: 'mediumDate' }}
                      <span class="post-visibility" *ngIf="post.visibility !== 'public' && post.visibility !== 'country'">
                        · {{ visibilityLabel(post.visibility) }}
                      </span>
                    </div>
                  </div>
                </div>
                <div class="post-head-actions">
                  <button
                    *ngIf="meId && !isAuthorSelf(post.author_id)"
                    class="follow-chip"
                    type="button"
                    [class.following]="isFollowingAuthor(post.author_id)"
                    (click)="toggleFollowAuthor(post.author_id); $event.stopPropagation()"
                    [disabled]="followBusyFor(post.author_id)"
                  >
                    {{ isFollowingAuthor(post.author_id) ? 'Following' : 'Follow' }}
                  </button>
                  <div class="overflow-wrap">
                    <button
                      type="button"
                      class="icon-ghost"
                      aria-label="More"
                      [attr.aria-expanded]="overflowPostId === post.id"
                      (click)="togglePostOverflow(post.id, $event)"
                    >
                      ⋯
                    </button>
                    <div
                      class="overflow-menu"
                      *ngIf="overflowPostId === post.id"
                      (click)="$event.stopPropagation()"
                      role="menu"
                    >
                      <button type="button" role="menuitem" class="overflow-item" (click)="copyPostLink(post)">
                        Copy link
                      </button>
                      <button type="button" role="menuitem" class="overflow-item" (click)="openPost(post); closePostOverflow()">
                        Open
                      </button>
                      <button
                        type="button"
                        role="menuitem"
                        class="overflow-item"
                        (click)="sharePostToCountry(post, $event); closePostOverflow()"
                      >
                        Share to country
                      </button>
                      <button
                        type="button"
                        role="menuitem"
                        class="overflow-item danger"
                        *ngIf="meId && !isAuthorSelf(post.author_id)"
                        (click)="reportSearchPost(post)"
                      >
                        Report
                      </button>
                    </div>
                  </div>
                </div>
              </div>

              <div
                class="post-body"
                *ngIf="(!post.media_url || post.media_type === 'none') && postCaptionText(post) as caption"
              >
                <p
                  class="post-text"
                  [class.clamped]="!isPostExpanded(post.id) && isTextExpandable(caption)"
                  (click)="onPostTextClick(post.id, $event)"
                >
                  <span>{{ isPostExpanded(post.id) ? caption : postPreview(caption) }}</span>
                  <button
                    class="see-more inline"
                    type="button"
                    *ngIf="!isPostExpanded(post.id) && isTextExpandable(caption)"
                    (click)="togglePostExpanded(post.id, $event)"
                  >
                    See more
                  </button>
                </p>
              </div>

              <div class="post-shared" *ngIf="post.shared_post as shared">
                <div class="shared-label">Shared post</div>
                <div
                  class="shared-card"
                  role="button"
                  tabindex="0"
                  (click)="openSharedPost(shared, $event)"
                  (keyup.enter)="openSharedPost(shared, $event)"
                >
                  <div class="shared-author">
                    <div class="shared-avatar">
                      <img *ngIf="shared.author?.avatar_url" [src]="normalizeAvatarUrl(shared.author?.avatar_url)" alt="avatar" />
                      <div class="shared-initials" *ngIf="!shared.author?.avatar_url">
                        {{ (shared.author?.display_name || shared.author?.username || 'User').slice(0, 2).toUpperCase() }}
                      </div>
                    </div>
                    <div class="shared-info">
                      <div class="shared-name">{{ shared.author?.display_name || shared.author?.username || 'Member' }}</div>
                      <div class="shared-meta">
                        @{{ shared.author?.username || 'user' }} · {{ shared.created_at | date: 'mediumDate' }}

                      </div>
                    </div>
                  </div>
                  <div class="shared-title" *ngIf="sharedTitleText(shared) as sharedTitle">{{ sharedTitle }}</div>
                  <div class="shared-body" *ngIf="postCaptionText(shared) as sharedCaption">{{ postPreview(sharedCaption) }}</div>
                  <div class="shared-media" *ngIf="shared.media_url && shared.media_type !== 'none'">
                    <ng-container *ngIf="postMediaUrls(shared) as sharedUrls">
                      <ng-container *ngIf="postMediaTypes(shared) as sharedTypes">
                        <img
                          *ngIf="sharedTypes[0] === 'image'"
                          [src]="sharedUrls[0]"
                          alt="shared media"
                        />
                        <div class="shared-video" *ngIf="sharedTypes[0] === 'video'">
                          <img *ngIf="shared.thumb_url" [src]="shared.thumb_url" alt="video thumbnail" />
                          <div class="shared-video-tag">Video</div>
                        </div>
                      </ng-container>
                    </ng-container>
                  </div>
                </div>
              </div>
              <div class="post-media" *ngIf="post.media_url && post.media_type !== 'none'">
                <ng-container *ngIf="postMediaUrls(post) as mediaUrls">
                  <ng-container *ngIf="postMediaTypes(post) as mediaTypes">
                    <ng-container *ngIf="mediaUrls.length <= 1; else mediaGallery">
                      <img
                        *ngIf="mediaTypes[0] === 'image'"
                        class="zoomable"
                        [src]="mediaUrls[0]"
                        alt="post media"
                        (click)="openImageLightbox(mediaUrls[0]); $event.stopPropagation()"
                      />
                      <!-- Poster-first: only one live player at a time (no AV storm). -->
                      <ng-container *ngIf="mediaTypes[0] === 'video'">
                        <app-video-player
                          *ngIf="playingSearchPostId === post.id"
                          [src]="mediaUrls[0]"
                          [adPlacement]="postIsReel(post) ? 'reel' : 'video'"
                          [adCountryCode]="post.country_code"
                          [adContentCountryCode]="post.country_code"
                          [adPostId]="post.id"
                          [tapBehavior]="postIsReel(post) ? 'emit' : 'toggle'"
                          (viewed)="recordView(post)"
                          (videoTap)="onPostVideoTap(post)"
                        ></app-video-player>
                        <button
                          *ngIf="playingSearchPostId !== post.id"
                          type="button"
                          class="search-video-poster"
                          (click)="openSearchVideo(post); $event.stopPropagation()"
                          aria-label="Play video"
                        >
                          <img
                            *ngIf="searchVideoPoster(post, mediaUrls[0]) as poster"
                            [src]="poster"
                            alt=""
                          />
                          <span class="search-video-play" aria-hidden="true">▶</span>
                        </button>
                      </ng-container>
                    </ng-container>
                    <ng-template #mediaGallery>
                      <div class="media-gallery">
                        <div class="media-strip" (scroll)="onPostMediaScroll(post, $event)">
                          <div class="media-item" *ngFor="let url of mediaUrls; let idx = index">
                            <ng-container *ngIf="mediaTypes[idx] === 'video'">
                              <app-video-player
                                *ngIf="playingSearchPostId === post.id && playingSearchMediaIdx === idx"
                                [src]="url"
                                [adPlacement]="postIsReel(post) ? 'reel' : 'video'"
                                [adCountryCode]="post.country_code"
                                [adContentCountryCode]="post.country_code"
                                [adPostId]="post.id"
                                [tapBehavior]="postIsReel(post) ? 'emit' : 'toggle'"
                                (viewed)="recordView(post)"
                                (videoTap)="onPostVideoTap(post)"
                              ></app-video-player>
                              <button
                                *ngIf="!(playingSearchPostId === post.id && playingSearchMediaIdx === idx)"
                                type="button"
                                class="search-video-poster"
                                (click)="openSearchVideo(post, idx); $event.stopPropagation()"
                                aria-label="Play video"
                              >
                                <img
                                  *ngIf="searchVideoPoster(post, url) as poster"
                                  [src]="poster"
                                  alt=""
                                />
                                <span class="search-video-play" aria-hidden="true">▶</span>
                              </button>
                            </ng-container>
                            <img
                              *ngIf="mediaTypes[idx] === 'image'"
                              class="zoomable"
                              [src]="url"
                              alt="post media"
                              (click)="openImageLightbox(url); $event.stopPropagation()"
                            />
                          </div>
                        </div>
                        <div class="media-dots">
                          <span
                            *ngFor="let _ of mediaUrls; let dotIndex = index"
                            [class.active]="dotIndex === postMediaIndexValue(post)"
                          ></span>
                          <span class="media-count">{{ postMediaIndexValue(post) + 1 }}/{{ mediaUrls.length }}</span>
                        </div>
                      </div>
                    </ng-template>
                  </ng-container>
                </ng-container>
              </div>

              <div
                class="post-caption post-text"
                *ngIf="post.media_url && post.media_type !== 'none' && postCaptionText(post) as caption"
                [class.clamped]="!isPostExpanded(post.id) && isTextExpandable(caption)"
                (click)="onPostTextClick(post.id, $event)"
              >
                <span>{{ isPostExpanded(post.id) ? caption : postPreview(caption) }}</span>
                <button
                  class="see-more inline"
                  type="button"
                  *ngIf="!isPostExpanded(post.id) && isTextExpandable(caption)"
                  (click)="togglePostExpanded(post.id, $event)"
                >
                  See more
                </button>
              </div>
              <div class="post-actions">
                <div class="post-action-group">
                  <button
                    class="post-action like"
                    type="button"
                    [class.active]="post.liked_by_me"
                    [disabled]="likeBusy[post.id]"
                    (click)="togglePostLike(post); $event.stopPropagation()"
                  >
                    <span class="icon">{{ post.liked_by_me ? '\u2665' : '\u2661' }}</span>
                  </button>
                  <button
                    class="post-action count"
                    type="button"
                    [class.active]="likeOpen[post.id]"
                    (click)="toggleLikes(post.id); $event.stopPropagation()"
                  >
                    <span class="count">{{ post.like_count }}</span>
                  </button>
                </div>
                <button
                  class="post-action comment"
                  type="button"
                  [class.active]="commentOpen[post.id]"
                  (click)="toggleComments(post.id); $event.stopPropagation()"
                >
                  <span class="icon">{{ '\u{1F4AC}' }}</span>
                  <span class="count">{{ post.comment_count }}</span>
                </button>
                <button
                  class="post-action share"
                  type="button"
                  (click)="sharePostAnywhere(post, $event)"
                  aria-label="Share"
                >
                  <span class="icon">{{ '\u{1F517}' }}</span>
                </button>
                <span class="post-share-feedback" *ngIf="postShareFeedback[post.id]">
                  {{ postShareFeedback[post.id] }}
                </span>
                <div class="post-action view" aria-label="Views">
                  <span class="icon">{{ '\u{1F441}' }}</span>
                  <span class="count">{{ post.view_count }}</span>
                </div>
              </div>

              <div class="post-action-error" *ngIf="postActionError[post.id]">
                {{ postActionError[post.id] }}
              </div>

              <div class="post-likes" *ngIf="likeOpen[post.id]">
                <div class="like-status" *ngIf="likeLoading[post.id]">Loading likes...</div>
                <div class="like-status error" *ngIf="likeErrors[post.id]">{{ likeErrors[post.id] }}</div>
                <div class="like-list" *ngIf="!likeLoading[post.id] && !likeErrors[post.id]">
                  <div class="like-empty" *ngIf="!(likeItems[post.id]?.length)">No likes yet.</div>
                  <button
                    class="like-row"
                    type="button"
                    *ngFor="let like of likeItems[post.id]"
                    (click)="openAuthorProfile(like.user); $event.stopPropagation()"
                  >
                    <div class="like-avatar">
                      <img
                        *ngIf="like.user?.avatar_url"
                        [src]="normalizeAvatarUrl(like.user?.avatar_url)"
                        alt="avatar"
                      />
                      <div class="like-initials" *ngIf="!like.user?.avatar_url">
                        {{ (like.user?.display_name || like.user?.username || 'U').slice(0, 2).toUpperCase() }}
                      </div>
                    </div>
                    <div class="like-body">
                      <div class="like-name">{{ like.user?.display_name || like.user?.username || 'Member' }}</div>
                      <div class="like-handle">@{{ like.user?.username || 'user' }}</div>
                    </div>
                    <div class="like-time">{{ like.created_at | date: 'mediumDate' }}</div>
                  </button>
                </div>
              </div>

              <div class="post-comments" *ngIf="commentOpen[post.id]">
                <div class="comment-status" *ngIf="commentLoading[post.id]">Loading comments...</div>
                <div class="comment-status error" *ngIf="commentErrors[post.id]">{{ commentErrors[post.id] }}</div>
                <div class="comment-list" *ngIf="!commentLoading[post.id] && !commentErrors[post.id]">
                  <div class="comment-empty" *ngIf="!(commentDisplay[post.id]?.length)">No comments yet.</div>
                  <div
                    class="comment"
                    *ngFor="let comment of (commentDisplay[post.id] || [])"
                    [style.marginLeft.px]="(commentDepth[post.id]?.[comment.id] ?? 0) * 18"
                  >
                    <div class="comment-avatar">
                      <img
                        *ngIf="comment.author?.avatar_url"
                        [src]="normalizeAvatarUrl(comment.author?.avatar_url)"
                        alt="avatar"
                      />
                      <div class="comment-initials" *ngIf="!comment.author?.avatar_url">
                        {{ (comment.author?.display_name || comment.author?.username || 'U').slice(0, 2).toUpperCase() }}
                      </div>
                    </div>
                    <div class="comment-body">
                      <div class="comment-meta">
                        <span class="comment-name">{{ comment.author?.display_name || comment.author?.username || 'Member' }}</span>
                        <span class="comment-time">{{ comment.created_at | date: 'mediumDate' }}</span>
                      </div>
                      <div class="comment-text">{{ displayCommentBody(comment) }}</div>
                      <div class="comment-actions">
                        <button
                          class="comment-action"
                          type="button"
                          (click)="startCommentReply(post.id, comment); $event.stopPropagation()"
                          [disabled]="commentBusy[post.id]"
                        >
                          Reply
                        </button>
                        <button
                          class="comment-action"
                          type="button"
                          (click)="toggleCommentLike(post.id, comment); $event.stopPropagation()"
                          [class.active]="comment.liked_by_me"
                          [disabled]="commentLikeBusy[post.id]?.[comment.id]"
                        >
                          <span class="comment-heart" *ngIf="!comment.liked_by_me" aria-hidden="true">&#9825;</span>
                          <span class="comment-heart active" *ngIf="comment.liked_by_me" aria-hidden="true">&#9829;</span>
                          <span class="comment-like-count" *ngIf="comment.like_count">
                            {{ comment.like_count }}
                          </span>
                        </button>
                      </div>
                    </div>
                  </div>
                </div>
                <div class="comment-compose" *ngIf="meId; else commentSignIn">
                  <div class="comment-reply" *ngIf="commentReplyTarget[post.id] as replyTarget">
                    Replying to <span>@{{ replyTarget.authorName }}</span>
                    <button type="button" class="ghost-link" (click)="cancelCommentReply(post.id); $event.stopPropagation()">Cancel</button>
                  </div>
                  <input
                    class="comment-input"
                    placeholder="Write a comment"
                    [disabled]="commentBusy[post.id]"
                    [(ngModel)]="commentDrafts[post.id]"
                    (click)="$event.stopPropagation()"
                  />
                  <button
                    class="comment-submit"
                    type="button"
                    [disabled]="commentBusy[post.id]"
                    (click)="submitComment(post); $event.stopPropagation()"
                  >
                    {{ commentBusy[post.id] ? 'Sending...' : 'Comment' }}
                  </button>
                </div>
                <ng-template #commentSignIn>
                  <div class="comment-hint">Sign in to comment.</div>
                </ng-template>
              </div>
            </div>
          </div>
        </section>
      </div>
      </div>
    </div>

    <div class="lightbox" *ngIf="lightboxUrl" (click)="closeImageLightbox()">
      <div class="lightbox-frame">
        <img [src]="lightboxUrl" alt="Full size" />
      </div>
      <button class="lightbox-close" type="button" aria-label="Close" (click)="closeImageLightbox()">×</button>
    </div>

    <app-bottom-tabs></app-bottom-tabs>
  `,
  styles: [
    `
      :host {
        display: block;
        min-height: 100dvh;
        height: 100dvh;
        background: var(--m-paper, #f8f6f2);
        color: var(--m-ink, #2c2825);
        overflow: hidden;
      }
      .search-shell {
        min-height: 100dvh;
        height: 100%;
        display: flex;
        flex-direction: column;
        align-items: stretch;
        background: var(--m-paper, #f8f6f2);
        padding-bottom: 0;
      }
      .search-column {
        flex: 1;
        min-height: 0;
        width: 100%;
        max-width: 100%;
        margin: 0;
        display: flex;
        flex-direction: column;
        box-sizing: border-box;
      }
      .search-header {
        position: sticky;
        top: 0;
        z-index: 5;
        display: flex;
        align-items: center;
        gap: 10px;
        padding: calc(10px + env(safe-area-inset-top)) 14px 10px;
        background: var(--m-surface, #fefdfb);
        border-bottom: 0.5px solid var(--m-divider, #e2ded8);
      }
      .search-field {
        flex: 1;
        display: flex;
        align-items: center;
        gap: 8px;
        padding: 10px 12px;
        border-radius: 999px;
        background: var(--m-canvas-muted, #f2f0ec);
      }
      .search-icon {
        color: var(--m-ink-muted, #948b82);
        font-size: 15px;
        line-height: 1;
      }
      .search-field input {
        flex: 1;
        width: 100%;
        border: 0;
        padding: 0;
        font-size: 16px;
        background: transparent;
        color: var(--m-ink, #2c2825);
        outline: none;
      }
      .clear-btn,
      .cancel-btn {
        border: 0;
        background: transparent;
        color: var(--m-ink, #2c2825);
        cursor: pointer;
        font-size: 16px;
        padding: 0;
      }
      .clear-btn {
        width: 28px;
        height: 28px;
        color: var(--m-ink-muted, #948b82);
        font-size: 20px;
        line-height: 1;
      }
      .cancel-btn {
        font-weight: 400;
        padding: 6px 2px;
      }
      .scope-picker {
        display: flex;
        background: var(--m-surface, #fefdfb);
        border-bottom: 0.5px solid var(--m-divider, #e2ded8);
      }
      .scope-tab {
        flex: 1;
        border: 0;
        background: transparent;
        padding: 12px 8px 10px;
        font-size: 14px;
        font-weight: 500;
        color: var(--m-ink-muted, #948b82);
        cursor: pointer;
        position: relative;
      }
      .scope-tab.active {
        font-weight: 650;
        color: var(--m-ink, #2c2825);
      }
      .scope-tab.active::after {
        content: '';
        position: absolute;
        left: 0;
        right: 0;
        bottom: 0;
        height: 2px;
        background: var(--m-ink, #2c2825);
      }
      .idle {
        padding: 48px 32px;
        text-align: center;
        color: var(--m-ink-muted, #948b82);
      }
      .idle-icon {
        font-size: 36px;
        opacity: 0.55;
        margin-bottom: 14px;
      }
      .idle-title {
        font-size: 18px;
        font-weight: 650;
        color: var(--m-ink, #2c2825);
      }
      .idle-sub {
        margin-top: 6px;
        font-size: 14px;
      }
      .search-body {
        flex: 1;
        overflow-y: auto;
        padding: 16px 16px calc(24px + var(--tabs-safe, 64px));
      }
      .search-state {
        font-size: 13px;
        color: var(--m-ink-muted, #948b82);
        margin-bottom: 12px;
      }
      .search-state.error {
        color: var(--m-danger, #ea000b);
      }
      .results-section {
        margin-bottom: 28px;
      }
      .section-title {
        font-size: 13px;
        font-weight: 650;
        letter-spacing: 0.04em;
        text-transform: uppercase;
        color: var(--m-ink-muted, #948b82);
        margin-bottom: 12px;
      }
      .country-list,
      .people-list {
        display: flex;
        flex-direction: column;
        gap: 8px;
      }
      .country-row {
        display: flex;
        justify-content: space-between;
        align-items: center;
        padding: 12px 14px;
        border-radius: 12px;
        border: 0.5px solid var(--m-border, #ddd8d1);
        background: var(--m-surface, #fefdfb);
        font-size: 14px;
        color: var(--m-ink, #2c2825);
        cursor: pointer;
      }
      .country-row small {
        font-size: 11px;
        color: var(--m-ink-muted, #948b82);
        text-transform: uppercase;
        letter-spacing: 0.06em;
      }
      .person-card {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 12px;
        padding: 8px 0;
      }
      .person-card .author-core {
        flex: 1;
        border: 0;
        background: transparent;
        padding: 0;
        min-width: 0;
      }
      .author-name-row {
        display: inline-flex;
        align-items: center;
        gap: 5px;
      }
      .see-all {
        border: 0;
        background: transparent;
        color: var(--m-ink, #2c2825);
        font-size: 14px;
        font-weight: 650;
        padding: 8px 0;
        cursor: pointer;
      }

      .posts-state { font-size: 13px; color: var(--m-ink-muted, #948b82); }
      .posts-state.error { color: var(--m-danger, #ea000b); }
      .posts-list { display: flex; flex-direction: column; gap: 10px; box-sizing: border-box; padding-bottom: 10px; overflow-x: hidden; }
      .posts-empty { text-align: center; font-size: 13px; color: var(--m-ink-muted, #948b82); }
      .post-card {
        position: relative;
        border-radius: var(--m-card-radius, 12px);
        border: 0.5px solid var(--m-border, #ddd8d1);
        background: var(--m-surface, #fefdfb);
        --post-pad-x: 16px;
        padding: var(--post-pad-x);
        box-shadow: 0 16px 40px color-mix(in srgb, var(--m-ink, #2c2825) 4%, transparent);
        box-sizing: border-box;
        overflow-x: hidden;
      }
      .post-author {
        display: flex;
        align-items: flex-start;
        gap: 12px;
        flex-wrap: wrap;
      }
      .author-core {
        display: flex;
        align-items: center;
        gap: 12px;
        flex: 1;
        cursor: default;
      }
      .author-core.clickable { cursor: pointer; }
      .author-avatar {
        width: 52px;
        height: 52px;
        border-radius: 999px;
        overflow: hidden;
        background: var(--m-canvas-deep, #edeae5);
        border: 0.5px solid var(--m-border, #ddd8d1);
        display: grid;
        place-items: center;
        color: var(--m-ink, #2c2825);
        font-weight: 700;
      }
      .author-avatar img { width: 100%; height: 100%; object-fit: cover; }
      .author-info { flex: 1; min-width: 0; }
      .author-name { font-weight: 650; font-size: 14px; color: var(--m-ink, #2c2825); }
      .author-meta { font-size: 12px; color: var(--m-ink-muted, #948b82); }
      .person-actions,
      .post-head-actions {
        display: inline-flex;
        align-items: center;
        gap: 8px;
        flex-shrink: 0;
      }
      .msg-chip,
      .follow-chip {
        border: 0;
        border-radius: 999px;
        padding: 7px 14px;
        font-size: 12px;
        font-weight: 700;
        cursor: pointer;
        flex-shrink: 0;
      }
      .msg-chip {
        background: var(--m-matte, #f6f3ef);
        color: var(--m-ink, #2c2825);
        border: 0.5px solid var(--m-border, #ddd8d1);
      }
      .msg-chip:disabled,
      .follow-chip:disabled { opacity: 0.55; cursor: not-allowed; }
      .follow-chip {
        background: var(--m-ink, #2c2825);
        color: var(--m-paper, #f8f6f2);
      }
      .follow-chip.following {
        background: var(--m-surface-muted, var(--m-canvas-muted, #f2f0ec));
        color: var(--m-ink-secondary, #6b645d);
        border: 0.5px solid var(--m-border, #ddd8d1);
      }
      .icon-ghost {
        border: 0;
        background: transparent;
        width: 34px;
        height: 34px;
        border-radius: 999px;
        font-size: 18px;
        line-height: 1;
        color: var(--m-ink, #2c2825);
        cursor: pointer;
      }
      .icon-ghost:hover {
        background: var(--m-matte, #f0ebe4);
      }
      .overflow-wrap {
        position: relative;
      }
      .overflow-menu {
        position: absolute;
        top: calc(100% - 2px);
        right: 0;
        z-index: 40;
        min-width: 168px;
        padding: 6px;
        border-radius: 12px;
        background: var(--m-surface, #fefdfb);
        border: 0.5px solid var(--m-border, #ddd8d1);
        box-shadow: 0 12px 28px rgba(44, 40, 37, 0.16);
      }
      .overflow-item {
        display: block;
        width: 100%;
        border: 0;
        background: transparent;
        text-align: left;
        padding: 10px 12px;
        border-radius: 8px;
        font: inherit;
        font-size: 14px;
        color: var(--m-ink, #2c2825);
        cursor: pointer;
      }
      .overflow-item:hover {
        background: var(--m-matte, #f0ebe4);
      }
      .overflow-item.danger {
        color: var(--m-danger, #ea000b);
      }
      .load-more-btn {
        margin-top: 12px;
        border: 0.5px solid var(--m-border, #ddd8d1);
        border-radius: var(--m-control-radius, 8px);
        padding: 10px 16px;
        background: var(--m-matte, #f6f3ef);
        color: var(--m-ink, #2c2825);
        font-size: 13px;
        font-weight: 650;
        cursor: pointer;
      }
      .post-body { margin-top: 12px; font-size: 14px; line-height: 1.4; color: rgba(10, 12, 18, 0.85); }
      .post-shared { margin-top: 12px; }
      .shared-label {
        font-size: 11px;
        font-weight: 800;
        letter-spacing: 0.08em;
        text-transform: uppercase;
        color: rgba(10, 12, 18, 0.55);
        margin-bottom: 6px;
      }
      .shared-card {
        border: 1px solid rgba(10, 12, 18, 0.08);
        border-radius: 14px;
        padding: 12px;
        background: #f5f7fb;
        cursor: pointer;
        transition: transform .2s ease, box-shadow .2s ease;
      }
      .shared-card:hover {
        transform: translateY(-1px);
        box-shadow: 0 10px 24px rgba(0, 0, 0, 0.12);
      }
      .shared-author { display: flex; gap: 10px; align-items: center; }
      .shared-avatar {
        width: 34px;
        height: 34px;
        border-radius: 50%;
        overflow: hidden;
        background: rgba(10, 12, 18, 0.1);
        display: grid;
        place-items: center;
        flex-shrink: 0;
      }
      .shared-avatar img { width: 100%; height: 100%; object-fit: cover; }
      .shared-initials { font-weight: 800; font-size: 12px; letter-spacing: .08em; }
      .shared-info { min-width: 0; }
      .shared-name { font-weight: 800; font-size: 13px; }
      .shared-meta { font-size: 11px; opacity: .7; }
      .shared-title { margin-top: 10px; font-weight: 800; font-size: 12px; letter-spacing: .06em; text-transform: uppercase; }
      .shared-body { margin-top: 6px; font-size: 13px; line-height: 1.4; color: rgba(10, 12, 18, 0.8); }
      .shared-media { margin-top: 10px; border-radius: 12px; overflow: hidden; background: #000; }
      .shared-media img { width: 100%; height: auto; display: block; }
      .shared-video {
        position: relative;
        display: grid;
        place-items: center;
        min-height: 120px;
        background: #0b0f18;
        color: #e6eefc;
        font-size: 12px;
        letter-spacing: .08em;
        text-transform: uppercase;
      }
      .shared-video img { width: 100%; height: auto; display: block; }
      .shared-video-tag {
        position: absolute;
        right: 8px;
        bottom: 8px;
        background: rgba(0, 0, 0, 0.65);
        color: #fff;
        padding: 4px 6px;
        border-radius: 8px;
        font-size: 10px;
        letter-spacing: .12em;
        text-transform: uppercase;
      }
      .post-text { display: inline; line-height: 1.4; margin: 0; }
      .post-text.clamped { display: inline; padding-bottom: 0; }
      .post-caption { margin-top: 10px; font-size: 13px; line-height: 1.45; color: rgba(10, 12, 18, 0.75); }
      .post-text .see-more.inline {
        margin-left: 6px;
        padding: 0;
        border: 0;
        background: transparent;
        font-size: 12px;
        font-weight: 800;
        letter-spacing: 0.02em;
        color: rgba(10, 12, 18, 0.6);
        text-decoration: underline;
        cursor: pointer;
        white-space: nowrap;
      }
      .post-media {
        margin-top: 12px;
        margin-left: calc(-1 * var(--post-pad-x));
        margin-right: calc(-1 * var(--post-pad-x));
        border-radius: 0;
        overflow: hidden;
        border: 1px solid rgba(0, 0, 0, 0.06);
        background: #fff;
        position: relative;
        width: calc(100% + (var(--post-pad-x) * 2));
      }
      .post-media img,
      .post-media video {
        width: 100%;
        display: block;
        height: auto;
        max-height: none;
        object-fit: contain;
        background: #000;
      }
      .search-video-poster {
        position: relative;
        display: block;
        width: 100%;
        border: 0;
        padding: 0;
        margin: 0;
        background: #111;
        cursor: pointer;
        min-height: 180px;
      }
      .search-video-poster img {
        display: block;
        width: 100%;
        max-height: 420px;
        min-height: 180px;
        object-fit: cover;
        background: #111;
      }
      .search-video-play {
        position: absolute;
        inset: 0;
        display: grid;
        place-items: center;
        font-size: 28px;
        color: #fff;
        text-shadow: 0 1px 8px rgba(0, 0, 0, 0.55);
        pointer-events: none;
      }
      .media-gallery {
        position: relative;
        width: 100%;
        background: #000;
        padding-bottom: 34px;
        box-sizing: border-box;
      }
      .media-strip {
        display: flex;
        width: 100%;
        overflow-x: auto;
        scroll-snap-type: x mandatory;
        scroll-behavior: smooth;
        -webkit-overflow-scrolling: touch;
        scrollbar-width: none;
      }
      .media-strip::-webkit-scrollbar { display: none; }
      .media-item {
        min-width: 100%;
        flex: 0 0 100%;
        scroll-snap-align: center;
      }
      .media-dots {
        position: absolute;
        bottom: 10px;
        left: 50%;
        transform: translateX(-50%);
        display: flex;
        gap: 6px;
        padding: 4px 8px;
        border-radius: 999px;
        background: rgba(0, 0, 0, 0.4);
        z-index: 2;
        align-items: center;
      }
      .media-dots span {
        width: 6px;
        height: 6px;
        border-radius: 50%;
        background: rgba(255, 255, 255, 0.5);
        display: inline-block;
      }
      .media-dots span.active { background: #fff; }
      .media-dots .media-count {
        width: auto;
        height: auto;
        border-radius: 12px;
        padding: 1px 6px;
        font-size: 10px;
        font-weight: 800;
        background: rgba(255, 255, 255, 0.16);
        color: #fff;
      }
      .post-title { font-weight: 900; margin-bottom: 6px; letter-spacing: 0.06em; text-transform: uppercase; font-size: 12px; }
      .post-visibility { font-weight: 800; font-size: 10px; letter-spacing: 0.16em; text-transform: uppercase; opacity: 0.7; }
      .post-actions {
        margin-top: 12px;
        display: flex;
        gap: 10px;
        align-items: center;
        flex-wrap: wrap;
      }
      .post-action-group {
        display: inline-flex;
        align-items: center;
        gap: 6px;
      }
      .post-action {
        display: flex;
        align-items: center;
        gap: 6px;
        border-radius: 999px;
        border: 1px solid rgba(0, 199, 255, 0.45);
        background: rgba(245, 247, 250, 0.92);
        padding: 6px 12px;
        font-size: 12px;
        font-weight: 800;
        letter-spacing: 0.06em;
        color: rgba(10, 12, 18, 0.7);
        cursor: pointer;
      }
      .post-action .icon { font-size: 14px; }
      .post-action .count { font-size: 11px; font-weight: 800; }
      .post-action.active {
        border-color: rgba(0, 199, 255, 0.7);
        background: rgba(0, 199, 255, 0.12);
        color: rgba(10, 12, 18, 0.75);
      }
      .post-action.like.active .icon { color: #c33; }
      .post-action.count {
        padding: 6px 10px;
        min-width: 36px;
        justify-content: center;
      }
      .post-action.share { padding: 6px 10px; }
      .post-share-feedback {
        font-size: 11px;
        font-weight: 800;
        letter-spacing: 0.08em;
        text-transform: uppercase;
        color: rgba(10, 12, 18, 0.65);
      }
      .post-action:disabled { opacity: 0.6; cursor: not-allowed; }
      .post-action-error {
        margin-top: 6px;
        font-size: 11px;
        font-weight: 700;
        color: #c33;
        letter-spacing: 0.06em;
      }
      .post-comments {
        margin-top: 10px;
        padding-top: 10px;
        border-top: 1px solid rgba(0, 0, 0, 0.06);
        display: flex;
        flex-direction: column;
        gap: 10px;
      }
      .comment-status { font-size: 12px; opacity: 0.7; }
      .comment-status.error { color: #c33; }
      .comment-list { display: flex; flex-direction: column; gap: 10px; }
      .comment-empty { font-size: 12px; opacity: 0.6; }
      .comment {
        display: flex;
        gap: 10px;
        align-items: flex-start;
      }
      .comment-avatar {
        width: 30px;
        height: 30px;
        border-radius: 999px;
        overflow: hidden;
        background: rgba(245, 247, 250, 0.95);
        border: 1px solid rgba(0, 0, 0, 0.08);
        display: grid;
        place-items: center;
        font-weight: 900;
        font-size: 11px;
        color: rgba(10, 12, 18, 0.8);
      }
      .comment-avatar img { width: 100%; height: 100%; object-fit: cover; }
      .comment-body { flex: 1; min-width: 0; }
      .comment-meta { display: flex; gap: 8px; align-items: center; font-size: 11px; opacity: 0.65; }
      .comment-name { font-weight: 800; text-transform: uppercase; letter-spacing: 0.08em; }
      .comment-text { font-size: 12px; color: rgba(10, 12, 18, 0.85); margin-top: 2px; }
      .comment-actions {
        display: flex;
        gap: 10px;
        margin-top: 4px;
        font-size: 11px;
      }
      .comment-action {
        border: 0;
        background: transparent;
        padding: 0;
        color: rgba(10, 12, 18, 0.58);
        font-weight: 800;
        letter-spacing: 0.08em;
        text-transform: uppercase;
        display: inline-flex;
        align-items: center;
        gap: 6px;
        cursor: pointer;
      }
      .comment-action.active { color: rgba(0, 155, 220, 0.88); }
      .comment-action:disabled { opacity: 0.5; cursor: not-allowed; }
      .comment-heart { font-size: 12px; line-height: 1; }
      .comment-heart.active { color: rgba(0, 155, 220, 0.95); }
      .comment-like-count { font-size: 11px; font-weight: 800; color: rgba(10, 12, 18, 0.75); }
      .comment-reply {
        display: flex;
        align-items: center;
        gap: 8px;
        font-size: 11px;
        font-weight: 800;
        letter-spacing: 0.06em;
        color: rgba(10, 12, 18, 0.6);
        text-transform: uppercase;
      }
      .comment-reply span { color: rgba(0, 155, 220, 0.85); }
      .comment-compose {
        display: flex;
        gap: 8px;
        align-items: center;
        flex-wrap: wrap;
      }
      .comment-input {
        flex: 1;
        min-width: 180px;
        border-radius: 12px;
        border: 1px solid rgba(0, 0, 0, 0.08);
        background: rgba(245, 247, 250, 0.9);
        padding: 8px 10px;
        font-family: inherit;
        font-size: 12px;
        color: rgba(10, 12, 18, 0.85);
      }
      .comment-submit {
        border-radius: 999px;
        border: 1px solid rgba(0, 0, 0, 0.12);
        background: rgba(255, 255, 255, 0.96);
        padding: 6px 12px;
        font-size: 11px;
        font-weight: 800;
        letter-spacing: 0.08em;
        text-transform: uppercase;
        color: rgba(10, 12, 18, 0.7);
        cursor: pointer;
      }
      .post-likes {
        margin-top: 10px;
        padding-top: 10px;
        border-top: 1px solid rgba(0, 0, 0, 0.06);
        display: flex;
        flex-direction: column;
        gap: 10px;
      }
      .like-status { font-size: 12px; opacity: 0.7; }
      .like-status.error { color: #c33; }
      .like-list { display: flex; flex-direction: column; gap: 10px; }
      .like-empty { font-size: 12px; opacity: 0.6; }
      .like-row {
        display: flex;
        align-items: center;
        gap: 10px;
        border: 0;
        background: transparent;
        padding: 4px 0;
        text-align: left;
        cursor: pointer;
        color: inherit;
      }
      .like-avatar {
        width: 30px;
        height: 30px;
        border-radius: 999px;
        overflow: hidden;
        background: rgba(245, 247, 250, 0.95);
        border: 1px solid rgba(0, 0, 0, 0.08);
        display: grid;
        place-items: center;
        font-weight: 900;
        font-size: 11px;
        color: rgba(10, 12, 18, 0.8);
      }
      .like-avatar img { width: 100%; height: 100%; object-fit: cover; }
      .like-body { flex: 1; min-width: 0; }
      .like-name { font-weight: 800; text-transform: uppercase; letter-spacing: 0.08em; font-size: 11px; }
      .like-handle { font-size: 11px; opacity: 0.6; }
      .like-time { font-size: 11px; opacity: 0.55; }
      .comment-submit:disabled { opacity: 0.6; cursor: not-allowed; }
      .comment-hint { font-size: 12px; opacity: 0.6; }
      /* Desktop: centered ~680–720 results column; mobile stays full width */
      @media (min-width: 900px) {
        :host {
          background: var(--m-canvas-muted, #f2f0ec);
          height: auto;
          min-height: 100dvh;
          overflow: visible;
        }
        .search-shell {
          background: transparent;
          min-height: 100dvh;
          height: auto;
          align-items: center;
          padding: 16px var(--m-page-padding, 16px) 48px;
          box-sizing: border-box;
        }
        .search-column {
          max-width: 700px;
          width: 100%;
          margin: 0 auto;
          background: var(--m-paper, #f8f6f2);
          border-radius: 16px;
          border: 0.5px solid var(--m-divider, #e2ded8);
          box-shadow: 0 12px 36px rgba(44, 40, 37, 0.06);
          overflow: hidden;
        }
        .search-header {
          padding: 14px 20px;
        }
        .scope-picker {
          padding: 0 8px;
        }
        .search-body {
          padding: 20px 20px 40px;
          overflow: visible;
        }
        .results-section {
          max-width: none;
          margin: 0 0 32px;
          padding: 0;
        }
        .results-section:last-child {
          margin-bottom: 0;
        }
        .section-title {
          font-size: 12px;
          margin-bottom: 14px;
        }
        .search-field input {
          font-size: 16px;
        }
        .idle {
          padding: 64px 32px;
        }
      }

    `,
  ],
})
export class SearchPageComponent implements OnInit, OnDestroy {
  searchTerm = '';
  searchBusy = false;
  searchError = '';
  browsePeopleMode = false;
  loadingMorePeople = false;
  hasMorePeople = false;
  scope: SearchScope = 'top';
  readonly scopes: { id: SearchScope; title: string }[] = [
    { id: 'top', title: 'Top' },
    { id: 'people', title: 'People' },
    { id: 'content', title: 'Content' },
  ];
  countries: CountryModel[] = [];
  countryResults: CountryModel[] = [];
  peopleResults: Profile[] = [];
  postResults: CountryPost[] = [];
  /** Single search-result video mount — poster cells elsewhere stay silent. */
  playingSearchPostId: string | null = null;
  playingSearchMediaIdx = 0;
  lightboxUrl: string | null = null;
  overflowPostId: string | null = null;

  meId: string | null = null;
  profile: Profile | null = null;
  private messageBusyMap = new Map<string, boolean>();

  likeOpen: Record<string, boolean> = {};
  likeItems: Record<string, PostLike[]> = {};
  likeLoading: Record<string, boolean> = {};
  likeErrors: Record<string, string> = {};
  likeBusy: Record<string, boolean> = {};

  commentOpen: Record<string, boolean> = {};
  commentItems: Record<string, PostComment[]> = {};
  commentLoading: Record<string, boolean> = {};
  commentErrors: Record<string, string> = {};
  commentBusy: Record<string, boolean> = {};
  commentLikeBusy: Record<string, Record<string, boolean>> = {};
  commentDrafts: Record<string, string> = {};
  commentReplyTarget: Record<string, { commentId: string; authorName: string } | null> = {};
  commentDisplay: Record<string, PostComment[]> = {};
  commentDepth: Record<string, Record<string, number>> = {};

  postActionError: Record<string, string> = {};
  postShareFeedback: Record<string, string> = {};
  postShareBusy: Record<string, boolean> = {};

  postMediaIndex: Record<string, number> = {};
  private mediaUrlsCache = new Map<string, string[]>();
  private mediaTypesCache = new Map<string, Array<'image' | 'video'>>();
  expandedPosts = new Set<string>();

  private followingIds = new Set<string>();
  private followBusyMap = new Map<string, boolean>();
  private readonly POST_TEXT_PREVIEW = 140;
  private readonly PEOPLE_PAGE_SIZE = 80;
  private searchSeq = 0;

  constructor(
    private router: Router,
    private route: ActivatedRoute,
    private countriesService: CountriesService,
    private searchService: SearchService,
    private auth: AuthService,
    private postsService: PostsService,
    private profiles: ProfileService,
    private followService: FollowService,
    private messages: MessagesService,
    private fakeData: FakeDataService,
    private hubsPlayback: HubsPlaybackService,
    private postWarm: PostDetailWarmService
  ) {}

  @HostListener('document:click')
  onDocClick(): void {
    if (!this.overflowPostId) return;
    this.overflowPostId = null;
  }

  @HostListener('document:keydown.escape', ['$event'])
  onEscape(event: Event): void {
    if (this.lightboxUrl) {
      event.preventDefault();
      this.closeImageLightbox();
      return;
    }
    if (this.overflowPostId) {
      event.preventDefault();
      this.overflowPostId = null;
    }
  }

  async ngOnInit(): Promise<void> {
    this.setAppBackground('feed');
    const user = await this.auth.getUser();
    this.meId = user?.id ?? null;
    try {
      const { meProfile } = await this.profiles.meProfile();
      this.profile = meProfile ?? null;
    } catch {
      this.profile = null;
    }
    void this.refreshFollowingSnapshot();
    await this.loadCountries();

    const q = String(this.route.snapshot.queryParamMap.get('q') || '').trim();
    this.browsePeopleMode = this.route.snapshot.queryParamMap.get('browse') === 'people';
    if (q) {
      this.searchTerm = q;
      void this.runSearch(q);
    } else if (this.browsePeopleMode) {
      void this.loadPeopleDirectory(true);
    }
  }

  ngOnDestroy(): void {
    this.setAppBackground('light');
  }

  private setAppBackground(mode: 'feed' | 'light'): void {
    try {
      const root = document.documentElement;
      root.classList.remove('app-bg-globe', 'app-bg-feed', 'app-bg-light');
      const cls = mode === 'feed' ? 'app-bg-feed' : 'app-bg-light';
      root.classList.add(cls);
      const computed = getComputedStyle(root).getPropertyValue('--app-bg').trim();
      const bg = computed || (mode === 'feed' ? '#ffffff' : '#f5f6f8');
      document.body.style.backgroundColor = bg;
      document.documentElement.style.backgroundColor = bg;
      const themeMeta = document.querySelector('meta[name="theme-color"]') as HTMLMetaElement | null;
      if (themeMeta) {
        themeMeta.setAttribute('content', bg);
      }
    } catch {}
  }

  async loadCountries(): Promise<void> {
    try {
      const data = await this.countriesService.loadCountries();
      this.countries = data.countries ?? [];
    } catch {
      this.countries = [];
    }
  }

  onSearchInput(value: string): void {
    this.searchTerm = value;
    const term = String(value || '').trim();
    if (!term) {
      this.searchSeq++;
      this.searchBusy = false;
      this.searchError = '';
      this.countryResults = [];
      if (this.browsePeopleMode) {
        void this.loadPeopleDirectory(true);
      } else {
        this.peopleResults = [];
        this.hasMorePeople = false;
      }
      this.postResults = [];
      return;
    }
    void this.runSearch(term);
  }

  private async runSearch(term: string): Promise<void> {
    const seq = ++this.searchSeq;
    this.searchBusy = true;
    this.searchError = '';
    const normalized = this.searchService.normalizeName(term);
    this.countryResults = normalized
      ? this.countries.filter((c) => c.norm.includes(normalized)).slice(0, 12)
      : [];

    try {
      const [posts, people] = await Promise.all([
        this.postsService.searchPosts(term, 40),
        this.profiles.searchProfilesReal(term, 20),
      ]);
      if (seq !== this.searchSeq) return;
      this.postResults = (posts ?? []).filter(
        (p) => !this.postsService.isMoment(p) && !isAdultPost(p)
      );
      this.peopleResults = people.searchProfiles ?? [];
      this.playingSearchPostId = null;
      this.playingSearchMediaIdx = 0;
    } catch (e: any) {
      if (seq !== this.searchSeq) return;
      this.searchError = e?.message ?? 'Search failed.';
      this.postResults = [];
      this.peopleResults = [];
    } finally {
      if (seq === this.searchSeq) {
        this.searchBusy = false;
      }
    }
  }

  async loadMorePeople(): Promise<void> {
    if (!this.browsePeopleMode || this.loadingMorePeople || !this.hasMorePeople) return;
    await this.loadPeopleDirectory(false);
  }

  private async loadPeopleDirectory(reset: boolean): Promise<void> {
    const pageIndex = reset ? 0 : Math.floor(this.peopleResults.length / this.PEOPLE_PAGE_SIZE);
    const offset = pageIndex * this.PEOPLE_PAGE_SIZE;
    if (reset) {
      this.peopleResults = [];
    }
    this.loadingMorePeople = true;
    this.searchBusy = reset;
    this.searchError = '';
    try {
      const [real, fake] = await Promise.all([
        this.profiles.browseProfilesReal(this.PEOPLE_PAGE_SIZE, offset),
        this.fakeData.getProfiles(this.countries),
      ]);
      const fakeSlice = fake.slice(offset, offset + this.PEOPLE_PAGE_SIZE);
      const merged = this.mergePeople(reset ? [] : this.peopleResults, real.browseProfiles ?? [], fakeSlice);
      this.peopleResults = merged;
      this.hasMorePeople =
        (real.browseProfiles?.length ?? 0) >= this.PEOPLE_PAGE_SIZE || fake.length > offset + this.PEOPLE_PAGE_SIZE;
    } catch (e: any) {
      this.searchError = e?.message ?? 'Failed to load people.';
      this.hasMorePeople = false;
    } finally {
      this.loadingMorePeople = false;
      this.searchBusy = false;
    }
  }

  private mergePeople(base: Profile[], real: Profile[], fake: Profile[]): Profile[] {
    const next: Profile[] = [];
    const seen = new Set<string>();
    const push = (profile: Profile) => {
      const key = String(profile.user_id || profile.username || '').trim();
      if (!key || seen.has(key)) return;
      seen.add(key);
      next.push(profile);
    };
    base.forEach(push);
    real.forEach(push);
    fake.forEach(push);
    return next;
  }

  get normalizedQuery(): string {
    return String(this.searchTerm || '').trim();
  }

  get visiblePeople(): Profile[] {
    if (this.scope === 'content' && this.normalizedQuery) return [];
    if (this.scope === 'top' && this.normalizedQuery) return this.peopleResults.slice(0, 6);
    return this.peopleResults;
  }

  get visiblePosts(): CountryPost[] {
    if (this.scope === 'people' && this.normalizedQuery) return [];
    if (this.scope === 'top' && this.normalizedQuery) return this.postResults.slice(0, 24);
    return this.postResults;
  }

  get showCountries(): boolean {
    return (
      this.countryResults.length > 0 &&
      (!this.normalizedQuery || this.scope === 'top' || this.scope === 'content')
    );
  }

  get showPeople(): boolean {
    if (this.browsePeopleMode && !this.normalizedQuery) return this.peopleResults.length > 0;
    if (!this.normalizedQuery) return false;
    if (this.scope === 'content') return false;
    return this.visiblePeople.length > 0;
  }

  get showPosts(): boolean {
    if (this.browsePeopleMode && !this.normalizedQuery) return false;
    if (!this.normalizedQuery && !this.postResults.length) return false;
    if (this.scope === 'people') return false;
    return true;
  }

  get peopleSectionTitle(): string {
    if (this.scope === 'people') return `${this.peopleResults.length} people`;
    return 'People';
  }

  clearQuery(): void {
    this.searchTerm = '';
    this.onSearchInput('');
  }

  goHome(): void {
    if (window.history.length > 1) window.history.back();
    else void this.router.navigate(['/feed']);
  }

  focusCountry(country: CountryModel): void {
    if (!country) return;
    const code = country.code || String(country.id);
    void this.router.navigate(['/country', code]);
  }

  openPost(post: CountryPost, event?: Event): void {
    if (!post?.id) return;
    const target = event?.target as HTMLElement | null;
    if (target && (target.closest('button') || target.closest('input') || target.closest('textarea'))) {
      return;
    }
    this.postWarm.warmNow(post);
    void this.router.navigate(['/post', post.id], {
      state: this.postWarm.navigateState(post),
    });
  }

  togglePostOverflow(postId: string, event: Event): void {
    event.stopPropagation();
    this.overflowPostId = this.overflowPostId === postId ? null : postId;
  }

  closePostOverflow(): void {
    this.overflowPostId = null;
  }

  async copyPostLink(post: CountryPost): Promise<void> {
    this.closePostOverflow();
    if (!post?.id) return;
    const url = `${window.location.origin}/post/${post.id}`;
    try {
      await navigator.clipboard.writeText(url);
      this.postShareFeedback[post.id] = 'Link copied';
      window.setTimeout(() => {
        if (this.postShareFeedback[post.id] === 'Link copied') delete this.postShareFeedback[post.id];
      }, 1600);
    } catch {
      this.postShareFeedback[post.id] = 'Copy failed';
    }
  }

  async reportSearchPost(post: CountryPost): Promise<void> {
    this.closePostOverflow();
    if (!post?.id || this.isAuthorSelf(post.author_id)) return;
    const reason = window.prompt('Report this post', 'spam')?.trim();
    if (!reason) return;
    try {
      await this.postsService.reportPost(post.id, reason);
      this.postShareFeedback[post.id] = 'Reported — thank you';
    } catch {
      this.postShareFeedback[post.id] = 'Report failed';
    }
    window.setTimeout(() => {
      if (this.postShareFeedback[post.id]) delete this.postShareFeedback[post.id];
    }, 1800);
  }

  async sharePostAnywhere(post: CountryPost, event?: Event): Promise<void> {
    event?.stopPropagation?.();
    if (!post?.id) return;
    const url = `${window.location.origin}/post/${post.id}`;
    const title = displayText(post.title || post.body || 'Matterya post').slice(0, 80) || 'Matterya';
    try {
      if (typeof navigator !== 'undefined' && typeof navigator.share === 'function') {
        await navigator.share({ title, url });
        this.postShareFeedback[post.id] = 'Shared';
      } else {
        await navigator.clipboard.writeText(url);
        this.postShareFeedback[post.id] = 'Link copied';
      }
    } catch {
      try {
        await navigator.clipboard.writeText(url);
        this.postShareFeedback[post.id] = 'Link copied';
      } catch {
        this.postShareFeedback[post.id] = 'Share failed';
      }
    }
    window.setTimeout(() => {
      if (this.postShareFeedback[post.id]) delete this.postShareFeedback[post.id];
    }, 1800);
  }

  messageBusyFor(userId?: string | null): boolean {
    if (!userId) return false;
    return !!this.messageBusyMap.get(userId);
  }

  async messagePerson(person: Profile): Promise<void> {
    if (!person?.user_id || !this.meId || this.isAuthorSelf(person.user_id)) return;
    if (this.messageBusyFor(person.user_id)) return;
    this.messageBusyMap.set(person.user_id, true);
    try {
      const convo = await this.messages.startConversation(person.user_id);
      const id = (convo as any)?.id || (convo as any)?.conversation_id;
      void this.router.navigate(['/messages'], { queryParams: id ? { c: id } : {} });
    } catch {
      // keep silent — navigation failure is rare
    } finally {
      this.messageBusyMap.set(person.user_id, false);
    }
  }

  openUserProfile(profile: Profile): void {
    if (!profile) return;
    const slug = profile.username?.trim() || profile.user_id;
    if (!slug) return;
    void this.router.navigate(['/user', slug]);
  }

  avatarFor(person: Profile): string {
    return resolveAvatarUrl(person.avatar_url, person.username || person.user_id) || '';
  }

  isVerified(person: Profile): boolean {
    return showsVerifiedBadge(person);
  }

  openAuthorProfile(author: CountryPost['author'] | null | undefined, fallbackId?: string | null): void {
    const slug = fallbackId || author?.user_id || author?.username?.trim();
    if (!slug) return;
    void this.router.navigate(['/user', slug]);
  }

  visibilityLabel(value: string): string {
    const normalized = String(value || '').toLowerCase();
    if (normalized === 'private') return 'Only me';
    if (normalized === 'followers') return 'Followers';
    return 'Public';
  }

  normalizeAvatarUrl(url: string | null | undefined): string {
    const raw = String(url || '').trim();
    if (!raw) return '';
    if (raw.startsWith('data:') || raw.startsWith('blob:') || raw.startsWith('/')) {
      return raw;
    }
    const storageMatch = raw.match(/\/storage\/v1\/object\/(?:sign|public)\/avatars\/([^?#]+)/i);
    if (storageMatch?.[1]) {
      const normalizedPath = decodeURIComponent(storageMatch[1]).replace(/^\/+/, '');
      return `${SUPABASE_URL}/storage/v1/object/public/avatars/${normalizedPath}`;
    }
    if (/^https?:\/\//i.test(raw)) return raw;
    const normalized = raw.replace(/^\/+/, '');
    return `${SUPABASE_URL}/storage/v1/object/public/avatars/${normalized}`;
  }

  isAuthorSelf(authorId?: string | null): boolean {
    return !!authorId && this.meId === authorId;
  }

  isFollowingAuthor(authorId?: string | null): boolean {
    return !!authorId && this.followingIds.has(authorId);
  }

  followBusyFor(authorId: string): boolean {
    return this.followBusyMap.get(authorId) === true;
  }

  async toggleFollowAuthor(authorId: string | null | undefined): Promise<void> {
    if (!this.meId || !authorId || this.meId === authorId) return;
    if (this.followBusyFor(authorId)) return;

    this.followBusyMap.set(authorId, true);
    try {
      if (this.followingIds.has(authorId)) {
        await this.followService.unfollow(this.meId, authorId);
        this.followingIds.delete(authorId);
      } else {
        await this.followService.follow(this.meId, authorId);
        this.followingIds.add(authorId);
      }
    } catch {}
    this.followBusyMap.delete(authorId);
  }

  private async refreshFollowingSnapshot(): Promise<void> {
    if (!this.meId) {
      this.followingIds.clear();
      return;
    }
    try {
      const ids = await this.followService.listFollowingIds(this.meId);
      this.followingIds = new Set(ids);
    } catch {
      this.followingIds.clear();
    }
  }

  trackPostById(index: number, post: CountryPost): string {
    return post?.id ?? String(index);
  }

  postHasVideo(post: CountryPost): boolean {
    if (!post) return false;
    if (String(post.media_type || '').toLowerCase() === 'video') return true;
    const types = this.postMediaTypes(post);
    return types.includes('video');
  }

  /** Body when present; headline only when body empty — never both. */
  postCaptionText(post: CountryPost): string {
    if (!post) return '';
    const body = displayText(post.body);
    if (body) return body;
    return displayText(post.title);
  }

  sharedTitleText(shared: { title?: string | null } | null | undefined): string {
    return displayText(shared?.title);
  }

  displayCommentBody(comment: { body?: string | null }): string {
    return displayText(comment?.body);
  }

  postMediaUrls(post: CountryPost): string[] {
    const raw = String(post?.media_url || '').trim();
    if (!raw) return [];
    const cachedUrls = this.mediaUrlsCache.get(raw);
    if (cachedUrls) return cachedUrls;
    let urls: string[] = [];
    if (raw.startsWith('{') || raw.startsWith('[')) {
      try {
        const parsed = JSON.parse(raw) as any;
        if (Array.isArray(parsed)) urls = parsed.filter(Boolean).map(String);
        else if (Array.isArray(parsed?.urls)) urls = parsed.urls.filter(Boolean).map(String);
        else if (parsed?.url) urls = [String(parsed.url)];
      } catch {}
    }
    if (!urls.length) urls = [raw];
    this.mediaUrlsCache.set(raw, urls);
    return urls;
  }

  postMediaTypes(post: CountryPost): Array<'image' | 'video'> {
    const raw = String(post?.media_url || '').trim();
    if (!raw) return [];
    const typeKey = `${raw}::${String(post.media_type || '').toLowerCase()}`;
    const cachedTypes = this.mediaTypesCache.get(typeKey);
    if (cachedTypes) return cachedTypes;
    let types: Array<'image' | 'video'> = [];
    if (raw.startsWith('{') || raw.startsWith('[')) {
      try {
        const parsed = JSON.parse(raw) as any;
        if (Array.isArray(parsed)) {
          types = parsed.map((url: string) => this.inferMediaTypeFromUrl(url, post.media_type));
        } else if (Array.isArray(parsed?.types) && parsed.types.length) {
          if (Array.isArray(parsed?.urls) && parsed.urls.length) {
            types = parsed.urls.map((url: string, idx: number) => {
              const declared = parsed.types?.[idx];
              if (declared === 'video' || declared === 'image') return declared;
              return this.inferMediaTypeFromUrl(url, post.media_type);
            });
          } else {
            types = parsed.types.map((t: string) => (t === 'video' ? 'video' : 'image'));
          }
        } else if (Array.isArray(parsed?.urls)) {
          types = parsed.urls.map((url: string) => this.inferMediaTypeFromUrl(url, post.media_type));
        } else if (parsed?.url) {
          types = [this.inferMediaTypeFromUrl(parsed.url, post.media_type)];
        }
      } catch {}
    }
    if (!types.length) types = [this.inferMediaTypeFromUrl(raw, post.media_type)];
    this.mediaTypesCache.set(typeKey, types);
    return types;
  }

  private inferMediaTypeFromUrl(url: string, fallback: string | null | undefined): 'image' | 'video' {
    const lower = String(url || '').toLowerCase();
    if (/\.(mp4|webm|mov|m4v|avi|mkv)(\?|#|$)/.test(lower)) return 'video';
    if (/\.(jpg|jpeg|png|gif|webp|avif)(\?|#|$)/.test(lower)) return 'image';
    return String(fallback || '').toLowerCase() === 'video' ? 'video' : 'image';
  }

  postIsReel(post: CountryPost): boolean {
    const raw = String(post?.media_url || '').trim();
    if (!raw) return false;
    if (raw.startsWith('{') || raw.startsWith('[')) {
      try {
        const parsed = JSON.parse(raw) as any;
        const reelFlag = parsed?.reel;
        return reelFlag === true || reelFlag === 'true' || reelFlag === 1 || reelFlag === '1';
      } catch {}
    }
    return false;
  }

  postMediaIndexValue(post: CountryPost): number {
    return this.postMediaIndex[post.id] ?? 0;
  }

  onPostMediaScroll(post: CountryPost, event: Event): void {
    const target = event?.target as HTMLElement | null;
    if (!target) return;
    const width = target.clientWidth || 1;
    const max = Math.max(0, target.children.length - 1);
    const idx = Math.round(target.scrollLeft / width);
    this.postMediaIndex[post.id] = Math.min(Math.max(idx, 0), max);
  }

  onPostVideoTap(post: CountryPost): void {
    if (this.postIsReel(post)) {
      this.openReels(post);
    }
  }

  openSearchVideo(post: CountryPost, mediaIdx = 0): void {
    if (!post?.id) return;
    if (this.postIsReel(post)) {
      this.openReels(post);
      return;
    }
    // Pause Hubs mini so Search never dual-plays.
    try {
      this.hubsPlayback.setPlaying(false);
    } catch {
      // hubs service optional at boot
    }
    this.playingSearchPostId = post.id;
    this.playingSearchMediaIdx = Math.max(0, mediaIdx | 0);
  }

  searchVideoPoster(post: CountryPost, mediaUrl?: string | null): string | null {
    const thumb = resolveMediaUrl(post?.thumb_url || '');
    if (thumb) return thumb;
    const url = String(mediaUrl || post?.media_url || '').trim();
    if (!url) return null;
    const yt =
      url.match(/(?:youtu\.be\/|youtube\.com\/(?:watch\?v=|embed\/|shorts\/))([A-Za-z0-9_-]{6,})/) ||
      url.match(/[?&]v=([A-Za-z0-9_-]{6,})/);
    if (yt?.[1]) return `https://i.ytimg.com/vi/${yt[1]}/hqdefault.jpg`;
    return null;
  }

  openReels(post: CountryPost): void {
    if (!post) return;
    const code = post.country_code?.toUpperCase() || post.author?.country_code?.toUpperCase();
    if (!code) return;
    void this.router.navigate(['/reels', code], {
      queryParams: { postId: post.id },
      state: {
        seedPosts: [post],
        seedCountry: code,
        countryName: post.country_name || null,
      },
    });
  }

  recordView(post: CountryPost): void {
    if (!post?.id) return;
    void this.postsService.recordView(post);
  }

  isPostExpanded(postId: string): boolean {
    return this.expandedPosts.has(postId);
  }

  isTextExpandable(text: string | null | undefined): boolean {
    const value = String(text || '').replace(/\s+/g, ' ').trim();
    if (!value) return false;
    return value.length > this.getPostPreviewLimit();
  }

  postPreview(text: string | null | undefined): string {
    const value = String(text || '').replace(/\s+/g, ' ').trim();
    if (!value) return '';
    const limit = this.getPostPreviewLimit();
    if (value.length <= limit) return value;
    const slice = value.slice(0, limit);
    const lastSpace = slice.lastIndexOf(' ');
    return (lastSpace > 40 ? slice.slice(0, lastSpace) : slice).trim();
  }

  togglePostExpanded(postId: string, event?: Event): void {
    if (event) {
      event.stopPropagation();
      event.preventDefault();
    }
    if (!postId) return;
    if (this.expandedPosts.has(postId)) {
      this.expandedPosts.delete(postId);
    } else {
      this.expandedPosts.add(postId);
    }
  }

  onPostTextClick(postId: string, event: Event): void {
    if (!this.expandedPosts.has(postId)) return;
    const target = event.target as HTMLElement | null;
    if (target?.closest('button')) return;
    event.stopPropagation();
    this.expandedPosts.delete(postId);
  }

  private getPostPreviewLimit(): number {
    if (typeof window === 'undefined') return this.POST_TEXT_PREVIEW;
    const width = window.innerWidth || 0;
    if (width < 480) return 60;
    if (width < 720) return 80;
    if (width < 1024) return 105;
    return this.POST_TEXT_PREVIEW;
  }

  openImageLightbox(url: string | null): void {
    const next = String(url || '').trim();
    if (!next) return;
    this.lightboxUrl = next;
  }

  closeImageLightbox(): void {
    if (!this.lightboxUrl) return;
    this.lightboxUrl = null;
  }

  async togglePostLike(post: CountryPost): Promise<void> {
    if (!this.meId || !post?.id) {
      this.postActionError[post.id] = 'Sign in to like posts.';
      return;
    }
    if (this.likeBusy[post.id]) return;
    this.likeBusy[post.id] = true;
    this.postActionError[post.id] = '';

    try {
      const updated = post.liked_by_me
        ? await this.postsService.unlikePost(post.id)
        : await this.postsService.likePost(post.id);
      this.applyPostUpdate(updated);
      if (this.likeOpen[post.id]) {
        void this.loadLikes(post.id);
      }
    } catch (e: any) {
      this.postActionError[post.id] = e?.message ?? String(e);
    } finally {
      this.likeBusy[post.id] = false;
    }
  }

  toggleLikes(postId: string): void {
    if (!postId) return;
    const next = !this.likeOpen[postId];
    this.likeOpen[postId] = next;
    if (next && !this.likeItems[postId] && !this.likeLoading[postId]) {
      void this.loadLikes(postId);
    }
  }

  private async loadLikes(postId: string): Promise<void> {
    if (!postId) return;
    this.likeLoading[postId] = true;
    this.likeErrors[postId] = '';

    try {
      const likes = await this.postsService.listLikes(postId, 40);
      this.likeItems[postId] = likes;
    } catch (e: any) {
      this.likeErrors[postId] = e?.message ?? String(e);
    } finally {
      this.likeLoading[postId] = false;
    }
  }

  toggleComments(postId: string): void {
    if (!postId) return;
    const next = !this.commentOpen[postId];
    this.commentOpen[postId] = next;
    if (next && !this.commentItems[postId] && !this.commentLoading[postId]) {
      void this.loadComments(postId);
    }
    if (!next) {
      this.commentReplyTarget[postId] = null;
    }
  }

  private async loadComments(postId: string): Promise<void> {
    if (!postId) return;
    this.commentLoading[postId] = true;
    this.commentErrors[postId] = '';

    try {
      const comments = await this.postsService.listComments(postId, 40);
      this.commentItems[postId] = comments;
      this.rebuildCommentThread(postId);
    } catch (e: any) {
      this.commentErrors[postId] = e?.message ?? String(e);
    } finally {
      this.commentLoading[postId] = false;
    }
  }

  private rebuildCommentThread(postId: string): void {
    const items = this.commentItems[postId] ?? [];
    const byParent: Record<string, PostComment[]> = {};
    const roots: PostComment[] = [];

    for (const comment of items) {
      const parentId = comment.parent_id ?? '';
      if (parentId) {
        if (!byParent[parentId]) byParent[parentId] = [];
        byParent[parentId].push(comment);
      } else {
        roots.push(comment);
      }
    }

    const ordered: PostComment[] = [];
    const depthMap: Record<string, number> = {};
    const pushWithChildren = (node: PostComment, depth: number) => {
      ordered.push(node);
      depthMap[node.id] = depth;
      const children = byParent[node.id] ?? [];
      for (const child of children) {
        pushWithChildren(child, depth + 1);
      }
    };

    for (const root of roots) {
      pushWithChildren(root, 0);
    }

    this.commentDisplay[postId] = ordered;
    this.commentDepth[postId] = depthMap;
  }

  private applyCommentUpdate(postId: string, comment: PostComment): void {
    const existing = this.commentItems[postId] ?? [];
    const next = [...existing];
    const idx = next.findIndex((item) => item.id === comment.id);
    if (idx >= 0) {
      next[idx] = { ...next[idx], ...comment };
    } else {
      next.push(comment);
    }
    this.commentItems[postId] = next;
    this.rebuildCommentThread(postId);
  }

  private commentAuthorName(comment: PostComment): string {
    return comment.author?.username || comment.author?.display_name || 'Member';
  }

  startCommentReply(postId: string, comment: PostComment): void {
    if (!postId || !comment?.id) return;
    this.commentReplyTarget[postId] = {
      commentId: comment.id,
      authorName: this.commentAuthorName(comment),
    };
  }

  cancelCommentReply(postId: string): void {
    if (!postId) return;
    this.commentReplyTarget[postId] = null;
  }

  async toggleCommentLike(postId: string, comment: PostComment): Promise<void> {
    if (!postId || !comment?.id) return;
    if (!this.meId) {
      this.commentErrors[postId] = 'Sign in to like comments.';
      return;
    }

    const perPost = { ...(this.commentLikeBusy[postId] ?? {}) };
    if (perPost[comment.id]) return;
    perPost[comment.id] = true;
    this.commentLikeBusy[postId] = perPost;
    this.commentErrors[postId] = '';

    try {
      const updated = comment.liked_by_me
        ? await this.postsService.unlikeComment(comment.id)
        : await this.postsService.likeComment(comment.id);
      this.applyCommentUpdate(postId, updated);
    } catch (e: any) {
      this.commentErrors[postId] = e?.message ?? String(e);
    } finally {
      this.commentLikeBusy[postId] = {
        ...perPost,
        [comment.id]: false,
      };
    }
  }

  async submitComment(post: CountryPost): Promise<void> {
    if (!post?.id) return;
    if (!this.meId) {
      this.commentErrors[post.id] = 'Sign in to comment.';
      return;
    }

    const draft = (this.commentDrafts[post.id] ?? '').trim();
    if (!draft) {
      this.commentErrors[post.id] = 'Write something before commenting.';
      return;
    }

    if (this.commentBusy[post.id]) return;
    this.commentBusy[post.id] = true;
    this.commentErrors[post.id] = '';

    try {
      const parentId = this.commentReplyTarget[post.id]?.commentId ?? null;
      const comment = await this.postsService.addComment(post.id, draft, parentId);
      this.applyCommentUpdate(post.id, comment);
      this.commentDrafts[post.id] = '';
      this.commentReplyTarget[post.id] = null;
      const updated = { ...post, comment_count: post.comment_count + 1 };
      this.applyPostUpdate(updated);
    } catch (e: any) {
      this.commentErrors[post.id] = e?.message ?? String(e);
    } finally {
      this.commentBusy[post.id] = false;
    }
  }

  async sharePostToCountry(post: CountryPost, event?: Event): Promise<void> {
    event?.stopPropagation?.();
    if (!post?.id) return;
    if (!this.profile || !this.meId) {
      this.postShareFeedback[post.id] = 'Sign in to share';
      return;
    }
    const countryCode = String(this.profile.country_code || '').trim();
    const countryName = String(this.profile.country_name || '').trim();
    if (!countryCode || !countryName) {
      this.postShareFeedback[post.id] = 'Set your country to share';
      return;
    }
    if (this.postShareBusy[post.id]) return;
    this.postShareBusy[post.id] = true;
    const originalId = post.shared_post_id || post.id;
    try {
      await this.postsService.createPost({
        authorId: this.meId,
        title: null,
        body: '',
        countryName,
        countryCode,
        cityName: this.profile.city_name ?? null,
        visibility: 'country',
        mediaType: 'none',
        mediaUrl: null,
        thumbUrl: null,
        sharedPostId: originalId,
      });
      this.postShareFeedback[post.id] = 'Shared to your country';
    } catch (e: any) {
      this.postShareFeedback[post.id] = e?.message ?? 'Share failed';
    } finally {
      delete this.postShareBusy[post.id];
      window.setTimeout(() => {
        if (this.postShareFeedback[post.id]) {
          delete this.postShareFeedback[post.id];
        }
      }, 1800);
    }
  }

  openSharedPost(post: CountryPost, event?: Event): void {
    event?.stopPropagation?.();
    if (!post?.id) return;
    const targetId = post.shared_post_id || post.id;
    void this.router.navigate(['/post', targetId], {
      state: { post, seedPost: post },
    });
  }

  private applyPostUpdate(post: CountryPost): void {
    if (!post?.id) return;
    const next = [...this.postResults];
    const idx = next.findIndex((item) => item.id === post.id);
    if (idx >= 0) {
      next[idx] = { ...next[idx], ...post };
      this.postResults = next;
    }
  }
}
