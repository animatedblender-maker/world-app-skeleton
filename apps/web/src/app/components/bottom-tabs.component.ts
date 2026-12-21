import { CommonModule } from '@angular/common';
import {
  ChangeDetectorRef,
  Component,
  ElementRef,
  OnDestroy,
  OnInit,
  ViewChild,
} from '@angular/core';
import { NavigationEnd, Router } from '@angular/router';
import { Subscription } from 'rxjs';

import { AuthService } from '../core/services/auth.service';
import { LocationService } from '../core/services/location.service';
import { NotificationsService } from '../core/services/notifications.service';
import { ProfileService } from '../core/services/profile.service';
import { resolveAvatarUrl } from '../core/utils/media-url.util';
import { PostComposerModalComponent } from './post-composer.modal';

type TabKey = 'feed' | 'anonymous' | 'hubs' | 'messages' | 'profile';

@Component({
  selector: 'app-bottom-tabs',
  standalone: true,
  imports: [CommonModule, PostComposerModalComponent],
  host: {
    '[class.hidden]': 'tabsHidden',
  },
  template: `
    <nav class="bottom-tabs" role="navigation" aria-label="Primary">
      <button
        type="button"
        class="rail-brand"
        aria-label="Matterya Home"
        (click)="goHomeBrand()"
      >
        Matterya
      </button>

      <button
        type="button"
        class="tab-btn"
        aria-label="Feed"
        [class.active]="active === 'feed'"
        (pointerdown)="prefetchTab('feed')"
        (mouseenter)="prefetchTab('feed')"
        (click)="goFeed()"
      >
        <svg class="tab-svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7">
          <path d="M4 10.5L12 4l8 6.5V20a1 1 0 0 1-1 1h-5v-6H10v6H5a1 1 0 0 1-1-1v-9.5z" stroke-linejoin="round" />
        </svg>
        <span class="tab-label">Feed</span>
      </button>

      <button
        type="button"
        class="tab-btn"
        aria-label="Masquerade"
        [class.active]="active === 'anonymous'"
        (pointerdown)="prefetchTab('anonymous')"
        (mouseenter)="prefetchTab('anonymous')"
        (click)="goAnonymous()"
      >
        <!-- iOS MatteryaMasqueradeLogoView — same domino mask geometry; size only differs. -->
        <svg class="tab-svg masquerade-mark" viewBox="0 0 100 100" aria-hidden="true">
          <path
            class="masq-fill"
            d="M6 46 Q5 28 22 22 Q34 12 50 16 Q66 12 78 22 Q95 28 94 46 Q96 58 78 64 Q66 78 50 72 Q34 78 22 64 Q4 58 6 46 Z"
            fill="rgba(254,253,251,0.97)"
            stroke="currentColor"
            stroke-width="6.5"
            stroke-linejoin="round"
          />
          <path
            class="masq-eye"
            d="M21 44 Q32 33 43 44 Q32 54 21 44 Z"
            fill="currentColor"
            opacity="0.9"
          />
          <path
            class="masq-eye"
            d="M57 44 Q68 33 79 44 Q68 54 57 44 Z"
            fill="currentColor"
            opacity="0.9"
          />
          <path
            class="masq-bridge"
            d="M46 36 Q50 32 54 36"
            fill="none"
            stroke="currentColor"
            stroke-width="3.5"
            stroke-linecap="round"
            opacity="0.45"
          />
        </svg>
        <span class="tab-label">Masquerade</span>
      </button>

      <button
        #createBtn
        type="button"
        class="create-btn"
        aria-label="Create"
        [attr.aria-expanded]="createMenuOpen"
        (click)="toggleCreateMenu($event)"
      >
        <span class="create-plus">+</span>
        <span class="tab-label">Create</span>
      </button>

      <button
        type="button"
        class="tab-btn"
        aria-label="Hubs"
        [class.active]="active === 'hubs'"
        (pointerdown)="prefetchTab('hubs')"
        (mouseenter)="prefetchTab('hubs')"
        (click)="goHubs()"
      >
        <!-- Same TV + app-icon mark as the Matterya Hubs header / feed chip. -->
        <span class="hubs-tab-mark" aria-hidden="true">
          <svg class="tab-svg hubs-tv" viewBox="0 0 24 24" fill="none">
            <path d="M7.5 3.2 L8.8 5.6" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/>
            <path d="M16.5 3.1 L15.2 5.6" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/>
            <rect x="3.2" y="4.6" width="17.6" height="12.2" rx="2.4" fill="rgba(254,253,251,0.96)" stroke="currentColor" stroke-width="1.45"/>
            <path d="M11.2 16.8 L10.6 20.2 L13.4 20.2 L12.8 16.8 Z" fill="currentColor"/>
            <path d="M6.5 21.1 Q12 22.4 17.5 21.2" stroke="currentColor" stroke-width="1.55" stroke-linecap="round"/>
          </svg>
          <img
            class="hubs-tab-icon"
            src="assets/matterya-app-icon.png"
            alt=""
            width="10"
            height="10"
            decoding="async"
          />
        </span>
        <span class="tab-label">Hubs</span>
      </button>

      <button
        type="button"
        class="tab-btn"
        aria-label="Messages"
        [class.active]="active === 'messages'"
        (pointerdown)="prefetchTab('messages')"
        (mouseenter)="prefetchTab('messages')"
        (click)="goMessages()"
      >
        <svg class="tab-svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7">
          <path
            d="M5 16.5V7.8A2.3 2.3 0 0 1 7.3 5.5h9.4A2.3 2.3 0 0 1 19 7.8v5.4a2.3 2.3 0 0 1-2.3 2.3H9.2L5 18.5v-2z"
            stroke-linejoin="round"
          />
        </svg>
        <span class="tab-label">Messages</span>
        <span class="tab-dot" *ngIf="messagesUnreadCount > 0"></span>
      </button>

      <button
        type="button"
        class="tab-btn profile-tab"
        aria-label="Profile"
        [class.active]="active === 'profile'"
        (pointerdown)="prefetchTab('profile')"
        (mouseenter)="prefetchTab('profile')"
        (click)="goProfile()"
      >
        <span class="profile-avatar" [class.selected]="active === 'profile'">
          <img
            *ngIf="avatarUrl"
            [src]="avatarUrl"
            alt=""
            (error)="onAvatarError()"
          />
          <span *ngIf="!avatarUrl">{{ avatarInitials }}</span>
        </span>
        <span class="tab-label">Profile</span>
      </button>
    </nav>

    <button
      *ngIf="createMenuOpen"
      type="button"
      class="create-backdrop"
      aria-label="Close create menu"
      (click)="closeCreateMenu()"
    ></button>

    <div
      class="create-sheet"
      *ngIf="createMenuOpen"
      [style.top]="createMenuTop != null ? createMenuTop + 'px' : null"
      role="menu"
      aria-label="Create"
    >
      <div class="create-handle"></div>
      <div class="create-head">
        <div>
          <div class="create-title">Create</div>
        </div>
        <button type="button" class="create-close" (click)="closeCreateMenu()" aria-label="Close">×</button>
      </div>
      <!-- iOS create menu: Post | Hubs video only (no Spark / Moment create). -->
      <button type="button" class="create-row" (click)="create('post')">
        <span class="create-row-title">Post</span>
        <span class="create-row-sub">Share an update</span>
      </button>
      <button type="button" class="create-row" (click)="create('video')">
        <span class="create-row-title">Hubs video</span>
        <span class="create-row-sub">Long-form on Matterya Hubs</span>
      </button>
    </div>

    <app-post-composer-modal
      [open]="postComposerOpen"
      [mode]="postComposerMode"
      (openChange)="onPostComposerOpenChange($event)"
    ></app-post-composer-modal>
  `,
  styles: [
    `
      :host {
        position: fixed;
        left: 0;
        right: 0;
        bottom: 0;
        z-index: 90;
        pointer-events: none;
        transition: transform 180ms ease, opacity 180ms ease;
      }
      :host.hidden {
        transform: translateY(calc(var(--tabs-height, 50px) + env(safe-area-inset-bottom) + 6px));
        opacity: 0;
        pointer-events: none;
      }
      .rail-brand {
        display: none;
      }
      .tab-label {
        display: none;
      }
      .bottom-tabs {
        pointer-events: auto;
        display: grid;
        grid-template-columns: repeat(6, minmax(0, 1fr));
        align-items: center;
        width: 100%;
        margin: 0;
        padding: 2px 4px calc(2px + env(safe-area-inset-bottom));
        min-height: calc(var(--tabs-height, 50px) + env(safe-area-inset-bottom));
        background: rgba(253, 252, 250, 0.96);
        border-top: 0.5px solid var(--m-divider, #e2ded8);
        box-shadow: 0 -8px 24px rgba(44, 40, 37, 0.04);
      }
      .tab-btn {
        border: 0;
        border-radius: 14px;
        background: transparent;
        color: var(--m-ink, #2c2825);
        cursor: pointer;
        padding: 8px 2px;
        position: relative;
        display: grid;
        place-items: center;
        min-height: 44px;
      }
      .tab-btn.active {
        color: var(--m-ink, #2c2825);
      }
      .tab-svg {
        width: 24px;
        height: 24px;
      }
      .tab-btn.active .tab-svg {
        stroke-width: 2;
      }
      .tab-btn .masquerade-mark {
        opacity: 0.72;
      }
      .tab-btn.active .masquerade-mark {
        opacity: 1;
        /* Filled mark — do not bump stroke like outline glyphs. */
        stroke-width: initial;
      }
      .tab-btn.active .masquerade-mark .masq-fill {
        stroke-width: 6.5;
      }
      .hubs-tab-mark {
        position: relative;
        width: 26px;
        height: 26px;
        display: grid;
        place-items: center;
      }
      .hubs-tab-mark .hubs-tv {
        width: 26px;
        height: 26px;
      }
      .hubs-tab-icon {
        position: absolute;
        top: 7px;
        left: 50%;
        width: 10px;
        height: 10px;
        transform: translateX(-50%);
        border-radius: 2px;
        object-fit: cover;
        pointer-events: none;
      }
      .tab-dot {
        position: absolute;
        top: 8px;
        right: calc(50% - 14px);
        width: 8px;
        height: 8px;
        border-radius: 999px;
        background: var(--m-danger, #ea000b);
      }
      .create-btn {
        pointer-events: auto;
        border: 0;
        background: transparent;
        width: 100%;
        height: 48px;
        display: grid;
        place-items: center;
        cursor: pointer;
        transform: translateY(-8px);
        color: var(--m-ink, #2c2825);
      }
      .create-plus {
        width: 36px;
        height: 36px;
        border-radius: 12px;
        display: grid;
        place-items: center;
        font-size: 28px;
        font-weight: 300;
        line-height: 1;
        color: var(--m-ink, #2c2825);
        background: transparent;
      }
      .profile-avatar {
        width: 28px;
        height: 28px;
        border-radius: 999px;
        overflow: hidden;
        display: grid;
        place-items: center;
        background: var(--m-canvas-muted, #f2f0ec);
        font-size: 10px;
        font-weight: 700;
        color: var(--m-ink-secondary, #6b645d);
        border: 1.5px solid transparent;
      }
      .profile-avatar.selected {
        border-color: var(--m-accent, #2c2825);
        width: 26px;
        height: 26px;
      }
      .profile-avatar img {
        width: 100%;
        height: 100%;
        object-fit: cover;
      }
      .create-backdrop {
        position: fixed;
        inset: 0;
        border: 0;
        background: rgba(44, 40, 37, 0.16);
        pointer-events: auto;
        z-index: 91;
      }
      .create-sheet {
        position: fixed;
        left: 0;
        right: 0;
        bottom: 0;
        z-index: 92;
        width: 100%;
        pointer-events: auto;
        background: var(--m-surface, #fefdfb);
        border-radius: 18px 18px 0 0;
        padding: 8px 0 calc(12px + env(safe-area-inset-bottom));
        box-shadow: 0 -16px 40px rgba(44, 40, 37, 0.12);
        border-top: 0.5px solid var(--m-divider, #e2ded8);
        box-sizing: border-box;
      }
      .create-handle {
        width: 36px;
        height: 4px;
        border-radius: 999px;
        background: var(--m-border, #ddd8d1);
        margin: 6px auto 10px;
      }
      .create-head {
        display: flex;
        align-items: flex-start;
        justify-content: space-between;
        padding: 0 20px 10px;
      }
      .create-title {
        font-family: var(--m-serif, 'Iowan Old Style', Palatino, Georgia, serif);
        font-size: 24px;
        color: var(--m-ink, #2c2825);
      }
      .create-sub {
        font-size: 12px;
        color: var(--m-ink-muted, #948b82);
        margin-top: 2px;
      }
      .create-close {
        border: 0;
        background: transparent;
        font-size: 24px;
        color: var(--m-ink-muted, #948b82);
        cursor: pointer;
        line-height: 1;
        width: 36px;
        height: 36px;
      }
      .create-row {
        width: 100%;
        border: 0;
        background: transparent;
        text-align: left;
        padding: 14px 20px;
        cursor: pointer;
        display: grid;
        gap: 2px;
        border-top: 0.5px solid var(--m-divider, #e2ded8);
      }
      .create-row:hover {
        background: rgba(44, 40, 37, 0.04);
      }
      .create-row-title {
        font-size: 16px;
        font-weight: 650;
        color: var(--m-ink, #2c2825);
      }
      .create-row-sub {
        font-size: 12px;
        color: var(--m-ink-muted, #948b82);
      }

      /* Desktop left rail — IG/X proportions, Matterya paper/ink */
      @media (min-width: 900px) {
        :host {
          top: 0;
          bottom: 0;
          left: 0;
          right: auto;
          width: var(--m-sidebar-w, 260px);
          transform: none !important;
          opacity: 1 !important;
          pointer-events: auto;
          border-right: 1px solid var(--m-divider, #e2ded8);
          background: var(--m-paper, #f8f6f2);
          box-shadow: 8px 0 28px rgba(44, 40, 37, 0.04);
          z-index: 40;
        }
        :host.hidden {
          transform: translateX(calc(-1 * var(--m-sidebar-w, 244px) - 8px)) !important;
          opacity: 0 !important;
          pointer-events: none;
        }
        .bottom-tabs {
          display: flex;
          flex-direction: column;
          align-content: stretch;
          gap: 4px;
          height: 100%;
          min-height: 100%;
          padding: 16px 12px 20px;
          border-top: 0;
          box-shadow: none;
          background: transparent;
          width: 100%;
          max-width: none;
          margin: 0;
          border-radius: 0;
          grid-template-columns: none;
          box-sizing: border-box;
        }
        .rail-brand {
          display: block;
          width: 100%;
          border: 0;
          background: transparent;
          text-align: left;
          cursor: pointer;
          font-family: var(--m-serif, 'Iowan Old Style', Palatino, Georgia, serif);
          font-size: 30px;
          font-weight: 400;
          letter-spacing: 0.01em;
          color: var(--m-ink, #2c2825);
          padding: 12px 16px 22px;
          margin-bottom: 6px;
          line-height: 1.15;
          border-radius: 12px;
        }
        .rail-brand:hover {
          background: rgba(44, 40, 37, 0.05);
        }
        .tab-label {
          display: inline;
          font-size: 16px;
          font-weight: 550;
          letter-spacing: 0;
          color: inherit;
        }
        .tab-btn {
          display: flex;
          flex-direction: row;
          align-items: center;
          justify-content: flex-start;
          gap: 16px;
          width: 100%;
          min-height: 52px;
          padding: 12px 16px;
          border-radius: 999px;
          place-items: unset;
        }
        .tab-btn:hover {
          background: rgba(44, 40, 37, 0.07);
        }
        .tab-btn.active {
          background: rgba(44, 40, 37, 0.12);
          font-weight: 700;
        }
        .tab-btn.active .tab-label {
          font-weight: 600;
        }
        .tab-svg {
          width: 25px;
          height: 25px;
          flex-shrink: 0;
        }
        .hubs-tab-mark,
        .hubs-tab-mark .hubs-tv {
          width: 26px;
          height: 26px;
        }
        .tab-dot {
          top: 50%;
          right: 14px;
          transform: translateY(-50%);
        }
        .create-btn {
          display: flex;
          flex-direction: row;
          align-items: center;
          justify-content: flex-start;
          gap: 14px;
          width: 100%;
          height: auto;
          min-height: 50px;
          padding: 12px 14px;
          margin: 8px 0 10px;
          transform: none;
          border-radius: 999px;
          background: var(--m-ink, #2c2825);
          color: var(--m-surface, #fefdfb);
        }
        .create-btn:hover {
          filter: brightness(1.08);
        }
        .create-plus {
          width: 26px;
          height: 26px;
          font-size: 22px;
          border-radius: 8px;
          color: inherit;
          background: rgba(255, 255, 255, 0.1);
        }
        .create-btn .tab-label {
          color: inherit;
          font-weight: 600;
        }
        .profile-tab {
          margin-top: auto;
        }
        .profile-avatar,
        .profile-avatar.selected {
          width: 26px;
          height: 26px;
        }
        .create-backdrop {
          left: var(--m-sidebar-w, 244px);
          background: transparent;
        }
        .create-sheet {
          left: calc(var(--m-sidebar-w, 244px) + 10px);
          right: auto;
          bottom: auto;
          top: 160px;
          transform: none;
          width: min(300px, calc(100vw - var(--m-sidebar-w, 244px) - 28px));
          border-radius: 14px;
          border: 0.5px solid var(--m-border, #ddd8d1);
          box-shadow: 0 12px 40px rgba(44, 40, 37, 0.16);
          padding: 6px 0 10px;
        }
        .create-handle {
          display: none;
        }
        .create-head {
          padding: 8px 16px 6px;
        }
        .create-title {
          font-size: 18px;
        }
        .create-close {
          width: 32px;
          height: 32px;
          font-size: 20px;
        }
        .create-row {
          padding: 12px 16px;
        }
        .create-row-title {
          font-size: 15px;
        }
      }
    `,
  ],
})
export class BottomTabsComponent implements OnInit, OnDestroy {
  @ViewChild('createBtn') createBtn?: ElementRef<HTMLButtonElement>;

