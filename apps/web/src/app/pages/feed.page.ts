import { CommonModule } from '@angular/common';
import {
  AfterViewInit,
  ChangeDetectorRef,
  Component,
  ElementRef,
  HostListener,
  OnDestroy,
  OnInit,
  ViewChild,
} from '@angular/core';
import { FormsModule } from '@angular/forms';
import { NavigationEnd, Router } from '@angular/router';
import { Subscription, filter } from 'rxjs';

import { BottomTabsComponent } from '../components/bottom-tabs.component';
import { MatteryaPostCardComponent } from '../components/matterya-post-card.component';
import { MatteryaTopbarComponent } from '../components/matterya-topbar.component';
import { SparksStripComponent } from '../components/sparks-strip.component';
import { VideoPlayerComponent } from '../components/video-player.component';
import { MatteryaCopy } from '../core/copy/matterya-copy';
import { AuthService } from '../core/services/auth.service';
import { NotificationsUiService } from '../core/services/notifications-ui.service';
import { LocationService } from '../core/services/location.service';
import { Frame0PosterService } from '../core/services/frame0-poster.service';
import { MediaService } from '../core/services/media.service';
import { MediaSessionService } from '../core/services/media-session.service';
import { PostsService } from '../core/services/posts.service';
import { ProfileService } from '../core/services/profile.service';
import { R2PlaybackService } from '../core/services/r2-playback.service';
import {
  compactExcludeIds,
  newIdempotencyKey,
  SurfacePageService,
} from '../core/services/surface-page.service';
import { ContentCacheService } from '../core/services/content-cache.service';
import { EngagementBatchService } from '../core/services/engagement-batch.service';
import { PostDetailWarmService } from '../core/services/post-detail-warm.service';
import { RemoteConfigService } from '../core/services/remote-config.service';
import { HubsPlaybackService } from '../hubs/hubs-playback.service';
import { HubsCatalogService } from '../hubs/hubs-catalog.service';
import type { CountryPost } from '../core/models/post.model';
import { displayText, isAdultPost } from '../core/utils/content-sanitize';
import {
  breakAdjacentSameMedia,
  dedupeHomeFeedContent,
  homeFeedContentKey,
  sparkDiscoveryKeys,
} from '../core/utils/home-feed-content-key';
import {
  postLooksLikeVideo,
  resolveAvatarUrl,
  resolveMediaUrl,
} from '../core/utils/media-url.util';

@Component({
  selector: 'app-feed-page',
  standalone: true,
  imports: [
    CommonModule,
    FormsModule,
    BottomTabsComponent,
    MatteryaTopbarComponent,
    MatteryaPostCardComponent,
    SparksStripComponent,
  ],
  template: `
    <div class="feed-shell m-social-shell">
      <app-matterya-topbar
        title="Matterya"
        (search)="openSearch()"
        (notifications)="openNotifications()"
      ></app-matterya-topbar>

      <div class="feed-layout m-social-layout">
        <main class="feed-body m-social-main" #feedBody>
          <!-- Inline composer — expands in-card (never opens the + create menu). -->
          <section class="composer-card" *ngIf="!loading || posts.length" [class.is-expanded]="composerExpanded">
            <button
              *ngIf="!composerExpanded"
              type="button"
              class="composer-hit"
              (click)="expandComposer('post')"
            >
              <span class="composer-avatar">
                <img *ngIf="myAvatar" [src]="myAvatar" alt="" />
                <span *ngIf="!myAvatar">{{ myInitials }}</span>
              </span>
              <span class="composer-prompt">What's happening in your world?</span>
            </button>
            <div class="composer-actions" *ngIf="!composerExpanded">
              <button type="button" class="composer-action" (click)="expandComposer('post')">Post</button>
              <button type="button" class="composer-action" (click)="openSparks()">{{ copy.spark }}</button>
              <button type="button" class="composer-action" (click)="expandComposer('hub')">Hubs</button>
            </div>

            <div class="composer-expanded" *ngIf="composerExpanded">
              <div class="composer-expanded-head">
                <span class="composer-avatar">
                  <img *ngIf="myAvatar" [src]="myAvatar" alt="" />
                  <span *ngIf="!myAvatar">{{ myInitials }}</span>
                </span>
                <div class="composer-kind-row" role="tablist" aria-label="Post kind">
                  <button
                    type="button"
                    class="composer-kind"
                    [class.active]="composerMode === 'post'"
                    (click)="composerMode = 'post'"
                    [disabled]="composerBusy"
                  >
                    Post
                  </button>
                  <button
                    type="button"
                    class="composer-kind"
                    [class.active]="composerMode === 'hub'"
                    (click)="composerMode = 'hub'"
                    [disabled]="composerBusy"
                  >
                    Hubs video
                  </button>
                </div>
                <button
                  type="button"
                  class="composer-cancel"
                  (click)="collapseComposer()"
                  [disabled]="composerBusy"
                >
                  Cancel
                </button>
              </div>
              <textarea
                class="composer-textarea"
                [(ngModel)]="composerBody"
                [rows]="composerMode === 'hub' ? 3 : 4"
                maxlength="4000"
                [placeholder]="
                  composerMode === 'hub'
                    ? 'Title or description for your Hubs video…'
                    : 'What is happening in your world?'
                "
                [disabled]="composerBusy"
              ></textarea>
              <div class="composer-media-row">
                <input
                  #composerMediaInput
                  type="file"
                  [attr.accept]="composerMode === 'hub' ? 'video/*' : 'image/*,video/*'"
                  hidden
                  (change)="onComposerMediaPicked($event)"
                />
                <button
                  type="button"
                  class="composer-media-btn"
                  (click)="composerMediaInput.click()"
                  [disabled]="composerBusy"
                >
                  {{ composerMode === 'hub' ? 'Choose video' : 'Add photo or video' }}
                </button>
                <button
                  type="button"
                  class="composer-media-clear"
                  *ngIf="composerMediaFile"
                  (click)="clearComposerMedia()"
                  [disabled]="composerBusy"
                >
                  Remove
                </button>
                <button
                  type="button"
                  class="composer-submit"
                  (click)="submitComposer()"
                  [disabled]="composerBusy || !canSubmitComposer"
                >
                  {{
                    composerBusy
                      ? composerMode === 'hub'
                        ? 'Uploading…'
                        : 'Posting…'
                      : composerMode === 'hub'
                        ? 'Publish'
                        : 'Post'
                  }}
                </button>
              </div>
              <div class="composer-media-error" *ngIf="composerMediaError">{{ composerMediaError }}</div>
              <div class="composer-error" *ngIf="composerError">{{ composerError }}</div>
              <div class="composer-media-preview" *ngIf="composerMediaPreview">
                <img *ngIf="composerMediaType === 'image'" [src]="composerMediaPreview" alt="" />
                <video
                  *ngIf="composerMediaType === 'video'"
                  [src]="composerMediaPreview"
                  controls
                  playsinline
                ></video>
                <div class="composer-media-name" *ngIf="composerMediaFile">{{ composerMediaFile.name }}</div>
              </div>
            </div>
          </section>

          <div class="feed-rank-bar" *ngIf="feedSurface">
            <span class="feed-rank-title">For you</span>
          </div>


          <!-- iOS FeedView: Sparks for you horizontal strip -->
          <app-sparks-strip
            *ngIf="sparksRail.length"
            [title]="copy.sparksForYou"
            subtitle="Swipe the world on Matterya"
            [posts]="sparksRail"
            [showsBrand]="false"
            (open)="openSpark($event)"
            (brandTap)="openSparks()"
          ></app-sparks-strip>

          <!-- iOS FeedView: Continue watching (Hubs long-form history) -->
          <section class="continue-strip" *ngIf="continueWatching.length">
            <div class="continue-head">
              <div class="continue-title">{{ copy.continueWatching }}</div>
              <button type="button" class="continue-link" (click)="openHubs()">{{ copy.matteryaHubs }}</button>
            </div>
            <div class="continue-rail">
              <button
                type="button"
                class="continue-card"
                *ngFor="let p of continueWatching; trackBy: trackById"
                (click)="openContinue(p)"
              >
                <div class="continue-thumb">
                  <img *ngIf="posterForRail(p)" [src]="posterForRail(p)!" alt="" loading="lazy" />
                </div>
                <div class="continue-card-title">{{ continueHeadline(p) }}</div>
                <div class="continue-progress" *ngIf="continueProgress(p) > 0">
                  <span [style.width.%]="continueProgress(p)"></span>
                </div>
              </button>
            </div>
          </section>

          <!-- New on Matterya Hubs — rotates every Home visit -->
          <section class="continue-strip new-on-hubs" *ngIf="newOnHubs.length">
            <div class="continue-head">
              <div class="continue-title">{{ copy.newOnHubs }}</div>
              <button type="button" class="continue-link" (click)="openHubs()">{{ copy.exploreHubs }}</button>
            </div>
            <div class="continue-rail">
              <button
                type="button"
                class="continue-card"
                *ngFor="let p of newOnHubs; trackBy: trackById"
                (click)="openContinue(p)"
              >
                <div class="continue-thumb">
                  <img *ngIf="posterForRail(p)" [src]="posterForRail(p)!" alt="" loading="lazy" />
                </div>
                <div class="continue-card-title">{{ continueHeadline(p) }}</div>
              </button>
            </div>
          </section>

          <div class="feed-state" *ngIf="loading">Loading feed…</div>
          <div class="feed-state error" *ngIf="!loading && error">
            <div>{{ error }}</div>
            <button type="button" class="feed-retry" (click)="retryFeed()">Try again</button>
          </div>
          <div class="feed-state" *ngIf="!loading && !error && !posts.length">
            Your feed is quiet. Posts from everywhere will show up here as people share.
          </div>

          <!-- iOS FacebookPostCard parity — Sparks as cards; AV only on focus winner -->
          <div
            class="feed-card-slot"
            *ngFor="let post of posts; trackBy: trackById"
            [attr.data-post-id]="post.id"
            [attr.data-has-video]="isVideoPost(post) ? '1' : null"
          >
            <app-matterya-post-card
              [post]="post"
              [edgeToEdge]="false"
              [playGate]="shouldMountVideo(post)"
              [viewerId]="meId"
              (changed)="onPostChanged($event)"
              (requestPlay)="onRequestPlay($event)"
              (openSpark)="openSpark($event)"
              (clipViewed)="onClipViewed($event)"
            ></app-matterya-post-card>
          </div>

          <!-- Endless sentinel — IntersectionObserver (body scroll can miss window:scroll). -->
          <div class="feed-endless-sentinel" #endlessSentinel aria-hidden="true"></div>

          <div class="feed-more" *ngIf="!loading && posts.length">
            <div class="feed-state" *ngIf="loadingMore">Loading more…</div>
            <button
              type="button"
              class="feed-more-btn"
              *ngIf="!loadingMore && feedCursor"
              (click)="loadMore()"
            >
              See more posts
            </button>
            <div class="feed-state subtle" *ngIf="!loadingMore && !feedCursor && posts.length">
              You're caught up for now.
            </div>
          </div>
        </main>

        <!-- Desktop right rail (≥1280px) — People (Sparks live in the top strip) -->
        <aside class="feed-rail m-social-aside" aria-label="Suggestions">
          <section class="rail-card" *ngIf="railPeople.length">
            <div class="rail-head">
              <span class="rail-title">People</span>
              <button type="button" class="rail-link" (click)="openPeople()">Browse</button>
            </div>
            <button
              type="button"
              class="rail-person"
              *ngFor="let person of railPeople"
              (click)="openRailPerson(person)"
            >
              <span class="rail-avatar">
                <img *ngIf="person.avatar" [src]="person.avatar" alt="" />
                <span *ngIf="!person.avatar">{{ person.initials }}</span>
              </span>
              <span class="rail-person-copy">
                <span class="rail-person-name">{{ person.name }}</span>
                <span class="rail-person-meta">@{{ person.username }}</span>
              </span>
            </button>
          </section>

        </aside>
      </div>

      <app-bottom-tabs></app-bottom-tabs>
    </div>
  `,
  styles: [
    `
      :host {
        display: block;
        min-height: 100%;
        background: var(--m-paper, #f8f6f2);
        color: var(--m-ink, #2c2825);
      }
      /* Shell / layout / main / aside: .m-social-* utilities own desktop proportions */
      .feed-shell {
        /* mobile paper wash; desktop muted canvas comes from .m-social-shell */
        background:
          radial-gradient(900px 420px at 50% -10%, rgba(255, 255, 255, 0.9), transparent 60%),
          var(--m-paper, #f8f6f2);
      }
      .feed-body {
        display: flex;
        flex-direction: column;
        gap: 0;
        padding: 0 0 16px;
      }
      .feed-state {
        padding: 48px 24px;
        text-align: center;
        color: var(--m-ink-muted, #948b82);
        font-size: var(--m-text-base, 15px);
        line-height: 1.45;
      }
      .feed-state.error {
        color: var(--m-danger, #ea000b);
      }
      .feed-retry {
        margin-top: 14px;
        border: 0;
        border-radius: 999px;
        padding: 10px 18px;
        background: var(--m-ink, #2c2825);
        color: var(--m-paper, #f8f6f2);
        font: inherit;
        font-size: 14px;
        font-weight: 650;
        cursor: pointer;
      }
      .feed-card-slot {
        /* Avoid content-visibility:auto — it zeroed IntersectionObserver ratios in Chrome
           so playGate never mounted and Home looked like a static photo grid. */
        contain: layout style;
      }
      .feed-endless-sentinel {
        height: 1px;
        width: 100%;
        pointer-events: none;
      }
      .composer-card {
        display: grid;
        gap: 8px;
        padding: 12px 14px;
        margin: 0 0 2px;
        background: var(--m-surface, #fefdfb);
        border: 1px solid var(--m-border, #ddd8d1);
        border-radius: var(--m-card-radius, 12px);
        box-shadow: 0 8px 24px rgba(44, 40, 37, 0.06);
      }
      .composer-hit {
        display: grid;
        grid-template-columns: var(--m-avatar-sm, 40px) 1fr;
        gap: 12px;
        align-items: center;
        width: 100%;
        border: 0;
        background: transparent;
        padding: 0;
        cursor: pointer;
        text-align: left;
        color: inherit;
        font: inherit;
      }
      .composer-avatar {
        width: var(--m-avatar-sm, 40px);
        height: var(--m-avatar-sm, 40px);
        border-radius: 50%;
        overflow: hidden;
        display: grid;
        place-items: center;
        background: var(--m-canvas-muted, #f2f0ec);
        border: 1px solid var(--m-border, #ddd8d1);
        font-weight: 700;
        font-size: 12px;
      }
      .composer-avatar img {
        width: 100%;
        height: 100%;
        object-fit: cover;
      }
      .composer-prompt {
        display: flex;
        align-items: center;
        min-height: 44px;
        padding: 0 16px;
        border-radius: 999px;
        background: var(--m-canvas-muted, #f2f0ec);
        border: 1px solid var(--m-border, #ddd8d1);
        color: var(--m-ink-muted, #948b82);
        font-size: var(--m-text-base, 15px);
      }
      .composer-actions {
        display: flex;
        flex-wrap: wrap;
        gap: 8px;
        padding-top: 2px;
      }
      .composer-action {
        border: 0;
        background: transparent;
        color: var(--m-ink, #2c2825);
        font: inherit;
        font-size: var(--m-text-sm, 13px);
        font-weight: 650;
        padding: 8px 12px;
        border-radius: 999px;
        cursor: pointer;
        min-height: 40px;
      }
      .composer-action:hover {
        background: rgba(44, 40, 37, 0.06);
      }
      .composer-card.is-expanded {
        gap: 10px;
      }
      .composer-expanded {
        display: grid;
        gap: 10px;
      }
      .composer-expanded-head {
        display: grid;
        grid-template-columns: auto 1fr auto;
        gap: 10px;
        align-items: center;
      }
      .composer-kind-row {
        display: inline-flex;
        gap: 6px;
        flex-wrap: wrap;
      }
      .composer-kind {
        border: 0.5px solid var(--m-border, #ddd8d1);
        background: transparent;
        color: var(--m-ink-muted, #948b82);
        border-radius: 999px;
        padding: 6px 12px;
        font: inherit;
        font-size: 13px;
        font-weight: 650;
        cursor: pointer;
      }
      .composer-kind.active {
        background: var(--m-ink, #2c2825);
        color: var(--m-paper, #f8f6f2);
        border-color: var(--m-ink, #2c2825);
      }
      .composer-cancel {
        border: 0;
        background: transparent;
        color: var(--m-ink-muted, #948b82);
        font: inherit;
        font-weight: 650;
        cursor: pointer;
        padding: 6px 8px;
      }
      .composer-textarea {
        width: 100%;
        min-height: 88px;
        resize: vertical;
        border: 0.5px solid var(--m-border, #ddd8d1);
        border-radius: 14px;
        padding: 12px 14px;
        font: inherit;
        font-size: 15px;
        line-height: 1.45;
        background: var(--m-paper, #f8f6f2);
        color: var(--m-ink, #2c2825);
        box-sizing: border-box;
      }
      .composer-textarea:focus {
        outline: 2px solid rgba(44, 40, 37, 0.18);
        outline-offset: 1px;
      }
      .composer-media-row {
        display: flex;
        flex-wrap: wrap;
        gap: 8px;
        align-items: center;
      }
      .composer-media-btn,
      .composer-submit {
        border: 0;
        border-radius: 999px;
        font: inherit;
        font-weight: 650;
        cursor: pointer;
        padding: 8px 14px;
      }
      .composer-media-btn {
        background: rgba(44, 40, 37, 0.06);
        color: var(--m-ink, #2c2825);
      }
      .composer-submit {
        margin-left: auto;
        background: var(--m-ink, #2c2825);
        color: var(--m-paper, #f8f6f2);
      }
      .composer-submit:disabled,
      .composer-media-btn:disabled,
      .composer-kind:disabled,
      .composer-cancel:disabled {
        opacity: 0.5;
        cursor: default;
      }
      .composer-media-clear {
        border: 0;
        background: transparent;
        color: var(--m-ink-muted, #948b82);
        font: inherit;
        font-weight: 650;
        cursor: pointer;
      }
      .composer-media-error,
      .composer-error {
        font-size: 13px;
        color: #b42318;
      }
      .composer-media-preview {
        display: grid;
        gap: 6px;
      }
      .composer-media-preview img,
      .composer-media-preview video {
        width: 100%;
        max-height: 280px;
        object-fit: contain;
        border-radius: 12px;
        background: #0a0a0a;
      }
      .composer-media-name {
        font-size: 12px;
        color: var(--m-ink-muted, #948b82);
      }
      .feed-rank-bar {
        display: flex;
        flex-wrap: wrap;
        align-items: center;
        gap: 8px;
        padding: 4px 2px 10px;
      }
      .feed-rank-title {
        font-family: ui-serif, Georgia, serif;
        font-size: var(--m-text-lg, 18px);
        font-weight: 500;
        color: var(--m-ink, #2c2825);
      }
      .feed-rank-meta {
        font-size: 11px;
        font-weight: 650;
        color: var(--m-ink-muted, #948b82);
        padding: 4px 8px;
        border-radius: 999px;
        background: rgba(44, 40, 37, 0.06);
        border: 0.5px solid var(--m-border, #ddd8d1);
      }
      .feed-more {
        padding: 8px 0 24px;
        display: grid;
        gap: 8px;
        justify-items: center;
      }
      .feed-more-btn {
        border: 1px solid var(--m-border, #ddd8d1);
        background: var(--m-surface, #fefdfb);
        color: var(--m-ink, #2c2825);
        font: inherit;
        font-size: var(--m-text-sm, 13px);
        font-weight: 650;
        padding: 12px 20px;
        border-radius: 999px;
        cursor: pointer;
        min-height: 44px;
        box-shadow: 0 6px 18px rgba(44, 40, 37, 0.06);
      }
      .feed-state.subtle {
        padding: 12px;
        font-size: 12px;
      }
      .rail-card {
        background: var(--m-surface, #fffcf8);
        border: 1px solid var(--m-border, #ddd8d1);
        border-radius: 16px;
        padding: 16px;
        display: grid;
        gap: 10px;
        box-shadow:
          0 1px 2px rgba(44, 40, 37, 0.04),
          0 14px 36px rgba(44, 40, 37, 0.08);
      }
      .rail-head {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 8px;
      }
      .rail-title {
        font-family: ui-serif, Georgia, serif;
        font-size: var(--m-text-md, 16px);
        font-weight: 500;
        color: var(--m-ink, #2c2825);
      }
      .rail-link {
        border: 0;
        background: transparent;
        color: var(--m-accent, #2c2825);
        font: inherit;
        font-size: var(--m-text-sm, 13px);
        font-weight: 650;
        cursor: pointer;
        text-align: left;
        padding: 0;
      }
      .rail-link:hover {
        text-decoration: underline;
      }
      .rail-person {
        display: grid;
        grid-template-columns: var(--m-avatar-md, 48px) 1fr;
        gap: 10px;
        align-items: center;
        width: 100%;
        border: 0;
        background: transparent;
        cursor: pointer;
        text-align: left;
        padding: 4px 0;
        min-height: var(--m-control-h, 44px);
        color: inherit;
        font: inherit;
      }
      .rail-person-copy {
        display: grid;
        gap: 2px;
        min-width: 0;
      }
      .rail-person-name {
        font-weight: 650;
        font-size: var(--m-text-sm, 13px);
        line-height: 1.3;
        display: block;
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
      }
      .rail-person-meta {
        color: var(--m-ink-muted, #948b82);
        font-size: var(--m-text-xs, 11px);
      }
      .rail-avatar {
        width: var(--m-avatar-md, 48px);
        height: var(--m-avatar-md, 48px);
        border-radius: 50%;
        overflow: hidden;
        display: grid;
        place-items: center;
        background: var(--m-canvas-muted, #f2f0ec);
        border: 1px solid var(--m-border, #ddd8d1);
        font-weight: 700;
        font-size: var(--m-text-sm, 13px);
      }
      .rail-avatar img {
        width: 100%;
        height: 100%;
        object-fit: cover;
      }
      @media (min-width: 900px) {
        .feed-shell {
          /* muted canvas from .m-social-shell; drop mobile paper wash */
          background: transparent;
        }
        .feed-body {
          padding: 0;
          gap: var(--m-feed-card-gap, 10px);
        }
        .composer-card {
          margin: 0;
        }
        .continue-strip,
        .new-on-hubs,
        app-sparks-strip {
          margin-bottom: 2px;
          background: var(--m-surface, #fefdfb);
          border: 1px solid var(--m-border, #ddd8d1);
          border-radius: var(--m-card-radius, 12px);
          padding: 10px 12px 12px;
          box-shadow: 0 10px 28px rgba(44, 40, 37, 0.06);
        }
      }

      .continue-strip {
        padding: 2px 0 10px;
      }
      .continue-head {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 12px;
        padding: 0 var(--m-feed-text-inset, 16px) 10px;
      }
      .continue-title {
        font-size: var(--m-text-lg, 18px);
        font-weight: 650;
        color: var(--m-ink, #2c2825);
      }
      .continue-link {
        border: 0;
        background: transparent;
        color: var(--m-accent, #2c2825);
        font: inherit;
        font-size: var(--m-text-sm, 13px);
        font-weight: 650;
        cursor: pointer;
        padding: 0;
        min-height: var(--m-control-h, 44px);
      }
      .continue-rail {
        display: flex;
        gap: 12px;
        overflow-x: auto;
        padding: 0 var(--m-feed-text-inset, 16px);
        scrollbar-width: none;
      }
      .continue-rail::-webkit-scrollbar { display: none; }
      .continue-card {
        flex: 0 0 min(268px, 72vw);
        width: min(268px, 72vw);
        border: 0;
        background: transparent;
        padding: 0;
        text-align: left;
        color: inherit;
        cursor: pointer;
        font: inherit;
      }
      .continue-thumb {
        width: 100%;
        aspect-ratio: 16 / 9;
        border-radius: var(--m-card-radius, 12px);
        overflow: hidden;
        background: #171412;
        border: 1px solid var(--m-border, #ddd8d1);
      }
      .continue-thumb img {
        width: 100%;
        height: 100%;
        object-fit: cover;
        display: block;
      }
      .continue-card-title {
        margin-top: 8px;
        font-size: var(--m-text-sm, 13px);
        font-weight: 650;
        line-height: 1.25;
        display: -webkit-box;
        -webkit-line-clamp: 2;
        -webkit-box-orient: vertical;
        overflow: hidden;
      }
      .continue-progress {
        margin-top: 6px;
        height: 3px;
        border-radius: 99px;
        background: rgba(44, 40, 37, 0.12);
        overflow: hidden;
      }
      .continue-progress span {
        display: block;
        height: 100%;
        background: var(--m-accent, #2c2825);
      }
      @media (min-width: 900px) {
        .continue-head,
        .continue-rail {
          padding-left: 0;
          padding-right: 0;
        }
        .continue-card {
          flex-basis: 268px;
          width: 268px;
        }
      }
    `,
  ],
})
export class FeedPageComponent implements OnInit, AfterViewInit, OnDestroy {
  @ViewChild('feedBody') feedBody?: ElementRef<HTMLElement>;
  @ViewChild('endlessSentinel') endlessSentinel?: ElementRef<HTMLElement>;

