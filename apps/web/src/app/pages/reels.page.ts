import { CommonModule } from '@angular/common';
import {
  ChangeDetectorRef,
  Component,
  ElementRef,
  HostListener,
  OnDestroy,
  OnInit,
  ViewChild,
} from '@angular/core';
import { FormsModule } from '@angular/forms';
import { ActivatedRoute, Router } from '@angular/router';
import { Subscription } from 'rxjs';

import { BottomTabsComponent } from '../components/bottom-tabs.component';
import { VerifiedBadgeComponent } from '../components/verified-badge.component';
import { VideoPlayerComponent } from '../components/video-player.component';
import { MatteryaCopy } from '../core/copy/matterya-copy';
import { AuthService } from '../core/services/auth.service';
import { FollowService } from '../core/services/follow.service';
import { Frame0PosterService } from '../core/services/frame0-poster.service';
import { MediaSessionService } from '../core/services/media-session.service';
import { PostsService } from '../core/services/posts.service';
import { showsVerifiedBadge } from '../core/services/profile.service';
import { R2PlaybackService } from '../core/services/r2-playback.service';
import { SurfacePageService } from '../core/services/surface-page.service';
import { ContentCacheService } from '../core/services/content-cache.service';
import { EngagementBatchService } from '../core/services/engagement-batch.service';
import { PostDetailWarmService } from '../core/services/post-detail-warm.service';
import { HubsCatalogService } from '../hubs/hubs-catalog.service';
import { HubsPlaybackService } from '../hubs/hubs-playback.service';

const SPARKS_VIEWED_KEY = 'matterya.sparks.viewed.v1';
/** Advance past sticky /v1/sparks page-1 across Sparks opens (API ignores session for head). */
const SPARKS_PLAYER_CURSOR_KEY = 'matterya.sparks.player.cursor.v3';
const SPARKS_LAST_HEAD_KEY = 'matterya.sparks.player.lastHead.v2';
const SPARKS_OPEN_COUNT_KEY = 'matterya.sparks.player.openCount.v1';
import { CountryPost, PostComment } from '../core/models/post.model';
import { displayText, isAdultPost } from '../core/utils/content-sanitize';
import {
  breakAdjacentSameMedia,
  dedupeHomeFeedContent,
  homeFeedContentKey,
  sparkDiscoveryKeys,
} from '../core/utils/home-feed-content-key';
import { resolveAvatarUrl, resolveMediaUrl } from '../core/utils/media-url.util';
import {
  bunnyPlayUrl,
  canPlayViaBunnySlug,
  looksLikeBunnyCDNUrl,
  warmBunnyWindow,
} from '../core/utils/bunny-media.util';

/** iOS FeedFeedbackStore — suppress Not interested / Hide across Sparks session. */
const SPARKS_FEEDBACK_KEY = 'matterya.sparks.feedback.v1';
const SPARKS_BLOCKED_KEY = 'matterya.sparks.blocked_authors.v1';

