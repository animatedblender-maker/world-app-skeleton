import { CommonModule } from '@angular/common';
import {
  ChangeDetectorRef,
  Component,
  ElementRef,
  EventEmitter,
  HostListener,
  Input,
  OnChanges,
  OnDestroy,
  OnInit,
  Output,
  SimpleChanges,
  ViewChild,
} from '@angular/core';
import { DomSanitizer, type SafeHtml } from '@angular/platform-browser';
import { Router } from '@angular/router';

import type { CountryPost } from '../core/models/post.model';
import { AuthService } from '../core/services/auth.service';
import { Frame0PosterService } from '../core/services/frame0-poster.service';
import { PostDetailWarmService } from '../core/services/post-detail-warm.service';
import { PostsService } from '../core/services/posts.service';
import {
  postLooksLikeVideo,
  resolveAvatarUrl,
  resolveMediaUrl,
} from '../core/utils/media-url.util';
import {
  bunnyPlayUrl,
  extractMediaObjectKey,
  looksLikeBunnyCDNUrl,
} from '../core/utils/bunny-media.util';
import {
  displayText,
  formatInlineBold,
  isAdultPost,
} from '../core/utils/content-sanitize';
import { HubsCatalogService } from '../hubs/hubs-catalog.service';
import { HubsPlaybackService } from '../hubs/hubs-playback.service';
import { PostCommentsComponent } from './post-comments.component';
import { VideoPlayerComponent } from './video-player.component';

/**
 * Ports iOS FacebookPostCard layout for home / country feeds:
 * journal header → media → body → heart/comment/share/save → meta → inline comments.
 */