  posts: CountryPost[] = [];
  sparksRail: CountryPost[] = [];
  continueWatching: CountryPost[] = [];
  /** Fresh Hubs long-form shelf — rotates every Home visit. */
  newOnHubs: CountryPost[] = [];
  railPeople: Array<{
    id: string;
    name: string;
    username: string;
    avatar: string | null;
    initials: string;
  }> = [];
  loading = true;
  loadingMore = false;
  error = '';
  homeCountry: string | null = null;
  meId: string | null = null;
  myAvatar: string | null = null;
  myInitials = 'ME';
  /** MIND home_for_you paging — preserve server order, never reshuffle. */
  feedCursor: string | null = null;
  feedSurface: string | null = null;
  feedModelVersion: string | null = null;
  feedMixLabel: string | null = null;
  private feedSession: string | null = null;
  /** Rotates New on Hubs /v1/hubs/for-you mix each Home visit. */
  private hubsRailSession: string | null = null;
  /** Rotates Home Sparks strip /v1/sparks — separate from Sparks player session (iOS). */
  private sparksRailSession: string | null = null;
  /**
   * Walk /v1/sparks pages for Home *top-up* so we drain the pool instead of
   * replaying page-1. Separate from the Sparks strip rail cursor.
   */
  private homeSparksSurfaceCursor: string | null = null;
  /** Sparks strip pager — must not share cursor with Home top-up (strip ≠ cards). */
  private homeSparksRailCursor: string | null = null;
  /** True while Home is paging /v1/feed (or sparks fallback with a usable cursor). */
  private usingThinFeed = false;
  private endlessObserver: IntersectionObserver | null = null;
  private loadMoreWalks = 0;
  /** Brand tap / Try again — allow a full spine replace. Quiet network refresh must not. */
  private hardRefreshRequested = false;
  /** Scroll Y when focus was claimed — steal only after the user actually scrolls. */
  private focusLockedScrollY: number | null = null;
  private static readonly FOCUS_LOCK_SCROLL_PX = 56;
  /** Min short videos (Sparks/TikTok family) we want on Home. */
  private static readonly MIN_HOME_SHORTFORM = 16;
  /**
   * Prefer-unwatched video floor — iOS liveOnlyPosts ~20 spirit.
   * Below this, keep viewed videos at the tail instead of a photo wall.
   */
  private static readonly HOME_VIDEO_FLOOR = 20;
  /**
   * When thin `/v1/feed` already has this many videos, skip Sparks/Hubs
   * injection into the Home spine (keep For You distinct from Sparks).
   */
  private static readonly MIN_THIN_VIDEOS_SKIP_TOPUP = 12;
  /** Deep buffer target — iOS minBufferedPool spirit. */
  private static readonly MIN_HOME_BUFFER = 28;
  /** Sparks Home strip thumbs — more variety without sticky page-1. */
  private static readonly SPARKS_RAIL_CAP = 18;
  /** Single feed focus winner — only this card mounts AV (iOS playGate). */
  focusPostId: string | null = null;
  /**
   * Web: start unlocked. Waiting on unlock left Home as a poster/photo wall when
   * refresh reset this flag and paint raced ahead of scheduleAutoplayUnlock.
   */
  autoplayUnlocked = true;
  readonly copy = MatteryaCopy;

  /**
   * iOS FeedVideoFocus thresholds — play ~12%, keep ~8%.
   * Steal is higher on web: two tall cards often share the viewport; a tiny
   * epsilon made focus flap / dual AV feel awkward.
   */
  private static readonly MIN_VISIBLE_TO_PLAY = 0.18;
  private static readonly MIN_VISIBLE_TO_KEEP = 0.1;
  private static readonly STEAL_EPSILON = 0.08;
  private static readonly EMPTY_SILENCE_MS = 450;
  /** Unlock immediately — waiting left Home as a static photo wall. */
  private static readonly AUTOPLAY_UNLOCK_MS = 0;

  private focusObserver: IntersectionObserver | null = null;
  private observedIds = new Set<string>();
  private ratios = new Map<string, number>();
  private stickyRatios = new Map<string, number>();
  private zeroStreak = new Map<string, number>();
  private hubsSub?: Subscription;
  private routerSub?: Subscription;
  private focusRaf = 0;
  private emptySilenceTimer: ReturnType<typeof setTimeout> | null = null;
  private autoplayUnlockTimer: ReturnType<typeof setTimeout> | null = null;
  private bodyScrollListener: (() => void) | undefined;
  private visibilityListener?: () => void;
  /** Session-viewed video ids — never silently reshuffle these to the front. */
  private viewedVideoIds = new Set<string>();
  private static readonly HOME_VIEWED_KEY = 'matterya.home.viewed.v1';
  private static readonly HOME_LAST_HEAD_KEY = 'matterya.home.lastHead.v1';
  private brandTapHandler?: () => void;
  /** True when returning from Sparks — soft-merge + restore focus, no skeleton flash. */
  private returningFromSparks = false;
  private pendingRestoreFocusId: string | null = null;
  /** TabReuse: skip duplicate refresh on the very first NavigationEnd after ngOnInit. */
  private feedBootstrapped = false;
  private lastFeedRefreshAt = 0;