@Component({
  selector: 'app-reels-page',
  standalone: true,
  imports: [
    CommonModule,
    FormsModule,
    VideoPlayerComponent,
    VerifiedBadgeComponent,
    BottomTabsComponent,
  ],
  template: `
    <app-bottom-tabs class="sparks-side-menu"></app-bottom-tabs>
    <div
      class="reels-root"
      [class.comments-open]="!!commentOpenPostId"
      (click)="onBackdropClick($event)"
    >
      <div class="keep-toast" *ngIf="keepToast" aria-live="polite">{{ keepToast }}</div>

      <div class="spark-stage" (click)="$event.stopPropagation()">
        <!-- Instagram: no top-left X — leave via white backdrop click / browser back. -->
        <header class="reels-chrome">
          <div class="chrome-wordmark" aria-hidden="true">
            <span class="wordmark-label">{{ copy.sparks }}</span>
          </div>
        </header>

        <div class="reels-feed" #feed (scroll)="onFeedScroll($event)">
          <div class="reels-state" *ngIf="loading">Loading {{ copy.sparks.toLowerCase() }}…</div>
          <div class="reels-state error" *ngIf="!loading && error">
            <div>{{ error }}</div>
            <button type="button" class="reels-retry" (click)="retrySparks()">Try again</button>
          </div>
          <div class="reels-state" *ngIf="!loading && !error && !videoPosts.length">
            {{ copy.noSparksForCountry }} {{ countryName || countryCode || 'this country' }} yet.
            <button type="button" class="reels-retry ghost" (click)="retrySparks()">Refresh</button>
          </div>

          <section
            class="reel"
            *ngFor="let post of videoPosts; let i = index; trackBy: trackPostById"
            [class.is-active]="i === activeIndex"
            [style.--reel-scale]="reelScaleAt(i)"
            [style.--reel-fade]="reelFadeAt(i)"
            [attr.data-post-id]="post.id"
            [attr.data-index]="i"
          >
            <div class="reel-frame">
              <!-- Outside warm window: img poster or dark floor — never N metadata MP4s. -->
              <img
                *ngIf="!shouldMountPlayer(i) && posterFor(post)"
                class="reel-poster"
                [src]="posterFor(post)!"
                alt=""
                loading="lazy"
              />
              <div
                *ngIf="!shouldMountPlayer(i) && !posterFor(post)"
                class="reel-poster"
                aria-hidden="true"
              ></div>
              <app-video-player
                *ngIf="shouldMountPlayer(i)"
                class="reel-player controls-hidden"
                [src]="reelMediaSrc(post)"
                [poster]="posterFor(post)"
                adPlacement="reel"
                [adCountryCode]="post.country_code ?? countryCode"
                [adContentCountryCode]="post.country_code ?? countryCode"
                [adPostId]="post.id"
                [preload]="preloadFor(i)"
                [startTime]="handoffStartTime(post, i)"
                [loop]="true"
                [blockDownload]="true"
                centerOverlayMode="on-click"
                [showMute]="true"
                [playbackActive]="i === activeIndex"
                [pauseWhenOutOfView]="false"
                [playWhenVisibleRatio]="0.35"
                [keepVisibleRatio]="0.12"
                (viewed)="recordView(post)"
                (mediaError)="onReelMediaError(post)"
              ></app-video-player>

              <div class="reel-gradient" aria-hidden="true"></div>

              <!-- Bottom dock: author + caption + scrub + action icons (Instagram chrome). -->
              <div class="reel-bottom">
                <div class="spark-dock" (click)="$event.stopPropagation()">
                  <div class="reel-author-row">
                    <button
                      type="button"
                      class="reel-author"
                      (click)="openAuthorProfile(post.author, post.author_id)"
                    >
                      <span class="author-avatar">
                        <img *ngIf="avatarFor(post)" [src]="avatarFor(post)" alt="" />
                        <span *ngIf="!avatarFor(post)">{{ initialsFor(post) }}</span>
                      </span>
                      <span class="author-copy">
                        <span class="author-name-row">
                          <span class="author-name">{{ displayName(post) }}</span>
                          <app-verified-badge
                            *ngIf="authorVerified(post)"
                            [size]="13"
                          ></app-verified-badge>
                        </span>
                        <span class="author-sub-row" *ngIf="post.author?.username || post.country_name || post.country_code">
                          <span class="author-sub" *ngIf="post.author?.username">@{{ post.author?.username }}</span>
                          <span class="author-sub-dot" *ngIf="post.author?.username && (post.country_name || post.country_code)">·</span>
                          <button
                            type="button"
                            class="author-country"
                            *ngIf="post.country_name || post.country_code"
                            (click)="openCountrySparks(post); $event.stopPropagation()"
                          >
                            {{ post.country_name || post.country_code }}
                          </button>
                        </span>
                      </span>
                    </button>
                    <button
                      type="button"
                      class="follow-chip"
                      *ngIf="canFollowAuthor(post)"
                      [class.following]="isFollowingAuthor(post)"
                      [disabled]="followBusyFor(post)"
                      (click)="toggleFollowAuthor(post); $event.stopPropagation()"
                      [attr.aria-label]="isFollowingAuthor(post) ? copy.following : copy.follow"
                    >
                      {{ isFollowingAuthor(post) ? copy.following : copy.follow }}
                    </button>
                  </div>

                  <p class="reel-caption" *ngIf="captionFor(post)">{{ captionFor(post) }}</p>

                  <div
                    class="dock-timeline"
                    *ngIf="i === activeIndex"
                    (pointerdown)="$event.stopPropagation()"
                    (click)="$event.stopPropagation()"
                  >
                    <input
                      class="dock-scrub"
                      type="range"
                      min="0"
                      max="100"
                      step="0.1"
                      [value]="sparkProgressPct"
                      (input)="onDockScrub($event)"
                      aria-label="Spark timeline"
                    />
                  </div>

                  <div class="reel-actions" *ngIf="i === activeIndex">
                    <button
                      type="button"
                      class="action-chip"
                      [class.liked]="post.liked_by_me"
                      [disabled]="likeBusy[post.id]"
                      (click)="togglePostLike(post)"
                      aria-label="Like"
                    >
                      <svg class="chip-icon" viewBox="0 0 24 24" aria-hidden="true">
                        <path
                          [attr.fill]="post.liked_by_me ? 'currentColor' : 'none'"
                          stroke="currentColor"
                          stroke-width="1.8"
                          d="M12 21s-6.7-4.4-9.2-7.4C.9 11.4 1.5 7.6 4.6 6 6.6 5 9 5.6 10.5 7.4L12 9l1.5-1.6C15 5.6 17.4 5 19.4 6c3.1 1.6 3.7 5.4 1.8 7.6C18.7 16.6 12 21 12 21z"
                        ></path>
                      </svg>
                      <span>{{ post.like_count ? compactCount(post.like_count) : 'Like' }}</span>
                    </button>

                    <button
                      type="button"
                      class="action-chip"
                      [class.active]="commentOpenPostId === post.id"
                      (click)="toggleComments(post)"
                      aria-label="Chat"
                    >
                      <svg class="chip-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">
                        <path d="M4 5h16a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H9l-5 4v-4H4a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2z"></path>
                      </svg>
                      <span>{{ post.comment_count ? compactCount(post.comment_count) : 'Chat' }}</span>
                    </button>

                    <button
                      type="button"
                      class="action-chip"
                      [class.kept]="isKept(post)"
                      (click)="toggleKeep(post)"
                      [attr.aria-label]="isKept(post) ? 'Kept' : 'Keep'"
                    >
                      <svg class="chip-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">
                        <path
                          [attr.fill]="isKept(post) ? 'currentColor' : 'none'"
                          d="M6 4h12a1 1 0 0 1 1 1v16l-7-4-7 4V5a1 1 0 0 1 1-1z"
                        />
                      </svg>
                      <span>{{ isKept(post) ? 'Kept' : 'Keep' }}</span>
                    </button>

                    <button type="button" class="action-chip" (click)="sharePost(post)" aria-label="Send">
                      <svg class="chip-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">
                        <path d="M7 12c0-4 2.5-7 8-7" stroke-linecap="round" />
                        <path d="M12 2l4 3-4 3" stroke-linecap="round" stroke-linejoin="round" />
                        <path d="M15 5c-6.5 0-10 3.2-10 9v5" stroke-linecap="round" />
                      </svg>
                      <span>Send</span>
                    </button>

                    <div class="overflow-wrap dock-more">
                      <button
                        type="button"
                        class="action-chip more-chip"
                        (click)="toggleOverflow($event)"
                        [attr.aria-expanded]="overflowOpen"
                        aria-label="More options"
                      >
                        <svg class="chip-icon" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                          <circle cx="5" cy="12" r="1.6" />
                          <circle cx="12" cy="12" r="1.6" />
                          <circle cx="19" cy="12" r="1.6" />
                        </svg>
                      </button>
                      <div class="overflow-menu" *ngIf="overflowOpen" (click)="$event.stopPropagation()">
                        <button
                          type="button"
                          class="overflow-item"
                          *ngIf="!isOwnPost(post)"
                          (click)="notInterested(post)"
                        >
                          Not interested
                        </button>
                        <button
                          type="button"
                          class="overflow-item"
                          *ngIf="!isOwnPost(post)"
                          (click)="hideSpark(post)"
                        >
                          Hide {{ copy.spark.toLowerCase() }}
                        </button>
                        <button
                          type="button"
                          class="overflow-item"
                          *ngIf="!isOwnPost(post)"
                          (click)="blockAuthor(post)"
                        >
                          Block {{ displayName(post) }}
                        </button>
                        <button type="button" class="overflow-item danger" (click)="reportSpark(post)">
                          Report
                        </button>
                      </div>
                    </div>
                  </div>
                </div>
              </div>

              <div class="reel-error" *ngIf="postActionError[post.id]">
                {{ postActionError[post.id] }}
              </div>
            </div>
          </section>
        </div>
      </div>

      <!-- Desktop: clickable up/down in the empty band right of the spark stage. -->
      <div class="spark-nav" (click)="$event.stopPropagation()" aria-label="Spark navigation">
        <button
          type="button"
          class="spark-nav-btn"
          aria-label="Previous spark"
          [disabled]="!canStepSpark(-1)"
          (click)="stepSpark(-1)"
        >
          <svg viewBox="0 0 24 24" width="22" height="22" aria-hidden="true">
            <path
              fill="currentColor"
              d="M12 8.5l6 6H6l6-6z"
            />
          </svg>
        </button>
        <button
          type="button"
          class="spark-nav-btn"
          aria-label="Next spark"
          [disabled]="!canStepSpark(1)"
          (click)="stepSpark(1)"
        >
          <svg viewBox="0 0 24 24" width="22" height="22" aria-hidden="true">
            <path
              fill="currentColor"
              d="M12 15.5l-6-6h12l-6 6z"
            />
          </svg>
        </button>
      </div>

      <div
        class="comments-backdrop"
        *ngIf="commentOpenPostId as openId"
        (click)="onCommentsShellClick($event)"
      >
        <div class="comments-panel" (click)="$event.stopPropagation()">
          <div class="comments-head">
            <div class="comments-title">Comments</div>
            <button type="button" class="comments-close" (click)="closeComments()" aria-label="Close">×</button>
          </div>
          <div class="comments-meta" *ngIf="commentPost">
            <div>{{ displayName(commentPost) }}</div>
            <div class="comments-meta-sub">{{ commentPost.created_at | date: 'mediumDate' }}</div>
          </div>
          <div class="comment-status" *ngIf="commentLoading[openId]">Loading comments…</div>
          <div class="comment-status error" *ngIf="commentErrors[openId]">{{ commentErrors[openId] }}</div>
          <div class="comments-body" *ngIf="!commentLoading[openId] && !commentErrors[openId]">
            <div class="comment-empty" *ngIf="!(commentDisplay[openId]?.length)">No comments yet.</div>
            <div
              class="comment-row"
              *ngFor="let comment of commentDisplay[openId] || []"
              [style.marginLeft.px]="(commentDepth[openId]?.[comment.id] ?? 0) * 16"
            >
              <button class="comment-avatar" type="button" (click)="openAuthorProfile(comment.author)">
                <img *ngIf="commentAvatar(comment)" [src]="commentAvatar(comment)" alt="" />
                <span *ngIf="!commentAvatar(comment)">
                  {{ (comment.author?.display_name || comment.author?.username || 'U').slice(0, 2).toUpperCase() }}
                </span>
              </button>
              <div class="comment-core">
                <div class="comment-meta">
                  <span class="comment-name">{{ comment.author?.display_name || comment.author?.username || 'Member' }}</span>
                  <span class="comment-time">{{ comment.created_at | date: 'short' }}</span>
                </div>
                <div class="comment-text">{{ displayCommentBody(comment) }}</div>
                <div class="comment-actions">
                  <button
                    class="comment-action"
                    type="button"
                    (click)="startCommentReply(openId, comment)"
                    [disabled]="commentBusy[openId]"
                  >
                    Reply
                  </button>
                  <button
                    class="comment-action"
                    type="button"
                    (click)="toggleCommentLike(openId, comment)"
                    [class.active]="comment.liked_by_me"
                    [disabled]="commentLikeBusy[openId]?.[comment.id]"
                  >
                    <span>{{ comment.liked_by_me ? 'Loved' : 'Love' }}</span>
                    <span class="comment-like-count" *ngIf="comment.like_count">{{ comment.like_count }}</span>
                  </button>
                </div>
              </div>
            </div>
          </div>

          <div class="comment-compose" *ngIf="meId; else commentSignIn">
            <div class="comment-reply" *ngIf="commentReplyTarget[openId] as replyTarget">
              Replying to <span>{{ replyTarget.authorName }}</span>
              <button type="button" class="ghost-link" (click)="cancelCommentReply(openId)">Cancel</button>
            </div>
            <textarea
              class="comment-input"
              placeholder="Write a comment"
              rows="2"
              [disabled]="commentBusy[openId]"
              [(ngModel)]="commentDrafts[openId]"
            ></textarea>
            <button
              class="comment-submit"
              type="button"
              [disabled]="commentBusy[openId]"
              (click)="submitComment(openId)"
            >
              {{ commentBusy[openId] ? 'Sending…' : 'Comment' }}
            </button>
          </div>
          <ng-template #commentSignIn>
            <div class="comment-hint">Sign in to comment.</div>
          </ng-template>
        </div>
      </div>
    </div>
  `,
  styles: [
    `
      :host {
        display: block;
        height: 100%;
        background: #000;
        color: #fff;
      }
      .reels-root {
        position: relative;
        height: 100dvh;
        height: 100svh;
        overflow: hidden;
        background: #000;
      }
      .spark-stage {
        position: relative;
        width: 100%;
        height: 100%;
        overflow: hidden;
        background: #000;
      }
      .reels-chrome {
        position: absolute;
        top: 0;
        left: 0;
        right: 0;
        z-index: 8;
        display: flex;
        align-items: center;
        justify-content: center;
        padding: calc(env(safe-area-inset-top) + 8px) 14px 0;
        pointer-events: none;
      }
      .chrome-wordmark {
        pointer-events: none;
        display: flex;
        flex-direction: column;
        align-items: center;
        min-width: 0;
        max-width: min(62vw, 280px);
      }
      .wordmark-label {
        font-size: 13px;
        font-weight: 800;
        letter-spacing: 0.28em;
        text-transform: uppercase;
        /* iOS Theme.paper → accentBright → paper matte gradient */
        background: linear-gradient(
          90deg,
          rgba(248, 246, 242, 0.95),
          var(--m-accent-bright, #f6f3ef) 50%,
          rgba(248, 246, 242, 0.95)
        );
        -webkit-background-clip: text;
        background-clip: text;
        color: transparent;
        filter: drop-shadow(0 1px 6px rgba(0, 0, 0, 0.55));
      }
      .keep-toast {
        position: absolute;
        top: calc(env(safe-area-inset-top) + 56px);
        left: 50%;
        transform: translateX(-50%);
        z-index: 30;
        pointer-events: none;
        padding: 8px 14px;
        border-radius: 999px;
        background: rgba(248, 246, 242, 0.94);
        color: var(--m-ink, #141210);
        font-size: 12px;
        font-weight: 600;
        box-shadow: 0 3px 12px rgba(0, 0, 0, 0.18);
        white-space: nowrap;
      }
      .reels-feed {
        position: relative;
        height: 100%;
        overflow-y: auto;
        scroll-snap-type: y mandatory;
        scroll-behavior: auto;
        overscroll-behavior-y: contain;
        -webkit-overflow-scrolling: touch;
        /* Let vertical pans reach this scrollport — <video> otherwise eats swipe. */
        touch-action: pan-y;
        scrollbar-width: none;
      }
      .reels-feed::-webkit-scrollbar {
        width: 0;
        height: 0;
      }
      .reels-state {
        position: relative;
        margin: 28vh auto 0;
        width: min(360px, 86%);
        padding: 18px 16px;
        text-align: center;
        font-size: 14px;
        color: rgba(255, 255, 255, 0.78);
        background: rgba(20, 18, 16, 0.55);
        border-radius: 16px;
      }
      .reels-state.error {
        color: #ffb3a8;
      }
      .reels-retry {
        display: inline-block;
        margin-top: 14px;
        border: 0;
        border-radius: 999px;
        padding: 10px 18px;
        background: rgba(255, 255, 255, 0.92);
        color: #1c1917;
        font: inherit;
        font-size: 14px;
        font-weight: 650;
        cursor: pointer;
      }
      .reels-retry.ghost {
        background: rgba(255, 255, 255, 0.14);
        color: rgba(255, 255, 255, 0.9);
      }
      .reel {
        height: 100%;
        min-height: 100%;
        scroll-snap-align: start;
        scroll-snap-stop: always;
        display: grid;
        place-items: center;
        touch-action: pan-y;
      }
      /*
       * Instagram-style size breath: active card is full; neighbors ease smaller
       * against the white (desktop) / black (mobile) theater while scrolling.
       */
      .reel-frame {
        position: relative;
        width: 100%;
        height: 100%;
        overflow: hidden;
        background: #000;
        border-radius: 0;
        transform: scale(var(--reel-scale, 1));
        opacity: var(--reel-fade, 1);
        transform-origin: center center;
        will-change: transform, opacity;
        box-shadow: 0 18px 48px rgba(0, 0, 0, 0.28);
        touch-action: pan-y;
      }
      .reel.is-active .reel-frame {
        box-shadow: 0 22px 56px rgba(0, 0, 0, 0.34);
      }
      .reel-player {
        width: 100%;
        height: 100%;
        touch-action: pan-y;
      }
      :host ::ng-deep app-video-player.reel-player,
      :host ::ng-deep app-video-player.reel-player .video-shell,
      :host ::ng-deep app-video-player.reel-player video {
        touch-action: pan-y;
      }
      .reel-poster {
        position: absolute;
        inset: 0;
        width: 100%;
        height: 100%;
        /* Instagram fill — film occupies the phone frame. */
        object-fit: cover !important;
        object-position: center center;
        background: #000;
        pointer-events: none;
      }
      :host ::ng-deep app-video-player.reel-player video {
        object-fit: cover !important;
        object-position: center center;
      }
      :host ::ng-deep app-video-player.reel-player .mute-toggle {
        /* Visible — autoplay policy may mute; user must be able to restore sound. */
        display: inline-flex !important;
        align-items: center !important;
        justify-content: center !important;
        padding: 0 !important;
        line-height: 0 !important;
        position: absolute;
        top: max(12px, env(safe-area-inset-top, 0px));
        right: 12px;
        z-index: 6;
      }
      :host ::ng-deep app-video-player.reel-player .mute-toggle .icon-svg {
        display: block;
        transform: translateX(1px);
      }
      .reel-gradient {
        position: absolute;
        left: 0;
        right: 0;
        bottom: 0;
        height: 38%;
        background: linear-gradient(
          180deg,
          transparent,
          rgba(20, 18, 16, 0.18) 45%,
          rgba(20, 18, 16, 0.42)
        );
        pointer-events: none;
      }
      .reel-bottom {
        position: absolute;
        left: 0;
        right: 0;
        bottom: 0;
        z-index: 8;
        display: flex;
        align-items: flex-end;
        justify-content: center;
        padding: 0 16px calc(14px + env(safe-area-inset-bottom));
        pointer-events: none;
      }
      /* iOS sparkDock — frosted meta + chips over film */
      .spark-dock {
        width: 100%;
        max-width: 100%;
        display: flex;
        flex-direction: column;
        align-items: stretch;
        gap: 8px;
        padding: 10px 12px;
        border-radius: 18px;
        pointer-events: auto;
        /* Vertical swipe on chrome still advances reels; scrub keeps touch-action: none. */
        touch-action: pan-y;
        background:
          linear-gradient(180deg, rgba(20, 18, 16, 0.18), rgba(20, 18, 16, 0.28)),
          rgba(20, 18, 16, 0.22);
        border: 0.5px solid rgba(248, 246, 242, 0.12);
        backdrop-filter: blur(14px) saturate(1.1);
        -webkit-backdrop-filter: blur(14px) saturate(1.1);
        box-shadow: 0 5px 16px rgba(0, 0, 0, 0.18);
      }
      .reel-author-row {
        display: flex;
        align-items: center;
        gap: 8px;
        min-width: 0;
      }
      .reel-author {
        display: inline-flex;
        align-items: center;
        gap: 8px;
        border: 0;
        background: transparent;
        color: var(--m-paper, #f8f6f2);
        padding: 0;
        cursor: pointer;
        text-align: left;
        min-width: 0;
        flex: 1 1 auto;
      }
      .author-avatar {
        width: 34px;
        height: 34px;
        border-radius: 50%;
        overflow: hidden;
        background: rgba(255, 255, 255, 0.12);
        border: 0.5px solid rgba(248, 246, 242, 0.35);
        display: grid;
        place-items: center;
        font-size: 11px;
        font-weight: 700;
        flex: 0 0 auto;
        color: var(--m-reels-accent, #f6f3ef);
      }
      .author-avatar img {
        width: 100%;
        height: 100%;
        object-fit: cover;
      }
      .author-copy {
        display: flex;
        flex-direction: column;
        gap: 1px;
        min-width: 0;
      }
      .author-name-row {
        display: inline-flex;
        align-items: center;
        gap: 5px;
        min-width: 0;
        max-width: 100%;
      }
      .author-name {
        font-family: 'Iowan Old Style', 'Palatino Linotype', Palatino, Georgia, serif;
        font-size: 14px;
        font-weight: 600;
        line-height: 1.2;
        color: var(--m-paper, #f8f6f2);
        text-shadow: 0 1px 6px rgba(0, 0, 0, 0.4);
        white-space: nowrap;
        overflow: hidden;
        text-overflow: ellipsis;
      }
      .author-sub-row {
        display: inline-flex;
        align-items: center;
        gap: 6px;
        min-width: 0;
        max-width: 100%;
      }
      .author-sub {
        font-size: 11px;
        font-weight: 500;
        color: rgba(248, 246, 242, 0.7);
        white-space: nowrap;
        overflow: hidden;
        text-overflow: ellipsis;
      }
      .author-sub-dot {
        font-size: 11px;
        color: rgba(248, 246, 242, 0.4);
        flex: 0 0 auto;
      }
      .author-country {
        flex: 0 1 auto;
        border: 0;
        background: transparent;
        padding: 0;
        margin: 0;
        font-size: 11px;
        font-weight: 500;
        color: rgba(248, 246, 242, 0.65);
        cursor: pointer;
        white-space: nowrap;
        overflow: hidden;
        text-overflow: ellipsis;
        min-width: 0;
      }
      /* iOS FollowButton compact onDark */
      .follow-chip {
        flex: 0 0 auto;
        border: 0;
        border-radius: 999px;
        padding: 4px 10px;
        font-size: 11px;
        font-weight: 700;
        line-height: 1.2;
        cursor: pointer;
        background: var(--m-matte, #f6f3ef);
        color: var(--m-ink, #141210);
        white-space: nowrap;
      }
      .follow-chip.following {
        background: rgba(255, 255, 255, 0.14);
        color: #fff;
        border: 0.5px solid rgba(255, 255, 255, 0.45);
      }
      .follow-chip:disabled {
        opacity: 0.6;
        cursor: not-allowed;
      }
      .reel-caption {
        margin: 0;
        font-family: 'Iowan Old Style', 'Palatino Linotype', Palatino, Georgia, serif;
        font-size: 14px;
        line-height: 1.35;
        color: rgba(248, 246, 242, 0.94);
        text-shadow: 0 1px 6px rgba(0, 0, 0, 0.45);
        display: -webkit-box;
        -webkit-line-clamp: 2;
        -webkit-box-orient: vertical;
        overflow: hidden;
      }
      /* iOS SparksTimelineBar — scrub inside frosted dock */
      .dock-timeline {
        width: 100%;
        height: 28px;
        display: flex;
        align-items: center;
        pointer-events: auto;
        touch-action: none;
      }
      .dock-scrub {
        -webkit-appearance: none;
        appearance: none;
        width: 100%;
        height: 28px;
        margin: 0;
        background: transparent;
        cursor: pointer;
        --scrub-pct: 0%;
      }
      .dock-scrub::-webkit-slider-runnable-track {
        height: 3px;
        border-radius: 999px;
        background: linear-gradient(
          90deg,
          rgba(246, 243, 239, 0.95) 0%,
          rgba(246, 243, 239, 0.95) var(--scrub-pct, 0%),
          rgba(255, 255, 255, 0.28) var(--scrub-pct, 0%),
          rgba(255, 255, 255, 0.28) 100%
        );
      }
      .dock-scrub::-webkit-slider-thumb {
        -webkit-appearance: none;
        appearance: none;
        width: 12px;
        height: 12px;
        margin-top: -4.5px;
        border-radius: 50%;
        background: #f8f6f2;
        border: 1.2px solid rgba(246, 243, 239, 0.95);
        box-shadow: 0 1px 4px rgba(0, 0, 0, 0.45);
      }
      .dock-scrub::-moz-range-track {
        height: 3px;
        border-radius: 999px;
        background: rgba(255, 255, 255, 0.28);
      }
      .dock-scrub::-moz-range-progress {
        height: 3px;
        border-radius: 999px;
        background: rgba(246, 243, 239, 0.95);
      }
      .dock-scrub::-moz-range-thumb {
        width: 12px;
        height: 12px;
        border-radius: 50%;
        background: #f8f6f2;
        border: 1.2px solid rgba(246, 243, 239, 0.95);
      }
      /* iOS sparkActionsRow — horizontal chips at social-web sizes */
      .reel-actions {
        display: flex;
        flex-direction: row;
        align-items: stretch;
        gap: 8px;
        width: 100%;
      }
      .action-chip {
        flex: 1 1 0;
        min-width: 0;
        border: 0;
        border-radius: 999px;
        display: inline-flex;
        align-items: center;
        justify-content: center;
        gap: 5px;
        min-height: 36px;
        padding: 8px 8px;
        cursor: pointer;
        color: var(--m-paper, #f8f6f2);
        background: rgba(20, 18, 16, 0.35);
        border: 0.5px solid rgba(248, 246, 242, 0.14);
        backdrop-filter: blur(8px);
        -webkit-backdrop-filter: blur(8px);
        font-size: 12px;
        font-weight: 650;
        line-height: 1;
        white-space: nowrap;
      }
      .action-chip span {
        overflow: hidden;
        text-overflow: ellipsis;
        min-width: 0;
      }
      .action-chip:disabled {
        opacity: 0.55;
        cursor: not-allowed;
      }
      .action-chip.liked {
        color: var(--m-like, #ea000b);
      }
      .action-chip.kept,
      .action-chip.active {
        color: var(--m-reels-accent, #f6f3ef);
      }
      .chip-icon {
        width: 16px;
        height: 16px;
        flex: 0 0 auto;
      }
      .overflow-wrap {
        position: relative;
      }
      .dock-more {
        flex: 0 0 auto;
      }
      .more-chip {
        flex: 0 0 auto;
        min-width: 40px;
        padding-left: 10px;
        padding-right: 10px;
      }
      .overflow-menu {
        position: absolute;
        bottom: calc(100% + 8px);
        right: 0;
        min-width: 180px;
        padding: 6px;
        border-radius: 14px;
        background: rgba(20, 18, 16, 0.94);
        border: 0.5px solid rgba(255, 255, 255, 0.12);
        box-shadow: 0 12px 32px rgba(0, 0, 0, 0.45);
        backdrop-filter: blur(12px);
        -webkit-backdrop-filter: blur(12px);
        z-index: 40;
        display: flex;
        flex-direction: column;
        gap: 2px;
      }
      .overflow-item {
        border: 0;
        background: transparent;
        color: rgba(255, 255, 255, 0.92);
        text-align: left;
        font-size: 13px;
        font-weight: 600;
        padding: 10px 12px;
        border-radius: 10px;
        cursor: pointer;
        white-space: nowrap;
      }
      .overflow-item:hover {
        background: rgba(255, 255, 255, 0.08);
      }
      .overflow-item.danger {
        color: #ff6b6b;
      }
      .reel-error {
        position: absolute;
        top: calc(env(safe-area-inset-top) + 72px);
        right: 14px;
        max-width: 200px;
        padding: 8px 10px;
        border-radius: 12px;
        background: rgba(40, 10, 10, 0.78);
        color: #ffb3a8;
        font-size: 12px;
        z-index: 4;
      }
      .comments-backdrop {
        position: fixed;
        inset: 0;
        background: rgba(0, 0, 0, 0.55);
        display: flex;
        align-items: flex-end;
        justify-content: center;
        z-index: 20;
      }
      .comments-panel {
        width: min(720px, 100%);
        max-height: 72vh;
        background: #141210;
        border-top-left-radius: 22px;
        border-top-right-radius: 22px;
        border: 1px solid rgba(255, 255, 255, 0.08);
        padding: 14px 14px calc(16px + env(safe-area-inset-bottom));
        display: flex;
        flex-direction: column;
        gap: 10px;
      }
      .comments-head {
        display: flex;
        align-items: center;
        justify-content: space-between;
      }
      .comments-title {
        font-size: 15px;
        font-weight: 700;
      }
      .comments-close {
        width: 32px;
        height: 32px;
        border: 0;
        border-radius: 999px;
        background: rgba(255, 255, 255, 0.08);
        color: #fff;
        font-size: 18px;
        cursor: pointer;
      }
      .comments-meta {
        font-size: 12px;
        color: rgba(255, 255, 255, 0.65);
      }
      .comments-meta-sub {
        margin-top: 2px;
        font-size: 11px;
      }
      .comment-status {
        font-size: 12px;
        color: rgba(255, 255, 255, 0.65);
      }
      .comment-status.error {
        color: #ffb3a8;
      }
      .comments-body {
        flex: 1;
        overflow-y: auto;
        display: flex;
        flex-direction: column;
        gap: 12px;
      }
      .comment-empty {
        font-size: 12px;
        color: rgba(255, 255, 255, 0.55);
      }
      .comment-row {
        display: flex;
        gap: 10px;
      }
      .comment-avatar {
        width: 34px;
        height: 34px;
        border-radius: 50%;
        overflow: hidden;
        border: 0;
        background: rgba(255, 255, 255, 0.1);
        color: #fff;
        display: grid;
        place-items: center;
        cursor: pointer;
        flex: 0 0 auto;
        font-size: 10px;
        font-weight: 700;
      }
      .comment-avatar img {
        width: 100%;
        height: 100%;
        object-fit: cover;
      }
      .comment-core {
        flex: 1;
        min-width: 0;
      }
      .comment-meta {
        display: flex;
        gap: 8px;
        font-size: 11px;
        color: rgba(255, 255, 255, 0.6);
      }
      .comment-name {
        font-weight: 700;
        color: rgba(255, 255, 255, 0.9);
      }
      .comment-text {
        margin-top: 3px;
        font-size: 13px;
        line-height: 1.4;
      }
      .comment-actions {
        display: flex;
        gap: 8px;
        margin-top: 6px;
      }
      .comment-action {
        border: 0;
        border-radius: 999px;
        background: rgba(255, 255, 255, 0.08);
        color: #fff;
        padding: 4px 10px;
        font-size: 11px;
        cursor: pointer;
      }
      .comment-action.active {
        color: #ff9d8c;
      }
      .comment-like-count {
        margin-left: 4px;
        font-weight: 700;
      }
      .comment-compose {
        border-top: 1px solid rgba(255, 255, 255, 0.08);
        padding-top: 10px;
        display: flex;
        flex-direction: column;
        gap: 8px;
      }
      .comment-reply {
        font-size: 12px;
        color: rgba(255, 255, 255, 0.75);
        display: flex;
        gap: 8px;
        align-items: center;
      }
      .comment-reply span {
        color: var(--m-accent-bright, #f6f3ef);
      }
      .ghost-link {
        border: 0;
        background: transparent;
        color: #fff;
        font-size: 11px;
        cursor: pointer;
      }
      .comment-input {
        border-radius: 14px;
        border: 1px solid rgba(255, 255, 255, 0.1);
        background: rgba(255, 255, 255, 0.06);
        color: #fff;
        padding: 10px 12px;
        font-size: 13px;
        resize: vertical;
        font-family: inherit;
      }
      .comment-submit {
        align-self: flex-end;
        border: 0;
        border-radius: 999px;
        background: #fff;
        color: #111;
        padding: 8px 16px;
        font-size: 12px;
        font-weight: 700;
        cursor: pointer;
      }
      .comment-submit:disabled {
        opacity: 0.55;
        cursor: not-allowed;
      }
      .comment-hint {
        font-size: 12px;
        color: rgba(255, 255, 255, 0.6);
        text-align: center;
      }

      /*
       * Desktop Sparks: Instagram web white theater.
       * White page chrome around a black 9:16 film stage (Instagram Reels desktop).
       * Click outside the stage (and comments pane) returns to Feed.
       */
      /* Mobile Sparks stays film-first; left rail + arrows are desktop chrome. */
      :host ::ng-deep app-bottom-tabs.sparks-side-menu {
        display: none;
      }
      .spark-nav {
        display: none;
      }
      .spark-nav-btn {
        width: 44px;
        height: 44px;
        border-radius: 999px;
        border: 1px solid rgba(0, 0, 0, 0.12);
        background: #ffffff;
        color: #262626;
        display: grid;
        place-items: center;
        cursor: pointer;
        box-shadow: 0 8px 20px rgba(0, 0, 0, 0.1);
        padding: 0;
      }
      .spark-nav-btn:hover:not(:disabled) {
        background: #f5f5f5;
      }
      .spark-nav-btn:disabled {
        opacity: 0.35;
        cursor: default;
      }

      @media (min-width: 900px) {
        :host {
          background: #ffffff;
        }
        :host ::ng-deep app-bottom-tabs.sparks-side-menu {
          z-index: 90;
          display: block;
        }
        .reels-root {
          position: fixed;
          top: 0;
          right: 0;
          bottom: 0;
          left: var(--m-sidebar-w, 244px);
          z-index: 80;
          display: flex;
          align-items: center;
          justify-content: center;
          gap: 20px;
          padding: 12px 24px;
          box-sizing: border-box;
          cursor: pointer;
          /* Instagram white surroundings — film stage stays black. */
          background: #ffffff;
          backdrop-filter: none;
          -webkit-backdrop-filter: none;
        }
        .spark-nav {
          display: flex;
          flex-direction: column;
          gap: 12px;
          flex: 0 0 auto;
          z-index: 3;
          cursor: default;
        }
        .spark-stage {
          --_cap-w: var(--spark-stage-w, 620px);
          --_want-h: var(--spark-stage-h, min(calc(100dvh - 20px), 96dvh));
          height: min(var(--_want-h), calc(var(--_cap-w) * 16 / 9), calc(100dvh - 16px));
          width: auto;
          aspect-ratio: 9 / 16;
          max-width: var(--_cap-w);
          flex: 0 0 auto;
          border-radius: 22px;
          /* Visible so neighbor cards can scale-breathe against white chrome. */
          overflow: visible;
          cursor: default;
          background: transparent;
          box-shadow: none;
          z-index: 1;
        }
        .reels-chrome {
          padding-top: 14px;
          padding-left: 12px;
          padding-right: 12px;
          /* Chrome sits over the active card. */
          width: 100%;
          pointer-events: none;
        }
        .keep-toast {
          top: 56px;
        }
        .reels-feed {
          width: 100%;
          height: 100%;
          border-radius: 0;
          overflow-x: hidden;
          overflow-y: auto;
          touch-action: pan-y;
        }
        .reel {
          background: transparent;
        }
        .reel-frame {
          border-radius: 22px;
          width: 100%;
          height: 100%;
          background: #000;
          box-shadow:
            0 0 0 1px rgba(0, 0, 0, 0.08),
            0 24px 64px rgba(0, 0, 0, 0.18);
        }
        .action-chip {
          min-height: 36px;
          padding: 8px 8px;
          font-size: 12px;
          gap: 4px;
        }
        .chip-icon {
          width: 16px;
          height: 16px;
        }
        .author-avatar {
          width: 40px;
          height: 40px;
        }
        .comments-backdrop {
          position: relative;
          inset: auto;
          flex: 0 0 min(400px, 30vw);
          width: min(400px, 30vw);
          height: min(
            var(--spark-stage-h, min(calc(100dvh - 20px), 96dvh)),
            calc(var(--spark-stage-w, 620px) * 16 / 9),
            calc(100dvh - 16px)
          );
          background: transparent;
          align-items: stretch;
          justify-content: stretch;
          display: flex;
          z-index: 2;
          cursor: default;
        }
        .comments-panel {
          width: 100%;
          max-height: none;
          height: 100%;
          border-radius: 18px;
          border: 1px solid rgba(0, 0, 0, 0.1);
          box-shadow: 0 16px 48px rgba(0, 0, 0, 0.1);
          /* Instagram white comments column beside the reel. */
          background: #ffffff;
          color: #262626;
          backdrop-filter: none;
          -webkit-backdrop-filter: none;
        }
        .comments-panel .comments-title,
        .comments-panel .comment-name,
        .comments-panel .comment-text {
          color: #262626;
        }
        .comments-panel .comments-meta,
        .comments-panel .comments-meta-sub,
        .comments-panel .comment-status,
        .comments-panel .comment-empty,
        .comments-panel .comment-meta {
          color: #8e8e8e;
        }
        .comments-panel .comments-close {
          background: rgba(0, 0, 0, 0.06);
          color: #262626;
        }
        .comments-panel .comment-avatar {
          background: rgba(0, 0, 0, 0.06);
          color: #262626;
          border-color: rgba(0, 0, 0, 0.08);
        }
        .comments-panel .comment-input,
        .comments-panel textarea {
          background: #fafafa;
          color: #262626;
          border: 1px solid rgba(0, 0, 0, 0.12);
        }
        .comments-panel .composer button,
        .comments-panel button.primary {
          background: #262626;
          color: #fff;
        }
      }
      @media (min-width: 1280px) {
        .comments-backdrop {
          flex-basis: min(420px, 28vw);
          width: min(420px, 28vw);
        }
      }
      @media (min-width: 1600px) {
        .comments-backdrop {
          flex-basis: min(440px, 26vw);
          width: min(440px, 26vw);
        }
      }
    `,
  ],
})
export class ReelsPageComponent implements OnInit, OnDestroy {
  @ViewChild('feed') feedRef?: ElementRef<HTMLDivElement>;