@Component({
  selector: 'app-matterya-post-card',
  standalone: true,
  imports: [CommonModule, VideoPlayerComponent, PostCommentsComponent],
  template: `
    <article class="card" [class.edge]="edgeToEdge">
      <!-- Journal header (iOS showsAuthorHeader: false on home feed) -->
      <div class="journal-head">
        <button type="button" class="author-hit" (click)="openAuthor()">
          <div class="avatar">
            <img *ngIf="avatar" [src]="avatar" alt="" />
            <span *ngIf="!avatar">{{ initials }}</span>
          </div>
          <div class="author-meta">
            <div class="name">{{ authorName }}</div>
            <div class="loc" *ngIf="locationLine">{{ locationLine }}</div>
          </div>
        </button>
        <div class="head-right">
          <div class="time">{{ relativeTime }}</div>
          <div class="overflow-wrap">
            <button
              type="button"
              class="icon-ghost"
              aria-label="More"
              [attr.aria-expanded]="overflowOpen"
              (click)="toggleOverflow($event)"
            >
              ⋯
            </button>
            <div class="overflow-menu" *ngIf="overflowOpen" (click)="$event.stopPropagation()" role="menu">
              <button type="button" role="menuitem" class="overflow-item" (click)="share(); closeOverflow()">
                Share
              </button>
              <button type="button" role="menuitem" class="overflow-item" (click)="copyLink()">
                Copy link
              </button>
              <button type="button" role="menuitem" class="overflow-item" (click)="openPost(); closeOverflow()">
                Open
              </button>
              <button
                type="button"
                role="menuitem"
                class="overflow-item danger"
                *ngIf="!isOwnPost"
                (click)="reportPost()"
              >
                Report
              </button>
            </div>
          </div>
        </div>
      </div>

      <div class="headline-row" *ngIf="showAdultBadge" (click)="openPost()">
        <span class="adult-badge" aria-label="18 plus content">18+</span>
      </div>

      <!-- Media — Facebook feed dimensions (FacebookMediaLayout) -->
      <div
        class="media"
        *ngIf="hasMedia"
        [class.video]="isVideo && !isReel"
        [class.reel]="isReel"
        [class.photo]="!isVideo"
        [style.height.px]="!isVideo && photoFrameH ? photoFrameH : null"
      >
        <ng-container *ngIf="isVideo; else imageTpl">
          <!-- iOS HubsOriginBadge: MatteryaHubsLogoView (TV + app icon) + “Hubs” -->
          <button type="button" class="hubs-chip" *ngIf="isLongFormHub" (click)="openHubs($event)" aria-label="Matterya Hubs">
            <span class="hubs-mark" aria-hidden="true">
              <svg class="hubs-tv" viewBox="0 0 24 24" width="16" height="16">
                <!-- antennas -->
                <path d="M7.5 3.2 L8.8 5.6" fill="none" stroke="rgba(255,255,255,0.95)" stroke-width="1.4" stroke-linecap="round"/>
                <path d="M16.5 3.1 L15.2 5.6" fill="none" stroke="rgba(255,255,255,0.95)" stroke-width="1.4" stroke-linecap="round"/>
                <!-- screen bezel -->
                <rect x="3.2" y="4.6" width="17.6" height="12.2" rx="2.4" fill="rgba(254,253,251,0.96)" stroke="rgba(255,255,255,0.95)" stroke-width="1.35"/>
                <!-- stand neck -->
                <path d="M11.2 16.8 L10.6 20.2 L13.4 20.2 L12.8 16.8 Z" fill="rgba(255,255,255,0.92)"/>
                <!-- base -->
                <path d="M6.5 21.1 Q12 22.4 17.5 21.2" fill="none" stroke="rgba(255,255,255,0.95)" stroke-width="1.5" stroke-linecap="round"/>
              </svg>
              <img
                class="hubs-icon"
                src="assets/matterya-app-icon.png"
                alt=""
                width="9"
                height="9"
                decoding="async"
                (error)="onHubsIconError($event)"
              />
            </span>
            <span class="hubs-label">Hubs</span>
          </button>

          <!-- iOS playGate: only the Feed focus winner mounts AV and autoplays with sound.
               Far cards stay poster + play; browser may mute until gesture, then unmute UI. -->
          <app-video-player
            *ngIf="playGate && mediaSrc; else posterFloor"
            class="feed-media-player"
            [class.reel-player]="isReel"
            [src]="mediaSrc"
            [poster]="poster"
            [adPlacement]="null"
            [adCountryCode]="post.country_code || null"
            [adPostId]="post.id"
            [showsControls]="isLongFormHub"
            [tapToRevealControls]="isLongFormHub"
            [allowsFullscreen]="isLongFormHub"
            [showMute]="true"
            [preload]="'auto'"
            [autoplayWhenVisible]="true"
            [blockDownload]="true"
            [centerOverlayMode]="isReel ? 'on-click' : 'always'"
            [tapBehavior]="isReel ? 'emit' : 'toggle'"
            (videoTap)="onVideoTap()"
            (viewed)="onClipViewed()"
          ></app-video-player>
          <ng-template #posterFloor>
            <button type="button" class="poster-floor" (click)="onPosterTap()" aria-label="Play">
              <img
                *ngIf="poster"
                class="poster-img"
                [src]="poster"
                alt=""
                loading="lazy"
                decoding="async"
                (error)="onPosterImgError($event)"
              />
              <span class="poster-play" aria-hidden="true">
                <svg viewBox="0 0 24 24" width="28" height="28" fill="currentColor">
                  <path d="M8.2 5.6v12.8l10.2-6.4L8.2 5.6z" />
                </svg>
              </span>
            </button>
          </ng-template>
        </ng-container>
        <ng-template #imageTpl>
          <img
            *ngIf="mediaSrc"
            class="photo-img"
            [src]="mediaSrc"
            alt=""
            loading="lazy"
            decoding="async"
            (load)="onPhotoLoad($event)"
            (click)="openPhotoLightbox(); $event.stopPropagation()"
          />
        </ng-template>
      </div>

      <!-- One caption: body when present; headline only when body empty (never both). -->
      <p
        class="body"
        *ngIf="feedCaptionHtml"
        [class.expanded]="captionExpanded"
        (click)="onCaptionClick($event)"
        [innerHTML]="feedCaptionHtml"
      ></p>
      <button
        type="button"
        class="caption-more"
        *ngIf="feedCaptionHtml && !captionExpanded && captionLikelyClamped"
        (click)="captionExpanded = true; $event.stopPropagation()"
      >
        more
      </button>

      <!-- Actions — iOS FacebookPostCard: heart / bubble.right / arrowshape.turn.up.right / bookmark -->
      <div class="actions">
        <button type="button" class="act" (click)="toggleLike()" [class.on]="post.liked_by_me" aria-label="Like">
          <svg *ngIf="!post.liked_by_me" class="ico" viewBox="0 0 24 24" aria-hidden="true">
            <path
              fill="none"
              stroke="currentColor"
              stroke-width="1.75"
              stroke-linejoin="round"
              d="M12.001 20.727s-7.35-4.48-7.35-9.2a4.12 4.12 0 0 1 7.35-2.55 4.12 4.12 0 0 1 7.35 2.55c0 4.72-7.35 9.2-7.35 9.2z"
            />
          </svg>
          <svg *ngIf="post.liked_by_me" class="ico" viewBox="0 0 24 24" aria-hidden="true">
            <path
              fill="currentColor"
              d="M12.001 20.727s-7.35-4.48-7.35-9.2a4.12 4.12 0 0 1 7.35-2.55 4.12 4.12 0 0 1 7.35 2.55c0 4.72-7.35 9.2-7.35 9.2z"
            />
          </svg>
        </button>
        <button
          type="button"
          class="act"
          [class.muted]="!commentsExpanded"
          [class.on-ink]="commentsExpanded"
          (click)="toggleComments()"
          aria-label="Comment"
        >
          <svg *ngIf="!commentsExpanded" class="ico" viewBox="0 0 24 24" aria-hidden="true">
            <path
              fill="none"
              stroke="currentColor"
              stroke-width="1.75"
              stroke-linejoin="round"
              d="M4.75 17.25V8.6A3.1 3.1 0 0 1 7.85 5.5h8.3A3.1 3.1 0 0 1 19.25 8.6v5.55a3.1 3.1 0 0 1-3.1 3.1H10.1L4.75 19.8v-2.55z"
            />
          </svg>
          <svg *ngIf="commentsExpanded" class="ico" viewBox="0 0 24 24" aria-hidden="true">
            <path
              fill="currentColor"
              d="M4.75 17.25V8.6A3.1 3.1 0 0 1 7.85 5.5h8.3A3.1 3.1 0 0 1 19.25 8.6v5.55a3.1 3.1 0 0 1-3.1 3.1H10.1L4.75 19.8v-2.55z"
            />
          </svg>
        </button>
        <button type="button" class="act" (click)="share()" aria-label="Share">
          <svg class="ico ico-share" viewBox="0 0 24 24" aria-hidden="true">
            <path
              fill="none"
              stroke="currentColor"
              stroke-width="1.9"
              stroke-linecap="round"
              stroke-linejoin="round"
              d="M9.5 7.25V4.5L18.5 12l-9 7.5v-2.85c-5.1 0-7.65 1.35-9.15 4.1 0-5.4 2.55-9.35 9.15-9.9z"
            />
          </svg>
        </button>
        <button type="button" class="act" (click)="toggleSave()" [class.on-ink]="saved" [class.muted]="!saved" aria-label="Save">
          <svg *ngIf="!saved" class="ico" viewBox="0 0 24 24" aria-hidden="true">
            <path
              fill="none"
              stroke="currentColor"
              stroke-width="1.75"
              stroke-linejoin="round"
              d="M7.25 4.25h9.5A1.75 1.75 0 0 1 18.5 6v13.25L12 15.75 5.5 19.25V6A1.75 1.75 0 0 1 7.25 4.25z"
            />
          </svg>
          <svg *ngIf="saved" class="ico" viewBox="0 0 24 24" aria-hidden="true">
            <path
              fill="currentColor"
              d="M7.25 4.25h9.5A1.75 1.75 0 0 1 18.5 6v13.25L12 15.75 5.5 19.25V6A1.75 1.75 0 0 1 7.25 4.25z"
            />
          </svg>
        </button>
        <span class="actions-spacer"></span>
      </div>

      <div class="meta">
        <div class="likes" *ngIf="(post.like_count || 0) > 0">
          {{ post.like_count }} {{ post.like_count === 1 ? 'like' : 'likes' }}
        </div>
        <button
          type="button"
          class="view-comments"
          *ngIf="(post.comment_count || 0) > 0 && !commentsExpanded"
          (click)="toggleComments()"
        >
          View {{ post.comment_count }} {{ post.comment_count === 1 ? 'comment' : 'comments' }}
        </button>
      </div>

      <!-- Inline comments — same page as feed (iOS expandsCommentsInline) -->
      <div class="inline-comments" *ngIf="commentsExpanded">
        <div class="inline-comments-rule"></div>
        <app-post-comments
          [postId]="post.id"
          [post]="post"
          [totalCommentCount]="post.comment_count || 0"
          [initialVisible]="8"
          (commentCountChange)="onCommentCount($event)"
        ></app-post-comments>
      </div>
    </article>

    <!-- iOS MatteryaPhotoLightbox — outside .card; teleported to document.body for full viewport. -->
    <div
      #photoLightbox
      class="photo-lightbox"
      *ngIf="lightboxUrl"
      (click)="closePhotoLightbox()"
      role="dialog"
      aria-modal="true"
      aria-label="Photo"
    >
      <button
        type="button"
        class="photo-lightbox-close"
        (click)="closePhotoLightbox(); $event.stopPropagation()"
        aria-label="Close"
      >
        ×
      </button>
      <img
        [src]="lightboxUrl"
        alt=""
        (click)="$event.stopPropagation()"
      />
    </div>
  `,
  styles: [
    `
      :host {
        display: block;
      }
      .card {
        background: var(--m-canvas, #f8f6f2);
        border-bottom: 0.5px solid var(--m-divider, #e2ded8);
        padding-bottom: 8px;
        color: var(--m-ink, #2c2825);
      }
      .card:not(.edge) {
        background: var(--m-surface, #fefdfb);
        border: 1px solid var(--m-border, #ddd8d1);
        border-radius: var(--m-card-radius, 12px);
        /* Full width of feed column; vertical gap from --m-feed-card-gap on desktop */
        margin: 0 0 10px;
        /* Media clips itself — keep card overflow visible so lightbox is not trapped. */
        overflow: visible;
        box-shadow: 0 6px 20px rgba(44, 40, 37, 0.07);
      }
      @media (min-width: 900px) {
        .card:not(.edge) {
          margin-bottom: 0; /* parent .feed-body gap uses --m-feed-card-gap */
          border-radius: 16px;
          box-shadow:
            0 1px 2px rgba(44, 40, 37, 0.04),
            0 14px 36px rgba(44, 40, 37, 0.08);
        }
      }
      .journal-head {
        display: flex;
        align-items: flex-start;
        gap: 12px;
        padding: 12px var(--m-feed-text-inset, 16px) 10px;
      }
      .author-hit {
        display: flex;
        align-items: center;
        gap: 10px;
        flex: 1;
        min-width: 0;
        border: 0;
        background: transparent;
        padding: 0;
        text-align: left;
        color: inherit;
        cursor: pointer;
        min-height: var(--m-control-h, 44px);
      }
      .avatar {
        width: var(--m-avatar-sm, 40px);
        height: var(--m-avatar-sm, 40px);
        border-radius: 50%;
        overflow: hidden;
        background: var(--m-canvas-deep, #edeae5);
        display: grid;
        place-items: center;
        font-size: var(--m-text-xs, 11px);
        font-weight: 700;
        flex-shrink: 0;
        box-shadow: inset 0 0 0 1px rgba(44, 40, 37, 0.1);
      }
      .avatar img {
        width: 100%;
        height: 100%;
        object-fit: cover;
      }
      .name {
        font-size: var(--m-text-base, 15px);
        font-weight: 650;
        line-height: 1.2;
      }
      .loc,
      .time {
        font-size: var(--m-text-xs, 11px);
        color: var(--m-ink-muted, #948b82);
        margin-top: 2px;
      }
      .head-right {
        display: flex;
        flex-direction: column;
        align-items: flex-end;
        gap: 6px;
      }
      .icon-ghost {
        border: 0;
        background: transparent;
        color: var(--m-ink-muted, #948b82);
        font-size: 18px;
        line-height: 1;
        cursor: pointer;
        padding: 0;
        width: var(--m-icon-btn, 44px);
        height: var(--m-icon-btn, 44px);
        display: grid;
        place-items: center;
      }
      .overflow-wrap {
        position: relative;
      }
      .overflow-menu {
        position: absolute;
        top: calc(100% + 4px);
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
      .headline-row {
        display: flex;
        align-items: flex-start;
        gap: 8px;
        margin: 0 var(--m-feed-text-inset, 16px) 10px;
        cursor: pointer;
      }
      .headline {
        font-family: 'Iowan Old Style', Palatino, Georgia, serif;
        font-size: var(--m-text-lg, 18px);
        font-weight: 500;
        line-height: 1.3;
        margin: 0;
        flex: 1;
        min-width: 0;
      }
      .adult-badge {
        flex-shrink: 0;
        font-size: 10px;
        font-weight: 700;
        letter-spacing: 0.02em;
        color: #faf7f2;
        background: rgba(28, 25, 23, 0.85);
        padding: 2px 6px;
        border-radius: 999px;
        line-height: 1.2;
        margin-top: 2px;
      }
      /*
       * Facebook news-feed media (FacebookMediaLayout / FB feed):
       *  - column width ~680–900px (parent --m-feed-col-px)
       *  - photo: full card width; height = natural within max 4:5 and 520px
       *  - never crop (object-fit: contain)
       *  - landscape ~1.91:1; square 1:1; portrait max 4:5
       *  - in-feed video: 16:9 of card width
       *  - reel/spark: FULL width + iOS sparkFeedCardHeight (near 9:16 immersion,
       *    floor ~52dvh/520, ceil ~70dvh/680) — never a skinny centered phone frame
       */
      .media {
        position: relative;
        width: 100%;
        background: #0c0a09;
        overflow: hidden;
        container-type: inline-size;
        container-name: feed-media;
      }
      .media.photo {
        width: 100% !important;
        max-width: 100% !important;
        /* Default before load: FB portrait max (4:5) capped at 520 */
        height: min(520px, 125cqw);
        max-height: 520px !important;
        min-height: 0;
        display: flex !important;
        align-items: center;
        justify-content: center;
        aspect-ratio: unset !important;
        overflow: hidden !important;
        background: #000;
      }
      .media.photo .photo-img,
      .media.photo img {
        position: static !important;
        display: block !important;
        width: auto !important;
        height: auto !important;
        max-width: 100% !important;
        max-height: 100% !important;
        margin: 0 auto !important;
        padding: 0 !important;
        border: 0 !important;
        object-fit: contain !important;
        object-position: center center !important;
        cursor: pointer;
      }
      /* iOS hubFeedVideoHeight — LongForm / Hubs in-feed = 16:9 of post width */
      .media.video {
        width: 100%;
        aspect-ratio: 16 / 9;
        height: auto;
        max-height: min(520px, 68vh);
      }
      /* iOS sparkFeedCardHeight — ShortForm / TikTok Sparks = full-width tall stage */
      .media.reel {
        width: 100%;
        margin-left: 0;
        margin-right: 0;
        aspect-ratio: 9 / 16;
        height: auto;
        max-height: min(70dvh, 680px);
        min-height: min(52dvh, 420px);
      }
      .poster-floor {
        position: absolute;
        inset: 0;
        border: 0;
        padding: 0;
        margin: 0;
        background: #0c0a09;
        cursor: pointer;
        display: block;
        width: 100%;
        height: 100%;
      }
      .poster-img {
        width: 100%;
        height: 100%;
        object-fit: cover;
        display: block;
      }
      .media.video .poster-img {
        object-fit: contain;
        background: #000;
      }
      .poster-play {
        position: absolute;
        left: 50%;
        top: 50%;
        transform: translate(-50%, -50%);
        width: 64px;
        height: 64px;
        border-radius: 50%;
        background: rgba(20, 18, 16, 0.42);
        color: #fff;
        display: grid;
        place-items: center;
        backdrop-filter: blur(6px);
        -webkit-backdrop-filter: blur(6px);
        box-shadow: 0 10px 28px rgba(0, 0, 0, 0.35);
        pointer-events: none;
      }
      .media.video app-video-player,
      .media.reel app-video-player,
      .media.video .feed-media-player,
      .media.reel .feed-media-player {
        display: block;
        position: absolute;
        inset: 0;
        width: 100%;
        height: 100%;
      }
      :host ::ng-deep .media.video .video-shell,
      :host ::ng-deep .media.reel .video-shell {
        width: 100% !important;
        height: 100% !important;
        max-height: none !important;
      }
      /* iOS SparksStageLayout: fill portrait without letterbox; landscape contain (no hard crop). */
      :host ::ng-deep .media.video video {
        width: 100% !important;
        height: 100% !important;
        max-height: none !important;
        object-fit: contain !important;
        object-position: center center !important;
        background: #000 !important;
      }
      /* Tall 9:16 stage + contain — matches iOS spark card height without hard crop. */
      :host ::ng-deep .media.reel video {
        width: 100% !important;
        height: 100% !important;
        max-height: none !important;
        object-fit: contain !important;
        object-position: center center !important;
        background: #000 !important;
      }
      /* iOS HubsOriginBadge — accent capsule + MatteryaHubsLogoView mark */
      .hubs-chip {
        position: absolute;
        top: 10px;
        left: 10px;
        z-index: 4;
        display: inline-flex;
        align-items: center;
        gap: 6px;
        padding: 6px 10px 6px 8px;
        border-radius: 999px;
        background: rgba(44, 40, 37, 0.92);
        border: 0.5px solid rgba(255, 255, 255, 0.28);
        box-shadow: 0 2px 8px rgba(0, 0, 0, 0.35);
        font-size: 11px;
        font-weight: 700;
        letter-spacing: 0.35px;
        color: #fff;
        cursor: pointer;
        line-height: 1;
        font-family: inherit;
      }
      .hubs-chip:hover {
        filter: brightness(1.06);
      }
      .hubs-mark {
        position: relative;
        width: 16px;
        height: 16px;
        flex-shrink: 0;
        display: block;
      }
      .hubs-tv {
        display: block;
        width: 16px;
        height: 16px;
      }
      /* MatteryaAppIcon inset on the TV screen (iOS MatteryaAppIconView) */
      .hubs-icon {
        position: absolute;
        left: 50%;
        top: 42%;
        width: 7px;
        height: 7px;
        transform: translate(-50%, -50%);
        border-radius: 1.5px;
        object-fit: cover;
        box-shadow: 0 0 0 0.4px rgba(44, 40, 37, 0.25);
        pointer-events: none;
      }
      .hubs-label {
        color: #fff;
        font-size: 11px;
        font-weight: 700;
        letter-spacing: 0.35px;
      }
      .body {
        margin: 10px var(--m-feed-text-inset, 16px) 4px;
        font-size: var(--m-text-base, 17px);
        line-height: 1.55;
        letter-spacing: 0.01em;
        color: var(--m-ink, #2c2825);
        white-space: pre-wrap;
        display: -webkit-box;
        -webkit-line-clamp: 5;
        -webkit-box-orient: vertical;
        overflow: hidden;
        cursor: pointer;
      }
      .body.expanded {
        display: block;
        -webkit-line-clamp: unset;
        overflow: visible;
      }
      .caption-more {
        display: block;
        margin: 0 var(--m-feed-text-inset, 16px) 4px;
        padding: 0;
        border: 0;
        background: transparent;
        color: var(--m-ink-muted, #948b82);
        font-size: var(--m-text-sm, 14px);
        font-weight: 650;
        cursor: pointer;
        text-align: left;
      }
      .body strong {
        font-weight: 700;
        color: inherit;
      }
      .body strong.md-h {
        display: inline;
        font-size: 1.2em;
        font-weight: 700;
        color: inherit;
      }
      .body em {
        font-style: italic;
        color: inherit;
      }
      .actions {
        display: flex;
        align-items: center;
        gap: 8px;
        padding: 4px var(--m-feed-text-inset, 16px);
        min-height: var(--m-control-h, 44px);
      }
      .actions-spacer {
        flex: 1;
      }
      .act {
        border: 0;
        background: transparent;
        color: var(--m-ink, #2c2825);
        padding: 0;
        cursor: pointer;
        display: grid;
        place-items: center;
        line-height: 0;
        width: var(--m-icon-btn, 44px);
        height: var(--m-icon-btn, 44px);
        flex-shrink: 0;
      }
      .act.muted {
        color: var(--m-ink-muted, #948b82);
      }
      /* Theme.like / danger for liked heart */
      .act.on {
        color: var(--m-danger, #ea000b);
      }
      /* Saved bookmark uses ink (iOS), not red */
      .act.on-ink {
        color: var(--m-ink, #2c2825);
      }
      .act .ico,
      .act svg {
        display: block;
        width: 22px;
        height: 22px;
      }
      .act .ico-share {
        width: 21px;
        height: 21px;
      }
      .meta {
        padding: 0 var(--m-feed-text-inset, 16px) 12px;
      }
      .likes {
        font-size: var(--m-text-base, 15px);
        font-weight: 650;
        margin-bottom: 4px;
        color: var(--m-ink, #2c2825);
      }
      .view-comments {
        border: 0;
        background: transparent;
        padding: 0;
        min-height: var(--m-control-h, 44px);
        font-size: var(--m-text-sm, 13px);
        color: var(--m-ink-muted, #948b82);
        cursor: pointer;
      }
      .inline-comments {
        padding: 0 var(--m-feed-text-inset, 16px) 14px;
      }
      .inline-comments-rule {
        height: 0.5px;
        background: var(--m-divider, #e2ded8);
        margin: 4px 0 12px;
      }
      .photo-lightbox {
        position: fixed;
        inset: 0;
        z-index: 12000;
        display: grid;
        place-items: center;
        padding:
          max(16px, env(safe-area-inset-top, 0px))
          max(16px, env(safe-area-inset-right, 0px))
          max(16px, env(safe-area-inset-bottom, 0px))
          max(16px, env(safe-area-inset-left, 0px));
        background: rgba(12, 10, 9, 0.92);
        cursor: zoom-out;
        /* Survives teleport to document.body (emulated attrs stay on the node). */
        width: 100vw;
        height: 100dvh;
        height: 100svh;
        box-sizing: border-box;
      }
      .photo-lightbox img {
        max-width: min(
          96vw,
          calc(100vw - 32px - env(safe-area-inset-left, 0px) - env(safe-area-inset-right, 0px)),
          1200px
        );
        max-height: calc(
          100dvh - 32px - env(safe-area-inset-top, 0px) - env(safe-area-inset-bottom, 0px)
        );
        max-height: calc(
          100svh - 32px - env(safe-area-inset-top, 0px) - env(safe-area-inset-bottom, 0px)
        );
        width: auto;
        height: auto;
        object-fit: contain;
        border-radius: 8px;
        cursor: default;
      }
      .photo-lightbox-close {
        position: absolute;
        top: max(12px, env(safe-area-inset-top));
        right: max(12px, env(safe-area-inset-right));
        width: 40px;
        height: 40px;
        border: 0;
        border-radius: 999px;
        background: rgba(255, 255, 255, 0.12);
        color: #fff;
        font-size: 28px;
        line-height: 1;
        cursor: pointer;
        z-index: 1;
      }
    `,
  ],
})
export class MatteryaPostCardComponent implements OnInit, OnChanges, OnDestroy {
  @Input({ required: true }) post!: CountryPost;
  /** Viewer id from parent — avoids N× auth.getUser() on every card mount. */
  @Input() viewerId: string | null = null;
  @Input() edgeToEdge = true;
  /**
   * iOS playGate — mount AV only for the single feed focus winner.
   * When false, render Frame0/poster floor + play affordance.
   * Feed binds this; profile/detail pages leave the default true.
   */
  @Input() playGate = true;
  @Output() liked = new EventEmitter<CountryPost>();
  @Output() changed = new EventEmitter<CountryPost>();
  @Output() requestPlay = new EventEmitter<CountryPost>();
  /** Parent (Feed) owns Sparks navigation — return scroll + continueAt handoff. */
  @Output() openSpark = new EventEmitter<CountryPost>();
  /** iOS noteClipWatched — meaningful watch (≥0.5s) for FILO queue. */
  @Output() clipViewed = new EventEmitter<CountryPost>();

