import { CommonModule } from '@angular/common';
import {
  Component,
  ElementRef,
  OnDestroy,
  OnInit,
  ViewChild,
} from '@angular/core';
import { NavigationEnd, Router } from '@angular/router';
import { Subscription, filter } from 'rxjs';

import { MediaSessionService } from '../../core/services/media-session.service';
import { R2PlaybackService } from '../../core/services/r2-playback.service';
import { resolveMediaUrl } from '../../core/utils/media-url.util';
import { HubsCatalogService } from '../hubs-catalog.service';
import { HubsPlaybackService, type HubsPlaybackState } from '../hubs-playback.service';

/**
 * Hubs mini player — continuous film while docked (GlobalHubPlaybackLayer mini).
 * Same content + playhead as watch; expand remounts watch from saved position.
 */
@Component({
  selector: 'app-hubs-mini-player',
  standalone: true,
  imports: [CommonModule],
  template: `
    <!-- Keep film mounted while a hubs post is active (even on watch) to avoid remount flicker on collapse. -->
    <div
      class="mini-wrap"
      *ngIf="mounted"
      [class.mini-hidden]="!show"
      [class.dock-in-chat]="dockInChat"
      [attr.aria-hidden]="show ? null : 'true'"
      role="region"
      aria-label="Hubs mini player"
    >
      <div class="mini" [class.in-browser-pip]="inBrowserPip" [class.is-paused]="!state.playing">
        <div class="stage">
          <video
            #film
            class="film"
            playsinline
            webkit-playsinline
            [attr.poster]="thumb || null"
            (timeupdate)="onTime()"
            (play)="onNativePlay()"
            (pause)="onNativePause()"
            (enterpictureinpicture)="onEnterBrowserPip()"
            (leavepictureinpicture)="onLeaveBrowserPip()"
            (click)="onFilmClick($event)"
          ></video>
          <img *ngIf="thumb && !filmReady" class="poster-floor" [src]="thumb" alt="" />
          <span class="pip-badge" *ngIf="inBrowserPip" aria-hidden="true">PiP</span>
        </div>

        <!-- Browser PiP-style chrome (hover / always on touch & paused). -->
        <div class="pip-chrome" *ngIf="!dockInChat">
          <div class="pip-top">
            <button
              type="button"
              class="pip-btn mute"
              (click)="toggleMute(); $event.stopPropagation()"
              [attr.aria-label]="state.muted ? 'Unmute' : 'Mute'"
            >
              <svg *ngIf="!state.muted" class="icon-svg icon-stroke" viewBox="0 0 24 24" aria-hidden="true">
                <path d="M4 10h4l5-4v12l-5-4H4z"></path>
                <path d="M16 9a3 3 0 0 1 0 6"></path>
                <path d="M18.5 6.5a6 6 0 0 1 0 11"></path>
              </svg>
              <svg *ngIf="state.muted" class="icon-svg icon-stroke" viewBox="0 0 24 24" aria-hidden="true">
                <path d="M4 10h4l5-4v12l-5-4H4z"></path>
                <line x1="16" y1="8" x2="21" y2="13"></line>
                <line x1="21" y1="8" x2="16" y2="13"></line>
              </svg>
            </button>
            <span class="pip-spacer"></span>
            <button
              type="button"
              class="pip-btn float"
              *ngIf="!inBrowserPip && pipSupported"
              (click)="requestBrowserPip($event)"
              aria-label="Picture in picture"
              title="Picture in picture"
            >
              <!-- Chrome-like PiP glyph: screen + floating pane -->
              <svg class="icon-svg icon-stroke" viewBox="0 0 24 24" aria-hidden="true">
                <rect x="3" y="5" width="18" height="14" rx="2"></rect>
                <rect x="12" y="11" width="7" height="5.5" rx="1"></rect>
              </svg>
            </button>
            <button
              type="button"
              class="pip-btn close"
              (click)="stop(); $event.stopPropagation()"
              aria-label="Close"
              title="Close"
            >
              <svg class="icon-svg icon-stroke" viewBox="0 0 24 24" aria-hidden="true">
                <path d="M7 7l10 10M17 7L7 17"></path>
              </svg>
            </button>
          </div>

          <button
            type="button"
            class="pip-play"
            (click)="togglePlay(); $event.stopPropagation()"
            [attr.aria-label]="state.playing ? 'Pause' : 'Play'"
          >
            <svg *ngIf="!state.playing" class="icon-svg icon-fill" viewBox="0 0 24 24" aria-hidden="true">
              <path d="M8.5 6.5v11l9-5.5z"></path>
            </svg>
            <svg *ngIf="state.playing" class="icon-svg icon-fill" viewBox="0 0 24 24" aria-hidden="true">
              <rect x="7" y="6.5" width="3.5" height="11" rx="0.6"></rect>
              <rect x="13.5" y="6.5" width="3.5" height="11" rx="0.6"></rect>
            </svg>
          </button>

          <div class="pip-bottom">
            <button type="button" class="pip-meta" (click)="expand(); $event.stopPropagation()">
              <div class="title">{{ title }}</div>
              <div class="sub">{{ author }}</div>
            </button>
            <button
              type="button"
              class="pip-btn back-tab"
              (click)="expand(); $event.stopPropagation()"
              aria-label="Back to Matterya"
              title="Back to Matterya"
            >
              <!-- Chrome “return to tab” — pane with arrow into it -->
              <svg class="icon-svg icon-stroke" viewBox="0 0 24 24" aria-hidden="true">
                <rect x="4" y="6" width="16" height="12" rx="2"></rect>
                <path d="M10 12h7"></path>
                <path d="M14.5 9.5L17 12l-2.5 2.5"></path>
              </svg>
            </button>
          </div>
        </div>

        <!-- Compact chat-dock strip (unchanged role; PiP-styled icons). -->
        <div class="side" *ngIf="dockInChat">
          <button type="button" class="meta" (click)="expand()">
            <div class="title">{{ title }}</div>
            <div class="sub">{{ author }}</div>
          </button>
          <div class="controls">
            <button
              type="button"
              class="circle play"
              (click)="togglePlay()"
              [attr.aria-label]="state.playing ? 'Pause' : 'Play'"
            >
              {{ state.playing ? '❚❚' : '▶' }}
            </button>
            <button
              type="button"
              class="circle mute"
              (click)="toggleMute()"
              [attr.aria-label]="state.muted ? 'Unmute' : 'Mute'"
            >
              <svg *ngIf="!state.muted" class="icon-svg icon-stroke" viewBox="0 0 24 24" aria-hidden="true">
                <path d="M4 10h4l5-4v12l-5-4H4z"></path>
                <path d="M16 9a3 3 0 0 1 0 6"></path>
                <path d="M18.5 6.5a6 6 0 0 1 0 11"></path>
              </svg>
              <svg *ngIf="state.muted" class="icon-svg icon-stroke" viewBox="0 0 24 24" aria-hidden="true">
                <path d="M4 10h4l5-4v12l-5-4H4z"></path>
                <line x1="16" y1="8" x2="21" y2="13"></line>
                <line x1="21" y1="8" x2="16" y2="13"></line>
              </svg>
            </button>
            <span class="flex"></span>
            <button type="button" class="circle close" (click)="stop()" aria-label="Close mini player">
              ✕
            </button>
          </div>
        </div>
      </div>
    </div>
  `,
  styles: [
    `
      /*
       * Floating PiP — bottom-right, 16:9, scales with viewport (slightly under
       * the previous huge BR sizes; dock-in-chat strip unchanged).
       */
      .mini-wrap {
        position: fixed;
        left: auto;
        right: max(12px, env(safe-area-inset-right, 0px));
        bottom: calc(var(--tabs-safe, 49px) + 12px);
        z-index: 130;
        width: min(88vw, 24rem);
        max-width: calc(100vw - 24px);
        padding: 0;
        pointer-events: none;
        box-sizing: border-box;
      }
      /* iOS/Android: when a conversation is open, dock into the hole above the composer (tabs hidden). */
      .mini-wrap.dock-in-chat {
        left: 0;
        right: 0;
        width: 100%;
        max-width: none;
        bottom: var(--chat-composer-safe, calc(64px + env(safe-area-inset-bottom, 0px)));
        padding: 0;
        z-index: 8;
      }
      .mini-wrap.dock-in-chat .mini {
        display: flex;
        align-items: center;
        flex-direction: row;
        aspect-ratio: auto;
        width: 100%;
        max-width: none;
        margin: 0;
        border-radius: 0;
        padding: 8px 12px;
        gap: 10px;
        height: 56px;
        box-sizing: border-box;
        box-shadow: none;
        border-left: 0;
        border-right: 0;
        border-bottom: 0;
        background: var(--m-surface, #fefdfb);
        overflow: visible;
      }
      .mini-wrap.dock-in-chat .stage {
        position: relative;
        inset: auto;
        width: 72px;
        height: 40px;
        border-radius: 6px;
        flex-shrink: 0;
      }
      .mini-wrap.dock-in-chat .side {
        position: static;
        inset: auto;
        padding: 0;
        background: transparent;
        gap: 0;
        justify-content: center;
        flex: 1;
        min-width: 0;
      }
      .mini-wrap.dock-in-chat .title {
        font-size: 13px;
        font-weight: 650;
        -webkit-line-clamp: 1;
        line-height: 1.25;
        color: var(--m-ink, #2c2825);
      }
      .mini-wrap.dock-in-chat .sub {
        display: none;
      }
      .mini-wrap.dock-in-chat .controls {
        gap: 8px;
      }
      .mini-wrap.dock-in-chat .circle {
        width: 32px;
        height: 32px;
        font-size: 11px;
      }
      .mini-wrap.dock-in-chat .circle.close {
        width: 28px;
        height: 28px;
        font-size: 11px;
      }
      .mini.in-browser-pip .film {
        opacity: 0.35;
      }
      .pip-badge {
        position: absolute;
        left: 8px;
        top: 8px;
        z-index: 2;
        padding: 3px 7px;
        border-radius: 999px;
        font-size: 10px;
        font-weight: 700;
        letter-spacing: 0.04em;
        color: #141210;
        background: rgba(246, 243, 239, 0.92);
        pointer-events: none;
      }
      .mini-wrap.mini-hidden {
        visibility: hidden;
        opacity: 0;
        pointer-events: none;
        /* Keep off-screen so it never intercepts taps on watch. */
        transform: translateY(120%);
      }
      .mini {
        pointer-events: auto;
        position: relative;
        display: block;
        width: 100%;
        margin: 0;
        padding: 0;
        border-radius: 14px;
        overflow: hidden;
        aspect-ratio: 16 / 9;
        background: #171412;
        border: 0.5px solid rgba(44, 40, 37, 0.35);
        box-shadow:
          0 10px 28px rgba(12, 10, 9, 0.28),
          0 2px 8px rgba(12, 10, 9, 0.18);
      }
      .stage {
        position: absolute;
        inset: 0;
        width: 100%;
        height: 100%;
        overflow: hidden;
        background: #171412;
      }
      .stage .film,
      .stage .poster-floor {
        position: absolute;
        inset: 0;
        width: 100%;
        height: 100%;
        object-fit: cover;
        object-position: center center;
        display: block;
        background: #171412;
      }
      .stage .poster-floor {
        z-index: 1;
        pointer-events: none;
      }
      .stage .film {
        z-index: 2;
        cursor: pointer;
      }
      /* Browser PiP chrome — dark frosted pills, hover-reveal like OS PiP. */
      .pip-chrome {
        position: absolute;
        inset: 0;
        z-index: 5;
        display: grid;
        grid-template-rows: auto 1fr auto;
        pointer-events: none;
        opacity: 0;
        transition: opacity 140ms ease;
        background:
          linear-gradient(to bottom, rgba(0, 0, 0, 0.55) 0%, transparent 28%),
          linear-gradient(to top, rgba(0, 0, 0, 0.72) 0%, transparent 36%);
      }
      .mini:hover .pip-chrome,
      .mini:focus-within .pip-chrome,
      .mini.is-paused .pip-chrome {
        opacity: 1;
      }
      @media (hover: none) {
        .pip-chrome {
          opacity: 1;
        }
      }
      .pip-top,
      .pip-bottom {
        display: flex;
        align-items: center;
        gap: 6px;
        padding: 8px;
        pointer-events: auto;
      }
      .pip-top {
        justify-content: flex-end;
      }
      .pip-spacer {
        flex: 1;
      }
      .pip-bottom {
        gap: 8px;
      }
      .pip-meta {
        flex: 1;
        min-width: 0;
        border: 0;
        background: transparent;
        padding: 0;
        text-align: left;
        cursor: pointer;
        color: inherit;
      }
      .pip-btn {
        width: 32px;
        height: 32px;
        border: 0;
        border-radius: 999px;
        cursor: pointer;
        display: grid;
        place-items: center;
        color: #fff;
        background: rgba(32, 32, 32, 0.72);
        backdrop-filter: blur(8px);
        -webkit-backdrop-filter: blur(8px);
        box-shadow: 0 1px 4px rgba(0, 0, 0, 0.35);
        pointer-events: auto;
      }
      .pip-btn:hover {
        background: rgba(48, 48, 48, 0.88);
      }
      .pip-btn .icon-svg {
        width: 16px;
        height: 16px;
        display: block;
      }
      .pip-btn .icon-stroke {
        fill: none;
        stroke: currentColor;
        stroke-width: 1.85;
        stroke-linecap: round;
        stroke-linejoin: round;
      }
      .pip-btn.back-tab {
        width: 36px;
        height: 36px;
        flex-shrink: 0;
      }
      .pip-btn.back-tab .icon-svg {
        width: 18px;
        height: 18px;
      }
      .pip-play {
        place-self: center;
        width: 56px;
        height: 56px;
        border: 0;
        border-radius: 999px;
        cursor: pointer;
        display: grid;
        place-items: center;
        color: #fff;
        background: rgba(32, 32, 32, 0.78);
        backdrop-filter: blur(10px);
        -webkit-backdrop-filter: blur(10px);
        box-shadow: 0 4px 16px rgba(0, 0, 0, 0.4);
        pointer-events: auto;
      }
      .pip-play:hover {
        background: rgba(48, 48, 48, 0.92);
        transform: scale(1.04);
      }
      .pip-play .icon-svg {
        width: 26px;
        height: 26px;
        display: block;
      }
      .pip-play .icon-fill {
        fill: currentColor;
      }
      .pip-chrome .title {
        font-size: 13px;
        font-weight: 650;
        color: #faf7f2;
        line-height: 1.3;
        display: -webkit-box;
        -webkit-line-clamp: 1;
        -webkit-box-orient: vertical;
        overflow: hidden;
        text-shadow: 0 1px 2px rgba(0, 0, 0, 0.45);
      }
      .pip-chrome .sub {
        margin-top: 2px;
        font-size: 11px;
        color: rgba(250, 247, 242, 0.78);
        white-space: nowrap;
        overflow: hidden;
        text-overflow: ellipsis;
      }
      /* Chat-dock strip controls. */
      .side {
        position: absolute;
        left: 0;
        right: 0;
        bottom: 0;
        z-index: 4;
        display: flex;
        flex-direction: column;
        gap: 8px;
        padding: 0;
        background: transparent;
        min-width: 0;
        box-sizing: border-box;
      }
      .meta {
        border: 0;
        background: transparent;
        padding: 0;
        text-align: left;
        color: inherit;
        cursor: pointer;
        width: 100%;
      }
      .side .title {
        font-size: 13px;
        font-weight: 650;
        color: #faf7f2;
        line-height: 1.3;
        display: -webkit-box;
        -webkit-line-clamp: 1;
        -webkit-box-orient: vertical;
        overflow: hidden;
      }
      .side .sub {
        margin-top: 2px;
        font-size: 11px;
        color: rgba(250, 247, 242, 0.72);
        white-space: nowrap;
        overflow: hidden;
        text-overflow: ellipsis;
      }
      .controls {
        display: flex;
        align-items: center;
        gap: 8px;
      }
      .flex {
        flex: 1;
      }
      .circle {
        width: 34px;
        height: 34px;
        border-radius: 999px;
        border: 0;
        cursor: pointer;
        display: grid;
        place-items: center;
        font-size: 12px;
        font-weight: 700;
        color: var(--m-matte, #f6f3ef);
        background: rgba(44, 40, 37, 0.55);
      }
      .circle.play {
        background: rgba(44, 40, 37, 0.72);
        color: var(--m-matte, #f6f3ef);
        box-shadow: 0 2px 4px rgba(12, 10, 9, 0.25);
      }
      .circle.close {
        width: 32px;
        height: 32px;
        color: var(--m-matte, #f6f3ef);
        font-size: 12px;
      }
      .circle.mute .icon-svg {
        width: 16px;
        height: 16px;
        display: block;
      }
      .circle.mute .icon-stroke {
        fill: none;
        stroke: currentColor;
        stroke-width: 1.75;
        stroke-linecap: round;
        stroke-linejoin: round;
      }
      @media (min-width: 700px) {
        .mini-wrap:not(.dock-in-chat) {
          width: min(52vw, 34rem);
          right: max(16px, env(safe-area-inset-right, 0px));
          bottom: calc(var(--tabs-safe, 0px) + 16px);
        }
        .mini-wrap:not(.dock-in-chat) .mini {
          width: 100%;
          height: auto;
          aspect-ratio: 16 / 9;
          border-radius: 14px;
        }
        .mini-wrap:not(.dock-in-chat) .pip-chrome .title {
          font-size: 0.9375rem;
        }
        .mini-wrap:not(.dock-in-chat) .pip-play {
          width: 3.75rem;
          height: 3.75rem;
        }
      }
      @media (min-width: 900px) {
        .mini-wrap:not(.dock-in-chat) {
          width: min(42vw, 38rem);
          right: max(24px, env(safe-area-inset-right, 0px));
          bottom: 24px;
        }
        .mini-wrap:not(.dock-in-chat) .mini {
          width: 100%;
          height: auto;
          aspect-ratio: 16 / 9;
          border-radius: 16px;
        }
        .mini-wrap:not(.dock-in-chat) .pip-chrome .title {
          font-size: 1rem;
          -webkit-line-clamp: 2;
        }
        .mini-wrap:not(.dock-in-chat) .pip-chrome .sub {
          font-size: 0.8125rem;
        }
        .mini-wrap:not(.dock-in-chat) .pip-btn {
          width: 2.25rem;
          height: 2.25rem;
        }
        .mini-wrap:not(.dock-in-chat) .pip-play {
          width: 4rem;
          height: 4rem;
        }
        /* Desktop messages: list (320) + thread — dock only over the thread column. */
        .mini-wrap.dock-in-chat {
          left: calc(var(--m-sidebar-w, 220px) + 320px);
          right: 0;
          width: auto;
        }
      }
      @media (min-width: 1280px) {
        .mini-wrap:not(.dock-in-chat) {
          width: min(38vw, 42rem);
        }
        .mini-wrap:not(.dock-in-chat) .pip-chrome .title {
          font-size: 1.0625rem;
        }
      }
      @media (min-width: 1600px) {
        .mini-wrap:not(.dock-in-chat) {
          width: min(34vw, 48rem);
        }
      }
    `,
  ],
})
export class HubsMiniPlayerComponent implements OnInit, OnDestroy {
  state: HubsPlaybackState = { post: null, expanded: false, playing: false, muted: false };
  /** Full watch page already has the main player — never stack a mini on top of it. */
  private onWatchRoute = false;
  /** Messages thread open — dock compact bar above composer (iOS chat hole). */
  dockInChat = false;
  private sub?: Subscription;
  private routeSub?: Subscription;
  private mediaSub?: Subscription;
  private boundPostId: string | null = null;
  private boundSrc = '';
  /** Tracks the live <video> node — *ngIf remounts a new element after expand→watch→mini. */
  private boundFilmEl: HTMLVideoElement | null = null;
  /** Fresh /v1/playback URL when catalog Bunny LongForm 404s. */
  private resolvedPlaySrc = '';
  private resolveSeq = 0;
  private startApplied = false;
  private syncing = false;
  filmReady = false;
  /** True while the mini <video> is in the OS/browser Picture-in-Picture window. */
  inBrowserPip = false;
  private visibilityHandler?: () => void;
  private muteListener?: (event: Event) => void;
  private pipActionRegistered = false;