  readonly copy = MatteryaCopy;
  countryCode = '';
  countryName = '';
  loading = false;
  error = '';
  posts: CountryPost[] = [];
  videoPosts: CountryPost[] = [];
  activeIndex = 0;
  /** Fractional scroll index for Instagram-style scale breath between snaps. */
  private scrollProgress = 0;
  private scrollPaintRaf = 0;
  /** Last index that received a full warm+paint (throttle predictive scroll warm). */
  private lastWarmIndex = -1;
  /** Dock scrub progress 0–100 (iOS SparksTimelineBar). */
  sparkProgressPct = 0;
  /** Sparks default unmuted — never start the deck silent. */
  reelMuted = false;
  meId: string | null = null;
  likeBusy: Record<string, boolean> = {};
  postActionError: Record<string, string> = {};
  private viewedPostIds = new Set<string>();

  commentOpenPostId: string | null = null;
  commentPost: CountryPost | null = null;
  commentLoading: Record<string, boolean> = {};
  commentBusy: Record<string, boolean> = {};
  commentErrors: Record<string, string> = {};
  commentDrafts: Record<string, string> = {};
  commentItems: Record<string, PostComment[]> = {};
  commentDisplay: Record<string, PostComment[]> = {};
  commentDepth: Record<string, Record<string, number>> = {};
  commentReplyTarget: Record<string, { commentId: string; authorName: string } | null> = {};
  commentLikeBusy: Record<string, Record<string, boolean>> = {};