  @ViewChild('photoLightbox') photoLightboxRef?: ElementRef<HTMLElement>;

  saved = false;
  /** iOS expandsCommentsInline — stay on the feed card */
  commentsExpanded = false;
  /** Expand clamped caption in-card (IG/X “more”). */
  captionExpanded = false;
  /** iOS MatteryaPhotoLightbox */
  lightboxUrl: string | null = null;
  private lightboxHost: HTMLElement | null = null;
  /** Feed / profile ⋯ menu (Report stays behind overflow). */
  overflowOpen = false;
  private meId: string | null = null;
  /**
   * Facebook photo frame height (px).
   * natural height at full card width, capped to min(520, width×5/4) — portrait max 4:5.
   * Null until image loads (CSS fallback uses 4:5 max).
   */
  photoFrameH: number | null = null;
  /** Resolved Frame0 URL when thumb_url is missing (R2 Sparks). */
  private frame0Poster: string | null = null;

  /** FacebookMediaLayout.maxFeedMediaHeight */
  private readonly maxFeedMediaHeight = 520;
  /** FacebookMediaLayout.photoPortraitAspect = 4/5 → max H = W × 5/4 */
  private readonly photoPortraitMaxRatio = 5 / 4;
  constructor(
    private posts: PostsService,
    private catalog: HubsCatalogService,
    private hubsPlayback: HubsPlaybackService,
    private frame0: Frame0PosterService,
    private cdr: ChangeDetectorRef,
    private router: Router,
    private sanitizer: DomSanitizer,
    private auth: AuthService,
    private postWarm: PostDetailWarmService
  ) {}