  /** Inline Feed composer (expands in-card — never opens + create menu). */
  composerExpanded = false;
  composerMode: 'post' | 'hub' = 'post';
  composerBody = '';
  composerBusy = false;
  composerError = '';
  composerMediaFile: File | null = null;
  composerMediaPreview = '';
  composerMediaType: 'image' | 'video' | null = null;
  composerMediaError = '';
  private composerCountryCode = '';
  private composerCountryName = '';
  private composerCityName: string | null = null;

  constructor(
    private postsService: PostsService,
    private surface: SurfacePageService,
    private playback: R2PlaybackService,
    private frame0: Frame0PosterService,
    private mediaSession: MediaSessionService,
    private hubsPlayback: HubsPlaybackService,
    private catalog: HubsCatalogService,
    private auth: AuthService,
    private profiles: ProfileService,
    private location: LocationService,
    private notificationsUi: NotificationsUiService,
    private router: Router,
    private cdr: ChangeDetectorRef,
    private engagement: EngagementBatchService,
    private remoteConfig: RemoteConfigService,
    private contentCache: ContentCacheService,
    private media: MediaService,
    private postWarm: PostDetailWarmService
  ) {}

  get canSubmitComposer(): boolean {
    if (!this.meId) return false;
    if (this.composerMode === 'hub') {
      return !!this.composerMediaFile && this.composerMediaType === 'video';
    }
    return !!(this.composerBody.trim() || this.composerMediaFile);
  }

  async ngOnInit(): Promise<void> {
    void this.remoteConfig.refreshIfNeeded();
    // Share Sparks + Home viewed ledgers (iOS FILO / endless unwatched).
    try {
      for (const id of this.contentCache.getViewedIds('matterya.sparks.viewed.v1')) {
        this.viewedVideoIds.add(id);
      }
      for (const id of this.contentCache.getViewedIds(FeedPageComponent.HOME_VIEWED_KEY)) {
        this.viewedVideoIds.add(id);
      }
    } catch {
      // ignore
    }
    this.brandTapHandler = () => this.onHomeBrandTap();
    window.addEventListener('matterya:home-brand-tap', this.brandTapHandler);
    // Drop a stuck Sparks/Hubs claim so Home can mount playGate (poster-only feed).
    if (this.mediaSession.sparksOwns) this.mediaSession.releaseSparks();
    if (this.mediaSession.hubsOwns && !this.hubsPlayback.isActive) {
      this.mediaSession.releaseHubs();
    }
    // Instant first paint from disk/session cache (iOS ContentCache).
    // Do NOT wipe cache on every open — that forced a cold network wait every visit.
    // paintFromCache skips photo-wall blobs so we never flash images-only.
    this.paintFromCache();
    this.peekReturnBookmark();
    // Fire-and-forget so a hung network never blocks bootstrap forever.
    void this.refresh().then(() => {
      this.feedBootstrapped = true;
      this.lastFeedRefreshAt = Date.now();
      this.restoreFeedPlace();
    });
    // TabReuse keeps this component alive — re-entering Feed must rotate the spine
    // (ngOnInit does not re-run). Soft-return from Sparks still uses bookmark path.
    // Leaving Feed must hard-hush AV: detached <video> keeps playing under other tabs.
    this.routerSub = this.router.events
      .pipe(filter((e): e is NavigationEnd => e instanceof NavigationEnd))
      .subscribe((e) => {
        const url = e.urlAfterRedirects || e.url;
        if (!this.isFeedUrl(url)) {
          this.hushFeedForOtherTab();
          return;
        }
        if (!this.feedBootstrapped) return;
        this.peekReturnBookmark();
        if (this.returningFromSparks || this.pendingRestoreFocusId) {
          void this.refresh().then(() => this.restoreFeedPlace());
          return;
        }
        // Rotate Home when coming back from Sparks/Hubs/Masquerade.
        // Short debounce only guards double NavigationEnd, not a multi-second no-op.
        if (Date.now() - this.lastFeedRefreshAt < 800) return;
        this.rememberDisplayedHead();
        this.homeSparksSurfaceCursor = null;
        this.homeSparksRailCursor = null;
        // Force demoted spine replace so tab return is not yesterday's head.
        this.hardRefreshRequested = true;
        if (!this.posts.length) {
          this.contentCache.invalidate('homeFeed');
        }
        void this.refresh().then(() => {
          this.lastFeedRefreshAt = Date.now();
        });
      });
    // Hubs “Repost with quote” lands on Feed with a draft — open composer.
    try {
      const quote = sessionStorage.getItem('matterya.share.quote');
      const compose = new URLSearchParams(window.location.search).get('compose');
      if (quote || compose === 'post') {
        window.setTimeout(() => {
          window.dispatchEvent(new CustomEvent('matterya:open-post-composer'));
        }, 120);
      }
    } catch {
      // ignore
    }
    this.hubsSub = this.hubsPlayback.changes$.subscribe((s) => {
      if (s.post) {
        this.mediaSession.claimHubs(s.post.id);
        // Mini/expanded hubs owns AV — clear feed focus so cards stay posters.
        if (this.focusPostId) {
          this.focusPostId = null;
          this.paint();
        }
      } else if (this.mediaSession.hubsOwns) {
        this.mediaSession.releaseHubs();
      }
    });
    // iOS MediaPlaybackCoordinator: silence feed AV when the tab/document hides.
    this.visibilityListener = () => {
      if (typeof document !== 'undefined' && document.hidden) {
        this.silenceFeedForHiddenTab();
      } else {
        this.scheduleFocusPick();
      }
    };
    document.addEventListener('visibilitychange', this.visibilityListener);
    this.bodyScrollListener = () => this.maybeLoadMoreFromScroll();
    document.body.addEventListener('scroll', this.bodyScrollListener, { passive: true });
  }

  ngAfterViewInit(): void {
    this.ensureEndlessObserver();
    this.ensureFocusObserver();
  }

  ngOnDestroy(): void {
    this.hubsSub?.unsubscribe();
    this.routerSub?.unsubscribe();
    this.focusObserver?.disconnect();
    this.focusObserver = null;
    this.endlessObserver?.disconnect();
    this.endlessObserver = null;
    if (this.focusRaf) cancelAnimationFrame(this.focusRaf);
    if (this.emptySilenceTimer) {
      clearTimeout(this.emptySilenceTimer);
      this.emptySilenceTimer = null;
    }
    if (this.autoplayUnlockTimer) {
      clearTimeout(this.autoplayUnlockTimer);
      this.autoplayUnlockTimer = null;
    }
    if (this.visibilityListener) {
      document.removeEventListener('visibilitychange', this.visibilityListener);
      this.visibilityListener = undefined;
    }
    if (this.bodyScrollListener) {
      document.body.removeEventListener('scroll', this.bodyScrollListener);
      this.bodyScrollListener = undefined;
    }
    if (this.brandTapHandler) {
      window.removeEventListener('matterya:home-brand-tap', this.brandTapHandler);
      this.brandTapHandler = undefined;
    }
    this.rememberDisplayedHead();
    this.mediaSession.releaseFeed(this.focusPostId);
  }

  /**
   * iOS noteClipWatched / FILO: watched video leaves the upcoming head
   * (pinned on-screen stays), then we pull new content into the queue.
   */
  onClipViewed(post: CountryPost): void {
    if (!post?.id || !this.isVideo(post)) return;
    // iOS SparkDiscoveryEngine.markWatched — collapse share + original identities.
    for (const key of sparkDiscoveryKeys(post)) {
      this.viewedVideoIds.add(key);
    }
    try {
      this.contentCache.setViewedIds(FeedPageComponent.HOME_VIEWED_KEY, this.viewedVideoIds);
      // Cross-surface: Sparks must not re-serve a Home-watched clip as fresh.
      this.contentCache.setViewedIds('matterya.sparks.viewed.v1', this.viewedVideoIds);
    } catch {
      // ignore
    }
    this.noteClipWatched(post.id);
    // Soft-refill only after the user leaves this card — doing it mid-play was
    // still shifting layout and stealing focus to other videos.
  }

  /** Matterya wordmark / Feed tab while already on Home — scroll top + FILO refresh. */
  private onHomeBrandTap(): void {
    try {
      window.scrollTo({ top: 0, behavior: 'smooth' });
    } catch {
      // ignore
    }
    this.rememberDisplayedHead();
    // Drop sticky cache so refresh pulls a new mix from the Sparks/Hubs pools.
    this.contentCache.invalidate('homeFeed');
    this.homeSparksSurfaceCursor = null;
    this.homeSparksRailCursor = null;
    this.sparksRailSession = null;
    this.hubsRailSession = null;
    this.hardRefreshRequested = true;
    void this.refresh();
  }

  /** Drop watched clips from below the visible pin (iOS noteClipWatched). */
  private noteClipWatched(postId: string): void {
    if (!this.posts.length) return;
    const focusIdx = this.focusPostId
      ? this.posts.findIndex((p) => p.id === this.focusPostId)
      : -1;
    // Pin MUST cover the focused card. Capping at 3 removed scrolled-to videos
    // the moment they hit "viewed" and jumped the feed to other clips.
    const pin = Math.min(
      this.posts.length,
      Math.max(1, focusIdx >= 0 ? focusIdx + 1 : 2)
    );
    const head = this.posts.slice(0, pin);
    const headIds = new Set(head.map((p) => p.id));
    const keepId = postId || this.focusPostId;
    const rest: CountryPost[] = [];
    for (const p of this.posts.slice(pin)) {
      if (!p?.id || headIds.has(p.id)) continue;
      // Never strip the clip the user is on / just watched from the live list.
      if (keepId && p.id === keepId) {
        headIds.add(p.id);
        rest.push(p);
        continue;
      }
      if (this.viewedVideoIds.has(p.id) && this.isVideo(p)) continue;
      headIds.add(p.id);
      rest.push(p);
    }
    const next = [...head, ...rest];
    if (next.length === this.posts.length && next.every((p, i) => p.id === this.posts[i]?.id)) {
      return;
    }
    this.posts = next;
    this.persistHomeCache();
    this.paint();
  }

  /** iOS demoteRecentHead — last session's head goes to the tail; image cards hard-drop. */
  private demoteRecentHead(posts: CountryPost[]): CountryPost[] {
    const recent = this.readLastHeadIds();
    const recentKeys = this.readLastHeadKeys();
    if (!recent.size && !recentKeys.size) return posts;
    const fresh: CountryPost[] = [];
    const stale: CountryPost[] = [];
    for (const post of posts) {
      const key = homeFeedContentKey(post);
      const wasHead = recent.has(post.id) || (!!key && recentKeys.has(key));
      if (wasHead) {
        if (this.isImage(post) && !this.isVideo(post)) continue;
        stale.push(post);
      } else {
        fresh.push(post);
      }
    }
    if (!fresh.length) return posts;
    return breakAdjacentSameMedia([...fresh, ...stale]);
  }

  private rememberDisplayedHead(): void {
    try {
      // iOS demote head = latest open prefix only (~36). Accumulating 120+ across
      // tab hops starved fresh video and left image cards owning the return head.
      const head = this.posts.slice(0, 36);
      const ids = head.map((p) => p.id).filter(Boolean);
      const keys = head.map((p) => homeFeedContentKey(p)).filter(Boolean);
      if (!ids.length) return;
      sessionStorage.setItem(FeedPageComponent.HOME_LAST_HEAD_KEY, JSON.stringify(ids));
      sessionStorage.setItem(
        FeedPageComponent.HOME_LAST_HEAD_KEY + '.keys',
        JSON.stringify(keys)
      );
    } catch {
      // ignore
    }
  }

  private readLastHeadKeys(): Set<string> {
    try {
      const raw = sessionStorage.getItem(FeedPageComponent.HOME_LAST_HEAD_KEY + '.keys');
      if (!raw) return new Set();
      const parsed = JSON.parse(raw) as unknown;
      if (!Array.isArray(parsed)) return new Set();
      return new Set(
        parsed.map((x) => String(x)).filter(Boolean).slice(0, 36)
      );
    } catch {
      return new Set();
    }
  }

  private readLastHeadIds(): Set<string> {
    try {
      const raw = sessionStorage.getItem(FeedPageComponent.HOME_LAST_HEAD_KEY);
      if (!raw) return new Set();
      const parsed = JSON.parse(raw) as unknown;
      if (!Array.isArray(parsed)) return new Set();
      return new Set(
        parsed.map((x) => String(x)).filter(Boolean).slice(0, 36)
      );
    } catch {
      return new Set();
    }
  }

  /** iOS FeedVideoFocus.unlockAutoplayAfterFirstPaint — immediate on web. */
  private scheduleAutoplayUnlock(): void {
    if (this.autoplayUnlocked) {
      // Soft-merge / freshen often lands after the first unlock — still re-elect.
      this.kickFocusElection();
      this.ensureFirstVideoFocus();
      return;
    }
    if (this.autoplayUnlockTimer) {
      clearTimeout(this.autoplayUnlockTimer);
      this.autoplayUnlockTimer = null;
    }
    const unlock = () => {
      this.autoplayUnlockTimer = null;
      if (!this.autoplayUnlocked) {
        this.autoplayUnlocked = true;
        this.paint();
      }
      this.ensureFirstVideoFocus();
      this.kickFocusElection();
    };
    if (FeedPageComponent.AUTOPLAY_UNLOCK_MS <= 0) {
      unlock();
      return;
    }
    this.autoplayUnlockTimer = setTimeout(unlock, FeedPageComponent.AUTOPLAY_UNLOCK_MS);
  }

  /** Guarantee at least one video card mounts AV on cold open. */
  private ensureFirstVideoFocus(): void {
    if (this.focusPostId) return;
    if (this.hubsPlayback.isActive) return;
    const first = this.posts.find((p) => this.isVideoPost(p));
    if (!first?.id) return;
    this.setFocus(first.id, 0.25);
  }

  /**
   * Re-bind IntersectionObserver + elect playGate winner after list/DOM settles.
   * Soft-merge used to skip this when unlock already fired → silent Feed forever.
   */
  private kickFocusElection(): void {
    if (typeof document !== 'undefined' && document.hidden) return;
    // Drop stale observations for posts no longer in the list.
    const live = new Set(
      this.posts.filter((p) => this.isVideoPost(p)).map((p) => p.id)
    );
    for (const id of [...this.observedIds]) {
      if (!live.has(id)) {
        this.observedIds.delete(id);
        this.ratios.delete(id);
        this.stickyRatios.delete(id);
        this.zeroStreak.delete(id);
      }
    }
    if (this.focusPostId && !live.has(this.focusPostId)) {
      this.clearFocusImmediate();
    }
    // Force re-observe on next paint / rAF.
    this.observedIds.clear();
    this.focusObserver?.disconnect();
    this.focusObserver = null;
    this.paint();
    requestAnimationFrame(() => {
      this.ensureFocusObserver();
      this.scheduleFocusPick();
      // Second pass after layout (tall Sparks cards / strip) settles.
      window.setTimeout(() => {
        this.ensureFocusObserver();
        this.scheduleFocusPick();
      }, 120);
    });
  }