  @ViewChild('film') filmRef?: ElementRef<HTMLVideoElement>;

  constructor(
    private playback: HubsPlaybackService,
    private catalog: HubsCatalogService,
    private mediaSession: MediaSessionService,
    private r2: R2PlaybackService,
    private router: Router
  ) {}

  ngOnInit(): void {
    this.onWatchRoute = this.isWatchUrl(this.router.url);
    this.dockInChat = this.playback.dockInChat || this.isMessagesThreadUrl(this.router.url);
    this.syncDockHostClass();
    // Inherit session mute from Feed/Sparks (one mute → all muted).
    try {
      if ((window as any).__videoMuted === true && !this.playback.muted) {
        this.playback.setMuted(true);
      } else if ((window as any).__videoMuted === false && this.playback.muted) {
        this.playback.setMuted(false);
      }
    } catch {
      // ignore
    }
    this.muteListener = (event: Event) => {
      const muted = !!(event as CustomEvent<boolean>).detail;
      if (this.playback.muted !== muted) this.playback.setMuted(muted);
      const video = this.filmRef?.nativeElement;
      if (video) {
        try {
          video.muted = muted;
        } catch {
          // ignore
        }
      }
    };
    window.addEventListener('video-player-mute', this.muteListener);
    this.sub = this.playback.changes$.subscribe((s) => {
      const prevId = this.state.post?.id;
      this.state = s;
      this.dockInChat = this.playback.dockInChat || this.isMessagesThreadUrl(this.router.url);
      this.syncDockHostClass();
      if (s.post?.id !== prevId) {
        this.resolvedPlaySrc = '';
        this.ensurePlayableSrc();
      } else if (s.post && !this.resolvedPlaySrc) {
        this.ensurePlayableSrc();
      }
      // Defer DOM sync until *ngIf has created the <video>.
      this.queueFilmSync();
      this.syncBrowserPipEligibility();
    });
    // Pause docked film when Feed/Sparks (or idle) steal the media session.
    this.mediaSub = this.mediaSession.changes$.subscribe((session) => {
      if (!this.state.post) return;
      if (session.mode === 'hubs') return;
      if (this.state.playing) this.playback.setPlaying(false);
      void this.hardSilenceFilm();
    });
    this.routeSub = this.router.events
      .pipe(filter((e): e is NavigationEnd => e instanceof NavigationEnd))
      .subscribe((e) => {
        const url = e.urlAfterRedirects || e.url;
        const nextWatch = this.isWatchUrl(url);
        // Leaving watch → mini: re-apply catalog playhead (watch advanced while film was paused).
        if (this.onWatchRoute && !nextWatch) {
          this.startApplied = false;
        }
        this.onWatchRoute = nextWatch;
        this.dockInChat = this.playback.dockInChat || this.isMessagesThreadUrl(url);
        this.syncDockHostClass();
        this.queueFilmSync();
        this.syncBrowserPipEligibility();
      });
    if (typeof document !== 'undefined') {
      this.visibilityHandler = () => this.onDocumentVisibility();
      document.addEventListener('visibilitychange', this.visibilityHandler);
    }
  }