  ngOnInit(): void {
    if (this.viewerId) {
      this.meId = this.viewerId;
      return;
    }
    // Fallback only when parent did not pass viewerId (non-Feed surfaces).
    void this.auth.getUser().then((u) => {
      if (this.viewerId) return;
      this.meId = u?.id ?? null;
      try {
        this.cdr.detectChanges();
      } catch {
        // destroyed
      }
    });
  }

  ngOnChanges(changes: SimpleChanges): void {
    if (changes['viewerId'] && this.viewerId) {
      this.meId = this.viewerId;
    }
    if (changes['post'] && this.post) {
      this.saved = this.catalog.isSaved(this.post.id);
      this.photoFrameH = null;
      this.commentsExpanded = false;
      this.captionExpanded = false;
      this.overflowOpen = false;
      this.frame0Poster = this.frame0.url(this.post.id);
      // Bunny Frame0 paths 404 until synced — skip /v1/poster storms on R2 packs.
      // Prefer YouTube hqdefault from ShortForm/LongForm pack path; else Theme void
      // until focus playGate paints the first film frame.
      if (
        this.isVideo &&
        !this.posterFromThumb() &&
        !this.hasMatteryaPackKey() &&
        !this.isDeadBunnyFrame0(this.frame0Poster)
      ) {
        void this.resolveFrame0();
      }
    }
  }