  overflowOpen = false;
  keepToast: string | null = null;
  private keptTick = 0;
  private keepToastTimer: ReturnType<typeof setTimeout> | null = null;
  private followingIds = new Set<string>();
  private followBusyMap = new Map<string, boolean>();
  private suppressedIds = new Set<string>();
  private blockedAuthorIds = new Set<string>();
  private docClickCloser?: (event: Event) => void;
  /** iOS GlobalSparksViewer: showsOpenPostAction = false */
  readonly showsOpenPostAction = false;

  /**
   * iOS Sparks path-local warm (MediaBudget / BunnyFilm): mount tip+ahead so the
   * next swipe already has a paused first frame — not a cold black remount.
   * deepPrerollSparks ≈ playerAheadSparks (preload before enter-frame).
   * Only active has playbackActive — neighbors must not claim the play slot.
   */
  private static readonly WARM_AHEAD = 3;
  private static readonly DEEP_AHEAD = 3;
  private static readonly WARM_BEHIND = 1;
  /** Range-prefetch beyond the mounted AV band (HTTP cache before mount). */
  private static readonly RANGE_AHEAD = 5;
  /** iOS SparksQueueBudget.minQueueAhead — never leave a single-snap deck. */
  private static readonly MIN_QUEUE_AHEAD = 8;
  /** Soft cap on painted reel sections — unbounded *ngFor froze the tab. */
  private static readonly DECK_SOFT_CAP = 48;

  private seeded = false;
  private routeSub?: Subscription;
  private querySub?: Subscription;
  private pendingScrollId: string | null = null;
  private muteListener?: (event: Event) => void;
  private visibilityListener?: () => void;
  private sparksCursor: string | null = null;
  /** Distinct from Home Sparks strip session — iOS GlobalSparksViewer MIND session. */
  private sparksPlayerSession: string | null = null;
  private loadingMore = false;
  private loadMoreCooldownUntil = 0;
  /** iOS recyclePass — only soft-recycle after network walks fail. */
  private sparksRecyclePass = 0;
  private sparksNetworkExhausted = false;
  private resolvedSrc = new Map<string, string>();
  private recoveringIds = new Set<string>();
  /** Feed→Sparks mid-clip continue (iOS SparkWarmPool handoff). */
  private continueAt = 0;
  private continuePostId: string | null = null;
  private sparkProgressTimer: ReturnType<typeof setInterval> | null = null;
  private sparkResumeTimers: Array<ReturnType<typeof setTimeout>> = [];
  private sparkScrubbing = false;

  constructor(
    private route: ActivatedRoute,
    private router: Router,
    private auth: AuthService,
    private postsService: PostsService,
    private surface: SurfacePageService,
    private playback: R2PlaybackService,
    private mediaSession: MediaSessionService,
    private hubsPlayback: HubsPlaybackService,
    private catalog: HubsCatalogService,
    private follows: FollowService,
    private cdr: ChangeDetectorRef,
    private engagement: EngagementBatchService,
    private contentCache: ContentCacheService,
    private postWarm: PostDetailWarmService,
    private frame0: Frame0PosterService
  ) {
    for (const id of this.contentCache.getViewedIds(SPARKS_VIEWED_KEY)) {
      this.viewedPostIds.add(id);
    }
    // Share Home viewed ledger (iOS SparkDiscoveryEngine is cross-surface).
    for (const id of this.contentCache.getViewedIds('matterya.home.viewed.v1')) {
      this.viewedPostIds.add(id);
    }
  }

  get activePost(): CountryPost | null {
    return this.videoPosts[this.activeIndex] || null;
  }

  private paint(): void {
    try {
      this.cdr.detectChanges();
    } catch {
      // destroyed
    }
  }

  ngOnInit(): void {
    // Sparks owns the single app-wide session — silence hubs mini while open.
    if (this.hubsPlayback.isActive) this.hubsPlayback.setPlaying(false);
    this.mediaSession.claimSparks();
    // Sparks opens unmuted. Only an explicit user mute (or prior unmute=false
    // session flag) may silence the deck — never inherit sticky autoplay mute.
    this.reelMuted = this.readGlobalMute() === true;
    if (!this.reelMuted) {
      try {
        (window as any).__videoMuted = false;
      } catch {
        // ignore
      }
      window.dispatchEvent(new CustomEvent('video-player-mute', { detail: false }));
    }
    this.loadFeedbackState();
    this.muteListener = (event: Event) => {
      this.reelMuted = !!(event as CustomEvent<boolean>).detail;
      // Apply to every mounted Sparks <video> — mute one = mute the whole deck.
      this.applyMuteToAllReelVideos(this.reelMuted);
      this.paint();
    };
    window.addEventListener('video-player-mute', this.muteListener);
    this.visibilityListener = () => {
      if (typeof document !== 'undefined' && document.hidden) {
        this.pauseAllReelVideos();
        return;
      }
      // Resume active spark after brief resign (iOS resumeAfterInterrupt).
      this.resumeActiveReelVideo();
    };
    document.addEventListener('visibilitychange', this.visibilityListener);
    this.docClickCloser = () => {
      if (!this.overflowOpen) return;
      this.overflowOpen = false;
      this.paint();
    };
    document.addEventListener('click', this.docClickCloser);
    void this.loadMe();
    this.routeSub = this.route.paramMap.subscribe((params) => {
      this.countryCode = (params.get('country') || '').toUpperCase();
      this.commentOpenPostId = null;
      this.commentPost = null;
      this.overflowOpen = false;
      this.activeIndex = 0;
      this.seeded = this.applySeedFromState();
      if (!this.seeded) {
        void this.loadReels();
      } else {
        this.tryScrollToPending();
        this.warmPlaybackWindow(this.activeIndex);
        const settled = this.videoPosts[this.activeIndex];
        if (settled) this.postWarm.onSparksDwell(settled);
      }
    });
    this.querySub = this.route.queryParamMap.subscribe((params) => {
      this.pendingScrollId = params.get('postId') || params.get('post');
      this.tryScrollToPending();
    });
  }

  ngOnDestroy(): void {
    this.pauseAllReelVideos();
    this.stopSparkProgressTicker();
    for (const t of this.sparkResumeTimers) clearTimeout(t);
    this.sparkResumeTimers = [];
    this.routeSub?.unsubscribe();
    this.querySub?.unsubscribe();
    if (this.keepToastTimer) {
      clearTimeout(this.keepToastTimer);
      this.keepToastTimer = null;
    }
    if (this.muteListener) {
      window.removeEventListener('video-player-mute', this.muteListener);
      this.muteListener = undefined;
    }
    if (this.visibilityListener) {
      document.removeEventListener('visibilitychange', this.visibilityListener);
      this.visibilityListener = undefined;
    }
    if (this.docClickCloser) {
      document.removeEventListener('click', this.docClickCloser);
      this.docClickCloser = undefined;
    }
    this.mediaSession.releaseSparks();
    // If hubs mini is still alive, restore exclusive hubs ownership (paused).
    if (this.hubsPlayback.isActive) {
      this.hubsPlayback.reclaimSession();
    }
  }

  trackPostById(_: number, post: CountryPost): string {
    return post.id;
  }

  onFeedScroll(event: Event): void {
    const el = event.target as HTMLElement | null;
    if (!el || !this.videoPosts.length) return;
    const h = el.clientHeight || 1;
    const progress = el.scrollTop / h;
    this.scrollProgress = progress;
    const idx = Math.max(0, Math.min(this.videoPosts.length - 1, Math.round(progress)));
    // Predictive Range-warm toward swipe destination (no paint thrash mid-fling).
    const dest = Math.max(
      0,
      Math.min(this.videoPosts.length - 1, Math.ceil(progress + 0.15))
    );
    if (dest !== this.activeIndex && dest !== this.lastWarmIndex) {
      this.warmPlaybackWindow(dest, { paint: false });
    }
    // Scale breath via direct DOM — never full detectChanges on every scroll frame.
    if (!this.scrollPaintRaf) {
      this.scrollPaintRaf = requestAnimationFrame(() => {
        this.scrollPaintRaf = 0;
        this.applyReelBreathDom();
      });
    }
    if (idx !== this.activeIndex) {
      this.activeIndex = idx;
      this.scrollProgress = idx;
      this.sparkProgressPct = 0;
      this.sparkScrubbing = false;
      this.overflowOpen = false;
      const post = this.videoPosts[idx];
      if (post) {
        this.mediaSession.claimSparks(post.id);
        this.recordView(post);
        this.warmPlaybackWindow(idx);
        // Comments: tip only on settle — ahead warm was a network storm mid-fling.
        if (this.commentOpenPostId) {
          if (this.commentOpenPostId !== post.id) this.bindCommentsToPost(post);
        } else {
          void this.loadComments(post.id);
        }
        this.postWarm.onSparksDwell(post);
      }
      this.trimDeckSoftCap();
      this.paint();
      this.applyReelBreathDom();
      // Kick the newly active reel — warm neighbors must not leave it paused.
      requestAnimationFrame(() => this.resumeActiveReelVideo());
      window.setTimeout(() => this.resumeActiveReelVideo(), 120);
    }
    // Endless Sparks — unviewed memory fill only. Never recycle/rotate mid-scroll.
    if (this.aheadRemaining() < ReelsPageComponent.MIN_QUEUE_AHEAD) {
      const before = this.videoPosts.length;
      this.topUpAheadLocally(ReelsPageComponent.MIN_QUEUE_AHEAD, false);
      if (this.videoPosts.length !== before) this.paint();
    }
    if (
      idx >= this.videoPosts.length - 4 ||
      this.aheadRemaining() < ReelsPageComponent.MIN_QUEUE_AHEAD
    ) {
      void this.loadMoreReels();
    }
  }

  /** Active ~1.0; neighbors ease down to ~0.88 while scrolling (Instagram breath). */
  reelScaleAt(index: number): number {
    const dist = Math.abs(index - this.scrollProgress);
    const t = Math.min(1, dist);
    return 1 - t * 0.12;
  }

  reelFadeAt(index: number): number {
    const dist = Math.abs(index - this.scrollProgress);
    const t = Math.min(1, dist);
    return 1 - t * 0.28;
  }

  /** Imperative scale/fade — keeps swipe at 60fps without Angular CD. */
  private applyReelBreathDom(): void {
    const root = this.feedRef?.nativeElement;
    if (!root) return;
    const reels = root.querySelectorAll<HTMLElement>('.reel');
    const progress = this.scrollProgress;
    for (const reel of Array.from(reels)) {
      const i = Number(reel.dataset['index'] ?? NaN);
      if (!Number.isFinite(i)) continue;
      const dist = Math.abs(i - progress);
      const t = Math.min(1, dist);
      const scale = 1 - t * 0.12;
      const fade = 1 - t * 0.28;
      reel.style.setProperty('--reel-scale', String(scale));
      reel.style.setProperty('--reel-fade', String(fade));
      if (i === this.activeIndex) reel.classList.add('is-active');
      else reel.classList.remove('is-active');
    }
  }

  /** Mount AV for behind + warm ahead (iOS Sparks maxSlots / tip+neighbors). */
  shouldMountPlayer(index: number): boolean {
    const i = this.activeIndex;
    return index >= i - ReelsPageComponent.WARM_BEHIND && index <= i + ReelsPageComponent.WARM_AHEAD;
  }

  /**
   * iOS deepPrerollSparks = playerAhead — full `auto` preload on the mounted
   * ahead band so neighbors decode frame 0 before the swipe lands.
   */
  preloadFor(index: number): 'auto' | 'metadata' | 'none' {
    const delta = index - this.activeIndex;
    if (delta >= 0 && delta <= ReelsPageComponent.DEEP_AHEAD) return 'auto';
    if (this.shouldMountPlayer(index)) return 'metadata';
    return 'none';
  }

  toggleGlobalMute(): void {
    const next = !this.readGlobalMute();
    this.reelMuted = next;
    try {
      (window as any).__videoMuted = next;
    } catch {
      // ignore
    }
    this.applyMuteToAllReelVideos(next);
    window.dispatchEvent(new CustomEvent('video-player-mute', { detail: next }));
  }

  /** One mute flag for every Sparks tip + warm neighbor. */
  private applyMuteToAllReelVideos(muted: boolean): void {
    const root = this.feedRef?.nativeElement;
    if (!root) return;
    root.querySelectorAll('video').forEach((node) => {
      try {
        (node as HTMLVideoElement).muted = muted;
      } catch {
        // ignore
      }
    });
  }

  /** Expired R2 / 403 — invalidate cache and re-resolve /v1/playback. */
  onReelMediaError(post: CountryPost): void {
    if (!post?.id || this.recoveringIds.has(post.id)) return;
    this.recoveringIds.add(post.id);
    void this.ensurePlayable(post, true).finally(() => {
      window.setTimeout(() => this.recoveringIds.delete(post.id), 4000);
    });
  }

  private warmPlaybackWindow(
    index: number,
    opts: { paint?: boolean } = {}
  ): void {
    const shouldPaint = opts.paint !== false;
    const lo = Math.max(0, index - ReelsPageComponent.WARM_BEHIND);
    const mountHi = Math.min(
      this.videoPosts.length,
      index + ReelsPageComponent.WARM_AHEAD + 1
    );
    const rangeHi = Math.min(
      this.videoPosts.length,
      index + ReelsPageComponent.RANGE_AHEAD + 1
    );
    const rangeBand: CountryPost[] = [];
    for (let i = lo; i < rangeHi; i++) {
      const post = this.videoPosts[i];
      if (!post) continue;
      rangeBand.push(post);
      // Sync Bunny slug stamp — never await /v1/playback on the swipe hot path.
      void this.ensurePlayable(post);
    }
    // Tip + next: larger Range so first swipe already has moov + early media.
    const tip = this.videoPosts[index];
    if (tip) {
      this.playback.warmSlugs([tip], 768 * 1024);
      warmBunnyWindow([tip], { bytes: 768 * 1024 });
    }
    const ahead = rangeBand.filter((p) => p.id !== tip?.id);
    this.playback.warmSlugs(ahead, 512 * 1024);
    warmBunnyWindow(ahead, { bytes: 512 * 1024 });
    this.lastWarmIndex = index;
    // Remount band so newly entered ahead slots get <video preload=auto>.
    if (shouldPaint) this.paint();
  }