  active: TabKey = 'feed';
  messagesUnreadCount = 0;
  tabsHidden = false;
  createMenuOpen = false;
  /** Desktop popover top (px); ignored on mobile bottom sheet. */
  createMenuTop: number | null = null;
  postComposerOpen = false;
  postComposerMode: 'post' | 'hub' = 'post';
  avatarUrl: string | null = null;
  avatarInitials = 'ME';

  private sub?: Subscription;
  private unreadPollTimer: number | null = null;
  private unreadRefreshInFlight = false;
  private lastScrollTop = 0;
  private prefetchedTabs = new Set<TabKey>();
  private scrollHandler = (event: Event) => this.handleScroll(event);
  private resizeHandler = () => this.repositionCreateMenu();
  private openCreateHandler = () => {
    if (!this.createMenuOpen) this.toggleCreateMenu();
  };
  private openPostComposerHandler = () => {
    void this.openPostComposer('post');
  };
  private openHubComposerHandler = () => {
    void this.openPostComposer('hub');
  };
  @ViewChild(PostComposerModalComponent) postComposer?: PostComposerModalComponent;

  constructor(
    private router: Router,
    private location: LocationService,
    private auth: AuthService,
    private notifications: NotificationsService,
    private profiles: ProfileService,
    private cdr: ChangeDetectorRef
  ) {}