  @HostListener('document:click')
  onDocClick(): void {
    if (!this.overflowOpen) return;
    this.overflowOpen = false;
  }

  @HostListener('document:keydown.escape', ['$event'])
  onEscape(event: Event): void {
    if (this.lightboxUrl) {
      event.preventDefault();
      this.closePhotoLightbox();
      return;
    }
    if (this.overflowOpen) {
      event.preventDefault();
      this.overflowOpen = false;
    }
  }

  get isOwnPost(): boolean {
    if (!this.meId || !this.post) return false;
    return this.post.author_id === this.meId || this.post.author?.user_id === this.meId;
  }

  toggleOverflow(event: Event): void {
    event.stopPropagation();
    this.overflowOpen = !this.overflowOpen;
  }

  closeOverflow(): void {
    this.overflowOpen = false;
  }

  async copyLink(): Promise<void> {
    this.closeOverflow();
    const url = `${window.location.origin}/post/${this.post.id}`;
    try {
      await navigator.clipboard.writeText(url);
    } catch {
      // ignore
    }
  }

  async reportPost(): Promise<void> {
    this.closeOverflow();
    if (!this.post?.id || this.isOwnPost) return;
    const reason = window.prompt('Report this post', 'spam')?.trim();
    if (!reason) return;
    try {
      await this.posts.reportPost(this.post.id, reason);
    } catch {
      // keep silent — report is best-effort from the card
    }
  }