  private filmSyncTimer: ReturnType<typeof setTimeout> | null = null;

  private queueFilmSync(): void {
    if (this.filmSyncTimer != null) {
      clearTimeout(this.filmSyncTimer);
    }
    this.filmSyncTimer = setTimeout(() => {
      this.filmSyncTimer = null;
      this.syncFilm();
    }, 0);
  }

  ngOnDestroy(): void {
    if (this.filmSyncTimer != null) {
      clearTimeout(this.filmSyncTimer);
      this.filmSyncTimer = null;
    }
    if (this.visibilityHandler) {
      document.removeEventListener('visibilitychange', this.visibilityHandler);
      this.visibilityHandler = undefined;
    }
    if (this.muteListener) {
      window.removeEventListener('video-player-mute', this.muteListener);
      this.muteListener = undefined;
    }
    void this.hardSilenceFilm().then(() => this.teardownFilm());
    this.persistPosition(true);
    this.sub?.unsubscribe();
    this.routeSub?.unsubscribe();
    this.mediaSub?.unsubscribe();
    this.clearDockHostClass();
  }

  private isWatchUrl(url: string): boolean {
    return /\/hubs\/watch(\/|$|\?)/.test(url || '');
  }

  /** `/messages` with conversation query `c` — tabs hidden, mini docks above composer. */
  private isMessagesThreadUrl(url: string): boolean {
    if (!url) return false;
    try {
      const parsed = new URL(url, typeof window !== 'undefined' ? window.location.origin : 'http://local');
      if (!parsed.pathname.startsWith('/messages')) return false;
      const c = parsed.searchParams.get('c');
      return !!c && c.trim().length > 0;
    } catch {
      return /\/messages(\?|$)/.test(url) && /[?&]c=/.test(url);
    }
  }