  private paint(): void {
    try {
      this.cdr.detectChanges();
    } catch {
      // destroyed
    }
  }

  ngOnInit(): void {
    this.syncActive(this.router.url);
    void this.loadProfileAvatar();
    this.sub = this.router.events.subscribe((event) => {
      if (event instanceof NavigationEnd) {
        this.syncActive(event.urlAfterRedirects || event.url);
        this.createMenuOpen = false;
        this.createMenuTop = null;
        // Re-fetch when returning to app chrome (avatar may have changed on /me).
        if (this.active === 'feed' || this.active === 'profile') {
          void this.loadProfileAvatar();
        }
        this.paint();
      }
    });
    void this.refreshUnreadMessages();
    this.unreadPollTimer = window.setInterval(() => this.refreshUnreadMessages(), 20000);
    window.addEventListener('scroll', this.scrollHandler, true);
    window.addEventListener('resize', this.resizeHandler);
    window.addEventListener('matterya:open-create', this.openCreateHandler);
    window.addEventListener('matterya:open-post-composer', this.openPostComposerHandler);
    window.addEventListener('matterya:open-hub-composer', this.openHubComposerHandler);
    // Idle-warm all primary tabs so the first switch never waits on a chunk.
    this.warmAllTabsIdle();
  }

  ngOnDestroy(): void {
    this.sub?.unsubscribe();
    if (this.unreadPollTimer) {
      window.clearInterval(this.unreadPollTimer);
      this.unreadPollTimer = null;
    }
    window.removeEventListener('scroll', this.scrollHandler, true);
    window.removeEventListener('resize', this.resizeHandler);
    window.removeEventListener('matterya:open-create', this.openCreateHandler);
    window.removeEventListener('matterya:open-post-composer', this.openPostComposerHandler);
    window.removeEventListener('matterya:open-hub-composer', this.openHubComposerHandler);
  }

