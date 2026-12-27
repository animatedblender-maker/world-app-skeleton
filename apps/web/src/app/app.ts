import { Component } from '@angular/core';
import { CommonModule } from '@angular/common';
import { NavigationEnd, Router, RouterOutlet } from '@angular/router';
import { filter } from 'rxjs';

import { CallService, IncomingCall } from './core/services/call.service';
import { AuthService } from './core/services/auth.service';
import { MediaSessionService } from './core/services/media-session.service';
import { NotificationEventsService } from './core/services/notification-events.service';
import { NotificationsUiService } from './core/services/notifications-ui.service';
import { RemoteConfigService } from './core/services/remote-config.service';
import { NotificationsOverlayComponent } from './components/notifications-overlay.component';
import { VideoPlayerComponent } from './components/video-player.component';
import { HubsMiniPlayerComponent } from './hubs/components/hubs-mini-player.component';
import { HubsPlaybackService } from './hubs/hubs-playback.service';
import { environment } from '../envirnoments/envirnoment';

@Component({
  selector: 'app-root',
  standalone: true,
  imports: [CommonModule, RouterOutlet, HubsMiniPlayerComponent, NotificationsOverlayComponent],
  template: `
    <router-outlet />
    <app-hubs-mini-player />
    <app-notifications-overlay />
    <button
      type="button"
      class="global-travel"
      *ngIf="showTravelButton"
      aria-label="Travel to a country"
      (click)="openTravelSearch()"
    >
      <span class="global-travel-icon">✈</span>
    </button>
    <div class="global-call" *ngIf="incomingCall && !isMessagesRoute">
      <div class="global-call-card">
        <div class="global-call-title">
          Incoming {{ incomingCall.callType === 'video' ? 'video' : 'voice' }} call
        </div>
        <div class="global-call-actions">
          <button type="button" class="global-call-btn accept" (click)="acceptCall()">Accept</button>
          <button type="button" class="global-call-btn decline" (click)="declineCall()">Decline</button>
        </div>
      </div>
    </div>
  `,
  styles: [
    `
    .global-call{
      position:fixed;
      inset:0;
      display:grid;
      place-items:center;
      background:rgba(5,10,18,0.55);
      backdrop-filter:blur(8px);
      z-index:140;
      padding:16px;
    }
    .global-call-card{
      width:min(92vw, 420px);
      background:rgba(8,16,28,0.96);
      color:#eef6ff;
      border-radius:22px;
      padding:18px;
      box-shadow:0 20px 50px rgba(0,0,0,0.35);
      display:flex;
      flex-direction:column;
      gap:14px;
      align-items:center;
      text-align:center;
    }
    .global-call-title{
      font-size:16px;
      font-weight:700;
    }
    .global-call-actions{
      display:flex;
      gap:12px;
      justify-content:center;
      flex-wrap:wrap;
    }
    .global-call-btn{
      border:0;
      border-radius:16px;
      padding:10px 16px;
      font-weight:600;
      cursor:pointer;
    }
    .global-call-btn.accept{
      background:#2f9d66;
      color:#fff;
    }
    .global-call-btn.decline{
      background:#d84c4c;
      color:#fff;
    }
    .global-travel{
      position: fixed;
      top: calc(env(safe-area-inset-top) + 14px);
      right: 56px;
      width: 34px;
      height: 34px;
      border-radius: 12px;
      border: 0;
      background: transparent;
      color: #f4f7ff;
      display: grid;
      place-items: center;
      cursor: pointer;
      z-index: 120;
      padding: 0;
      transition: opacity 0.2s ease, transform 0.2s ease;
    }
    :host-context(.feed-header-hidden) .global-travel{
      opacity: 0;
      pointer-events: none;
      transform: translateY(-8px);
    }
    .global-travel-icon{
      font-size: 20px;
      line-height: 1;
    }
    @media (max-width: 640px){
      .global-travel{
        top: calc(env(safe-area-inset-top) + 10px);
        right: 48px;
        width: 30px;
        height: 30px;
      }
      .global-travel-icon{
        font-size: 18px;
      }
    }
    `
  ],
})
export class AppComponent {
  incomingCall: IncomingCall | null = null;
  isMessagesRoute = false;
  showTravelButton = false;
  private meId: string | null = null;