  /** Lets messages.page reserve the 56px hole without coupling to this component tree. */
  private syncDockHostClass(): void {
    if (typeof document === 'undefined') return;
    const active = this.show && this.dockInChat;
    document.documentElement.classList.toggle('hubs-mini-dock-in-chat', active);
    if (active) {
      document.documentElement.style.setProperty('--hubs-mini-dock-h', '56px');
    } else {
      document.documentElement.style.removeProperty('--hubs-mini-dock-h');
    }
  }

  private clearDockHostClass(): void {
    if (typeof document === 'undefined') return;
    document.documentElement.classList.remove('hubs-mini-dock-in-chat');
    document.documentElement.style.removeProperty('--hubs-mini-dock-h');
  }

  /** Visible docked chrome — never on the full watch page. */
  get show(): boolean {
    if (this.onWatchRoute) return false;
    return !!this.state.post && !this.state.expanded;
  }

  /**
   * Mount mini <video> while docked, or while OS PiP still holds the element.
   * Destroying the <video> mid-PiP orphans "playing in video popout" audio.
   */
  get mounted(): boolean {
    if (this.inBrowserPip) return true;
    if (typeof document !== 'undefined' && document.pictureInPictureElement) return true;
    return this.show;
  }

  get title(): string {
    return this.state.post ? this.catalog.displayHeadline(this.state.post) : '';
  }