  private observeBindRaf = 0;
  private lastObserveBindAt = 0;
  private paint(opts?: { bindObservers?: boolean }): void {
    // Angular 21 is zoneless here — async state must be pushed into the view.
    try {
      this.cdr.detectChanges();
    } catch {
      // component may be destroyed mid-request
    }
    // Focus paints used to schedule observer rAF every time and fought scroll.
    // Bind at most ~3×/sec unless a list mutation forces it.
    const now = typeof performance !== 'undefined' ? performance.now() : Date.now();
    if (opts?.bindObservers || now - this.lastObserveBindAt > 320) {
      this.lastObserveBindAt = now;
      this.scheduleObserverBind();
    }
  }

  /** Observe new video slots only. */
  private scheduleObserverBind(): void {
    if (this.observeBindRaf) return;
    this.observeBindRaf = requestAnimationFrame(() => {
      this.observeBindRaf = 0;
      this.ensureFocusObserver();
      this.ensureEndlessObserver();
    });
  }

  trackById(_: number, post: CountryPost): string {
    return post.id;
  }

  isVideoPost(post: CountryPost): boolean {
    return this.isVideo(post);
  }

  /**
   * iOS playGate — mount AV only for the single Home focus winner.
   * Far cards stay on img poster + play (no metadata-video storm).
   * Focus autoplays with sound (autoplayWhenVisible=true).
   */
  shouldMountVideo(post: CountryPost): boolean {
    if (!this.autoplayUnlocked || !this.isVideoPost(post)) return false;
    if (this.hubsPlayback.isActive) return false;
    return this.focusPostId === post.id;
  }

  onRequestPlay(post: CountryPost): void {
    if (!post?.id || this.hubsPlayback.isActive) return;
    // Poster tap must always unlock + mount AV (iOS tap-to-play), even before autoplay timer.
    if (!this.autoplayUnlocked) {
      this.autoplayUnlocked = true;
      if (this.autoplayUnlockTimer) {
        clearTimeout(this.autoplayUnlockTimer);
        this.autoplayUnlockTimer = null;
      }
    }
    // Stuck Sparks session ownership would block claimFeed forever → posters only.
    if (this.mediaSession.sparksOwns) {
      this.mediaSession.releaseSparks();
    }
    this.setFocus(post.id);
  }

  onPostChanged(post: CountryPost): void {
    const i = this.posts.findIndex((p) => p.id === post.id);
    if (i >= 0) {
      this.posts[i] = post;
      this.paint();
    }
  }

  private ensureFocusObserver(): void {
    const root = this.feedBody?.nativeElement;
    if (!root || typeof IntersectionObserver === 'undefined') return;
    if (!this.focusObserver) {
      // Sparse bands around play/keep/steal — dense 2% steps flooded CD on scroll.
      const thresholds = [0, 0.08, 0.1, 0.18, 0.26, 0.4, 0.6, 1];
      this.focusObserver = new IntersectionObserver(
        (entries) => {
          for (const entry of entries) {
            const id = (entry.target as HTMLElement).dataset['postId'];
            if (!id) continue;
            this.reportFocusRatio(id, entry.intersectionRatio);
          }
          this.scheduleFocusPick();
        },
        {
          root: null,
          // Full viewport (iOS safe-area viewport) — no center-band rootMargin.
          rootMargin: '0px',
          threshold: thresholds,
        }
      );
    }
    const slots = root.querySelectorAll<HTMLElement>('.feed-card-slot[data-has-video="1"]');
    for (const el of Array.from(slots)) {
      const id = el.dataset['postId'];
      if (!id || this.observedIds.has(id)) continue;
      this.focusObserver.observe(el);
      this.observedIds.add(id);
    }
  }

  /** Port of FeedVideoFocus.report — sticky ratios ignore single-frame 0 glitches. */
  private reportFocusRatio(id: string, raw: number): void {
    const clamped = Math.max(0, Math.min(1, raw));
    if (clamped < 0.02) {
      const streak = (this.zeroStreak.get(id) || 0) + 1;
      this.zeroStreak.set(id, streak);
      const sticky = this.stickyRatios.get(id);
      if (streak < 6 && sticky != null && sticky >= FeedPageComponent.MIN_VISIBLE_TO_KEEP) {
        this.ratios.set(id, sticky);
        return;
      }
      this.ratios.delete(id);
      this.stickyRatios.delete(id);
      this.zeroStreak.delete(id);
      return;
    }
    this.zeroStreak.set(id, 0);
    this.ratios.set(id, clamped);
    this.stickyRatios.set(id, clamped);
  }

  private scheduleFocusPick(): void {
    if (typeof document !== 'undefined' && document.hidden) return;
    if (this.focusRaf) return;
    this.focusRaf = requestAnimationFrame(() => {
      this.focusRaf = 0;
      this.pickFocusWinner();
    });
  }

  private pickFocusWinner(): void {
    if (typeof document !== 'undefined' && document.hidden) {
      this.silenceFeedForHiddenTab();
      return;
    }
    // Cold open: never elect AV until unlock fires (~100ms after first paint).
    if (!this.autoplayUnlocked) return;
    // TabReuse keeps Feed alive under Sparks. Detached Feed must NEVER
    // releaseSparks / claimFeed — that paused Sparks mid-play via content-focus.
    // Still hard-pause Feed <video> so audio cannot leak under Sparks.
    if (this.mediaSession.sparksOwns || this.isSparksRouteActive()) {
      this.silenceFeedForHiddenTab();
      return;
    }
    // Same for Hubs / Masquerade / Messages while this component stays detached.
    if (!this.isFeedUrl(this.router.url || '')) {
      this.silenceFeedForHiddenTab();
      return;
    }
    if (this.hubsPlayback.isActive) {
      if (this.focusPostId) {
        this.clearFocusImmediate();
      }
      return;
    }

    const playMin = FeedPageComponent.MIN_VISIBLE_TO_PLAY;
    const keepMin = FeedPageComponent.MIN_VISIBLE_TO_KEEP;
    const steal = FeedPageComponent.STEAL_EPSILON;

    const current = this.focusPostId;
    const currentRatio = current ? this.ratios.get(current) ?? 0 : 0;

    // Sticky winner holds while still ≥ keep band; yield only after real user scroll
    // and a clearly more-visible challenger — layout shifts from top-up must not steal.
    if (current && currentRatio >= keepMin) {
      const scrollY =
        typeof window !== 'undefined'
          ? window.scrollY || document.documentElement.scrollTop || 0
          : 0;
      const lockedY = this.focusLockedScrollY;
      const scrolledAway =
        lockedY == null ||
        Math.abs(scrollY - lockedY) >= FeedPageComponent.FOCUS_LOCK_SCROLL_PX;
      const challenger = this.bestCandidate(playMin);
      if (
        scrolledAway &&
        challenger &&
        challenger.id !== current &&
        challenger.ratio >= currentRatio + steal
      ) {
        this.setFocus(challenger.id, challenger.ratio);
      } else {
        this.mediaSession.claimFeed(current, currentRatio);
        if (this.emptySilenceTimer) {
          clearTimeout(this.emptySilenceTimer);
          this.emptySilenceTimer = null;
        }
      }
      return;
    }

    const best = this.bestCandidate(playMin);
    if (best) {
      if (best.id !== this.focusPostId) {
        this.setFocus(best.id, best.ratio);
      } else {
        this.mediaSession.claimFeed(best.id, best.ratio);
      }
      if (this.emptySilenceTimer) {
        clearTimeout(this.emptySilenceTimer);
        this.emptySilenceTimer = null;
      }
      return;
    }

    // Cold open / IO zero-ratio: still mount the first video so Home is not a photo grid.
    if (!this.focusPostId) {
      const firstVideo = this.posts.find((p) => this.isVideoPost(p));
      if (firstVideo?.id) {
        this.setFocus(firstVideo.id, Math.max(playMin, 0.2));
        return;
      }
    }

    // Debounce empty election — layout flaps used to kill in-frame audio (iOS 450ms).
    if (!this.focusPostId) return;
    if (this.emptySilenceTimer) return;
    this.emptySilenceTimer = setTimeout(() => {
      this.emptySilenceTimer = null;
      if (this.bestCandidate(playMin)) {
        this.scheduleFocusPick();
        return;
      }
      this.clearFocusImmediate();
    }, FeedPageComponent.EMPTY_SILENCE_MS);
  }

  private bestCandidate(minRatio: number): { id: string; ratio: number } | null {
    let bestId: string | null = null;
    let bestRatio = 0;
    for (const [id, ratio] of this.ratios) {
      if (ratio < minRatio) continue;
      if (ratio > bestRatio || (ratio === bestRatio && bestId != null && id < bestId)) {
        bestRatio = ratio;
        bestId = id;
      }
    }
    return bestId ? { id: bestId, ratio: bestRatio } : null;
  }

  private clearFocusImmediate(): void {
    if (this.emptySilenceTimer) {
      clearTimeout(this.emptySilenceTimer);
      this.emptySilenceTimer = null;
    }
    if (!this.focusPostId) return;
    this.mediaSession.releaseFeed(this.focusPostId);
    this.focusPostId = null;
    this.focusLockedScrollY = null;
    this.paint();
  }

  private silenceFeedForHiddenTab(): void {
    this.clearFocusImmediate();
    // Pause any lingering feed videos (playGate may still be tearing down).
    // Detached TabReuse nodes still hold live <video> that keep emitting audio.
    this.pauseAllFeedVideos();
    try {
      VideoPlayerComponent.forceReleaseContentPlaybackSlot();
    } catch {
      // ignore
    }
  }

  /**
   * iOS tab/push away from Feed: hush now + follow-up (~0 / +180ms) so late
   * opacity-0 playGate kicks cannot leak under Masquerade / Hubs / Messages.
   */
  private hushFeedForOtherTab(): void {
    this.silenceFeedForHiddenTab();
    if (this.emptySilenceTimer) {
      clearTimeout(this.emptySilenceTimer);
      this.emptySilenceTimer = null;
    }
    // Immediate microtask + delayed pass (iOS MediaPlaybackCoordinator).
    queueMicrotask(() => this.silenceFeedForHiddenTab());
    this.emptySilenceTimer = window.setTimeout(() => {
      this.emptySilenceTimer = null;
      this.silenceFeedForHiddenTab();
    }, 180);
  }

  private pauseAllFeedVideos(): void {
    const roots: Array<ParentNode | null | undefined> = [
      this.feedBody?.nativeElement,
      typeof document !== 'undefined' ? document : null,
    ];
    const seen = new Set<HTMLVideoElement>();
    for (const root of roots) {
      if (!root) continue;
      const scope =
        root === document
          ? document.querySelectorAll('app-feed-page video, .feed-body video, .post-card video')
          : root.querySelectorAll('video');
      scope.forEach((node) => {
        const video = node as HTMLVideoElement;
        if (seen.has(video)) return;
        seen.add(video);
        try {
          if (!video.paused) video.pause();
          // Mute while detached so a late play() cannot leak sound.
          video.muted = true;
        } catch {
          // ignore
        }
      });
    }
  }

  /** True while the Sparks player route owns the viewport (Feed may be TabReuse-detached). */
  private isSparksRouteActive(): boolean {
    try {
      const url = this.router.url || '';
      return /\/sparks(\/|$|\?)/i.test(url) || /\/reels(\/|$|\?)/i.test(url);
    } catch {
      return false;
    }
  }

  private isFeedUrl(url: string): boolean {
    const path = String(url || '').split('?')[0] || '';
    return path === '/' || path === '' || path === '/feed' || path.endsWith('/feed');
  }

  private setFocus(postId: string, score = 1): void {
    if (this.focusPostId === postId) {
      this.mediaSession.claimFeed(postId, score);
      return;
    }
    if (!this.mediaSession.claimFeed(postId, score)) return;
    this.focusPostId = postId;
    // Lock steal until the user scrolls — top-up layout shifts must not jump focus.
    try {
      this.focusLockedScrollY =
        window.scrollY || document.documentElement.scrollTop || 0;
    } catch {
      this.focusLockedScrollY = 0;
    }
    // Do NOT mark viewed here — that made noteClipWatched strip the live card.
    // Do NOT replace the post object via freshen — remount kills mid-play AV.
    // Playback resolves URLs in-place on the player; FILO viewed is onClipViewed.
    // Warm /post (and Hubs watch for hub videos) while the user dwells.
    const focused = this.posts.find((p) => p.id === postId);
    if (focused && this.isVideoPost(focused)) this.postWarm.onFeedDwell(focused);
    this.paint();
  }

  displayName(post: CountryPost): string {
    return post.author?.display_name || post.author?.username || 'Member';
  }

  displayBody(post: CountryPost): string {
    return displayText(post.body);
  }

  initialsFor(post: CountryPost): string {
    return this.displayName(post).slice(0, 2).toUpperCase();
  }

  avatarFor(post: CountryPost): string | null {
    const seed = post.author?.username || post.author?.user_id || post.author_id || null;
    const resolved = resolveAvatarUrl(post.author?.avatar_url, seed);
    return resolved || null;
  }