  /** Left-rail Matterya wordmark → Home (iOS brand → Feed). */
  goHomeBrand(): void {
    this.createMenuOpen = false;
    const onFeed =
      this.router.url === '/' ||
      this.router.url.startsWith('/feed') ||
      this.active === 'feed';
    if (onFeed) {
      try {
        window.scrollTo({ top: 0, behavior: 'smooth' });
        window.dispatchEvent(new CustomEvent('matterya:home-brand-tap'));
      } catch {
        // ignore
      }
      return;
    }
    void this.router.navigate(['/feed']);
  }

  goFeed(): void {
    this.createMenuOpen = false;
    const onFeed =
      this.router.url === '/' ||
      this.router.url.startsWith('/feed') ||
      this.active === 'feed';
    if (onFeed) {
      try {
        window.scrollTo({ top: 0, behavior: 'smooth' });
        window.dispatchEvent(new CustomEvent('matterya:home-brand-tap'));
      } catch {
        // ignore
      }
      return;
    }
    this.jumpTab('feed', ['/feed']);
  }

  goAnonymous(): void {
    this.createMenuOpen = false;
    // Direct route — /masquerade is only a redirect hop.
    this.jumpTab('anonymous', ['/anonymous']);
  }

  goHubs(): void {
    this.createMenuOpen = false;
    this.jumpTab('hubs', ['/hubs']);
  }