  /**
   * Size photo like Facebook feed:
   * - width = full card
   * - height follows image aspect ratio
   * - never taller than 4:5 of width or 520px
   * - never crop (contain inside that frame)
   */
  onPhotoLoad(ev: Event): void {
    const img = ev.target as HTMLImageElement | null;
    if (!img?.naturalWidth || !img.naturalHeight) return;
    const frame = img.closest('.media') as HTMLElement | null;
    const width = frame?.clientWidth || img.clientWidth || 680;
    const naturalH = width * (img.naturalHeight / img.naturalWidth);
    const maxPortraitH = width * this.photoPortraitMaxRatio;
    // Landscape FB guideline ~1.91:1 is a soft floor only for very wide media —
    // we still use natural height so short images stay short.
    const capped = Math.min(naturalH, maxPortraitH, this.maxFeedMediaHeight);
    this.photoFrameH = Math.max(1, Math.round(capped));
  }

  toggleComments(): void {
    this.commentsExpanded = !this.commentsExpanded;
  }

  onCommentCount(n: number): void {
    if (!this.post) return;
    const next = Math.max(this.post.comment_count || 0, n);
    if (next !== this.post.comment_count) {
      this.post = { ...this.post, comment_count: next };
      this.changed.emit(this.post);
    }
  }

  get authorName(): string {
    return this.post.author?.display_name || this.post.author?.username || 'Member';
  }

  get initials(): string {
    return this.authorName.slice(0, 2).toUpperCase();
  }

  get avatar(): string | null {
    const seed = this.post.author?.username || this.post.author_id;
    return resolveAvatarUrl(this.post.author?.avatar_url, seed) || null;
  }

  /** Country under the author name is hidden on post cards. */
  get locationLine(): string | null {
    return null;
  }

  get relativeTime(): string {
    return this.catalog.relativeTime(this.post.created_at);
  }

  get headline(): string | null {
    const t = displayText(this.post.title || '');
    return t || null;
  }

  get showAdultBadge(): boolean {
    return isAdultPost(this.post);
  }

  get bodyText(): string {
    return displayText(this.post.body);
  }

  /** Single feed caption: body when present; headline only when body is empty. */
  get feedCaption(): string {
    const body = this.bodyText;
    if (body) return body;
    return this.headline || '';
  }

  /** Caption with `**bold**` rendered as <strong> (HTML-escaped first). */
  get feedCaptionHtml(): SafeHtml | null {
    const caption = this.feedCaption;
    if (!caption) return null;
    return this.sanitizer.bypassSecurityTrustHtml(formatInlineBold(caption));
  }

  /** Heuristic: long captions are clamped to 5 lines — show “more”. */
  get captionLikelyClamped(): boolean {
    const caption = this.feedCaption;
    if (!caption) return false;
    return caption.length > 220 || caption.split('\n').length > 5;
  }

  onCaptionClick(event: Event): void {
    if (!this.captionExpanded && this.captionLikelyClamped) {
      event.stopPropagation();
      this.captionExpanded = true;
      return;
    }
    this.openPost();
  }