  /** Seconds to seek on first mount for feed→Sparks handoff (stable; no CD mutation). */
  handoffStartTime(post: CountryPost, _index: number): number | null {
    if (!this.continueAt || this.continueAt < 0.35) return null;
    if (!this.continuePostId || post.id !== this.continuePostId) return null;
    return this.continueAt;
  }

  private pauseAllReelVideos(): void {
    const root = this.feedRef?.nativeElement;
    if (!root) return;
    const videos = root.querySelectorAll('video');
    videos.forEach((video) => {
      try {
        if (!video.paused && !video.ended) video.pause();
      } catch {
        // ignore
      }
    });
  }

  private resumeActiveReelVideo(): void {
    const root = this.feedRef?.nativeElement;
    if (!root || !this.videoPosts.length) return;
    const active = this.videoPosts[this.activeIndex];
    if (!active) return;
    // Pause every other mounted reel first so the global play slot is free.
    root.querySelectorAll('.reel video').forEach((node) => {
      const video = node as HTMLVideoElement;
      const section = video.closest('.reel') as HTMLElement | null;
      if (section?.getAttribute('data-post-id') === active.id) return;
      try {
        if (!video.paused && !video.ended) video.pause();
      } catch {
        // ignore
      }
    });
    // Hard-clear the global content slot — a warm neighbor can hold it after
    // IntersectionObserver pause races, which leaves the active reel stuck
    // until a manual tap (manual play bypasses the slot check).
    VideoPlayerComponent.forceReleaseContentPlaybackSlot();
    const section = root.querySelector(
      `.reel[data-post-id="${active.id}"]`
    ) as HTMLElement | null;
    const video = section?.querySelector('video') as HTMLVideoElement | null;
    if (!video || video.ended) return;
    const wantMuted = !!this.reelMuted;
    const attempt = () => {
      if (video.ended) return;
      try {
        // Prefer session mute flag only — do not OR sticky mute from neighbor
        // first-frame paint (that left tip silent after every swipe).
        video.muted = wantMuted;
      } catch {
        // ignore
      }
      void video.play().then(() => {
        // Ensure session preference after a successful start.
        try {
          video.muted = wantMuted;
        } catch {
          // ignore
        }
        this.ensureSparkProgressTicker();
        this.syncSparkProgress();
      }).catch(() => {
        // Autoplay blocked while unmuted: mute THIS element only and retry.
        // Never rewrite the session mute flag — fast swipe was sticky-muting.
        try {
          video.muted = true;
        } catch {
          // ignore
        }
        void video
          .play()
          .then(() => {
            if (!wantMuted) {
              try {
                video.muted = false;
              } catch {
                // ignore
              }
            }
            this.ensureSparkProgressTicker();
            this.syncSparkProgress();
          })
          .catch(() => undefined);
      });
    };
    attempt();
    // Retry — mount/IO/ad-decision can leave the first play() aborted.
    for (const delay of this.sparkResumeTimers) clearTimeout(delay);
    this.sparkResumeTimers = [80, 220, 500].map((ms) =>
      window.setTimeout(() => {
        if (video.paused && !video.ended) attempt();
      }, ms)
    );
    this.ensureSparkProgressTicker();
  }

  private activeReelVideo(): HTMLVideoElement | null {
    const root = this.feedRef?.nativeElement;
    const active = this.videoPosts[this.activeIndex];
    if (!root || !active) return null;
    const section = root.querySelector(
      `.reel[data-post-id="${active.id}"]`
    ) as HTMLElement | null;
    return (section?.querySelector('video') as HTMLVideoElement | null) ?? null;
  }

  onDockScrub(event: Event): void {
    event.stopPropagation();
    const video = this.activeReelVideo();
    if (!video || !Number.isFinite(video.duration) || video.duration <= 0) return;
    const target = event.target as HTMLInputElement;
    const pct = Math.min(100, Math.max(0, Number(target.value) || 0));
    this.sparkScrubbing = true;
    this.sparkProgressPct = pct;
    video.currentTime = (pct / 100) * video.duration;
    this.syncDockScrubDom(pct);
    // Allow timeupdate to resume driving the bar after the gesture.
    window.setTimeout(() => {
      this.sparkScrubbing = false;
    }, 160);
  }

  private ensureSparkProgressTicker(): void {
    if (this.sparkProgressTimer != null) return;
    this.sparkProgressTimer = window.setInterval(() => this.syncSparkProgress(), 100);
  }

  private stopSparkProgressTicker(): void {
    if (this.sparkProgressTimer != null) {
      clearInterval(this.sparkProgressTimer);
      this.sparkProgressTimer = null;
    }
  }

  private syncSparkProgress(): void {
    if (this.sparkScrubbing) return;
    const video = this.activeReelVideo();
    if (!video || !Number.isFinite(video.duration) || video.duration <= 0) {
      if (this.sparkProgressPct !== 0) {
        this.sparkProgressPct = 0;
        this.syncDockScrubDom(0);
      }
      return;
    }
    const pct = Math.min(100, Math.max(0, (video.currentTime / video.duration) * 100));
    // Avoid thrashing for sub-pixel noise.
    if (Math.abs(pct - this.sparkProgressPct) < 0.15) {
      this.syncDockScrubDom(pct);
      return;
    }
    this.sparkProgressPct = pct;
    this.syncDockScrubDom(pct);
  }

  /** Drive the range thumb + track without waiting on Angular CD. */
  private syncDockScrubDom(pct: number): void {
    const root = this.feedRef?.nativeElement;
    if (!root) return;
    const active = this.videoPosts[this.activeIndex];
    const scrub = (
      active
        ? root.querySelector(`.reel[data-post-id="${active.id}"] .dock-scrub`)
        : root.querySelector('.dock-scrub')
    ) as HTMLInputElement | null;
    if (!scrub) return;
    scrub.style.setProperty('--scrub-pct', `${pct}%`);
    if (String(scrub.value) !== String(pct)) {
      scrub.value = String(pct);
    }
  }

  /** Click the frosted void around the stage → return to Feed (or prior page). */
  onBackdropClick(event: MouseEvent): void {
    if (event.target !== event.currentTarget) return;
    this.goBack();
  }

  onCommentsShellClick(event: MouseEvent): void {
    event.stopPropagation();
    // Mobile: dimmer wraps the sheet — tap outside panel closes comments.
    if (typeof window !== 'undefined' && window.innerWidth < 900) {
      this.closeComments();
    }
  }

  @HostListener('document:keydown.escape', ['$event'])
  onEscape(event: Event): void {
    if (this.commentOpenPostId) {
      event.preventDefault();
      this.closeComments();
      return;
    }
    if (this.overflowOpen) {
      event.preventDefault();
      this.overflowOpen = false;
      this.paint();
      return;
    }
    event.preventDefault();
    this.goBack();
  }

  goBack(): void {
    // Prefer history so Feed scroll restore (session) lands on the same place.
    if (window.history.length > 1) {
      window.history.back();
      return;
    }
    void this.router.navigate(['/feed']);
  }

  goGlobe(): void {
    void this.router.navigate(['/anonymous']);
  }

  openPost(post: CountryPost): void {
    if (!this.showsOpenPostAction) return;
    this.postWarm.warmNow(post);
    void this.router.navigate(['/post', post.id], {
      state: this.postWarm.navigateState(post),
    });
  }

  openCountrySparks(post: CountryPost): void {
    const code = (post.country_code || this.countryCode || '').trim().toUpperCase();
    if (!code || code === this.countryCode) return;
    void this.router.navigate(['/sparks', code]);
  }

  isKept(post: CountryPost): boolean {
    void this.keptTick;
    return this.catalog.isSaved(post.id);
  }

  toggleKeep(post: CountryPost): void {
    if (!post?.id) return;
    const willSave = !this.catalog.isSaved(post.id);
    this.catalog.toggleSave(post.id);
    this.keptTick++;
    // iOS: "Saved to Saved sparks" / "Removed from saved"
    this.showKeepToast(
      willSave ? `Saved to ${MatteryaCopy.savedSparks}` : 'Removed from saved'
    );
    this.paint();
  }

  authorVerified(post: CountryPost): boolean {
    return showsVerifiedBadge(post.author);
  }

  canFollowAuthor(post: CountryPost): boolean {
    const authorId = post.author_id || post.author?.user_id;
    if (!authorId || !this.meId) return false;
    return authorId !== this.meId;
  }

  isFollowingAuthor(post: CountryPost): boolean {
    const authorId = post.author_id || post.author?.user_id;
    return !!authorId && this.followingIds.has(authorId);
  }

  followBusyFor(post: CountryPost): boolean {
    const authorId = post.author_id || post.author?.user_id;
    return !!authorId && this.followBusyMap.get(authorId) === true;
  }

  async toggleFollowAuthor(post: CountryPost): Promise<void> {
    const authorId = post.author_id || post.author?.user_id;
    if (!this.meId || !authorId || authorId === this.meId) return;
    if (this.followBusyMap.get(authorId)) return;

    const wasFollowing = this.followingIds.has(authorId);
    // Optimistic — keep Sparks playing (iOS FollowButton).
    if (wasFollowing) this.followingIds.delete(authorId);
    else this.followingIds.add(authorId);
    this.followBusyMap.set(authorId, true);
    this.paint();

    try {
      if (wasFollowing) await this.follows.unfollow(this.meId, authorId);
      else await this.follows.follow(this.meId, authorId);
    } catch {
      if (wasFollowing) this.followingIds.add(authorId);
      else this.followingIds.delete(authorId);
      this.postActionError[post.id] = 'Couldn’t update follow.';
    } finally {
      this.followBusyMap.delete(authorId);
      this.paint();
    }
  }

  private showKeepToast(message: string): void {
    this.keepToast = message;
    if (this.keepToastTimer) clearTimeout(this.keepToastTimer);
    this.keepToastTimer = setTimeout(() => {
      if (this.keepToast === message) this.keepToast = null;
      this.keepToastTimer = null;
      this.paint();
    }, 1600);
  }

  compactCount(n: number): string {
    const v = Math.abs(n || 0);
    if (v >= 1_000_000) {
      const m = v / 1_000_000;
      return m >= 10 ? `${Math.round(m)}M` : `${m.toFixed(1)}M`;
    }
    if (v >= 1_000) {
      const k = v / 1_000;
      return k >= 10 ? `${Math.round(k)}K` : `${k.toFixed(1)}K`;
    }
    return String(v);
  }

  isOwnPost(post: CountryPost): boolean {
    if (!this.meId || !post) return false;
    return post.author_id === this.meId || post.author?.user_id === this.meId;
  }

  toggleOverflow(event: Event): void {
    event.stopPropagation();
    this.overflowOpen = !this.overflowOpen;
    this.paint();
  }

  notInterested(post: CountryPost): void {
    this.overflowOpen = false;
    this.suppressPost(post, 'not_interested');
  }

  hideSpark(post: CountryPost): void {
    this.overflowOpen = false;
    this.suppressPost(post, 'hide');
  }

  blockAuthor(post: CountryPost): void {
    this.overflowOpen = false;
    const authorId = post.author_id || post.author?.user_id;
    if (authorId) {
      this.blockedAuthorIds.add(authorId);
      this.persistBlockedAuthors();
    }
    this.suppressPost(post, 'not_interested');
  }

  async reportSpark(post: CountryPost): Promise<void> {
    this.overflowOpen = false;
    const reason = window.prompt(`Report this ${this.copy.spark.toLowerCase()}`, 'spam')?.trim();
    if (!reason || !post?.id) return;
    try {
      await this.postsService.reportPost(post.id, reason);
      this.suppressPost(post, 'hide');
    } catch {
      this.postActionError[post.id] = 'Couldn’t report right now.';
      this.paint();
    }
  }

  private suppressPost(post: CountryPost, _kind: 'not_interested' | 'hide'): void {
    if (!post?.id) return;
    this.suppressedIds.add(post.id);
    this.persistSuppressed();
    const idx = this.videoPosts.findIndex((p) => p.id === post.id);
    this.videoPosts = this.videoPosts.filter((p) => p.id !== post.id);
    this.posts = this.posts.filter((p) => p.id !== post.id);
    if (idx >= 0) {
      this.activeIndex = Math.min(idx, Math.max(0, this.videoPosts.length - 1));
    }
    const next = this.videoPosts[this.activeIndex];
    if (next) this.mediaSession.claimSparks(next.id);
    this.warmPlaybackWindow(this.activeIndex);
    this.paint();
  }

  private loadFeedbackState(): void {
    try {
      const raw = localStorage.getItem(SPARKS_FEEDBACK_KEY);
      const parsed = raw ? JSON.parse(raw) : [];
      this.suppressedIds = new Set(Array.isArray(parsed) ? parsed.map(String) : []);
    } catch {
      this.suppressedIds = new Set();
    }
    try {
      const raw = localStorage.getItem(SPARKS_BLOCKED_KEY);
      const parsed = raw ? JSON.parse(raw) : [];
      this.blockedAuthorIds = new Set(Array.isArray(parsed) ? parsed.map(String) : []);
    } catch {
      this.blockedAuthorIds = new Set();
    }
  }

  private readSparksPlayerCursor(): string | null {
    try {
      // localStorage survives hard refresh — sessionStorage always restarted at sticky page-1.
      const raw =
        localStorage.getItem(SPARKS_PLAYER_CURSOR_KEY) ||
        sessionStorage.getItem(SPARKS_PLAYER_CURSOR_KEY);
      const v = String(raw || '').trim();
      return v || null;
    } catch {
      return null;
    }
  }

  private persistSparksPlayerCursor(cursor: string | null): void {
    try {
      if (cursor) {
        localStorage.setItem(SPARKS_PLAYER_CURSOR_KEY, cursor);
        sessionStorage.setItem(SPARKS_PLAYER_CURSOR_KEY, cursor);
      } else {
        localStorage.removeItem(SPARKS_PLAYER_CURSOR_KEY);
        sessionStorage.removeItem(SPARKS_PLAYER_CURSOR_KEY);
      }
    } catch {
      // ignore
    }
  }