  goMessages(): void {
    this.createMenuOpen = false;
    this.jumpTab('messages', ['/messages']);
  }

  goProfile(): void {
    this.createMenuOpen = false;
    this.jumpTab('profile', ['/me']);
  }

  /**
   * Instagram/iOS tab feel: highlight immediately, warm chunk, navigate without
   * waiting for auth/profile network (guard fast-path handles that).
   */
  private jumpTab(tab: TabKey, commands: string[]): void {
    this.active = tab;
    this.paint();
    this.prefetchTab(tab);
    void this.router.navigate(commands);
  }

  /** Warm lazy tab chunks on pointerdown so first switch feels instant. */
  prefetchTab(tab: TabKey): void {
    if (this.prefetchedTabs.has(tab)) return;
    this.prefetchedTabs.add(tab);
    const load =
      tab === 'feed'
        ? import('../pages/feed.page')
        : tab === 'hubs'
          ? import('../pages/hubs.page')
          : tab === 'anonymous'
            ? import('../pages/anonymous.page')
            : tab === 'messages'
              ? import('../pages/messages.page')
              : import('../pages/me.page');
    void load.catch(() => {
      this.prefetchedTabs.delete(tab);
    });
  }

  /** After first paint, warm every primary tab chunk on idle (iOS tab restore). */
  private warmAllTabsIdle(): void {
    const run = () => {
      (['feed', 'hubs', 'anonymous', 'messages', 'profile'] as TabKey[]).forEach((t) =>
        this.prefetchTab(t)
      );
    };
    try {
      const ric = (window as any).requestIdleCallback as
        | ((cb: () => void, opts?: { timeout: number }) => number)
        | undefined;
      if (typeof ric === 'function') {
        ric(run, { timeout: 2500 });
        return;
      }
    } catch {
      // fall through
    }
    window.setTimeout(run, 1200);
  }