  get hasMedia(): boolean {
    return !!(this.post.media_url || this.post.thumb_url) && this.post.media_type !== 'none';
  }

  get isVideo(): boolean {
    return postLooksLikeVideo(this.post);
  }

  /** iOS FacebookMediaLayout.reelAspect / isReel */
  get isReel(): boolean {
    return this.isVideo && this.posts.isSpark(this.post);
  }

  /**
   * Hubs badge (iOS HubsOriginBadge) — hub seed posts + re-shares from Hubs,
   * not every plain feed video.
   */
  get isLongFormHub(): boolean {
    if (!this.isVideo || this.posts.isSpark(this.post)) return false;
    return this.looksLikeHubOrigin(this.post);
  }

  private looksLikeHubOrigin(post: CountryPost): boolean {
    if (String(post.external_ref_type || '').toLowerCase() === 'hub') return true;
    const author = String(post.author_id || '');
    if (author.startsWith('hub_') || author.startsWith('ia_') || author.startsWith('archive_')) {
      return true;
    }
    const id = String(post.id || '');
    if (id.startsWith('ia_') || id.startsWith('hub_') || id.startsWith('archive_')) return true;
    const body = String(post.body || '');
    if (/shared from hubs/i.test(body) || body.includes('__hub__|')) return true;
    const media = String(post.media_url || '').toLowerCase();
    if (media.includes('archive.org') || media.includes('/download/')) return true;
    if (post.shared_post && this.looksLikeHubOrigin(post.shared_post as CountryPost)) return true;
    return false;
  }