  get author(): string {
    return this.state.post ? this.catalog.displayAuthor(this.state.post) : '';
  }

  get thumb(): string | null {
    if (!this.state.post) return null;
    const t = this.catalog.posterUrl(this.state.post);
    return t ? resolveMediaUrl(t) || t : null;
  }

  get mediaSrc(): string {
    if (!this.state.post) return '';
    if (this.resolvedPlaySrc) return this.resolvedPlaySrc;
    const raw = this.catalog.mediaUrl(this.state.post);
    return resolveMediaUrl(raw) || raw || '';
  }

  /** Resolve signed R2 when catalog points at dead Bunny LongForm. */
  private ensurePlayableSrc(): void {
    const post = this.state.post;
    if (!post?.id) {
      this.resolvedPlaySrc = '';
      return;
    }
    const seq = ++this.resolveSeq;
    const fallback = (() => {
      const raw = this.catalog.mediaUrl(post);
      return resolveMediaUrl(raw) || raw || '';
    })();
    void this.r2.playURL(post.id, fallback || null).then((url) => {
      if (seq !== this.resolveSeq) return;
      const next = url || fallback;
      if (!next || next === this.resolvedPlaySrc) return;
      this.resolvedPlaySrc = next;
      this.queueFilmSync();
    });
  }