  toggleCreateMenu(event?: Event): void {
    event?.stopPropagation();
    this.createMenuOpen = !this.createMenuOpen;
    if (this.createMenuOpen) {
      this.repositionCreateMenu();
    } else {
      this.createMenuTop = null;
    }
  }

  closeCreateMenu(): void {
    this.createMenuOpen = false;
    this.createMenuTop = null;
  }

  private repositionCreateMenu(): void {
    if (!this.createMenuOpen) return;
    if (typeof window === 'undefined' || window.innerWidth < 900) {
      this.createMenuTop = null;
      return;
    }
    const btn = this.createBtn?.nativeElement;
    if (!btn) {
      this.createMenuTop = 160;
      return;
    }
    const rect = btn.getBoundingClientRect();
    const menuH = 280;
    const pad = 12;
    let top = rect.top;
    if (top + menuH > window.innerHeight - pad) {
      top = Math.max(pad, window.innerHeight - menuH - pad);
    }
    this.createMenuTop = Math.round(top);
  }

  create(kind: 'post' | 'video'): void {
    this.createMenuOpen = false;
    this.createMenuTop = null;
    if (kind === 'video') {
      void this.openPostComposer('hub');
      return;
    }
    void this.openPostComposer('post');
  }

  async openPostComposer(mode: 'post' | 'hub' = 'post'): Promise<void> {
    this.createMenuOpen = false;
    this.createMenuTop = null;
    this.postComposerMode = mode;
    this.postComposerOpen = true;
    this.paint();
    // Wait a tick so *ngIf mounts the modal, then prepare profile/country.
    await Promise.resolve();
    await this.postComposer?.prepare(mode);
    this.paint();
  }

