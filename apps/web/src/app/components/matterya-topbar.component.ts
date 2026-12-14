import { CommonModule } from '@angular/common';
import { Component, EventEmitter, Input, Output } from '@angular/core';
import { Router } from '@angular/router';

import { NotificationsUiService } from '../core/services/notifications-ui.service';

@Component({
  selector: 'app-matterya-topbar',
  standalone: true,
  imports: [CommonModule],
  template: `
    <header
      class="matterya-topbar"
      [class.over-globe]="overGlobe"
      [class.brand-dup]="isBrandTitle"
    >
      <button type="button" class="topbar-icon" aria-label="Menu" (click)="onMenu()">
        <svg viewBox="0 0 24 24" width="22" height="22" fill="none" stroke="currentColor" stroke-width="1.7">
          <path d="M4 7h16M4 12h16M4 17h16" stroke-linecap="round" />
        </svg>
      </button>

      <!-- Mobile keeps banner brand; tap Matterya → Home (iOS). Desktop rail owns brand. -->
      <button
        *ngIf="isBrandTitle; else plainTitle"
        type="button"
        class="topbar-title is-brand topbar-brand-btn"
        aria-label="Matterya Home"
        (click)="goHome()"
      >
        {{ title }}
      </button>
      <ng-template #plainTitle>
        <div class="topbar-title">{{ title }}</div>
      </ng-template>

      <div class="topbar-actions">
        <button
          *ngIf="showSearch"
          type="button"
          class="topbar-icon"
          aria-label="Search"
          (click)="onSearch()"
        >
          <svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="1.6">
            <circle cx="11" cy="11" r="6.5" />
            <path d="M16.2 16.2L20 20" stroke-linecap="round" />
          </svg>
        </button>
        <button
          *ngIf="showNotifications"
          type="button"
          class="topbar-icon"
          aria-label="Notifications"
          (click)="onNotifications()"
        >
          <svg viewBox="0 0 24 24" width="22" height="22" fill="none" stroke="currentColor" stroke-width="1.5">
            <path d="M6 9a6 6 0 0 1 12 0c0 4 1.5 5.5 1.5 5.5H4.5S6 13 6 9z" stroke-linejoin="round" />
            <path d="M10 18.5a2 2 0 0 0 4 0" stroke-linecap="round" />
          </svg>
          <span class="topbar-badge" *ngIf="unreadCount > 0"></span>
        </button>
      </div>
    </header>
  `,
  styles: [
    `
      :host {
        display: block;
        position: sticky;
        top: 0;
        z-index: 50;
      }
      :host.fixed-host {
        position: fixed;
        left: 0;
        right: 0;
        top: 0;
      }
      .matterya-topbar {
        display: grid;
        grid-template-columns: 44px 1fr auto;
        align-items: center;
        gap: 0;
        min-height: 44px;
        padding: 0 12px;
        padding-top: env(safe-area-inset-top);
        background: rgba(254, 253, 251, 0.92);
        border-bottom: 0.5px solid var(--m-divider, #e2ded8);
        backdrop-filter: blur(14px);
        -webkit-backdrop-filter: blur(14px);
      }
      .matterya-topbar.over-globe {
        background: rgba(254, 253, 251, 0.9);
      }
      .topbar-title {
        text-align: center;
        font-family: var(--m-serif, 'Iowan Old Style', 'Palatino Linotype', Palatino, Georgia, serif);
        font-size: 22px;
        font-weight: 400;
        letter-spacing: 0.5px;
        color: var(--m-ink, #2c2825);
        line-height: 44px;
        min-width: 0;
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
        pointer-events: none;
      }
      .topbar-brand-btn {
        border: 0;
        background: transparent;
        padding: 0;
        margin: 0;
        width: 100%;
        cursor: pointer;
        pointer-events: auto;
        color: inherit;
        font: inherit;
        letter-spacing: inherit;
      }
      .topbar-actions {
        display: flex;
        align-items: center;
        justify-content: flex-end;
        gap: 2px;
        min-width: 88px;
      }
      .topbar-icon {
        position: relative;
        border: 0;
        background: transparent;
        color: var(--m-ink, #2c2825);
        width: var(--m-icon-btn, 44px);
        height: var(--m-icon-btn, 44px);
        display: grid;
        place-items: center;
        cursor: pointer;
        border-radius: 12px;
        padding: 0;
        flex: 0 0 auto;
      }
      .topbar-icon:hover {
        background: rgba(44, 40, 37, 0.05);
      }
      .topbar-icon svg {
        display: block;
      }
      .topbar-badge {
        position: absolute;
        top: 10px;
        right: 10px;
        width: 7px;
        height: 7px;
        border-radius: 999px;
        background: var(--m-danger, #ea000b);
      }
      /* Desktop content header — rail owns nav + brand; circular icon buttons */
      @media (min-width: 900px) {
        .matterya-topbar {
          min-height: 56px;
          height: 56px;
          padding: 0 var(--m-page-padding, 16px);
          padding-top: env(safe-area-inset-top);
          grid-template-columns: 1fr auto;
          background: var(--m-surface, #fefdfb);
          border-bottom: 0.5px solid var(--m-divider, #e2ded8);
          backdrop-filter: none;
          -webkit-backdrop-filter: none;
        }
        .topbar-title {
          text-align: left;
          font-size: 24px;
          line-height: 56px;
          padding-left: 4px;
          pointer-events: auto;
        }
        /* Left rail already shows Matterya — drop duplicate banner brand */
        .topbar-title.is-brand {
          display: none;
        }
        .matterya-topbar.brand-dup {
          grid-template-columns: 1fr auto;
        }
        .topbar-icon[aria-label='Menu'] {
          display: none;
        }
        .topbar-actions {
          min-width: 0;
          gap: 8px;
          margin-left: auto;
        }
        .topbar-icon {
          width: var(--m-icon-btn, 40px);
          height: var(--m-icon-btn, 40px);
          border-radius: 999px;
          background: var(--m-canvas-muted, #f2f0ec);
        }
        .topbar-icon:hover {
          background: var(--m-canvas-deep, #edeae5);
        }
        .topbar-badge {
          top: 8px;
          right: 8px;
        }
      }
      @media (min-width: 1280px) {
        .matterya-topbar {
          min-height: 58px;
          height: 58px;
        }
        .topbar-title {
          font-size: 26px;
          line-height: 58px;
        }
      }
    `,
  ],
})
export class MatteryaTopbarComponent {
  @Input() title = 'Matterya';
  @Input() showSearch = true;
  @Input() showNotifications = true;
  @Input() unreadCount = 0;
  @Input() overGlobe = false;
  @Input() menuMode: 'profile' | 'emit' = 'profile';

  @Output() search = new EventEmitter<void>();
  @Output() notifications = new EventEmitter<void>();
  @Output() menu = new EventEmitter<void>();

  /** True when title is only the product brand (duplicates left-rail wordmark). */
  get isBrandTitle(): boolean {
    return String(this.title || '')
      .trim()
      .toLowerCase() === 'matterya';
  }

  constructor(
    private router: Router,
    private notificationsUi: NotificationsUiService
  ) {}

  goHome(): void {
    const onFeed =
      this.router.url === '/' || this.router.url.startsWith('/feed');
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

  onMenu(): void {
    if (this.menuMode === 'emit') {
      this.menu.emit();
      return;
    }
    void this.router.navigate(['/me']);
  }

  onSearch(): void {
    if (this.search.observed) {
      this.search.emit();
      return;
    }
    void this.router.navigate(['/search']);
  }

  onNotifications(): void {
    if (this.notifications.observed) {
      this.notifications.emit();
      return;
    }
    this.notificationsUi.open();
  }
}