  get pipSupported(): boolean {
    if (typeof document === 'undefined') return false;
    return !!document.pictureInPictureEnabled;
  }

  /** OS PiP: click toggles play. In-page mini matches that. */
  onFilmClick(ev: Event): void {
    ev.stopPropagation();
    if (this.dockInChat) {
      this.expand();
      return;
    }
    this.togglePlay();
  }

  requestBrowserPip(ev?: Event): void {
    ev?.stopPropagation();
    void this.enterBrowserPip();
  }

  expand(): void {
    if (!this.state.post) return;
    this.persistPosition(true);
    const post = this.state.post;
    // Await PiP exit before watch mounts — otherwise OS popout audio overlaps hubs film.
    void this.hardSilenceFilm().then(() => {
      this.catalog.rememberPost(post);
      this.playback.expand();
      void this.router.navigate(['/hubs', 'watch', post.id], {
        state: { post, seedPost: post },
      });
    });
  }

  togglePlay(): void {
    this.playback.togglePlay();
  }

  toggleMute(): void {
    this.playback.toggleMute();
    const muted = this.playback.muted;
    // Broadcast so Feed + Sparks players share the same mute state.
    try {
      (window as any).__videoMuted = muted;
      window.dispatchEvent(new CustomEvent('video-player-mute', { detail: muted }));
    } catch {
      // SSR / non-browser
    }
  }

  stop(): void {
    this.persistPosition(true);
    void this.hardSilenceFilm().then(() => {
      this.teardownFilm();
      this.playback.stop();
    });
  }

  onTime(): void {
    this.persistPosition(false);
  }

  onNativePlay(): void {
    if (this.syncing) return;
    if (!this.state.playing) this.playback.setPlaying(true);
    this.syncBrowserPipEligibility();
  }