  isImage(post: CountryPost): boolean {
    if (this.isVideo(post)) return false;
    const t = String(post.media_type || '').toLowerCase();
    if (t === 'image' || t === 'photo' || t === 'gif') return true;
    if (t === 'story' || t === 'moment') {
      const url = this.mediaUrl(post).toLowerCase();
      return !/\.(mp4|webm|mov|m4v)(\?|#|$)/.test(url);
    }
    // Do not treat every media_url as an image — that classified ShortForm as photos
    // when media_type was missing and left Home looking like an image-only wall.
    const url = String(post.media_url || post.thumb_url || '').toLowerCase();
    return /\.(jpe?g|png|webp|gif)(\?|#|"|$)/i.test(url);
  }

  isVideo(post: CountryPost): boolean {
    return postLooksLikeVideo(post);
  }

  mediaUrl(post: CountryPost): string {
    const fromMedia = resolveMediaUrl(post.media_url || '');
    if (fromMedia) return fromMedia;
    if (this.isVideo(post)) return '';
    return resolveMediaUrl(post.thumb_url || '');
  }

  openSearch(): void {
    void this.router.navigate(['/search']);
  }

  openNotifications(): void {
    this.notificationsUi.open();
  }

  openAuthor(post: CountryPost): void {
    const username = post.author?.username?.trim();
    if (username) {
      void this.router.navigate(['/user', username]);
      return;
    }
    if (post.author_id) {
      void this.router.navigate(['/user', post.author_id]);
    }
  }

  openPost(post: CountryPost): void {
    this.postWarm.warmNow(post);
    void this.router.navigate(['/post', post.id], {
      state: this.postWarm.navigateState(post),
    });
  }

  openCountry(post: CountryPost): void {
    const code = post.country_code?.trim().toUpperCase();
    if (!code) return;
    void this.router.navigate(['/country', code]);
  }

  openSparks(): void {
    const code = this.homeCountry || this.sparksRail[0]?.country_code || 'WORLD';
    // Prefer unwatched sparks up front (iOS endless unwatched).
    // Deep seed so Sparks can scroll immediately without waiting on network.
    const fromRail = this.preferUnwatched(this.sparksRail);
    const fromFeed = this.preferUnwatched(this.posts.filter((p) => this.isVideo(p)));
    const seeds = [...fromRail, ...fromFeed.filter((p) => !fromRail.some((r) => r.id === p.id))].slice(
      0,
      48
    );
    this.rememberFeedPlace();
    this.postWarm.warmSparksRoute();
    void this.router.navigate(['/sparks', code], {
      state: { seedPosts: seeds, seedCountry: code, fromFeed: true },
    });
  }

  openSpark(post: CountryPost): void {
    const country = post.country_code || this.homeCountry || 'WORLD';
    // Feed→Sparks mid-clip handoff when this card is the focus winner.
    const continueAt = this.focusPostId === post.id ? this.readFocusCurrentTime(post.id) : 0;
    const fromRail = this.preferUnwatched(this.sparksRail.filter((p) => p.id !== post.id));
    const fromFeed = this.preferUnwatched(
      this.posts.filter((p) => p.id !== post.id && this.isVideo(p))
    );
    const rest = [
      ...fromRail,
      ...fromFeed.filter((p) => !fromRail.some((r) => r.id === p.id)),
    ];
    this.rememberFeedPlace(post.id);
    this.postWarm.warmSparksRoute();
    void this.router.navigate(['/sparks', country], {
      queryParams: { post: post.id },
      state: {
        seedPosts: [post, ...rest].slice(0, 48),
        seedCountry: country,
        countryName: post.country_name,
        continueAt: continueAt > 0.35 ? continueAt : 0,
        continuePostId: post.id,
        fromFeed: true,
      },
    });
  }

  /** Remember scroll + focus so Sparks close returns to the same Feed place. */
  private rememberFeedPlace(focusId?: string | null): void {
    try {
      sessionStorage.setItem(
        'matterya.feed.return.v1',
        JSON.stringify({
          y: typeof window !== 'undefined' ? window.scrollY : 0,
          focusPostId: focusId || this.focusPostId || null,
          at: Date.now(),
        })
      );
    } catch {
      // ignore quota / private mode
    }
  }

  /** Peek return bookmark before network so refresh soft-merges instead of blanking. */
  private peekReturnBookmark(): void {
    try {
      const raw = sessionStorage.getItem('matterya.feed.return.v1');
      if (!raw) return;
      const data = JSON.parse(raw) as { focusPostId?: string | null; at?: number };
      if (data.at && Date.now() - data.at > 30 * 60 * 1000) return;
      this.returningFromSparks = true;
      this.pendingRestoreFocusId = data.focusPostId || null;
    } catch {
      // ignore
    }
  }

  private restoreFeedPlace(): void {
    let raw: string | null = null;
    try {
      raw = sessionStorage.getItem('matterya.feed.return.v1');
      if (raw) sessionStorage.removeItem('matterya.feed.return.v1');
    } catch {
      return;
    }
    if (!raw) return;
    try {
      const data = JSON.parse(raw) as {
        y?: number;
        focusPostId?: string | null;
        at?: number;
      };
      // Ignore stale bookmarks older than 30 minutes.
      if (data.at && Date.now() - data.at > 30 * 60 * 1000) return;
      const y = Number(data.y) || 0;
      const focusId = data.focusPostId || this.pendingRestoreFocusId || null;
      this.pendingRestoreFocusId = focusId;
      const apply = () => {
        if (focusId) {
          const slot = document.querySelector(
            `.feed-card-slot[data-post-id="${focusId}"]`
          ) as HTMLElement | null;
          if (slot) {
            slot.scrollIntoView({ behavior: 'auto', block: 'center' });
            // Re-claim playGate on the same card (iOS return path).
            const focusPost = this.posts.find((p) => p.id === focusId) || null;
            if (this.autoplayUnlocked && focusPost && this.isVideoPost(focusPost)) {
              this.setFocus(focusId, 1);
            } else if (focusPost) {
              this.focusPostId = focusId;
              this.paint();
            }
            return;
          }
        }
        window.scrollTo(0, y);
      };
      // Wait for posts to paint after thin feed load.
      requestAnimationFrame(() => {
        setTimeout(apply, 40);
        setTimeout(apply, 280);
        setTimeout(() => {
          apply();
          this.returningFromSparks = false;
        }, 700);
      });
    } catch {
      // ignore
    }
  }

  /** Instant Home paint from ContentCache — no skeleton when cache is warm. */
  private paintFromCache(): void {
    const blob = this.contentCache.feedBlob('homeFeed');
    if (!blob?.posts?.length) return;
    // Same Moments/NSFW scrub as network path — never flash dirty cache head.
    // Prefer unwatched but keep video floor (do not hard-drop viewed → photo wall).
    let scrubbed = blob.posts.filter(
      (p) => !!p?.id && !this.postsService.isMoment(p) && !isAdultPost(p)
    );
    scrubbed = this.preferUnwatchedKeepingVideoFloor(scrubbed);
    if (!scrubbed.length) return;
    const videoCount = scrubbed.filter((p) => this.isVideo(p)).length;
    const shortCount = scrubbed.filter((p) => {
      const k = this.homeKind(p);
      return k === 'shortform' || k === 'tiktok';
    }).length;
    // Never flash a photo wall from a stale image-lane cache — wait for network mix.
    if (videoCount < 4 || shortCount < 2) {
      try {
        this.contentCache.invalidate('homeFeed');
      } catch {
        // ignore
      }
      return;
    }
    this.posts = scrubbed;
    // Sparks / New on Hubs always re-fetch — never sticky-cache the same strip forever.
    this.sparksRail = (blob.sparksRail || [])
      .filter((p) => !!p?.id && this.postsService.isSpark(p) && !isAdultPost(p))
      .slice(0, FeedPageComponent.SPARKS_RAIL_CAP);
    this.feedSurface = blob.surface || 'home_for_you';
    this.feedModelVersion = blob.modelVersion || null;
    this.feedCursor = blob.cursor || null;
    this.feedSession = blob.session || null;
    const cacheFresh = this.contentCache.isFresh('homeFeed');
    this.usingThinFeed = !!blob.cursor || !!blob.session || cacheFresh;
    this.rebuildRailPeople();
    this.loading = false;
    this.paint();
    this.scheduleAutoplayUnlock();
    void this.warmPostersAfterPaint();
    // Fresh cache: defer pool/rail storm so first focused AV can start (iOS cache-first).
    // Shortform-starved cache still refills immediately.
    const shortformOk = shortCount >= FeedPageComponent.MIN_HOME_SHORTFORM;
    if (cacheFresh && shortformOk) {
      window.setTimeout(() => {
        void this.refillHomeFromPools(false);
        void this.refreshSparksRail(true);
        void this.loadNewOnHubs(true);
      }, 1800);
    } else {
      void this.refillHomeFromPools(false);
      void this.refreshSparksRail(true);
      void this.loadNewOnHubs(true);
    }
  }

  private persistHomeCache(): void {
    this.contentCache.setHomeFeed({
      posts: this.posts,
      sparksRail: this.sparksRail,
      surface: this.feedSurface,
      modelVersion: this.feedModelVersion,
      cursor: this.feedCursor,
      session: this.feedSession,
    });
  }

  /** Current playhead of the focused feed video (for Sparks handoff). */
  private readFocusCurrentTime(postId: string): number {
    const root = this.feedBody?.nativeElement;
    if (!root) return 0;
    const slot = root.querySelector(`.feed-card-slot[data-post-id="${postId}"]`);
    const video = slot?.querySelector('video') as HTMLVideoElement | null;
    if (!video) return 0;
    const t = Number(video.currentTime);
    return Number.isFinite(t) && t > 0 ? t : 0;
  }

  /** Unwatched first; viewed videos stay eligible but trail (no silent reshuffle to front). */
  private preferUnwatched(posts: CountryPost[]): CountryPost[] {
    if (!this.viewedVideoIds.size) return posts.slice();
    const fresh: CountryPost[] = [];
    const seen: CountryPost[] = [];
    for (const p of posts) {
      if (this.viewedVideoIds.has(p.id) && this.isVideo(p)) seen.push(p);
      else fresh.push(p);
    }
    return [...fresh, ...seen];
  }

  openHubs(): void {
    void this.router.navigate(['/hubs']);
  }

  openContinue(post: CountryPost): void {
    if (!post?.id) return;
    this.catalog.rememberPost(post);
    this.catalog.recordWatch(post.id);
    this.hubsPlayback.start(post, true);
    void this.router.navigate(['/hubs/watch', post.id], {
      state: { post, seedPost: post, seedPosts: this.continueWatching },
    });
  }

  continueHeadline(post: CountryPost): string {
    return this.catalog.displayHeadline(post);
  }

  continueProgress(post: CountryPost): number {
    const pos = this.catalog.playbackPosition(post.id);
    const dur = Number((post as any).duration_seconds || (post as any).duration || 0);
    if (!pos || !dur || dur < 1) return 0;
    return Math.max(0, Math.min(100, (pos / dur) * 100));
  }

  private async loadContinueWatching(): Promise<void> {
    try {
      const videos = await this.catalog.loadCatalog({
        forceRefresh: false,
        viewerCountry: this.homeCountry,
      });
      const primary = this.catalog.historyVideos(videos).slice(0, 10);
      this.continueWatching = primary.length
        ? primary
        : this.catalog.continueWatchingFeed(videos, 8);
      this.paint();
    } catch {
      // strip is optional
    }
  }

  openPeople(): void {
    void this.router.navigate(['/people']);
  }

  openAnonymous(): void {
    void this.router.navigate(['/anonymous']);
  }

  openRailPerson(person: { username: string; id: string }): void {
    const slug = person.username?.trim() || person.id;
    if (!slug) return;
    void this.router.navigate(['/user', slug]);
  }

  posterForRail(post: CountryPost): string | null {
    const fresh = this.frame0.url(post.id);
    if (fresh && !/media\.matterya\.com.*frame0_/i.test(fresh)) return fresh;
    const raw = String(post.thumb_url || '').trim();
    if (!raw || raw.startsWith('{') || raw.startsWith('[')) {
      void this.frame0.resolve(post.id).then(() => this.paint());
      return null;
    }
    const url = resolveMediaUrl(raw) || raw;
    if (!url || /\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(url)) {
      void this.frame0.resolve(post.id).then(() => this.paint());
      return null;
    }
    // Live signed R2 thumbs are 206 — use them for the People/Sparks rails.
    if (/r2\.cloudflarestorage\.com/i.test(url) && !/X-Amz-|Signature=/i.test(url)) {
      void this.frame0.resolve(post.id).then(() => this.paint());
      return null;
    }
    return url;
  }

  private rebuildRailPeople(): void {
    const seen = new Set<string>();
    const out: FeedPageComponent['railPeople'] = [];
    for (const post of this.posts) {
      const id = post.author_id || post.author?.user_id || post.author?.username || '';
      if (!id || seen.has(id) || id === this.meId) continue;
      seen.add(id);
      const name = this.displayName(post);
      out.push({
        id,
        name,
        username: post.author?.username || id.slice(0, 8),
        avatar: this.avatarFor(post),
        initials: name.slice(0, 2).toUpperCase(),
      });
      if (out.length >= 6) break;
    }
    this.railPeople = out;
  }

  async toggleLike(post: CountryPost): Promise<void> {
    try {
      if (post.liked_by_me) {
        await this.postsService.unlikePost(post.id);
        post.liked_by_me = false;
        post.like_count = Math.max(0, (post.like_count || 0) - 1);
      } else {
        await this.postsService.likePost(post.id);
        post.liked_by_me = true;
        post.like_count = (post.like_count || 0) + 1;
      }
    } catch {
      // ignore
    }
  }

  private async refresh(): Promise<void> {
    const hadCachedPaint = this.posts.length > 0;
    // Soft path: keep painted cards visible (no skeleton flash on Sparks return / warm cache).
    if (!hadCachedPaint) {
      this.loading = true;
      this.error = '';
      this.paint();
    } else {
      this.error = '';
    }

    // Absolute ceiling: never leave Home on "Loading feed…" forever.
    const hardStop = window.setTimeout(() => {
      if (!this.loading) return;
      this.loading = false;
      if (!this.posts.length && !this.error) {
        this.error = 'Feed is taking too long. Pull to refresh or try again.';
      }
      this.paint();
    }, 10000);

    try {
      let countryCode = this.location.getCachedLocation()?.countryCode?.trim().toUpperCase() || null;
      // followingIds stay off the critical path (iOS: refresh follows in parallel / after paint).
      const followingIds: string[] = [];

      // iOS: do not block thin / Sparks on auth — kick feed first, resolve me in parallel.
      const authPromise = this.withTimeout(this.auth.getUser(), 2500, 'auth').catch(() => null);

      this.homeCountry = countryCode;
      this.paint();

      // Fresh Home visits rotate MIND feed + Sparks Home sessions so delivery
      // ledger / ANN pocket is not stuck on the same first page forever.
      // Keep Sparks pager cursor so top-up still walks past already-seen pages.
      if (!this.returningFromSparks && !this.pendingRestoreFocusId) {
        this.feedCursor = null;
        this.feedSurface = null;
        this.feedModelVersion = null;
        this.feedMixLabel = null;
        this.usingThinFeed = false;
        this.feedSession = newIdempotencyKey();
        this.hubsRailSession = null;
        this.sparksRailSession = newIdempotencyKey();
      } else if (!hadCachedPaint) {
        this.feedCursor = null;
        this.feedSurface = null;
        this.feedModelVersion = null;
        this.feedMixLabel = null;
        this.usingThinFeed = false;
        this.feedSession = null;
      }

      // Kick Sparks+Hubs in parallel with thin (iOS async let sparkTop / hubTop).
      // Advance the Sparks pager — do NOT reset to page-1 every open (that made
      // Feed + Sparks player share the same sticky head forever).
      const earlyTopPromise =
        this.returningFromSparks
          ? Promise.resolve([] as CountryPost[])
          : this.mergeSparksHubsTopUp([], {
              sparkLimit: hadCachedPaint ? 24 : 36,
              hubLimit: hadCachedPaint ? 8 : 12,
              forceSparkPagerReset: false,
              // Warm return: shallow walk — demoteRecentHead already rotates the head.
              maxSparkPages: hadCachedPaint ? 2 : 6,
              timeoutMs: hadCachedPaint ? 3500 : 9000,
              // Only fall back without viewed excludes when Home would otherwise be empty.
              allowViewedFallback: !hadCachedPaint,
            });

      // Do not exclude the whole viewed ledger on thin — that turned Home into
      // photos-only (videos stripped) or empty when Sparks history was large.
      const excludeForThin = compactExcludeIds([
        ...(hadCachedPaint && !this.returningFromSparks
          ? this.posts.map((p) => p.id)
          : []),
      ]);
      const thinPromise = this.withTimeout(
        this.surface.fetchHomeFeed(36, null, {
          session: this.feedSession,
          idempotencyKey: newIdempotencyKey(),
          excludeIds: excludeForThin.length ? excludeForThin : undefined,
        }),
        6000,
        'thinFeed'
      ).catch(() => null);

      // Resolve auth alongside thin — never serialize getUser → feed.
      const [user, thin] = await Promise.all([authPromise, thinPromise]);
      this.meId = user?.id ?? null;
      const authorId = this.meId;
      if (this.meId) {
        void this.withTimeout(this.profiles.meProfile(), 4000, 'profile')
          .then(({ meProfile }) => {
            if (meProfile?.country_code) {
              this.homeCountry = String(meProfile.country_code).trim().toUpperCase();
            }
            this.myAvatar =
              resolveAvatarUrl(meProfile?.avatar_url, meProfile?.username || meProfile?.user_id || this.meId) ||
              null;
            const name = meProfile?.display_name || meProfile?.username || user?.email || 'ME';
            this.myInitials = String(name).slice(0, 2).toUpperCase();
            this.paint();
          })
          .catch(() => undefined);
      }

      // iOS HomeFeedStore: Moments excluded; NSFW/adult never on Home.
      let feed = (thin?.items || []).filter(
        (p) => !this.postsService.isMoment(p) && !isAdultPost(p)
      );
      if (thin) {
        this.usingThinFeed = true;
        this.feedCursor = thin.nextCursor ?? this.feedCursor;
        this.feedSurface = thin.surface || this.feedSurface || 'home_for_you';
        this.feedModelVersion = thin.modelVersion || this.feedModelVersion;
        this.feedMixLabel = this.formatMix(thin.candidateMix) || this.feedMixLabel;
        if (thin.session) this.feedSession = thin.session;
      }
      // Empty thin only: one short cursor walk — never 3×5s stalls.
      if (!feed.length && thin?.nextCursor) {
        const more = await this.withTimeout(
          this.surface.fetchHomeFeed(24, thin.nextCursor, {
            session: this.feedSession,
            idempotencyKey: newIdempotencyKey(),
          }),
          3500,
          'thinFeedWalk1'
        ).catch(() => null);
        if (more) {
          this.feedCursor = more.nextCursor;
          if (more.session) this.feedSession = more.session;
          feed = (more.items || []).filter(
            (p) => !this.postsService.isMoment(p) && !isAdultPost(p)
          );
        }
      }
      // Prefer unwatched videos but NEVER strip the spine down to photos/empty.
      feed = this.preferUnwatchedKeepingVideoFloor(feed);
      feed = breakAdjacentSameMedia(dedupeHomeFeedContent(feed));

      // Auth home_for_you can be image-lane-only. When empty or photo-heavy, AWAIT
      // Sparks/Hubs for first paint. When thin already has enough videos, keep
      // MIND order — do not flood Home with Sparks leftovers.
      const thinVideos = feed.filter((p) => this.isVideo(p)).length;
      const needsMixBeforePaint =
        !this.returningFromSparks &&
        (!feed.length || thinVideos < FeedPageComponent.MIN_THIN_VIDEOS_SKIP_TOPUP);
      if (needsMixBeforePaint) {
        const topped = await earlyTopPromise.catch(() => [] as CountryPost[]);
        if (topped.length) {
          if (!feed.length) {
            feed = breakAdjacentSameMedia(dedupeHomeFeedContent(topped));
            this.feedSurface = 'sparks_fallback';
            this.usingThinFeed = true;
            if (this.homeSparksSurfaceCursor) this.feedCursor = this.homeSparksSurfaceCursor;
          } else {
            // Append fillers under thin — preserve MIND head order.
            feed = breakAdjacentSameMedia(
              dedupeHomeFeedContent([...feed, ...topped])
            );
          }
          // Re-apply floor after Sparks/Hubs mix so photo heads stay rare.
          feed = this.preferUnwatchedKeepingVideoFloor(feed);
          feed = breakAdjacentSameMedia(dedupeHomeFeedContent(feed));
        }
      }

      // Demote last session head on every spine path (soft + full) so opens rotate.
      feed = this.demoteRecentHead(feed);
      // After demote, unviewed images can own the tip (they never enter viewed ledger).
      // Weave restores video density + caps photos in the first 12 (iOS Home mix).
      const headImages = feed
        .slice(0, 12)
        .filter((p) => this.isImage(p) && !this.isVideo(p)).length;
      const headVideos = feed.slice(0, 12).filter((p) => this.isVideo(p)).length;
      if (headImages >= 3 || headVideos < 6) {
        feed = this.weaveHomeMix(feed);
      }

      // Soft-merge ONLY when returning from Sparks / restoring scroll place.
      // Full replace weaves when the tip went photo-heavy after demote.
      const restoringPlace =
        this.returningFromSparks || !!this.pendingRestoreFocusId;
      const doSoftMerge = restoringPlace && hadCachedPaint && !this.hardRefreshRequested;
      this.hardRefreshRequested = false;
      if (feed.length && doSoftMerge) {
        const pin = Math.min(6, this.posts.length);
        const focus = this.focusPostId;
        const merged = this.contentCache.softMergePreservingHead(this.posts, feed, pin);
        // Re-weave under a short pin so a photo-heavy cached head cannot stick.
        this.posts = [
          ...merged.slice(0, pin),
          ...this.weaveHomeMix(merged.slice(pin)),
        ];
        if (focus && this.posts.some((p) => p.id === focus)) this.focusPostId = focus;
      } else if (feed.length) {
        this.posts = breakAdjacentSameMedia(dedupeHomeFeedContent(feed));
        this.focusPostId = null;
        this.ratios.clear();
        this.stickyRatios.clear();
        this.zeroStreak.clear();
        this.observedIds.clear();
        this.focusObserver?.disconnect();
        this.focusObserver = null;
      } else if (!hadCachedPaint) {
        // Explicit empty — avoid stale "quiet" from a prior soft path.
        this.posts = [];
      }

      this.rebuildRailPeople();
      this.loading = false;
      this.paint();
      this.persistHomeCache();
      if (feed.length && !hadCachedPaint) {
        this.engagement.rankedServed(this.feedSurface || 'home_for_you', this.posts, {
          modelVersion: this.feedModelVersion || '',
        });
      }
      this.scheduleAutoplayUnlock();

      // Keep draining Sparks/Hubs after paint when still short / quiet.
      void this.applyVideoTopUpAfterPaint(earlyTopPromise);
      if (!this.posts.length) {
        void this.refillHomeFromPools(false);
      }
      window.setTimeout(() => {
        void this.freshenFeedHead();
        void this.warmPostersAfterPaint();
        void this.refreshSparksRail(true);
      }, 200);
      window.setTimeout(() => {
        void this.loadNewOnHubs(true);
        void this.loadContinueWatching();
        void this.loadSecondary(authorId, countryCode, followingIds);
      }, 900);
    } catch (e: any) {
      this.error = e?.message || 'Feed unavailable';
      if (!this.posts.length) {
        this.posts = [];
        this.sparksRail = [];
      }
      this.loading = false;
      this.paint();
    } finally {
      window.clearTimeout(hardStop);
      this.loading = false;
      this.paint();
    }
  }

  /**
   * Merge Sparks/Hubs under the live watch pin. While a card is focused, only
   * APPEND newcomers at the tail — never re-weave existing rows (layout shift
   * was jumping the playing video to another clip).
   */
  private mergeTopUpUnderWatchPin(extra: CountryPost[]): void {
    if (!extra.length) return;
    if (!this.posts.length) {
      // Caller usually already demoted; demote again is idempotent for empty recent.
      this.posts = this.weaveHomeMix(this.demoteRecentHead(extra));
      this.persistHomeCache();
      this.paint();
      this.scheduleAutoplayUnlock();
      return;
    }
    const focus = this.focusPostId;
    const seen = new Set(this.posts.map((p) => p.id));
    const seenKeys = new Set(
      this.posts.map((p) => homeFeedContentKey(p)).filter(Boolean)
    );
    const newcomers: CountryPost[] = [];
    for (const p of extra) {
      if (!p?.id || seen.has(p.id)) continue;
      const key = homeFeedContentKey(p);
      if (key && seenKeys.has(key)) continue;
      if (this.postsService.isMoment(p) || isAdultPost(p)) continue;
      seen.add(p.id);
      if (key) seenKeys.add(key);
      newcomers.push(p);
    }
    if (!newcomers.length) return;
    if (focus) {
      // Append only — keep every existing card in place, including the player.
      this.posts = [...this.posts, ...this.weaveHomeMix(newcomers)];
      if (this.posts.some((p) => p.id === focus)) this.focusPostId = focus;
    } else {
      const pin = Math.min(this.posts.length, 3);
      const merged = this.contentCache.softMergePreservingHead(
        this.posts,
        newcomers,
        pin
      );
      const head = merged.slice(0, pin);
      const wovenTail = this.weaveHomeMix(merged.slice(pin));
      this.posts = [...head, ...wovenTail];
    }
    this.persistHomeCache();
    this.paint();
  }

  /**
   * iOS HomeFeedStore post-paint spark+hub top-up. Soft-merge under the live pin —
   * never full-reweave while Home already has cards (that refreshed mid-video).
   */
  private async applyVideoTopUpAfterPaint(
    earlyTop: Promise<CountryPost[]>
  ): Promise<void> {
    try {
      if (this.returningFromSparks) {
        void this.refillHomeFromPools(false);
        return;
      }
      const videoCount = this.posts.filter((p) => this.isVideo(p)).length;
      const shortCount = this.posts.filter((p) => {
        const k = this.homeKind(p);
        return k === 'shortform' || k === 'tiktok';
      }).length;
      // Thin already rich → do not dump Sparks into Home; only refill if short.
      const thinRich =
        videoCount >= FeedPageComponent.MIN_THIN_VIDEOS_SKIP_TOPUP &&
        shortCount >= FeedPageComponent.MIN_HOME_SHORTFORM;
      if (!thinRich) {
        const extra = await earlyTop;
        if (extra.length) {
          this.mergeTopUpUnderWatchPin(extra);
        }
      }
      // Quiet buffer refill under the pin — never force a full reshuffle.
      void this.refillHomeFromPools(false);
    } catch {
      void this.refillHomeFromPools(false);
    }
  }

  /**
   * iOS liveOnlyPosts spirit: prefer unwatched videos, but if stripping viewed
   * leaves Home below HOME_VIDEO_FLOOR, keep viewed videos at the tail.
   * Never return a photo-only / empty spine when warm videos exist.
   * Images never get onClipViewed — keep them after videos inside the cold band
   * so tab-return demote cannot surface a photo wall above warm video backfill.
   */
  private preferUnwatchedKeepingVideoFloor(posts: CountryPost[]): CountryPost[] {
    if (!posts.length) return posts;
    const cold: CountryPost[] = [];
    const warm: CountryPost[] = [];
    for (const p of posts) {
      if (this.viewedVideoIds.has(p.id) && this.isVideo(p)) warm.push(p);
      else cold.push(p);
    }
    const orderColdVideosFirst = (rows: CountryPost[]): CountryPost[] => {
      const videos: CountryPost[] = [];
      const written: CountryPost[] = [];
      const images: CountryPost[] = [];
      for (const p of rows) {
        if (this.isVideo(p) || this.postsService.isSpark(p)) videos.push(p);
        else if (this.isImage(p)) images.push(p);
        else written.push(p);
      }
      return [...videos, ...written, ...images];
    };
    const coldOrdered = orderColdVideosFirst(cold);
    const coldVideos = coldOrdered.filter((p) => this.isVideo(p)).length;
    const floor = FeedPageComponent.HOME_VIDEO_FLOOR;
    if (coldVideos >= floor || !warm.length) {
      // Prefer cold when thick enough; if cold is empty, fall back to full.
      return coldOrdered.length ? coldOrdered : posts;
    }
    // Append least-recently-viewed warm until video floor met (never photo-only).
    const need = Math.max(0, floor - coldVideos);
    return [...coldOrdered, ...warm.slice(0, need)];
  }

  /**
   * iOS PostsService.homeFeedSparkTopUp + homeFeedHubTopUp — walk multiple /v1/sparks
   * pages (big pool) + hubs for-you, skipping viewed/dupes.
   */
  private async mergeSparksHubsTopUp(
    feed: CountryPost[],
    opts: {
      sparkLimit: number;
      hubLimit: number;
      forceSparkPagerReset?: boolean;
      maxSparkPages?: number;
      timeoutMs?: number;
      /** When viewed-ledger exclude yields nothing, retry without it (avoid quiet Home). */
      allowViewedFallback?: boolean;
    }
  ): Promise<CountryPost[]> {
    const feedIds = feed.map((p) => p.id).filter(Boolean);
    // In-feed IDs only on the wire — client demotes viewed after fetch.
    const exclude = new Set<string>(feedIds);
    const excludeKeys = new Set(
      feed.map((p) => homeFeedContentKey(p)).filter(Boolean)
    );
    if (opts.forceSparkPagerReset) this.homeSparksSurfaceCursor = null;
    const hubSession = this.hubsRailSession || newIdempotencyKey();
    const sparkTimeout = opts.timeoutMs ?? 8000;
    const hubTimeout = Math.min(6000, sparkTimeout);
    let [sparks, hubPage] = await Promise.all([
      this.fetchSparksPagesForHome(opts.sparkLimit, exclude, {
        maxPages: opts.maxSparkPages ?? 6,
        timeoutMs: sparkTimeout,
      }),
      this.withTimeout(
        this.surface.fetchHubsForYou(opts.hubLimit, null, { session: hubSession }),
        hubTimeout,
        'hubTopUpMerge'
      ).catch(() => null),
    ]);
    if (hubPage?.session) this.hubsRailSession = hubPage.session;

    // Still empty after deep walk — one more pass (cursor may have advanced).
    if (opts.allowViewedFallback && !sparks.length && !this.returningFromSparks) {
      sparks = await this.fetchSparksPagesForHome(opts.sparkLimit, exclude, {
        maxPages: opts.maxSparkPages ?? 4,
        timeoutMs: Math.min(sparkTimeout, 7000),
      });
    }

    const extra: CountryPost[] = [];
    const take = new Set<string>(feedIds);
    for (const p of sparks) {
      if (!p?.id || take.has(p.id)) continue;
      const key = homeFeedContentKey(p);
      if (key && excludeKeys.has(key)) continue;
      if (this.postsService.isMoment(p) || isAdultPost(p)) continue;
      if (!this.postsService.isSpark(p) && !this.isVideo(p)) continue;
      take.add(p.id);
      if (key) excludeKeys.add(key);
      extra.push(p);
    }
    for (const p of hubPage?.items || []) {
      if (!p?.id || take.has(p.id)) continue;
      const key = homeFeedContentKey(p);
      if (key && excludeKeys.has(key)) continue;
      if (isAdultPost(p) || this.postsService.isSpark(p)) continue;
      if (!this.isHubsShelfVideo(p) && !this.isVideo(p)) continue;
      take.add(p.id);
      if (key) excludeKeys.add(key);
      extra.push(p);
    }
    if (!extra.length) return feed;
    return breakAdjacentSameMedia(dedupeHomeFeedContent([...feed, ...extra]));
  }

  /**
   * iOS SurfacePageClient.fetchSparksPages — shared pager with Sparks player.
   */
  private async fetchSparksPagesForHome(
    want: number,
    excluding: Set<string>,
    opts?: { maxPages?: number; timeoutMs?: number }
  ): Promise<CountryPost[]> {
    if (!this.sparksRailSession) this.sparksRailSession = newIdempotencyKey();
    const surface = await this.withTimeout(
      this.surface.fetchSparksPages(want, {
        startingCursor: this.homeSparksSurfaceCursor,
        maxPages: opts?.maxPages ?? 6,
        excludeIds: [...excluding],
        session: this.sparksRailSession,
        skipIds: excluding,
      }),
      opts?.timeoutMs ?? 8000,
      'sparkPagesHome'
    ).catch(() => null);
    if (!surface) return [];
    if (surface.session) this.sparksRailSession = surface.session;
    this.homeSparksSurfaceCursor = surface.nextCursor;
    const rows = (surface.items || []).filter((p) => {
      if (!p?.id || excluding.has(p.id)) return false;
      if (this.postsService.isMoment(p) || isAdultPost(p)) return false;
      return this.postsService.isSpark(p) || this.isVideo(p);
    });
    // Prefer unwatched; keep viewed when cold set is thin (HOME_VIDEO_FLOOR).
    const cold = rows.filter((p) => !this.viewedVideoIds.has(p.id));
    const coldVideos = cold.filter((p) => this.isVideo(p) || this.postsService.isSpark(p))
      .length;
    if (coldVideos >= FeedPageComponent.HOME_VIDEO_FLOOR) return cold;
    return cold.length ? [...cold, ...rows.filter((p) => this.viewedVideoIds.has(p.id))] : rows;
  }

  /**
   * iOS post-paint soft-merge of spark+hub top-ups — always under the watch pin.
   * `force` only means "fetch even if buffers look full" — never a full reshuffle
   * while the user is on a video.
   */
  private async refillHomeFromPools(force: boolean): Promise<void> {
    try {
      const shortCount = this.posts.filter((p) => {
        const k = this.homeKind(p);
        return k === 'shortform' || k === 'tiktok';
      }).length;
      const videoCount = this.posts.filter((p) => this.isVideo(p)).length;
      const unwatchedVideos = this.posts.filter(
        (p) => this.isVideo(p) && !this.viewedVideoIds.has(p.id)
      ).length;
      if (
        !force &&
        shortCount >= FeedPageComponent.MIN_HOME_SHORTFORM &&
        videoCount >= FeedPageComponent.MIN_THIN_VIDEOS_SKIP_TOPUP &&
        unwatchedVideos >= FeedPageComponent.MIN_HOME_BUFFER
      ) {
        return;
      }
      // Thin already video-rich and not forced — leave For You alone.
      if (
        !force &&
        videoCount >= FeedPageComponent.HOME_VIDEO_FLOOR &&
        shortCount >= FeedPageComponent.MIN_HOME_SHORTFORM
      ) {
        return;
      }
      const needSparks = Math.max(
        24,
        FeedPageComponent.MIN_HOME_SHORTFORM - shortCount + 16
      );
      const extra = await this.mergeSparksHubsTopUp([], {
        sparkLimit: needSparks,
        hubLimit: force ? 12 : 8,
        maxSparkPages: force ? 6 : 4,
        timeoutMs: force ? 9000 : 8000,
        allowViewedFallback: !this.posts.length,
      });
      if (!extra.length) {
        if (this.feedCursor && this.posts.length < FeedPageComponent.MIN_HOME_BUFFER) {
          void this.loadMore();
        }
        return;
      }
      this.mergeTopUpUnderWatchPin(extra);
      if (this.posts.length < FeedPageComponent.MIN_HOME_BUFFER && this.feedCursor) {
        void this.loadMore();
      }
    } catch {
      // best-effort
    }
  }

  /** @deprecated alias — kept for any residual call sites. */
  private async topUpFeedSparksAndHubsAfterPaint(): Promise<void> {
    return this.refillHomeFromPools(false);
  }

  /** Thumbs / Frame0 only — mirrors iOS warmHead(lite). */
  private async warmPostersAfterPaint(): Promise<void> {
    try {
      // Warm Bunny film bytes for tip videos (Instagram-class); skip dead Frame0 API.
      const tipVideos = this.posts.filter((p) => this.isVideo(p)).slice(0, 8);
      this.playback.warmSlugs(tipVideos, 384 * 1024);
      this.paint();
    } catch {
      // best-effort
    }
  }

  /** Instant Bunny slug stamp for the visible head (no /v1/playback wait). */
  private async freshenFeedHead(): Promise<void> {
    try {
      const head = this.posts.slice(0, 8);
      if (!head.length) return;
      // Sync slug rewrite — Instagram-speed; never blocks on REST.
      const freshened = await this.playback.freshenPosts(head, 8);
      this.playback.warmSlugs(head, 384 * 1024);
      const byId = new Map(freshened.map((p) => [p.id, p]));
      const focus = this.focusPostId;
      let changed = false;
      this.posts = this.posts.map((p) => {
        // Never replace the focused card object mid-play — remount kills AV.
        if (focus && p.id === focus) return p;
        const next = byId.get(p.id);
        if (!next || next === p) return p;
        changed = true;
        return next;
      });
      if (changed) {
        this.paint();
      }
    } catch {
      // best-effort
    }
  }

  /** Share of posts that are playable video (Sparks / Hubs / TikTok family). */
  private videoRatio(posts: CountryPost[]): number {
    if (!posts.length) return 0;
    let n = 0;
    for (const p of posts) {
      if (this.isVideo(p)) n += 1;
    }
    return n / posts.length;
  }

  private isHubPost(post: CountryPost): boolean {
    if (this.postsService.isSpark(post) || this.postsService.isMoment(post)) return false;
    if (this.catalog.isLongForm(post)) return true;
    if (String(post.external_ref_type || '').toLowerCase() === 'hub') return true;
    const raw = String(post.media_url || '').toLowerCase();
    return raw.includes('/longform/') || raw.includes('longform');
  }

  /**
   * iOS HomeFeedStore.HomeFeedKind — ShortForm / TikTok / Hubs / image / text.
   * Do not collapse TikTok country packs into hub.
   */
  private homeKind(post: CountryPost): 'shortform' | 'tiktok' | 'hub' | 'image' | 'text' {
    if (this.isImage(post) && !this.isVideo(post)) return 'image';
    if (this.isHubPost(post)) return 'hub';
    const blob = `${post.media_url || ''} ${post.thumb_url || ''}`.toLowerCase();
    if (blob.includes('/longform/') || blob.includes('longform/')) return 'hub';
    if (blob.includes('/shortform/') || blob.includes('shortform/')) return 'shortform';
    // TikTok country-root packs: Country/<digits>/…
    if (/(united_states|germany|albania|egypt|kosovo)\/\d{8,}/i.test(blob)) return 'tiktok';
    if (this.postsService.isSpark(post)) {
      // Spark without ShortForm path → treat as TikTok-family short video.
      return 'tiktok';
    }
    if (this.isVideo(post)) return 'tiktok';
    return 'text';
  }

  /** iOS FeedView.refreshFeedReels — thin /v1/sparks only (never feed-post scrape / GraphQL). */
  private async refreshSparksRail(network: boolean): Promise<void> {
    try {
      const prevIds = this.readRailExclude('matterya.sparksRail.shown.v1');
      let pool: CountryPost[] = [];
      if (network) {
        // Separate rail cursor from Home top-up — strip must not echo in-feed cards.
        // Do not put viewed ledger on exclude (tiny recycle pool).
        if (!this.sparksRailSession) this.sparksRailSession = newIdempotencyKey();
        const exclude = compactExcludeIds([
          ...prevIds.slice(-24),
          ...this.sparksRail.map((p) => p.id),
          ...this.posts.filter((p) => this.postsService.isSpark(p)).map((p) => p.id).slice(0, 24),
        ]);
        const page = await this.withTimeout(
          this.surface.fetchSparksPages(36, {
            startingCursor: this.homeSparksRailCursor,
            maxPages: 8,
            excludeIds: exclude,
            session: this.sparksRailSession,
            skipIds: exclude,
          }),
          7000,
          'sparksRail'
        ).catch(() => null);
        if (page?.session) this.sparksRailSession = page.session;
        if (page?.nextCursor != null) this.homeSparksRailCursor = page.nextCursor;
        pool = (page?.items || []).filter(
          (p) => !!p?.id && this.postsService.isSpark(p) && !isAdultPost(p)
        );
      }
      if (!pool.length && this.sparksRail.length) return;
      if (!pool.length) {
        // Soft fallback only when strip empty: sparks already on the Home spine.
        pool = this.posts.filter(
          (p) => this.postsService.isSpark(p) && !isAdultPost(p)
        );
      }
      // iOS: preserve MIND order; demote viewed — never reshuffle the ranked spine.
      const ranked = this.preferUnwatched(pool);
      const railCap = FeedPageComponent.SPARKS_RAIL_CAP;
      const seen = new Set<string>(prevIds);
      const merged: CountryPost[] = [];
      for (const p of ranked) {
        if (!p?.id || seen.has(p.id)) continue;
        seen.add(p.id);
        merged.push(p);
        if (merged.length >= railCap) break;
      }
      if (!merged.length) {
        for (const p of ranked) {
          if (!p?.id || merged.some((x) => x.id === p.id)) continue;
          merged.push(p);
          if (merged.length >= railCap) break;
        }
      }
      if (!merged.length) return;
      this.sparksRail = merged;
      this.writeRailExclude(
        'matterya.sparksRail.shown.v1',
        merged.map((p) => p.id)
      );
      this.rebuildRailPeople();
      this.persistHomeCache();
      this.paint();
      void this.frame0.prefetch(merged.slice(0, 4).map((p) => p.id));
    } catch {
      // best-effort
    }
  }

  /** True for Hubs long-form shelf cards (iOS isHubFeedCardVideo / LongForm). */
  private isHubsShelfVideo(post: CountryPost): boolean {
    if (!post?.id || isAdultPost(post) || this.postsService.isSpark(post)) return false;
    if (this.catalog.isLongForm(post)) return true;
    const blob = `${post.media_url || ''} ${post.thumb_url || ''}`.toLowerCase();
    if (blob.includes('/longform/') || blob.includes('"kind":"longform"')) return true;
    return this.isHubPost(post) && this.isVideo(post);
  }

  /** New on Matterya Hubs — /v1/hubs/for-you with a fresh session every visit. */
  private async loadNewOnHubs(forceRotate: boolean): Promise<void> {
    try {
      const prevIds = this.readRailExclude('matterya.newOnHubs.shown.v1');
      const session =
        forceRotate || !this.hubsRailSession ? newIdempotencyKey() : this.hubsRailSession;
      this.hubsRailSession = session;
      const page = await this.withTimeout(
        this.surface.fetchHubsForYou(24, null, { session }),
        6000,
        'newOnHubs'
      ).catch(() => null);
      let pool = (page?.items || []).filter((p) => this.isHubsShelfVideo(p));
      if (page?.session) this.hubsRailSession = page.session;
      if (!pool.length) {
        const catalog = await this.catalog.loadCatalog({
          forceRefresh: forceRotate,
          viewerCountry: this.homeCountry,
        });
        pool = catalog.filter((p) => this.isHubsShelfVideo(p));
      }
      // Preserve MIND hubs_for_you order (iOS) — demote recently shown only.
      const ranked = pool.slice();
      const seen = new Set<string>(prevIds);
      const out: CountryPost[] = [];
      for (const p of ranked) {
        if (!p?.id || seen.has(p.id)) continue;
        seen.add(p.id);
        out.push(p);
        if (out.length >= 8) break;
      }
      if (!out.length) {
        for (const p of ranked) {
          if (!p?.id || out.some((x) => x.id === p.id)) continue;
          out.push(p);
          if (out.length >= 8) break;
        }
      }
      if (!out.length) return;
      this.newOnHubs = out;
      this.writeRailExclude(
        'matterya.newOnHubs.shown.v1',
        out.map((p) => p.id)
      );
      this.paint();
    } catch {
      // strip is optional
    }
  }

  private readRailExclude(key: string): string[] {
    try {
      const raw = sessionStorage.getItem(key);
      if (!raw) return [];
      const parsed = JSON.parse(raw) as unknown;
      if (!Array.isArray(parsed)) return [];
      return parsed.map((x) => String(x)).filter(Boolean).slice(-64);
    } catch {
      return [];
    }
  }

  private writeRailExclude(key: string, ids: string[]): void {
    try {
      const prev = this.readRailExclude(key);
      const merged = [...ids, ...prev].filter(Boolean);
      const seen = new Set<string>();
      const out: string[] = [];
      for (const id of merged) {
        if (seen.has(id)) continue;
        seen.add(id);
        out.push(id);
        if (out.length >= 64) break;
      }
      sessionStorage.setItem(key, JSON.stringify(out));
    } catch {
      // ignore
    }
  }

  private shuffleInPlace<T>(arr: T[]): T[] {
    for (let i = arr.length - 1; i > 0; i -= 1) {
      const j = Math.floor(Math.random() * (i + 1));
      const tmp = arr[i];
      arr[i] = arr[j];
      arr[j] = tmp;
    }
    return arr;
  }

  /** Variety weave — iOS weaveWrittenAmongMedia (5 families); cap photos in first 12. */
  private weaveHomeMix(posts: CountryPost[]): CountryPost[] {
    if (posts.length <= 1) return posts;
    // One card per underlying clip before weave (iOS dedupeHomeFeedContent).
    const unique = dedupeHomeFeedContent(posts);
    const shortform: CountryPost[] = [];
    const tiktok: CountryPost[] = [];
    const hub: CountryPost[] = [];
    const image: CountryPost[] = [];
    const text: CountryPost[] = [];
    for (const p of unique) {
      switch (this.homeKind(p)) {
        case 'shortform':
          shortform.push(p);
          break;
        case 'tiktok':
          tiktok.push(p);
          break;
        case 'hub':
          hub.push(p);
          break;
        case 'image':
          image.push(p);
          break;
        default:
          text.push(p);
      }
    }
    const hasNonImage =
      shortform.length + tiktok.length + hub.length + text.length > 0;
    const queues: Record<string, CountryPost[]> = {
      shortform: shortform.slice(),
      tiktok: tiktok.slice(),
      hub: hub.slice(),
      image: image.slice(),
      text: text.slice(),
    };
    // iOS: [.shortform, .hub, .tiktok, .image, .shortform, .hub, .tiktok, .text]
    const rotation = hasNonImage
      ? (['shortform', 'hub', 'tiktok', 'image', 'shortform', 'hub', 'tiktok', 'text'] as const)
      : (['image', 'text'] as const);
    const out: CountryPost[] = [];
    let rot = 0;
    let imagesInHead = 0;
    let guard = 0;
    let prev = '';
    let prevKey = '';
    const take = (kind: string, avoidKey: string): CountryPost | null => {
      const q = queues[kind];
      if (!q?.length) return null;
      if (!avoidKey) return q.shift() || null;
      const idx = q.findIndex((p) => homeFeedContentKey(p) !== avoidKey);
      if (idx < 0) return null;
      return q.splice(idx, 1)[0] || null;
    };
    const canImage = (): boolean => {
      if (out.length < 12 && hasNonImage && imagesInHead >= 2) return false;
      if (prev === 'image' && hasNonImage) return false;
      return true;
    };
    while (out.length < unique.length && guard < unique.length * 12) {
      guard += 1;
      const prefer = rotation[rot % rotation.length];
      rot += 1;
      let picked: CountryPost | null = null;
      if (prefer !== prev && (prefer !== 'image' || canImage())) {
        picked = take(prefer, prevKey);
      }
      if (!picked) {
        for (const kind of ['shortform', 'hub', 'tiktok', 'text', 'image']) {
          if (kind === prev) continue;
          if (kind === 'image' && !canImage()) continue;
          picked = take(kind, prevKey);
          if (picked) break;
        }
      }
      if (!picked) {
        for (const kind of ['shortform', 'hub', 'tiktok', 'text', 'image']) {
          picked = take(kind, '');
          if (picked) break;
        }
      }
      if (!picked) break;
      const kind = this.homeKind(picked);
      if (kind === 'image' && out.length < 12) imagesInHead += 1;
      prev = kind;
      prevKey = homeFeedContentKey(picked);
      out.push(picked);
    }
    return out.length ? breakAdjacentSameMedia(out) : unique;
  }

  private async loadSecondary(
    _authorId: string | null,
    _countryCode: string | null,
    _followingIds: string[]
  ): Promise<void> {
    try {
      // MIND spine stays intact — never append country GraphQL into Home posts.
      // Sparks strip is owned by refreshSparksRail (/v1/sparks).
      if (this.sparksRail.length < 8) {
        await this.refreshSparksRail(true);
      }
      this.rebuildRailPeople();
      this.paint();
    } catch {
      // secondary is best-effort
    }
  }

  @HostListener('window:scroll')
  onWindowScroll(): void {
    this.maybeLoadMoreFromScroll();
  }

  private maybeLoadMoreFromScroll(): void {
    if (this.loading || this.loadingMore) return;
    // Endless via thin cursor OR Sparks pager (big pool).
    if (!this.feedCursor && this.homeSparksSurfaceCursor == null) {
      // Still allow one refill when the buffer is shallow (Sparks pager restarts inside).
      const unwatched = this.posts.filter(
        (p) => this.isVideo(p) && !this.viewedVideoIds.has(p.id)
      ).length;
      if (unwatched >= FeedPageComponent.MIN_HOME_BUFFER) return;
    }
    const doc = document.documentElement;
    const body = document.body;
    const scrollY = window.scrollY || doc.scrollTop || body.scrollTop || 0;
    const height = Math.max(doc.scrollHeight, body.scrollHeight);
    const view = window.innerHeight || doc.clientHeight;
    const remaining = height - (scrollY + view);
    // Prefer endless IO sentinel; scroll heuristic is a backstop only.
    if (remaining < 900) {
      void this.loadMore();
    }
  }

  private ensureEndlessObserver(): void {
    const el = this.endlessSentinel?.nativeElement;
    if (!el || typeof IntersectionObserver === 'undefined') return;
    if (!this.endlessObserver) {
      this.endlessObserver = new IntersectionObserver(
        (entries) => {
          for (const entry of entries) {
            if (entry.isIntersecting) {
              void this.loadMore();
              break;
            }
          }
        },
        { root: null, rootMargin: '700px 0px', threshold: 0 }
      );
    }
    this.endlessObserver.observe(el);
  }

  retryFeed(): void {
    this.hardRefreshRequested = true;
    void this.refresh();
  }

  async loadMore(): Promise<void> {
    if (this.loadingMore) return;
    this.loadingMore = true;
    this.paint();
    try {
      // In-feed IDs only — never send the viewed ledger (tiny recycle pool).
      const excludeIds = compactExcludeIds(this.posts.map((p) => p.id));
      const sparksFallback = this.feedSurface === 'sparks_fallback';
      const seen = new Set(this.posts.map((p) => p.id));
      const appended: CountryPost[] = [];

      if (this.feedCursor) {
        const page = await this.withTimeout(
          sparksFallback
            ? this.surface.fetchSparks(36, this.feedCursor, null, {
                excludeIds,
                session: this.sparksRailSession || undefined,
                idempotencyKey: newIdempotencyKey(),
              })
            : this.surface.fetchHomeFeed(36, this.feedCursor, {
                session: this.feedSession,
                excludeIds,
                idempotencyKey: newIdempotencyKey(),
              }),
          12000,
          'thinFeedMore'
        ).catch(() => null);
        // Timeout / network blip — keep cursor so the next scroll retries (never kill endless).
        if (!page) {
          return;
        }
        this.usingThinFeed = true;
        this.feedCursor = page.nextCursor;
        if (page.session) this.feedSession = page.session;
        if (page.modelVersion) this.feedModelVersion = page.modelVersion;
        if (page.candidateMix?.length) this.feedMixLabel = this.formatMix(page.candidateMix);

        const seenKeys = new Set(
          this.posts.map((p) => homeFeedContentKey(p)).filter(Boolean)
        );
        const deferredViewed: CountryPost[] = [];
        for (const post of page.items || []) {
          if (!post?.id || seen.has(post.id)) continue;
          const key = homeFeedContentKey(post);
          if (key && seenKeys.has(key)) continue;
          if (this.postsService.isMoment(post) || isAdultPost(post)) continue;
          // Prefer unwatched, but do not drop viewed videos when the page would
          // otherwise append nothing — that killed endless scroll.
          if (this.viewedVideoIds.has(post.id) && this.isVideo(post)) {
            deferredViewed.push(post);
            continue;
          }
          seen.add(post.id);
          if (key) seenKeys.add(key);
          appended.push(post);
        }
        if (appended.length < 4) {
          for (const post of deferredViewed) {
            if (!post?.id || seen.has(post.id)) continue;
            const key = homeFeedContentKey(post);
            if (key && seenKeys.has(key)) continue;
            seen.add(post.id);
            if (key) seenKeys.add(key);
            appended.push(post);
          }
        }
        if (!appended.length && page.nextCursor && this.loadMoreWalks < 8) {
          // Page was all dupes / filtered — walk next cursor (iOS expandFreshHead).
          this.loadMoreWalks += 1;
          this.loadingMore = false;
          this.paint();
          await this.loadMore();
          return;
        }
      }

      // iOS loadMore spark+hub mix — when thin is dry or short on Sparks, pull the big pool.
      const shortAhead = [...this.posts, ...appended].filter((p) => {
        const k = this.homeKind(p);
        return (k === 'shortform' || k === 'tiktok') && !this.viewedVideoIds.has(p.id);
      }).length;
      if (
        appended.length < 8 ||
        shortAhead < FeedPageComponent.MIN_HOME_SHORTFORM
      ) {
        const poolExtra = await this.mergeSparksHubsTopUp(
          [...this.posts, ...appended],
          {
            sparkLimit: 36,
            hubLimit: 12,
            maxSparkPages: 6,
            allowViewedFallback: appended.length === 0 && this.posts.length < 12,
          }
        );
        const baseIds = new Set([...this.posts, ...appended].map((p) => p.id));
        for (const post of poolExtra) {
          if (!post?.id || baseIds.has(post.id) || seen.has(post.id)) continue;
          seen.add(post.id);
          appended.push(post);
        }
        // Keep endless scroll alive via Sparks pager when thin cursor ends.
        if (!this.feedCursor && this.homeSparksSurfaceCursor) {
          this.feedCursor = this.homeSparksSurfaceCursor;
          this.feedSurface = this.feedSurface || 'sparks_fallback';
        }
      }

      if (!appended.length) {
        this.loadMoreWalks = 0;
        if (!this.feedCursor && !this.homeSparksSurfaceCursor) {
          // Restart Sparks pager once so a deep pool can continue.
          this.homeSparksSurfaceCursor = null;
        }
        return;
      }
      this.loadMoreWalks = 0;
      this.posts = [...this.posts, ...this.weaveHomeMix(appended)];
      this.rebuildRailPeople();
      this.observedIds.clear();
      this.focusObserver?.disconnect();
      this.focusObserver = null;
      void this.frame0.prefetch(appended.filter((p) => this.isVideo(p)).map((p) => p.id));
      this.persistHomeCache();
    } finally {
      this.loadingMore = false;
      this.paint();
      // If we still have a cursor and the viewport isn't full, keep filling.
      if ((this.feedCursor || this.homeSparksSurfaceCursor) && this.posts.length) {
        requestAnimationFrame(() => this.maybeLoadMoreFromScroll());
      }
    }
  }

  openCreate(): void {
    // Quote drafts still use the modal; otherwise expand the in-feed composer.
    try {
      const raw = sessionStorage.getItem('matterya.share.quote');
      if (raw) {
        window.dispatchEvent(new CustomEvent('matterya:open-post-composer'));
        return;
      }
    } catch {
      // ignore
    }
    this.expandComposer('post');
  }

  expandComposer(mode: 'post' | 'hub' = 'post'): void {
    this.composerMode = mode;
    this.composerExpanded = true;
    this.composerError = '';
    this.composerMediaError = '';
    this.paint();
    void this.ensureComposerProfile();
  }

  collapseComposer(): void {
    if (this.composerBusy) return;
    this.composerExpanded = false;
    this.composerBody = '';
    this.composerError = '';
    this.clearComposerMedia();
    this.paint();
  }

  private async ensureComposerProfile(): Promise<void> {
    try {
      if (!this.meId) {
        const user = await this.auth.getUser();
        this.meId = user?.id ?? null;
      }
      if (!this.meId) {
        this.composerError = 'Sign in to post.';
        this.paint();
        return;
      }
      if (this.composerCountryCode) return;
      const { meProfile } = await this.profiles.meProfile().catch(() => ({ meProfile: null as any }));
      this.composerCountryCode = String(meProfile?.country_code || this.homeCountry || '')
        .trim()
        .toUpperCase();
      this.composerCountryName = String(
        meProfile?.country_name || this.composerCountryCode || ''
      ).trim();
      this.composerCityName = meProfile?.city_name ? String(meProfile.city_name) : null;
      if (!this.composerCountryCode) {
        this.composerError = 'Finish profile setup (home country) before posting.';
      }
      this.paint();
    } catch (e: any) {
      this.composerError = e?.message || 'Could not load profile.';
      this.paint();
    }
  }

  onComposerMediaPicked(ev: Event): void {
    const input = ev.target as HTMLInputElement | null;
    const file = input?.files?.[0] || null;
    if (input) input.value = '';
    if (!file) return;
    const isImage = file.type.startsWith('image/');
    const isVideo = file.type.startsWith('video/');
    if (this.composerMode === 'hub') {
      if (!isVideo) {
        this.composerMediaError = 'Hubs uploads need a video file.';
        this.paint();
        return;
      }
    } else if (!isImage && !isVideo) {
      this.composerMediaError = 'Only images or videos are allowed.';
      this.paint();
      return;
    }
    const maxBytes = isVideo ? 40 * 1024 * 1024 : 12 * 1024 * 1024;
    if (file.size > maxBytes) {
      this.composerMediaError = `File too large. Max ${isVideo ? '40MB' : '12MB'}.`;
      this.paint();
      return;
    }
    this.clearComposerMedia();
    this.composerMediaFile = file;
    this.composerMediaType = isVideo ? 'video' : 'image';
    this.composerMediaPreview = URL.createObjectURL(file);
    this.composerMediaError = '';
    this.paint();
  }

  clearComposerMedia(): void {
    if (this.composerMediaPreview) {
      try {
        URL.revokeObjectURL(this.composerMediaPreview);
      } catch {
        // ignore
      }
    }
    this.composerMediaFile = null;
    this.composerMediaPreview = '';
    this.composerMediaType = null;
    this.composerMediaError = '';
  }

  async submitComposer(): Promise<void> {
    if (!this.canSubmitComposer || this.composerBusy || !this.meId) return;
    await this.ensureComposerProfile();
    const body = this.composerBody.trim();
    if (this.composerMode === 'hub') {
      if (!this.composerMediaFile || this.composerMediaType !== 'video') {
        this.composerError = 'Choose a video to publish on Hubs.';
        this.paint();
        return;
      }
    } else if (!body && !this.composerMediaFile) {
      this.composerError = 'Add text or media before posting.';
      this.paint();
      return;
    }
    if (!this.composerCountryCode || !this.composerCountryName) {
      this.composerError = 'Home country missing. Finish profile setup.';
      this.paint();
      return;
    }

    this.composerBusy = true;
    this.composerError = '';
    this.paint();
    try {
      let mediaType: string | null = null;
      let mediaUrl: string | null = null;
      if (this.composerMediaFile) {
        const upload = await this.media.uploadPostMedia(this.composerMediaFile);
        mediaUrl = upload.publicUrl;
        mediaType =
          this.composerMediaType ||
          (this.composerMediaFile.type.startsWith('video/') ? 'video' : 'image');
      }
      const isHub = this.composerMode === 'hub';
      const created = await this.postsService.createPost({
        authorId: this.meId,
        title: isHub ? body.slice(0, 120) || null : null,
        body: body || (mediaType === 'video' ? 'Video' : 'Photo'),
        countryCode: this.composerCountryCode,
        countryName: this.composerCountryName,
        cityName: this.composerCityName,
        mediaType: isHub ? 'video' : mediaType,
        mediaUrl,
        sharedPostId: null,
        externalRefType: isHub ? 'hub' : null,
        externalRefId: isHub ? 'uploads' : null,
      });
      this.collapseComposer();
      if (isHub) {
        void this.router.navigate(['/hubs', 'watch', created.id], {
          state: { post: created, seedPost: created },
        });
      } else {
        // Soft-insert onto Home without a full reshape.
        this.posts = [created, ...this.posts.filter((p) => p.id !== created.id)];
        this.persistHomeCache();
        this.paint();
        void this.router.navigate(['/post', created.id], {
          state: { post: created, seedPost: created },
        });
      }
    } catch (e: any) {
      this.composerError =
        e?.message || (this.composerMode === 'hub' ? 'Could not publish.' : 'Could not post.');
    } finally {
      this.composerBusy = false;
      this.paint();
    }
  }

  private formatMix(
    mix: Array<{ lane: string; count: number }> | null | undefined
  ): string | null {
    if (!mix?.length) return null;
    const top = mix
      .slice()
      .sort((a, b) => (b.count || 0) - (a.count || 0))
      .slice(0, 3)
      .map((row) => row.lane.replace(/^home_/, '').replace(/_/g, ' '))
      .filter(Boolean);
    return top.length ? top.join(' · ') : null;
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
}