  private hushFollowUp: ReturnType<typeof setTimeout> | null = null;

  constructor(
    private callService: CallService,
    private router: Router,
    private auth: AuthService,
    private notificationEvents: NotificationEventsService,
    private notificationsUi: NotificationsUiService,
    private remoteConfig: RemoteConfigService,
    private hubsPlayback: HubsPlaybackService,
    private mediaSession: MediaSessionService
  ) {
    // Keep buildId referenced so production hashes change when it bumps (CDN bust).
    try {
      (window as any).__matteryaBuildId = (environment as { buildId?: string }).buildId || '';
    } catch {
      // ignore
    }
    this.checkForAppUpdate();
    // iOS AppState: refresh remote flags early (kill switches / thin_* / seed).
    void this.remoteConfig.refreshIfNeeded();
    const redirect = new URLSearchParams(window.location.search).get('redirect');
    if (redirect) {
      try {
        window.history.replaceState(null, '', redirect);
        void this.router.navigateByUrl(redirect);
      } catch {}
    }
    this.callService.incoming$.subscribe((call) => {
      this.incomingCall = call;
      // Global incoming banner — hush hubs mini before the user accepts.
      if (call) {
        try {
          this.hubsPlayback.setPlaying(false);
        } catch {
          // ignore
        }
      }
    });
    this.updateRouteFlags(this.router.url);
    this.syncRootBackground(this.router.url);
    this.router.events.pipe(filter((event) => event instanceof NavigationEnd)).subscribe((event) => {
      const nav = event as NavigationEnd;
      this.updateRouteFlags(nav.urlAfterRedirects || nav.url);
      this.syncRootBackground(nav.urlAfterRedirects || nav.url);
      // TabReuse leaves Feed/Sparks/Masquerade <video> alive — hard hush on every hop
      // so overlapping voices cannot follow the user across the app.
      this.hushAllAvForNavigation(nav.urlAfterRedirects || nav.url);
    });
    void this.initNotificationBadge();
  }

  /**
   * iOS MediaPlaybackCoordinator tab hush — pause every player + hubs mini.
   * Immediate hush clears the previous surface; follow-up only on non-AV tabs
   * so Feed/Sparks tip autoplay is not killed 180ms after mount.
   */
  private hushAllAvForNavigation(url: string): void {
    const path = String(url || '').split('?')[0] || '';
    const onHubsWatch = /\/hubs\/watch\//i.test(path);
    const onSparks = /\/sparks|\/reels/i.test(path);
    const onFeed =
      path === '/' || path === '' || path === '/feed' || path.endsWith('/feed');
    const enteringAvSurface = onFeed || onSparks || onHubsWatch;
    try {
      VideoPlayerComponent.hardSilenceAll();
    } catch {
      // ignore
    }
    // Pause continuous Hubs unless we landed on the watch page itself.
    if (!onHubsWatch) {
      try {
        this.hubsPlayback.setPlaying(false);
      } catch {
        // ignore
      }
    }
    // Clear stale ownership so a detached tip cannot re-claim under Masquerade.
    try {
      if (!onFeed) this.mediaSession.releaseFeed();
      if (!onSparks) this.mediaSession.releaseSparks();
      if (!onHubsWatch && !/\/hubs(\/|$)/i.test(path)) this.mediaSession.releaseHubs();
    } catch {
      // ignore
    }
    if (this.hushFollowUp) {
      clearTimeout(this.hushFollowUp);
      this.hushFollowUp = null;
    }
    if (enteringAvSurface) return;
    const hush = () => {
      try {
        VideoPlayerComponent.hardSilenceAll();
      } catch {
        // ignore
      }
    };
    queueMicrotask(hush);
    // Cover VideoPlayer kickFocus timers (120/400) that used to re-unmute Feed under other tabs.
    const passes = [180, 450, 900];
    let i = 0;
    const schedule = () => {
      if (i >= passes.length) {
        this.hushFollowUp = null;
        return;
      }
      const ms = passes[i++];
      this.hushFollowUp = setTimeout(() => {
        hush();
        schedule();
      }, ms);
    };
    schedule();
  }

  private updateRouteFlags(url: string): void {
    this.isMessagesRoute = url.startsWith('/messages');
    // Legacy floating travel/bell removed — topbar owns chrome on every surface.
    this.showTravelButton = false;
  }