  onNativePause(): void {
    if (this.syncing) return;
    // Ignore pause while tearing down / navigating to watch.
    if (!this.show) return;
    // Browser PiP may pause briefly while transferring — keep hubs playing intent.
    if (this.inBrowserPip || document.pictureInPictureElement) return;
    if (this.state.playing) this.playback.setPlaying(false);
  }

  onEnterBrowserPip(): void {
    this.inBrowserPip = true;
  }

  onLeaveBrowserPip(): void {
    this.inBrowserPip = false;
    // Back in-page — restore visible film (never leave opacity-dimmed "popout" ghost).
    if (this.show && this.state.playing) {
      this.queueFilmSync();
    } else if (!this.show) {
      // Watch/close tore down UI while PiP still held the element — silence now.
      void this.hardSilenceFilm();
    }
  }

  private onDocumentVisibility(): void {
    if (typeof document === 'undefined') return;
    if (document.hidden) {
      // Leave Matterya tab/app while mini is playing → float OS PiP when allowed.
      if (this.show && this.state.playing) {
        void this.enterBrowserPip();
      }
      return;
    }
    // Returned to Matterya — always exit OS PiP so film is visible again (not audio-only ghost).
    void this.exitBrowserPip().then(() => {
      this.inBrowserPip = false;
      if (this.show && this.state.playing) {
        this.queueFilmSync();
      } else {
        void this.hardSilenceFilm();
      }
    });
  }

  /**
   * Safari: autoPictureInPicture on the element.
   * Chrome: mediaSession "enterpictureinpicture" so the browser can open PiP
   * when the tab loses focus (Chrome 120+/142+ when eligible).
   */
  private syncBrowserPipEligibility(): void {
    const video = this.filmRef?.nativeElement;
    if (!video) return;
    const eligible = this.show && !!this.state.playing && !!this.state.post;
    try {
      if ('autoPictureInPicture' in video) {
        (video as HTMLVideoElement & { autoPictureInPicture: boolean }).autoPictureInPicture =
          eligible;
      }
    } catch {
      // ignore
    }
    try {
      video.disablePictureInPicture = false;
    } catch {
      // ignore
    }
    if (eligible) {
      this.registerPipActionHandler();
      this.publishMediaSessionMetadata(video);
    } else {
      this.clearPipActionHandler();
    }
  }

  private registerPipActionHandler(): void {
    if (typeof navigator === 'undefined' || !navigator.mediaSession) return;
    if (this.pipActionRegistered) return;
    try {
      // Not yet in all TS MediaSessionAction unions; Chrome/Safari support it.
      navigator.mediaSession.setActionHandler(
        'enterpictureinpicture' as MediaSessionAction,
        () => {
          void this.enterBrowserPip();
        }
      );
      this.pipActionRegistered = true;
    } catch {
      // Action unsupported in this browser.
    }
  }

  private clearPipActionHandler(): void {
    if (!this.pipActionRegistered) return;
    if (typeof navigator === 'undefined' || !navigator.mediaSession) return;
    try {
      navigator.mediaSession.setActionHandler(
        'enterpictureinpicture' as MediaSessionAction,
        null
      );
    } catch {
      // ignore
    }
    this.pipActionRegistered = false;
  }

  private publishMediaSessionMetadata(video: HTMLVideoElement): void {
    if (typeof navigator === 'undefined' || !navigator.mediaSession) return;
    try {
      const artwork = this.thumb
        ? [{ src: this.thumb, sizes: '512x512', type: 'image/jpeg' }]
        : [];
      navigator.mediaSession.metadata = new MediaMetadata({
        title: this.title || 'Hubs',
        artist: this.author || 'Matterya',
        artwork,
      });
      navigator.mediaSession.playbackState = video.paused ? 'paused' : 'playing';
    } catch {
      // ignore
    }
  }

  private async enterBrowserPip(): Promise<void> {
    const video = this.filmRef?.nativeElement;
    if (!video || !this.show || !this.state.playing) return;
    if (typeof document === 'undefined') return;
    if (!document.pictureInPictureEnabled) return;
    if (document.pictureInPictureElement === video) return;
    if (document.pictureInPictureElement) {
      try {
        await document.exitPictureInPicture();
      } catch {
        // ignore
      }
    }
    try {
      if (video.readyState < 2) {
        await new Promise<void>((resolve) => {
          const done = () => {
            video.removeEventListener('loadeddata', done);
            resolve();
          };
          video.addEventListener('loadeddata', done);
          window.setTimeout(resolve, 800);
        });
      }
      if (video.paused) {
        try {
          await video.play();
        } catch {
          // need playing media for PiP
          return;
        }
      }
      await video.requestPictureInPicture();
    } catch {
      // Gesture / policy / unsupported — keep in-page mini only.
    }
  }

  private async exitBrowserPip(): Promise<void> {
    if (typeof document === 'undefined') return;
    if (!document.pictureInPictureElement) {
      this.inBrowserPip = false;
      return;
    }
    try {
      await document.exitPictureInPicture();
    } catch {
      // ignore
    }
    this.inBrowserPip = false;
  }