  onPostComposerOpenChange(open: boolean): void {
    this.postComposerOpen = open;
    this.paint();
  }

  onAvatarError(): void {
    // Broken storage URL → fall back to generated avatar or initials (never a ? icon).
    if (this.avatarUrl && !this.avatarUrl.includes('dicebear.com')) {
      const seed = this.avatarSeed || this.avatarInitials || 'user';
      this.avatarUrl = resolveAvatarUrl(null, seed) || null;
      this.paint();
      return;
    }
    this.avatarUrl = null;
    this.paint();
  }

  private avatarSeed = '';

  private async loadProfileAvatar(): Promise<void> {
    try {
      const user = await this.auth.getUser();
      if (!user) {
        this.avatarUrl = null;
        this.avatarInitials = 'ME';
        this.paint();
        return;
      }
      const { meProfile } = await this.profiles.meProfile();
      const name =
        meProfile?.display_name ||
        meProfile?.username ||
        user.email?.split('@')[0] ||
        'ME';
      this.avatarInitials = this.initialsFrom(name);
      this.avatarSeed =
        meProfile?.username || meProfile?.user_id || user.id || this.avatarInitials;
      // Always resolve to a usable <img> URL (public storage path or dicebear).
      const resolved = resolveAvatarUrl(
        meProfile?.avatar_url,
        this.avatarSeed
      );
      this.avatarUrl = resolved || null;
      this.paint();
    } catch {
      // keep last known
      this.paint();
    }
  }