  private clearSparksPlayerCursor(): void {
    this.persistSparksPlayerCursor(null);
  }

  private readSparksLastHead(): string[] {
    try {
      const raw =
        localStorage.getItem(SPARKS_LAST_HEAD_KEY) ||
        sessionStorage.getItem(SPARKS_LAST_HEAD_KEY);
      const parsed = raw ? JSON.parse(raw) : [];
      return Array.isArray(parsed)
        ? parsed.map(String).filter((id) => /^[0-9a-f-]{36}$/i.test(id)).slice(0, 48)
        : [];
    } catch {
      return [];
    }
  }

  private persistSparksLastHead(ids: string[]): void {
    try {
      const clean = ids.filter((id) => /^[0-9a-f-]{36}$/i.test(id)).slice(0, 48);
      const json = JSON.stringify(clean);
      localStorage.setItem(SPARKS_LAST_HEAD_KEY, json);
      sessionStorage.setItem(SPARKS_LAST_HEAD_KEY, json);
    } catch {
      // ignore
    }
  }

  private nextSparksOpenCount(): number {
    try {
      const n = Number(localStorage.getItem(SPARKS_OPEN_COUNT_KEY) || 0) + 1;
      localStorage.setItem(SPARKS_OPEN_COUNT_KEY, String(n));
      return n;
    } catch {
      return Date.now() % 97;
    }
  }

  /**
   * iOS beginFreshSparksSession shuffle — seeded Fisher–Yates so every open
   * is a new tip, not sticky page-1 rotated by a tiny openCount%12.
   */
  private shuffleDeckForOpen(posts: CountryPost[], openCount: number): CountryPost[] {
    if (posts.length < 3) return posts;
    const out = posts.slice();
    let seed = (openCount + 1) * 2654435761 >>> 0;
    const rnd = () => {
      seed = (seed * 1664525 + 1013904223) >>> 0;
      return seed / 0x100000000;
    };
    for (let i = out.length - 1; i > 0; i--) {
      const j = Math.floor(rnd() * (i + 1));
      const tmp = out[i];
      out[i] = out[j];
      out[j] = tmp;
    }
    return out;
  }

  /** Demote last session tip IDs to the tail (iOS demote / skipViewed spirit). */
  private demoteLastHead(posts: CountryPost[], lastHead: string[]): CountryPost[] {
    if (!posts.length || !lastHead.length) return posts;
    const head = new Set(lastHead);
    const fresh: CountryPost[] = [];
    const seen: CountryPost[] = [];
    for (const p of posts) {
      if (p?.id && head.has(p.id)) seen.push(p);
      else fresh.push(p);
    }
    return fresh.length ? [...fresh, ...seen] : posts;
  }

  private persistSuppressed(): void {
    try {
      localStorage.setItem(SPARKS_FEEDBACK_KEY, JSON.stringify([...this.suppressedIds].slice(-2000)));
    } catch {
      // ignore
    }
  }

  private persistBlockedAuthors(): void {
    try {
      localStorage.setItem(SPARKS_BLOCKED_KEY, JSON.stringify([...this.blockedAuthorIds].slice(-500)));
    } catch {
      // ignore
    }
  }

  private passesFeedback(post: CountryPost): boolean {
    if (!post?.id) return false;
    if (this.suppressedIds.has(post.id)) return false;
    const authorId = post.author_id || post.author?.user_id;
    if (authorId && this.blockedAuthorIds.has(authorId)) return false;
    return true;
  }

  async sharePost(post: CountryPost): Promise<void> {
    const url = `${window.location.origin}/post/${post.id}`;
    const title =
      displayText(post.title) || this.captionFor(post) || 'Matterya Spark';
    const bodyText = displayText(post.body) || null;
    try {
      sessionStorage.setItem(
        'matterya.share.draft',
        JSON.stringify({
          postId: post.id,
          kind: 'reel',
          title,
          bodyText,
          authorName: post.author?.display_name || post.author?.username || null,
          authorId: post.author_id || post.author?.user_id || null,
          mediaUrl: post.media_url || null,
          posterUrl: post.thumb_url || null,
          mediaType: post.media_type || 'reel',
          url,
          text: title,
          at: Date.now(),
        })
      );
    } catch {
      // ignore
    }
    void this.router.navigate(['/messages'], {
      queryParams: { sharePost: post.id, shareText: title, shareUrl: url },
    });
  }

  displayName(post: CountryPost): string {
    return post.author?.display_name || post.author?.username || 'Member';
  }

  initialsFor(post: CountryPost): string {
    return this.displayName(post).slice(0, 2).toUpperCase();
  }

  avatarFor(post: CountryPost): string {
    return resolveAvatarUrl(
      post.author?.avatar_url,
      post.author?.username || post.author?.user_id || post.author_id
    );
  }

  commentAvatar(comment: PostComment): string {
    return resolveAvatarUrl(
      comment.author?.avatar_url,
      comment.author?.username || comment.author?.user_id || comment.author_id
    );
  }

  captionFor(post: CountryPost): string {
    return (
      displayText(post.media_caption) ||
      displayText(post.body) ||
      displayText(post.title) ||
      ''
    );
  }

  displayCommentBody(comment: { body?: string | null }): string {
    return displayText(comment?.body);
  }

  posterFor(post: CountryPost): string | null {
    if (!post?.id) return null;
    // LongForm: YouTube hqdefault is instant and public (Instagram-class card chrome).
    const yt = this.longFormYouTubePoster(post);
    if (yt) return yt;
    const frame0 = this.frame0.url(post.id);
    // Cached /v1/poster often returns media.matterya.com/…/frame0_512.webp which 404s
    // until Frame0 is synced to Bunny — never paint a broken poster over film.
    if (frame0 && !this.isDeadBunnyFrame0(frame0)) return frame0;
    const thumb = String(post.thumb_url || '').trim();
    // Private R2 account host 403s → broken-image glyph over the film.
    if (!thumb || /r2\.cloudflarestorage\.com/i.test(thumb)) return null;
    if (looksLikeBunnyCDNUrl(thumb) && /frame0_/i.test(thumb)) return null;
    const resolved = resolveMediaUrl(thumb);
    if (!resolved || /r2\.cloudflarestorage\.com/i.test(resolved)) return null;
    if (/\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(resolved)) return null;
    if (this.isDeadBunnyFrame0(resolved)) return null;
    return resolved;
  }