  /**
   * Exit OS PiP + pause + clear mediaSession. Must run before unmount/expand/stop
   * so Chrome never leaves a ghost "playing in video popout" audio layer.
   */
  private async hardSilenceFilm(): Promise<void> {
    this.clearPipActionHandler();
    const video = this.filmRef?.nativeElement;
    try {
      if (video && 'autoPictureInPicture' in video) {
        (video as HTMLVideoElement & { autoPictureInPicture: boolean }).autoPictureInPicture =
          false;
      }
    } catch {
      // ignore
    }
    await this.exitBrowserPip();
    if (video) {
      try {
        video.pause();
      } catch {
        // ignore
      }
    }
    try {
      if (typeof navigator !== 'undefined' && navigator.mediaSession) {
        navigator.mediaSession.playbackState = 'none';
        navigator.mediaSession.metadata = null;
      }
    } catch {
      // ignore
    }
    this.inBrowserPip = false;
  }

  private syncFilm(): void {
    if (!this.state.post) {
      void this.hardSilenceFilm().then(() => this.teardownFilm());
      return;
    }
    const video = this.filmRef?.nativeElement;
    if (!video) return;

    const postId = this.state.post.id;
    const src = this.mediaSrc;
    if (!src) return;

    // On full watch the main player owns audio — mini must be fully silent (incl. OS PiP).
    // Also stay silent when Feed/Sparks own MediaSession.
    const sessionAllows = this.mediaSession.mode === 'hubs' || this.mediaSession.mode === 'idle';
    const shouldPlay = this.show && !!this.state.playing && sessionAllows;

    if (!shouldPlay) {
      // Never keep PiP/audio alive under a hidden mini — that caused dual hubs audio.
      void this.hardSilenceFilm();
      // Expand destroys this <video> via *ngIf — drop bind so collapse remounts src.
      if (!this.show && !this.inBrowserPip) {
        this.boundFilmEl = null;
        this.boundPostId = null;
        this.boundSrc = '';
        this.startApplied = false;
        this.filmReady = false;
      }
      return;
    }

    // Remount after watch→mini creates a fresh element with empty src while
    // boundPostId still matches — always rebind when the node or src changed.
    const elChanged = this.boundFilmEl !== video;
    const srcMissing = !video.getAttribute('src') && !video.currentSrc;
    if (elChanged || srcMissing || this.boundPostId !== postId || this.boundSrc !== src) {
      this.boundFilmEl = video;
      this.boundPostId = postId;
      this.boundSrc = src;
      this.startApplied = false;
      this.filmReady = false;
      video.poster = this.thumb || '';
      video.src = src;
      video.load();
    }

    video.muted = !!this.state.muted;
    this.applyStartTime(video);
    this.syncBrowserPipEligibility();

    this.syncing = true;
    try {
      void video.play().then(
        () => {
          this.filmReady = true;
          this.syncBrowserPipEligibility();
        },
        () => {
          // Autoplay may require muted — keep poster floor visible.
        }
      );
    } finally {
      this.syncing = false;
    }
  }

  private applyStartTime(video: HTMLVideoElement): void {
    if (this.startApplied || !this.state.post) return;
    const t = this.catalog.playbackPosition(this.state.post.id);
    if (!Number.isFinite(t) || t < 1) {
      this.startApplied = true;
      return;
    }
    const apply = () => {
      try {
        if (Number.isFinite(video.duration) && video.duration > 0 && t >= video.duration - 1) {
          this.startApplied = true;
          return;
        }
        video.currentTime = t;
        this.startApplied = true;
      } catch {
        // seek may fail until buffered
      }
    };
    if (video.readyState >= 1) apply();
    else {
      const once = () => {
        video.removeEventListener('loadedmetadata', once);
        apply();
      };
      video.addEventListener('loadedmetadata', once);
    }
  }

  private persistPosition(force: boolean): void {
    const video = this.filmRef?.nativeElement;
    const post = this.state.post;
    if (!video || !post) return;
    const t = video.currentTime || 0;
    if (t < 0.5) return;
    if (force) {
      this.catalog.savePlaybackPosition(t, post.id, video.duration);
    } else {
      this.catalog.notePlaybackPosition(t, post.id, video.duration);
    }
  }

  private teardownFilm(): void {
    this.clearPipActionHandler();
    const video = this.filmRef?.nativeElement;
    if (video) {
      try {
        if ('autoPictureInPicture' in video) {
          (video as HTMLVideoElement & { autoPictureInPicture: boolean }).autoPictureInPicture =
            false;
        }
        video.pause();
        video.removeAttribute('src');
        video.load();
      } catch {
        // ignore
      }
    }
    this.boundFilmEl = null;
    this.boundPostId = null;
    this.boundSrc = '';
    this.startApplied = false;
    this.filmReady = false;
    this.inBrowserPip = false;
    try {
      if (typeof navigator !== 'undefined' && navigator.mediaSession) {
        navigator.mediaSession.playbackState = 'none';
        navigator.mediaSession.metadata = null;
      }
    } catch {
      // ignore
    }
  }
}