  private initialsFrom(name: string): string {
    const cleaned = String(name || '')
      .trim()
      .replace(/[@._-]+/g, ' ')
      .replace(/\s+/g, ' ');
    if (!cleaned) return 'ME';
    const parts = cleaned.split(' ').filter(Boolean);
    if (parts.length >= 2) {
      return (parts[0][0] + parts[1][0]).toUpperCase();
    }
    return cleaned.slice(0, 2).toUpperCase();
  }

  private async refreshUnreadMessages(): Promise<void> {
    if (this.unreadRefreshInFlight) return;
    this.unreadRefreshInFlight = true;
    try {
      const user = await this.auth.getUser();
      if (!user) {
        this.messagesUnreadCount = 0;
        this.paint();
        return;
      }
      const { notifications } = await this.notifications.list(80);
      const unread = (notifications ?? []).filter(
        (notif) => !notif.read_at && String(notif?.type ?? '').toLowerCase() === 'message'
      );
      this.messagesUnreadCount = unread.length;
      this.paint();
    } catch {
      // keep last known
    } finally {
      this.unreadRefreshInFlight = false;
    }
  }

  private syncActive(url: string): void {
    let parsed: URL | null = null;
    try {
      parsed = new URL(url, window.location.origin);
    } catch {}
    const pathname = parsed?.pathname ?? url;

    if (pathname.startsWith('/messages')) {
      this.active = 'messages';
      return;
    }
    if (pathname.startsWith('/me') || pathname.startsWith('/user')) {
      this.active = 'profile';
      return;
    }
    // Sparks is its own surface (opened from Feed) — do not light Hubs as active.
    if (pathname.startsWith('/hubs')) {
      this.active = 'hubs';
      return;
    }
    if (pathname.startsWith('/reels') || pathname.startsWith('/sparks')) {
      this.active = 'feed';
      return;
    }
    if (
      pathname.startsWith('/anonymous') ||
      pathname.startsWith('/masquerade') ||
      pathname.startsWith('/globe') ||
      pathname.startsWith('/globe-cesium')
    ) {
      this.active = 'anonymous';
      return;
    }
    if (pathname.startsWith('/feed') || pathname === '/') {
      this.active = 'feed';
      return;
    }
    if (pathname.startsWith('/search')) {
      this.active = 'feed';
      return;
    }
    this.active = 'feed';
  }

  private handleScroll(event: Event): void {
    if (typeof window !== 'undefined' && window.innerWidth >= 900) {
      this.tabsHidden = false;
      return;
    }
    const target = event.target as HTMLElement | Document | Window | null;
    let current = 0;
    if (target && (target as HTMLElement).scrollTop != null) {
      current = (target as HTMLElement).scrollTop;
    } else {
      current = window.scrollY || document.documentElement.scrollTop || 0;
    }
    const delta = current - this.lastScrollTop;
    if (Math.abs(delta) < 6) return;
    if (delta > 0 && current > 20) {
      this.tabsHidden = true;
      this.createMenuOpen = false;
    } else if (delta < 0) {
      this.tabsHidden = false;
    }
    this.lastScrollTop = current;
  }
}