  /** Prefer original hub/seed id for watch navigation when this is a feed re-share. */
  private hubsWatchId(): string {
    if (String(this.post.external_ref_type || '').toLowerCase() === 'hub') {
      const ref = String(this.post.external_ref_id || '').trim();
      if (ref) return ref;
    }
    const media = String(this.post.media_url || '');
    const m = media.match(/archive\.org\/download\/([^/?#]+)/i);
    if (m?.[1]) return `ia_${m[1]}`;
    return this.post.id;
  }

  get mediaSrc(): string {
    // Instant Bunny pack slug — Instagram-speed film, no /v1/playback wait.
    const bunny = bunnyPlayUrl(this.post?.media_url || '');
    if (bunny) return bunny;
    // Video cards must never fall back to thumb webp — that mounts an <video src=image>
    // and the feed looks like a photo grid.
    const fromMedia = resolveMediaUrl(this.post.media_url || '');
    if (fromMedia) {
      // If media_url resolved to a still but the payload is video, prefer empty
      // so posterFloor shows until freshen lands a playable URL.
      if (
        this.isVideo &&
        /\.(jpe?g|png|gif|webp|avif|heic|bmp)(\?|#|$)/i.test(fromMedia) &&
        !/\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(fromMedia)
      ) {
        return '';
      }
      return fromMedia;
    }
    if (this.isVideo) return '';
    return resolveMediaUrl(this.post.thumb_url || '');
  }

  /** Poster only — never a video URL (avoids <img src=mp4> storms). */
  get poster(): string | null {
    const fromThumb = this.posterFromThumb();
    if (fromThumb) return fromThumb;
    const cached = this.frame0Poster || this.frame0.url(this.post?.id || '');
    if (cached && !this.isDeadBunnyFrame0(cached)) return cached;
    return null;
  }

  private posterFromThumb(): string | null {
    // YouTube-sourced packs (ShortForm + LongForm) → public hqdefault.
    // Private R2 thumb_url is 403 and Bunny frame0_* is often 404 — without this
    // most Feed cards stay black (#0c0a09 posterFloor) forever.
    const yt = this.youtubePackPoster();
    if (yt) return yt;
    const raw = String(this.post?.thumb_url || '').trim();
    if (!raw) return null;
    // Private R2 account host returns 403 — browsers paint a broken-image glyph
    // as <video poster> (top-left over the film) until the first decoded frame.
    if (/r2\.cloudflarestorage\.com/i.test(raw)) return null;
    if (looksLikeBunnyCDNUrl(raw) && /frame0_/i.test(raw)) return null;
    const url = resolveMediaUrl(raw) || raw;
    if (!url) return null;
    // Reject JSON payloads / obvious video URLs used as thumbs.
    if (url.startsWith('{') || url.startsWith('[')) return null;
    if (/\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(url)) return null;
    if (/r2\.cloudflarestorage\.com/i.test(url)) return null;
    if (this.isDeadBunnyFrame0(url)) return null;
    return url;
  }

  private hasMatteryaPackKey(): boolean {
    return !!extractMediaObjectKey(this.post?.media_url || '');
  }

  private isDeadBunnyFrame0(url: string | null | undefined): boolean {
    const u = String(url || '');
    return looksLikeBunnyCDNUrl(u) && /frame0_/i.test(u);
  }

  /** iOS-style YouTube list poster from pack path (ShortForm + LongForm). */
  private youtubePackPoster(): string | null {
    const blob =
      typeof this.post?.media_url === 'object' && this.post?.media_url
        ? JSON.stringify(this.post.media_url)
        : String(this.post?.media_url || this.post?.thumb_url || '');
    if (!blob) return null;
    const m =
      blob.match(/(?:ShortForm|LongForm)\/[^/"'\s]+\/([a-zA-Z0-9_-]{11})\//i) ||
      blob.match(/\/([a-zA-Z0-9_-]{11})\/video\.mp4/i);
    const id = m?.[1];
    // TikTok-style numeric ids are not YouTube — skip those.
    if (!id || /^\d{10,}$/.test(id)) return null;
    return `https://i.ytimg.com/vi/${id}/hqdefault.jpg`;
  }

  private async resolveFrame0(): Promise<void> {
    const id = this.post?.id;
    if (!id) return;
    const url = await this.frame0.resolve(id).catch(() => null);
    if (!url || this.post?.id !== id) return;
    this.frame0Poster = url;
    try {
      this.cdr.detectChanges();
    } catch {
      // destroyed
    }
  }

  openAuthor(): void {
    const u = this.post.author?.username?.trim();
    if (u) void this.router.navigate(['/user', u]);
    else if (this.post.author_id) void this.router.navigate(['/user', this.post.author_id]);
  }

  openPost(): void {
    if (this.posts.isSpark(this.post)) {
      this.emitOpenSpark();
      return;
    }
    this.postWarm.warmNow(this.post);
    void this.router.navigate(['/post', this.post.id], {
      state: this.postWarm.navigateState(this.post),
    });
  }

  private emitOpenSpark(): void {
    if ((this.openSpark as any).observed || (this.openSpark as any).observers?.length) {
      this.openSpark.emit(this.post);
      return;
    }
    const country = this.post.country_code || 'WORLD';
    void this.router.navigate(['/sparks', country], {
      queryParams: { post: this.post.id },
      state: { seedPosts: [this.post], seedPost: this.post },
    });
  }

  openHubs(ev: Event): void {
    ev.stopPropagation();
    this.openHubsWatch();
  }

  private openHubsWatch(): void {
    const id = this.hubsWatchId();
    if (!id) return;
    this.catalog.rememberPost(this.post);
    this.hubsPlayback.start(this.post, true);
    void this.router.navigate(['/hubs', 'watch', id], {
      state: { post: this.post, seedPost: this.post },
    });
  }

  /** Prefer app icon; fall back to site logo if the imageset asset 404s. */
  onHubsIconError(ev: Event): void {
    const img = ev.target as HTMLImageElement | null;
    if (!img) return;
    const fallbacks = ['assets/logo.png', '/logo.png', '/matterya-app-icon.png'];
    const cur = img.getAttribute('src') || '';
    const next = fallbacks.find((u) => u !== cur && !img.dataset['tried']?.includes(u));
    if (!next) {
      // Hide rather than leave a broken-image glyph over the film.
      img.style.display = 'none';
      return;
    }
    img.dataset['tried'] = `${img.dataset['tried'] || ''}|${cur}`;
    img.src = next;
  }

  /** Drop broken poster thumbs (private R2 / expired) so the glyph never sits on film. */
  onPosterImgError(ev: Event): void {
    const img = ev.target as HTMLImageElement | null;
    if (!img) return;
    img.removeAttribute('src');
    img.style.display = 'none';
    this.frame0Poster = null;
    void this.resolveFrame0();
  }

  onClipViewed(): void {
    this.clipViewed.emit(this.post);
  }

  onVideoTap(): void {
    // Sparks → player. Hubs stay in-feed with Matterya chrome (iOS tapToRevealControls).
    if (this.posts.isSpark(this.post)) this.emitOpenSpark();
  }

  onPosterTap(): void {
    if (this.posts.isSpark(this.post)) {
      this.emitOpenSpark();
      return;
    }
    if (this.isLongFormHub) {
      this.openHubsWatch();
      return;
    }
    // Request feed focus so parent mounts the player for this card.
    this.requestPlay.emit(this.post);
  }

  openPhotoLightbox(): void {
    const url = this.mediaSrc || this.poster;
    if (!url) return;
    this.lightboxUrl = url;
    try {
      this.cdr.detectChanges();
    } catch {
      // destroyed
    }
    // Card uses overflow:hidden — move overlay to body before paint so the
    // first frame is full-viewport (avoid one-frame in-card clip).
    this.attachLightboxToBody();
    if (!this.lightboxHost) {
      queueMicrotask(() => this.attachLightboxToBody());
    }
  }

  closePhotoLightbox(): void {
    this.lightboxUrl = null;
    this.lightboxHost = null;
    try {
      document.body.style.overflow = '';
    } catch {
      // SSR
    }
    try {
      this.cdr.detectChanges();
    } catch {
      // destroyed — *ngIf removes the node from wherever it was appended (body)
    }
  }

  ngOnDestroy(): void {
    this.lightboxUrl = null;
    this.lightboxHost = null;
    try {
      document.body.style.overflow = '';
    } catch {
      // SSR
    }
  }

  private attachLightboxToBody(): void {
    const el = this.photoLightboxRef?.nativeElement;
    if (!el || !this.lightboxUrl) return;
    if (el.parentElement !== document.body) {
      document.body.appendChild(el);
      this.lightboxHost = el;
    }
    try {
      document.body.style.overflow = 'hidden';
    } catch {
      // SSR
    }
  }

  async toggleLike(): Promise<void> {
    try {
      const updated = this.post.liked_by_me
        ? await this.posts.unlikePost(this.post.id)
        : await this.posts.likePost(this.post.id);
      this.post = { ...this.post, ...updated };
      this.liked.emit(this.post);
      this.changed.emit(this.post);
    } catch {
      // optimistic fallback
      const liked = !this.post.liked_by_me;
      this.post = {
        ...this.post,
        liked_by_me: liked,
        like_count: Math.max(0, (this.post.like_count || 0) + (liked ? 1 : -1)),
      };
      this.changed.emit(this.post);
    }
  }

  toggleSave(): void {
    this.saved = this.catalog.toggleSave(this.post.id);
  }

  async share(): Promise<void> {
    const url = `${window.location.origin}/post/${this.post.id}`;
    const title = this.headline || this.authorName || 'Matterya';
    const bodyText = displayText(this.post.body) || null;
    const kind = this.posts.isSpark(this.post)
      ? 'reel'
      : this.isLongFormHub
        ? 'hub'
        : 'post';
    try {
      sessionStorage.setItem(
        'matterya.share.draft',
        JSON.stringify({
          postId: this.post.id,
          kind,
          title,
          bodyText,
          authorName: this.authorName || null,
          authorId: this.post.author_id || this.post.author?.user_id || null,
          mediaUrl: this.mediaSrc || this.post.media_url || null,
          posterUrl: this.poster || this.post.thumb_url || null,
          mediaType: this.post.media_type || null,
          url,
          text: title,
          at: Date.now(),
        })
      );
    } catch {
      // ignore
    }
    void this.router.navigate(['/messages'], {
      queryParams: { sharePost: this.post.id, shareText: title, shareUrl: url },
    });
  }
}