  private syncRootBackground(url: string): void {
    if (typeof document === 'undefined') return;
    const root = document.documentElement;
    root.classList.remove('app-bg-globe', 'app-bg-feed', 'app-bg-light', 'app-bg-sparks');
    const themeMeta = document.querySelector('meta[name="theme-color"]') as HTMLMetaElement | null;
    const setTheme = (color: string) => {
      if (themeMeta) themeMeta.setAttribute('content', color);
      document.body.style.backgroundColor = color;
      document.documentElement.style.backgroundColor = color;
    };
    let parsed: URL | null = null;
    try {
      parsed = new URL(url, window.location.origin);
    } catch {}
    const pathname = parsed?.pathname ?? url;
    const isReels = pathname.startsWith('/reels') || pathname.startsWith('/sparks');
    const isHomeFeed =
      pathname === '/' ||
      pathname.startsWith('/feed') ||
      pathname.startsWith('/hubs') ||
      pathname.startsWith('/anonymous') ||
      pathname.startsWith('/masquerade') ||
      pathname.startsWith('/country') ||
      pathname.startsWith('/messages') ||
      pathname.startsWith('/me') ||
      pathname.startsWith('/profile') ||
      pathname.startsWith('/user') ||
      pathname.startsWith('/search') ||
      pathname.startsWith('/post') ||
      pathname.startsWith('/privacy') ||
      pathname.startsWith('/terms') ||
      pathname.startsWith('/legal');


    if (isHomeFeed) {
      root.classList.add('app-bg-feed');
      // Clear any leftover inline overflow locks so paper pages can scroll.
      document.documentElement.style.overflowY = '';
      document.body.style.overflowY = '';
      const computed = getComputedStyle(root).getPropertyValue('--app-bg').trim();
      setTheme(computed || '#f8f6f2');
      return;
    }
    if (isReels) {
      // Instagram web Sparks — white page chrome; film stage stays black in-component.
      root.classList.add('app-bg-sparks');
      setTheme('#ffffff');
      return;
    }
    root.classList.add('app-bg-light');
    const computed = getComputedStyle(root).getPropertyValue('--app-bg').trim();
    setTheme(computed || '#f8f6f2');
  }

  openTravelSearch(): void {
    void this.router.navigate(['/search']);
  }

  private checkForAppUpdate(): void {
    if (typeof window === 'undefined') return;
    const versionUrl = new URL('/version.json', window.location.origin);
    versionUrl.searchParams.set('t', String(Date.now()));
    fetch(versionUrl.toString(), {
      cache: 'no-store',
      headers: { 'cache-control': 'no-cache' },
    })
      .then((res) => (res.ok ? res.json() : null))
      .then((data) => {
        if (!data?.version) return;
        const key = 'matterya_app_version';
        let current: string | null = null;
        try {
          current = window.localStorage.getItem(key);
        } catch {}
        try {
          window.localStorage.setItem(key, data.version);
        } catch {}
      })
      .catch(() => {});
  }

  acceptCall(): void {
    if (!this.incomingCall) return;
    try {
      this.hubsPlayback.setPlaying(false);
    } catch {
      // ignore
    }
    const { conversationId, callType, from, callId, roomName } = this.incomingCall;
    this.callService.clearIncomingCall();
    void this.router.navigate(['/messages'], {
      queryParams: {
        c: conversationId,
        call: callType,
        from,
        callId: callId || null,
        room: roomName || null,
        accept: '1',
      },
    });
  }

  declineCall(): void {
    if (!this.incomingCall) return;
    const { conversationId, callId } = this.incomingCall;
    this.callService.sendSignal('call-decline', conversationId, {
      callId,
      to: this.incomingCall.from,
    });
    this.callService.clearIncomingCall();
  }

  /** Topbar / in-page chrome opens the overlay — no floating global bell. */
  openNotifications(): void {
    this.notificationsUi.open();
  }

  /** Keep realtime notification channel warm for the overlay (no floating badge). */
  private async initNotificationBadge(): Promise<void> {
    try {
      const user = await this.auth.getUser();
      this.meId = user?.id ?? null;
      if (!this.meId) return;
      this.notificationEvents.start(this.meId);
    } catch {
      // ignore
    }
  }
}