  /** LongForm/<Country>/<youtube11>/… → i.ytimg.com hqdefault (instant). */
  private longFormYouTubePoster(post: CountryPost): string | null {
    const blob =
      typeof post.media_url === 'object' && post.media_url
        ? JSON.stringify(post.media_url)
        : String(post.media_url || post.thumb_url || '');
    const m =
      blob.match(/LongForm\/[^/"'\s]+\/([a-zA-Z0-9_-]{11})\//i) ||
      blob.match(/\/([a-zA-Z0-9_-]{11})\/video\.mp4/i);
    const id = m?.[1];
    if (!id || !/LongForm\//i.test(blob)) return null;
    return `https://i.ytimg.com/vi/${id}/hqdefault.jpg`;
  }

  private isDeadBunnyFrame0(url: string): boolean {
    const u = String(url || '');
    return looksLikeBunnyCDNUrl(u) && /frame0_/i.test(u);
  }

  openAuthorProfile(
    author: CountryPost['author'] | PostComment['author'] | null | undefined,
    fallbackId?: string | null
  ): void {
    const slug = author?.username?.trim() || fallbackId || author?.user_id;
    if (!slug) return;
    void this.router.navigate(['/user', slug]);
  }

  /** Keep next arrow live while network can still grow the deck. */
  canStepSpark(delta: number): boolean {
    if (!this.videoPosts.length) return false;
    if (delta < 0) return this.activeIndex > 0;
    if (this.activeIndex < this.videoPosts.length - 1) return true;
    return !this.sparksNetworkExhausted || this.loadingMore || !!this.sparksCursor;
  }

  /**
   * Desktop right-rail arrows — step one spark; kick loadMore at the tip.
   */
  stepSpark(delta: number): void {
    if (!delta || !this.videoPosts.length) return;
    if (delta > 0 && this.activeIndex >= this.videoPosts.length - 1) {
      void this.loadMoreReels();
      return;
    }
    const next = Math.max(
      0,
      Math.min(this.videoPosts.length - 1, this.activeIndex + delta)
    );
    if (next === this.activeIndex) return;
    const root = this.feedRef?.nativeElement;
    const target = root?.querySelectorAll<HTMLElement>('.reel')?.[next];
    // Instant snap — smooth scroll fought fling and left arrows feeling dead.
    if (target) {
      target.scrollIntoView({ behavior: 'auto', block: 'start' });
    }
    this.activeIndex = next;
    this.scrollProgress = next;
    const post = this.videoPosts[next];
    if (post) {
      this.recordView(post);
      this.warmPlaybackWindow(next);
      void this.loadComments(post.id);
      if (this.commentOpenPostId) this.bindCommentsToPost(post);
      this.mediaSession.claimSparks(post.id);
    }
    this.paint();
    requestAnimationFrame(() => this.resumeActiveReelVideo());
    if (this.aheadRemaining() < ReelsPageComponent.MIN_QUEUE_AHEAD) {
      void this.loadMoreReels();
    }
  }

  /** iOS SparkDiscoveryEngine.isViewed(post) — any clip identity already watched. */
  private isSparkViewed(post: CountryPost | null | undefined): boolean {
    if (!post?.id) return false;
    for (const key of sparkDiscoveryKeys(post)) {
      if (this.viewedPostIds.has(key)) return true;
    }
    return false;
  }

  recordView(post: CountryPost): void {
    if (!post?.id) return;
    const keys = sparkDiscoveryKeys(post);
    let added = false;
    for (const key of keys) {
      if (this.viewedPostIds.has(key)) continue;
      this.viewedPostIds.add(key);
      added = true;
    }
    if (!added) return;
    this.contentCache.setViewedIds(SPARKS_VIEWED_KEY, this.viewedPostIds);
    void this.postsService.recordView(post);
  }

  async togglePostLike(post: CountryPost): Promise<void> {
    if (!this.meId) {
      this.postActionError[post.id] = 'Sign in to like.';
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
    } catch (e: any) {
      this.postActionError[post.id] = e?.message ?? String(e);
    } finally {
      this.likeBusy[post.id] = false;
    }
  }

  toggleComments(post: CountryPost): void {
    if (this.commentOpenPostId === post.id) {
      this.closeComments();
      return;
    }
    this.bindCommentsToPost(post);
  }

  /** Point the open comments panel at `post` (swipe handoff or open). */
  private bindCommentsToPost(post: CountryPost): void {
    if (!post?.id) return;
    this.commentOpenPostId = post.id;
    this.commentPost = post;
    if (this.commentDrafts[post.id] == null) this.commentDrafts[post.id] = '';
    this.commentReplyTarget[post.id] = null;
    if (!this.commentItems[post.id] && !this.commentLoading[post.id]) {
      void this.loadComments(post.id);
    }
  }

  closeComments(): void {
    this.commentOpenPostId = null;
    this.commentPost = null;
  }

  startCommentReply(postId: string, comment: PostComment): void {
    if (!postId || !comment?.id) return;
    this.commentReplyTarget[postId] = {
      commentId: comment.id,
      authorName: this.commentAuthorName(comment),
    };
  }

  cancelCommentReply(postId: string): void {
    this.commentReplyTarget[postId] = null;
  }

  async toggleCommentLike(postId: string, comment: PostComment): Promise<void> {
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
        ...this.commentLikeBusy[postId],
        [comment.id]: false,
      };
    }
  }

  async submitComment(postId: string): Promise<void> {
    if (!this.meId) {
      this.commentErrors[postId] = 'Sign in to comment.';
      return;
    }
    const draft = (this.commentDrafts[postId] ?? '').trim();
    if (!draft) {
      this.commentErrors[postId] = 'Write something before commenting.';
      return;
    }
    if (this.commentBusy[postId]) return;
    this.commentBusy[postId] = true;
    this.commentErrors[postId] = '';
    try {
      const parentId = this.commentReplyTarget[postId]?.commentId ?? null;
      const comment = await this.postsService.addComment(postId, draft, parentId);
      this.applyCommentUpdate(postId, comment);
      this.commentDrafts[postId] = '';
      this.commentReplyTarget[postId] = null;
      this.bumpPostCommentCount(postId, 1);
    } catch (e: any) {
      this.commentErrors[postId] = e?.message ?? String(e);
    } finally {
      this.commentBusy[postId] = false;
    }
  }

  private async loadMe(): Promise<void> {
    try {
      const user = await this.withTimeout(this.auth.getUser(), 3000, 'auth');
      this.meId = user?.id ?? null;
    } catch {
      this.meId = null;
    }
    await this.refreshFollowingSnapshot();
    this.paint();
  }

  private async refreshFollowingSnapshot(): Promise<void> {
    if (!this.meId) {
      this.followingIds.clear();
      return;
    }
    try {
      const ids = await this.follows.listFollowingIds(this.meId);
      this.followingIds = new Set(ids);
    } catch {
      // keep prior snapshot
    }
  }

  retrySparks(): void {
    void this.loadReels();
  }

  private async loadReels(): Promise<void> {
    this.loading = true;
    this.error = '';
    this.posts = [];
    this.videoPosts = [];
    this.sparksCursor = null;
    this.paint();

    const hardStop = window.setTimeout(() => {
      if (!this.loading) return;
      this.loading = false;
      if (!this.videoPosts.length && !this.error) {
        this.error = `${MatteryaCopy.sparks} is taking too long. Try again.`;
      }
      this.paint();
    }, 10000);

    try {
      // Exact iOS PostsService.beginFreshSparksSession:
      // cursor null · skipViewed true → retry false if thin · 4× discoverSparks ·
      // unviewed-only deck (never park watched at tip). Wire exclude = lastHead only
      // (full viewed ledger on exclude starved the pool into the same tip forever).
      this.sparksPlayerSession = `sp-${Date.now().toString(36)}-${Math.random()
        .toString(36)
        .slice(2, 8)}`;
      const lastHead = this.readSparksLastHead();
      const skipViewed = new Set<string>([
        ...lastHead,
        ...[...this.viewedPostIds].slice(-400),
      ]);

      let surface = await this.withTimeout(
        this.surface.fetchSparksPages(80, {
          startingCursor: null,
          maxPages: 4,
          excludeIds: lastHead,
          session: this.sparksPlayerSession,
          skipIds: skipViewed,
        }),
        8000,
        'thinSparksPages'
      ).catch(() => null);

      // If skipViewed ate the window, walk again without the full viewed ledger.
      if ((surface?.items?.length || 0) < 24) {
        const retry = await this.withTimeout(
          this.surface.fetchSparksPages(80, {
            startingCursor: null,
            maxPages: 3,
            excludeIds: lastHead,
            session: this.sparksPlayerSession,
            skipIds: lastHead,
          }),
          7000,
          'thinSparksPagesRetry'
        ).catch(() => null);
        if ((retry?.items?.length || 0) > (surface?.items?.length || 0)) {
          surface = retry;
        }
      }

      let pool: CountryPost[] = (surface?.items || []).filter((p) =>
        this.isPlayableSpark(p)
      );
      this.sparksCursor = surface?.nextCursor ?? null;
      if (surface?.session) this.sparksPlayerSession = surface.session;
      this.persistSparksPlayerCursor(this.sparksCursor);

      // Discover more ShortForm — keep shallow so open stays fast (and never ingest photos).
      const seen = new Set(pool.map((p) => p.id).filter(Boolean));
      for (const id of lastHead) if (id) seen.add(id);
      for (let i = 0; i < 2; i++) {
        const exclude = [...seen].slice(0, 48);
        const discovered = await this.withTimeout(
          this.postsService.discoverSparks(60, exclude),
          7000,
          `discoverSparks_${i}`
        ).catch(() => [] as CountryPost[]);
        let added = 0;
        for (const p of discovered || []) {
          if (!p?.id || seen.has(p.id)) continue;
          if (!this.isPlayableSpark(p)) continue;
          if (this.isSparkViewed(p)) continue;
          seen.add(p.id);
          pool.push(p);
          added += 1;
          if (added >= 40) break;
        }
        if (added === 0) break;
        if (pool.length >= 120) break;
      }

      // Optional recent walk — ShortForm only (listRecent is the whole firehose).
      if (pool.length < 40) {
        let recentBefore: string | null = null;
        for (let i = 0; i < 3; i++) {
          const page: CountryPost[] = await this.withTimeout(
            this.postsService.listRecent(100, recentBefore),
            5000,
            `recentPosts_${i}`
          ).catch(() => [] as CountryPost[]);
          if (!page.length) break;
          for (const p of page) {
            if (!p?.id || seen.has(p.id)) continue;
            if (!this.isPlayableSpark(p)) continue;
            if (this.isSparkViewed(p)) continue;
            seen.add(p.id);
            pool.push(p);
          }
          const lastCreated: string | null | undefined = page[page.length - 1]?.created_at;
          recentBefore = lastCreated ? String(lastCreated) : null;
          if (!recentBefore || page.length < 40) break;
          if (pool.length >= 120) break;
        }
      }

      // Same underlying clip once — never stack original + re-shares (iOS content key).
      pool = breakAdjacentSameMedia(dedupeHomeFeedContent(pool));

      // Instant Bunny slug stamp (sync) — no await /v1/playback (Instagram-class open).
      void this.playback.freshenPosts(pool.slice(0, 12), 12).catch(() => pool);
      for (const p of pool) {
        const src = this.playback.resolvedSrc(p) || bunnyPlayUrl(p.media_url) || this.rawVideoUrl(p);
        if (src) this.resolvedSrc.set(p.id, src);
      }
      this.playback.warmSlugs(pool.slice(0, 8), 768 * 1024);
      warmBunnyWindow(pool.slice(0, 8), { bytes: 768 * 1024 });

      this.posts = pool;
      this.sparksRecyclePass = 0;
      this.sparksNetworkExhausted = false;
      const playableAll = pool.filter((p) => this.isPlayableSpark(p) && this.passesFeedback(p));
      // iOS hard rule: Sparks player open = unviewed only. Never park watched at
      // tip OR tail on open (early recycle made watched clips come back too soon).
      const playable = playableAll.filter((p) => !this.isSparkViewed(p));
      const openCount = this.nextSparksOpenCount();
      const ranked = this.demoteLastHead(playable, lastHead);
      this.videoPosts = breakAdjacentSameMedia(
        this.shuffleDeckForOpen(ranked, openCount)
      );
      // Unviewed ahead pad only — swipe snaps from cold inventory, not recycle.
      this.topUpAheadLocally(ReelsPageComponent.MIN_QUEUE_AHEAD, false);
      // Absolute empty only (gesture needs ≥2 snaps). Prefer network over recycle.
      if (this.videoPosts.length < 2) {
        this.appendPlayable(playableAll, { allowViewed: false });
      }
      if (this.videoPosts.length < 2) {
        this.appendPlayable(playableAll, { allowViewed: true });
        this.sparksRecyclePass = 1;
      }
      // Harden: if still thin after local pad, await one network top-up before
      // settling so the first paint is never a single-snap dead gesture.
      if (
        this.videoPosts.length < 2 ||
        this.aheadRemaining() < ReelsPageComponent.MIN_QUEUE_AHEAD
      ) {
        await this.loadMoreReels();
        this.topUpAheadLocally(ReelsPageComponent.MIN_QUEUE_AHEAD, false);
      }
      if (this.videoPosts.length < 2) {
        this.topUpAheadLocally(ReelsPageComponent.MIN_QUEUE_AHEAD, true);
        this.sparksRecyclePass = Math.max(this.sparksRecyclePass, 1);
      }
      this.persistSparksLastHead(this.videoPosts.slice(0, 36).map((p) => p.id));
      if (!this.countryName) {
        this.countryName =
          this.videoPosts.find((p) => p.country_name)?.country_name ||
          this.countryCode ||
          'World';
      }
      if (this.videoPosts.length) {
        this.engagement.rankedServed('sparks_for_you', this.videoPosts);
      }
      this.tryScrollToPending();
      const first = this.videoPosts[0];
      if (first) {
        this.mediaSession.claimSparks(first.id);
        // iOS markWatched on settle — don't wait for 0.5s viewed emit.
        this.recordView(first);
      }
      this.warmPlaybackWindow(this.activeIndex);
      this.warmCommentsAhead(this.activeIndex);
      if (first) this.postWarm.onSparksDwell(first);
      requestAnimationFrame(() => this.resumeActiveReelVideo());
      window.setTimeout(() => this.resumeActiveReelVideo(), 180);
      // Keep draining while ahead thin — still unviewed-only until exhausted.
      if (this.aheadRemaining() < ReelsPageComponent.MIN_QUEUE_AHEAD) {
        void this.loadMoreReels();
      }
    } catch (e: any) {
      this.error = e?.message ?? String(e);
    } finally {
      window.clearTimeout(hardStop);
      this.loading = false;
      this.paint();
    }
  }

  /**
   * iOS ReelsVerticalFeed.ensureBulkQueueAhead / loadMoreReels —
   * unviewed first; recycle only after network is exhausted (recyclePass).
   */
  private async loadMoreReels(): Promise<void> {
    if (this.loadingMore || this.loading) return;
    if (Date.now() < this.loadMoreCooldownUntil) return;
    this.loadingMore = true;
    const before = this.videoPosts.length;
    const target = before + Math.max(12, ReelsPageComponent.MIN_QUEUE_AHEAD);
    try {
      // Instant unviewed memory fill (never recycle here).
      this.topUpAheadLocally(ReelsPageComponent.MIN_QUEUE_AHEAD, false);
      if (this.aheadRemaining() >= ReelsPageComponent.MIN_QUEUE_AHEAD) return;

      // In-pager IDs only — viewed ledger on exclude caused the same-clip loop.
      const excludeIds = this.videoPosts.map((p) => p.id).filter(Boolean);
      let walks = 0;
      let cursor = this.sparksCursor;
      let skipViewedPass = true;
      let absorbedAny = false;
      // Cap walks — 16×5 pages locked the main thread / froze the tab.
      while (walks < 4 && this.videoPosts.length < target) {
        walks += 1;
        const lenBefore = this.videoPosts.length;
        const skipIds = skipViewedPass
          ? [...excludeIds, ...[...this.viewedPostIds].slice(-80)]
          : excludeIds;
        const surface = await this.withTimeout(
          this.surface.fetchSparksPages(24, {
            startingCursor: cursor || undefined,
            maxPages: 2,
            excludeIds,
            session: this.sparksPlayerSession,
            skipIds,
          }),
          5000,
          `sparkLoadMore_${walks}`
        ).catch(() => null);
        if (!surface) break;
        this.sparksCursor = surface.nextCursor;
        cursor = surface.nextCursor;
        this.persistSparksPlayerCursor(this.sparksCursor);
        if (surface.session) this.sparksPlayerSession = surface.session;
        if (surface.items.length) {
          void this.playback.freshenPosts(surface.items.slice(0, 4), 4).catch(() => undefined);
          this.appendPlayable(surface.items, { allowViewed: false });
          this.playback.warmSlugs(surface.items.slice(0, 3), 256 * 1024);
          for (const p of surface.items) {
            if (p?.id) excludeIds.push(p.id);
          }
        }
        if (this.videoPosts.length > lenBefore) absorbedAny = true;
        if (this.aheadRemaining() >= ReelsPageComponent.MIN_QUEUE_AHEAD) return;

        if (!surface.items.length || this.videoPosts.length === lenBefore) {
          if (skipViewedPass) {
            skipViewedPass = false;
            continue;
          }
        }
        if (!cursor) {
          if (skipViewedPass) {
            skipViewedPass = false;
            continue;
          }
          break;
        }
      }

      if (this.aheadRemaining() >= ReelsPageComponent.MIN_QUEUE_AHEAD) return;

      // Cursor exhausted — GraphQL discover (still unviewed-only).
      const discovered = await this.withTimeout(
        this.postsService.discoverSparks(
          32,
          this.videoPosts.map((p) => p.id).slice(0, 32)
        ),
        4000,
        'discoverSparksMore'
      ).catch(() => [] as CountryPost[]);
      if (discovered.length) {
        void this.playback.freshenPosts(discovered.slice(0, 4), 4).catch(() => undefined);
        this.appendPlayable(discovered, { allowViewed: false });
        this.playback.warmSlugs(discovered.slice(0, 3), 256 * 1024);
        if (this.aheadRemaining() >= ReelsPageComponent.MIN_QUEUE_AHEAD) return;
      }

      // iOS: only recycle after loadMore exhausted the cursor / unviewed inventory.
      this.sparksNetworkExhausted = true;
      this.sparksRecyclePass += 1;
      if (this.sparksRecyclePass >= 1 && this.aheadRemaining() < 2) {
        this.topUpAheadLocally(ReelsPageComponent.MIN_QUEUE_AHEAD, true);
      }
      if (
        this.sparksRecyclePass >= 2 &&
        this.aheadRemaining() < ReelsPageComponent.MIN_QUEUE_AHEAD
      ) {
        this.rotateQueueForEndless();
      }
      if (!absorbedAny && this.aheadRemaining() < 2) {
        this.appendPlayable(this.posts, { allowViewed: true });
      }
    } finally {
      this.loadingMore = false;
      this.loadMoreCooldownUntil = Date.now() + 600;
      this.trimDeckSoftCap();
      this.paint();
    }
  }

  /** Drop far-behind reels so *ngFor cannot grow without bound. */
  private trimDeckSoftCap(): void {
    const cap = ReelsPageComponent.DECK_SOFT_CAP;
    const n = this.videoPosts.length;
    if (n <= cap) return;
    const live = Math.max(0, Math.min(this.activeIndex, n - 1));
    const keepBehind = 6;
    const keepAhead = Math.max(ReelsPageComponent.MIN_QUEUE_AHEAD + 4, 16);
    const start = Math.max(0, live - keepBehind);
    const end = Math.min(n, live + keepAhead + 1);
    // Only trim when far past the tip — avoid chopping mid-swipe.
    if (start <= 0 && end >= n) return;
    if (n - (end - start) < 8) return;
    const liveId = this.videoPosts[live]?.id;
    this.videoPosts = this.videoPosts.slice(start, end);
    if (liveId) {
      const next = this.videoPosts.findIndex((p) => p.id === liveId);
      if (next >= 0) this.activeIndex = next;
    }
  }

  /** Snaps below the active tip (iOS ahead remaining). */
  private aheadRemaining(): number {
    return Math.max(0, this.videoPosts.length - this.activeIndex - 1);
  }

  /**
   * iOS topUpAheadLocally — pad the TAIL from in-memory catalog.
   * Never reshuffles the tip; recycle only appends after live clips.
   */
  private topUpAheadLocally(want: number, allowRecycle: boolean): number {
    const aheadBefore = this.aheadRemaining();
    if (aheadBefore >= want) return aheadBefore;
    // Pad the TAIL from the open-session catalog (iOS sparksCatalogSnapshot).
    this.appendPlayable(this.posts, { allowViewed: allowRecycle });
    return this.aheadRemaining();
  }

  /**
   * iOS rotateQueueForEndless — move far-behind clips to the tail so swipe
   * never stalls when the network has nothing new.
   */
  private rotateQueueForEndless(): void {
    const n = this.videoPosts.length;
    if (n < 8) return;
    const liveIndex = Math.max(0, Math.min(this.activeIndex, n - 1));
    const ahead = Math.max(0, n - liveIndex - 1);
    const keepBehind = ahead < 8 ? 6 : 24;
    const dropCount = Math.max(0, liveIndex - keepBehind);
    if (dropCount < 4) return;
    const liveId = this.videoPosts[liveIndex]?.id;
    const moved = this.videoPosts.slice(0, dropCount);
    const keep = this.videoPosts.slice(dropCount);
    this.videoPosts = [...keep, ...moved];
    if (liveId) {
      const next = this.videoPosts.findIndex((p) => p.id === liveId);
      if (next >= 0) this.activeIndex = next;
    }
  }

  private appendPlayable(
    batch: CountryPost[],
    opts: { allowViewed?: boolean } = {}
  ): void {
    const seen = new Set(this.videoPosts.map((p) => p.id));
    const seenKeys = new Set(
      this.videoPosts.map((p) => homeFeedContentKey(p)).filter(Boolean)
    );
    const keepHead = this.continuePostId;
    // iOS: never silently widen to viewed — caller opts in only when empty.
    const allowViewed = !!opts.allowViewed;
    const added: CountryPost[] = [];
    let prevKey =
      this.videoPosts.length > 0
        ? homeFeedContentKey(this.videoPosts[this.videoPosts.length - 1])
        : '';
    const deferred: CountryPost[] = [];
    for (const post of batch) {
      if (!post?.id || seen.has(post.id)) continue;
      const key = homeFeedContentKey(post);
      if (key && seenKeys.has(key)) continue;
      if (this.isSparkViewed(post) && post.id !== keepHead && !allowViewed) continue;
      if (!this.isPlayableSpark(post) || !this.passesFeedback(post)) continue;
      // Bunny slug first — never drop endless appends waiting on /v1/playback.
      const src =
        bunnyPlayUrl(post.media_url) ||
        this.playback.resolvedSrc(post) ||
        this.rawVideoUrl(post);
      if (!src) continue;
      this.resolvedSrc.set(post.id, src);
      // Defer same-media neighbor — never stack identical clips back-to-back.
      if (key && prevKey && key === prevKey) {
        deferred.push(post);
        continue;
      }
      seen.add(post.id);
      if (key) seenKeys.add(key);
      added.push(post);
      prevKey = key || prevKey;
    }
    for (const post of deferred) {
      if (!post?.id || seen.has(post.id)) continue;
      const key = homeFeedContentKey(post);
      if (key && seenKeys.has(key)) continue;
      seen.add(post.id);
      if (key) seenKeys.add(key);
      added.push(post);
    }
    if (!added.length) return;
    this.videoPosts = breakAdjacentSameMedia([...this.videoPosts, ...added]);
    this.posts = this.mergeUnique(this.posts, added);
  }

  private mergeUnique(primary: CountryPost[], extra: CountryPost[]): CountryPost[] {
    return breakAdjacentSameMedia(dedupeHomeFeedContent([...primary, ...extra]));
  }

  private async ensurePlayable(post: CountryPost, force = false): Promise<void> {
    if (!post?.id) return;
    if (!force && this.resolvedSrc.has(post.id)) return;
    if (force) {
      this.resolvedSrc.delete(post.id);
      this.playback.invalidate(post.id);
    }
    // Bunny slug first — sync, Instagram-speed. No API unless hard miss + force.
    const bunny = bunnyPlayUrl(post.media_url) || this.playback.resolvedSrc(post);
    if (bunny && (!force || canPlayViaBunnySlug(post))) {
      this.resolvedSrc.set(post.id, bunny);
      this.paint();
      return;
    }
    const fallback = this.rawVideoUrl(post) || bunny;
    const url = await this.playback.playURL(post.id, fallback);
    if (url) {
      this.resolvedSrc.set(post.id, url);
      this.paint();
    }
  }

  private async withTimeout<T>(promise: Promise<T>, ms: number, label: string): Promise<T> {
    let timer: ReturnType<typeof setTimeout> | null = null;
    try {
      return await Promise.race([
        promise,
        new Promise<T>((_, reject) => {
          timer = setTimeout(() => reject(new Error(`${label} timeout`)), ms);
        }),
      ]);
    } finally {
      if (timer) clearTimeout(timer);
    }
  }

  private applySeedFromState(): boolean {
    const state = (history.state || {}) as {
      seedPosts?: CountryPost[];
      seedCountry?: string;
      countryName?: string | null;
      continueAt?: number;
      continuePostId?: string;
      fromFeed?: boolean;
    };
    const seedCountry = String(state.seedCountry || '').toUpperCase();
    if (seedCountry && seedCountry !== this.countryCode && this.countryCode !== 'WORLD') {
      return false;
    }
    const seedPosts = Array.isArray(state.seedPosts) ? state.seedPosts : [];
    // Merge ContentCache Home spine so Feed→Sparks opens with a deep scrollable deck.
    const cachedHome = this.contentCache.posts('homeFeed') || [];
    const cachedRail = this.contentCache.feedBlob('homeFeed')?.sparksRail || [];
    const mergedSeed = dedupeHomeFeedContent([
      ...seedPosts,
      ...cachedRail,
      ...cachedHome,
    ]);
    const videos = mergedSeed.filter(
      (post) =>
        (!!this.rawVideoUrl(post) || !!post.media_url) &&
        this.passesFeedback(post) &&
        !isAdultPost(post)
    );
    if (!videos.length) return false;
    // Keep first seed (opened clip) first; stable unwatched order (no Fisher–Yates on MIND/seed).
    const openedId = seedPosts[0]?.id || null;
    const head =
      (openedId && videos.find((p) => p.id === openedId)) || videos[0] || null;
    const rest = videos.filter((p) => p.id !== head?.id);
    const restFresh = rest.filter((p) => !this.isSparkViewed(p));
    this.videoPosts = head
      ? [head, ...this.orderUnwatchedStable(restFresh)]
      : this.orderUnwatchedStable(restFresh);
    // Instant Bunny stamp so the first swipe never waits on /v1/playback.
    for (const p of this.videoPosts) {
      const src =
        bunnyPlayUrl(p.media_url) ||
        this.playback.resolvedSrc(p) ||
        this.rawVideoUrl(p);
      if (src) this.resolvedSrc.set(p.id, src);
    }
    this.posts = this.mergeUnique(this.posts, this.videoPosts);
    this.countryName = state.countryName || this.countryName;
    const at = Number(state.continueAt) || 0;
    if (at > 0.35) {
      this.continueAt = at;
      this.continuePostId = state.continuePostId || head?.id || null;
    }
    this.loading = false;
    this.error = '';
    this.paint();
    this.warmCommentsAhead(0);
    if (head) {
      this.recordView(head);
      this.mediaSession.claimSparks(head.id);
    }
    // Background: slug-stamp seed + pull discovery neighbors (no /v1/playback wait).
    // Preserve order — never reshuffle after first paint.
    void (async () => {
      const order = this.videoPosts.map((p) => p.id);
      const freshened = await this.playback
        .freshenPosts(this.videoPosts, 8)
        .catch(() => this.videoPosts);
      const byId = new Map(freshened.map((p) => [p.id, p]));
      for (const p of freshened) {
        const src = this.playback.resolvedSrc(p) || this.rawVideoUrl(p);
        if (src) this.resolvedSrc.set(p.id, src);
      }
      this.videoPosts = order
        .map((id) => byId.get(id))
        .filter((p): p is CountryPost => !!p && !!this.reelMediaSrc(p));
      this.topUpAheadLocally(ReelsPageComponent.MIN_QUEUE_AHEAD, false);
      this.paint();
      this.warmCommentsAhead(this.activeIndex);
      this.warmPlaybackWindow(this.activeIndex);
      await this.loadMoreReels();
      this.warmCommentsAhead(this.activeIndex);
    })();
    return true;
  }

  /** Prefetch tip (+1) comments — wider ahead warm froze the tab under scroll. */
  private warmCommentsAhead(fromIndex: number): void {
    const start = Math.max(0, fromIndex);
    const end = Math.min(this.videoPosts.length, start + 2);
    for (let i = start; i < end; i++) {
      const post = this.videoPosts[i];
      if (!post?.id) continue;
      if (this.commentItems[post.id] || this.commentLoading[post.id]) continue;
      void this.loadComments(post.id);
    }
  }

  /**
   * Endless unwatched preference: shuffle only within unwatched / watched bands.
   * Watched clips stay eligible at the tail — never silently jump to the front mid-session.
   * Prefer orderUnwatchedStable when a MIND spine is present (preserve ranked order).
   */
  private orderUnwatchedFirst(posts: CountryPost[]): CountryPost[] {
    const fresh: CountryPost[] = [];
    const seen: CountryPost[] = [];
    for (const p of posts) {
      if (this.isSparkViewed(p)) seen.push(p);
      else fresh.push(p);
    }
    return [...this.shufflePosts(fresh), ...this.shufflePosts(seen)];
  }

  /** Same bands as orderUnwatchedFirst but keep relative order (MIND / thin spine). */
  private orderUnwatchedStable(posts: CountryPost[]): CountryPost[] {
    const fresh: CountryPost[] = [];
    const seen: CountryPost[] = [];
    for (const p of posts) {
      if (this.isSparkViewed(p)) seen.push(p);
      else fresh.push(p);
    }
    return [...fresh, ...seen];
  }

  private shufflePosts(posts: CountryPost[]): CountryPost[] {
    const next = posts.slice();
    for (let i = next.length - 1; i > 0; i--) {
      const j = Math.floor(Math.random() * (i + 1));
      [next[i], next[j]] = [next[j], next[i]];
    }
    return next;
  }

  private tryScrollToPending(): void {
    const postId = this.pendingScrollId;
    if (!postId || !this.feedRef?.nativeElement || !this.videoPosts.length) return;
    setTimeout(() => {
      const target = this.feedRef?.nativeElement.querySelector(
        `[data-post-id="${postId}"]`
      ) as HTMLElement | null;
      if (target) {
        target.scrollIntoView({ behavior: 'auto', block: 'start' });
        this.pendingScrollId = null;
        const idx = this.videoPosts.findIndex((p) => p.id === postId);
        if (idx >= 0) this.activeIndex = idx;
      }
    }, 50);
  }

  private applyPostUpdate(updated: CountryPost): void {
    const idx = this.videoPosts.findIndex((post) => post.id === updated.id);
    if (idx >= 0) {
      this.videoPosts[idx] = { ...this.videoPosts[idx], ...updated };
    }
  }

  private readGlobalMute(): boolean {
    try {
      const flag = (window as any).__videoMuted;
      // undefined → unmuted (never default-mute). Only explicit true is muted.
      return flag === true;
    } catch {
      return false;
    }
  }

  reelMediaSrc(post: CountryPost): string {
    const cached = this.resolvedSrc.get(post.id) || this.playback.resolvedSrc(post);
    if (cached && /\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(cached)) return cached;
    const bunny = bunnyPlayUrl(post.media_url);
    if (bunny) {
      this.resolvedSrc.set(post.id, bunny);
      return bunny;
    }
    return this.rawVideoUrl(post);
  }

  /**
   * Hard Sparks gate: ShortForm/reel video only — never photo / Moment / LongForm.
   * listRecent used to dump the whole firehose into the deck (images in Sparks).
   */
  private isPlayableSpark(post: CountryPost | null | undefined): boolean {
    if (!post?.id) return false;
    if (isAdultPost(post) || this.postsService.isMoment(post)) return false;
    if (!this.postsService.isSpark(post)) return false;
    const mt = String(post.media_type || '').toLowerCase();
    if (
      mt === 'image' ||
      mt === 'photo' ||
      mt === 'gif' ||
      mt === 'none' ||
      mt === 'text'
    ) {
      return false;
    }
    const src =
      bunnyPlayUrl(post.media_url) ||
      this.playback.resolvedSrc(post) ||
      this.rawVideoUrl(post);
    if (!src) return false;
    const lower = src.toLowerCase();
    if (
      /\.(jpg|jpeg|png|gif|webp|avif)(\?|#|$)/i.test(lower) &&
      !/\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(lower)
    ) {
      return false;
    }
    return true;
  }

  private rawVideoUrl(post: CountryPost): string {
    const bunny = bunnyPlayUrl(post.media_url);
    if (bunny) return bunny;
    const urls = this.postMediaUrls(post).map((u) => resolveMediaUrl(u)).filter(Boolean);
    if (!urls.length) return '';
    const types = this.postMediaTypes(post);
    const idx = types.findIndex((t) => t === 'video');
    if (idx >= 0) return urls[idx] || urls[0] || '';
    const media = String(post.media_type || '').toLowerCase();
    if (media === 'video' || media === 'reel' || media === 'spark') return urls[0] || '';
    if (urls.some((u) => /\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(u))) {
      return urls.find((u) => /\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(u)) || urls[0];
    }
    return '';
  }

  private postMediaUrls(post: CountryPost): string[] {
    const raw = String(post?.media_url || '').trim();
    if (!raw) return [];
    if (raw.startsWith('{') || raw.startsWith('[')) {
      try {
        const parsed = JSON.parse(raw) as any;
        if (Array.isArray(parsed)) return parsed.filter(Boolean).map(String);
        if (Array.isArray(parsed?.urls)) return parsed.urls.filter(Boolean);
        if (parsed?.url) return [parsed.url];
      } catch {
        // keep raw
      }
    }
    return [raw];
  }

  private postMediaTypes(post: CountryPost): Array<'image' | 'video'> {
    const raw = String(post?.media_url || '').trim();
    if (!raw) return [];
    if (raw.startsWith('{') || raw.startsWith('[')) {
      try {
        const parsed = JSON.parse(raw) as any;
        if (Array.isArray(parsed)) {
          return parsed.map((url: string) => this.inferMediaTypeFromUrl(url, post.media_type));
        }
        if (Array.isArray(parsed?.types) && parsed.types.length) {
          if (Array.isArray(parsed?.urls) && parsed.urls.length) {
            return parsed.urls.map((url: string, idx: number) => {
              const declared = parsed.types?.[idx];
              if (declared === 'video' || declared === 'image') return declared;
              return this.inferMediaTypeFromUrl(url, post.media_type);
            });
          }
          return parsed.types.map((t: string) => (t === 'video' ? 'video' : 'image'));
        }
        if (Array.isArray(parsed?.urls)) {
          return parsed.urls.map((url: string) => this.inferMediaTypeFromUrl(url, post.media_type));
        }
        if (parsed?.url) {
          return [this.inferMediaTypeFromUrl(parsed.url, post.media_type)];
        }
      } catch {
        // keep fallback
      }
    }
    return [this.inferMediaTypeFromUrl(raw, post.media_type)];
  }

  private inferMediaTypeFromUrl(
    url: string,
    fallback: string | null | undefined
  ): 'image' | 'video' {
    const lower = String(url || '').toLowerCase();
    if (/\.(mp4|webm|mov|m4v|avi|mkv)(\?|#|$)/.test(lower)) return 'video';
    if (/\.(jpg|jpeg|png|gif|webp|avif)(\?|#|$)/.test(lower)) return 'image';
    const media = String(fallback || '').toLowerCase();
    if (media === 'video' || media === 'reel' || media === 'spark') return 'video';
    return 'image';
  }

  private bumpPostCommentCount(postId: string, delta: number): void {
    const idx = this.videoPosts.findIndex((post) => post.id === postId);
    if (idx >= 0) {
      const next = { ...this.videoPosts[idx] };
      next.comment_count = Math.max(0, Number(next.comment_count ?? 0) + delta);
      this.videoPosts[idx] = next;
    }
  }

  private async loadComments(postId: string): Promise<void> {
    this.commentLoading[postId] = true;
    this.commentErrors[postId] = '';
    try {
      const comments = await this.postsService.listComments(postId, 60);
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
}
