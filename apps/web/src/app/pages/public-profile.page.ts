import { CommonModule } from '@angular/common';
import { ChangeDetectorRef, Component, HostListener, OnInit } from '@angular/core';
import { ActivatedRoute, Router } from '@angular/router';

import { BottomTabsComponent } from '../components/bottom-tabs.component';
import { MatteryaPostCardComponent } from '../components/matterya-post-card.component';
import { VerifiedBadgeComponent } from '../components/verified-badge.component';
import { MatteryaCopy } from '../core/copy/matterya-copy';
import type { CountryPost } from '../core/models/post.model';
import { AuthService } from '../core/services/auth.service';
import { FollowService } from '../core/services/follow.service';
import { MessagesService } from '../core/services/messages.service';
import { PostsService } from '../core/services/posts.service';
import {
  ProfileService,
  showsVerifiedBadge,
  type Profile,
} from '../core/services/profile.service';
import { displayText, isAdultPost } from '../core/utils/content-sanitize';
import { resolveAvatarUrl, resolveMediaUrl } from '../core/utils/media-url.util';
import { HubsCatalogService } from '../hubs/hubs-catalog.service';

/** Pixel port of iOS PublicProfileView — same chrome language as owner profile. */
@Component({
  selector: 'app-public-profile-page',
  standalone: true,
  imports: [CommonModule, BottomTabsComponent, MatteryaPostCardComponent, VerifiedBadgeComponent],
  template: `
    <div class="shell">
      <header class="nav">
        <button type="button" class="nav-btn" (click)="back()" aria-label="Back">←</button>
        <div class="nav-title">{{ profile?.display_name || profile?.username || 'Profile' }}</div>
        <div class="nav-trailing">
          <button type="button" class="nav-btn" (click)="share()" aria-label="Share">↗</button>
          <div class="overflow-wrap" *ngIf="profile">
            <button
              type="button"
              class="nav-btn"
              aria-label="More"
              [attr.aria-expanded]="overflowOpen"
              (click)="toggleOverflow($event)"
            >
              ⋯
            </button>
            <div class="overflow-menu" *ngIf="overflowOpen" (click)="$event.stopPropagation()" role="menu">
              <button type="button" role="menuitem" class="overflow-item" (click)="copyProfileLink()">
                Copy link
              </button>
              <button type="button" role="menuitem" class="overflow-item" (click)="share(); overflowOpen = false">
                Share
              </button>
              <ng-container *ngIf="isOwner; else visitorMenu">
                <button type="button" role="menuitem" class="overflow-item" (click)="goOwnerEdit(); overflowOpen = false">
                  Edit profile
                </button>
                <button type="button" role="menuitem" class="overflow-item" (click)="goOwnerSettings(); overflowOpen = false">
                  Settings
                </button>
              </ng-container>
              <ng-template #visitorMenu>
                <button type="button" role="menuitem" class="overflow-item danger" (click)="reportProfile()">
                  Report
                </button>
                <button type="button" role="menuitem" class="overflow-item danger" (click)="blockProfile()">
                  Block
                </button>
              </ng-template>
            </div>
          </div>
        </div>
      </header>

      <div class="state" *ngIf="loading">Loading…</div>
      <div class="state error" *ngIf="!loading && error">
        <div>{{ error }}</div>
        <button type="button" class="profile-retry" (click)="retryProfile()">Try again</button>
      </div>

      <main *ngIf="!loading && profile as p" class="body">
        <section class="header">
          <div class="identity">
            <div class="avatar">
              <img *ngIf="avatar" [src]="avatar" alt="" />
              <span *ngIf="!avatar">{{ initials }}</span>
            </div>
            <div class="identity-text">
              <div class="name-row">
                <div class="name-badge">
                  <div class="display-name" *ngIf="p.display_name">{{ p.display_name }}</div>
                  <div class="display-name" *ngIf="!p.display_name">Member</div>
                  <app-verified-badge *ngIf="verified" [size]="18"></app-verified-badge>
                </div>
                <button
                  type="button"
                  class="follow-pill"
                  *ngIf="!isOwner && canFollow"
                  [class.on]="viewerFollowing"
                  [disabled]="followBusy"
                  (click)="toggleFollow()"
                >
                  {{ viewerFollowing ? 'Following' : 'Follow' }}
                </button>
              </div>
              <div class="handle" *ngIf="p.username">@{{ p.username }}</div>
              <div class="stats">
                <div class="stat"><div class="stat-val">{{ posts.length }}</div><div class="stat-lab">Posts</div></div>
                <div class="stat"><div class="stat-val">{{ followers }}</div><div class="stat-lab">Followers</div></div>
                <div class="stat"><div class="stat-val">{{ following }}</div><div class="stat-lab">Following</div></div>
              </div>
              <div class="actions desktop-actions" *ngIf="isOwner">
                <button type="button" class="text-pill" (click)="goOwnerEdit()">Edit profile</button>
                <button type="button" class="text-pill" (click)="goOwnerSettings()">Settings</button>
              </div>
              <div class="actions desktop-actions" *ngIf="!isOwner">
                <button type="button" class="text-pill emphasized compact" [disabled]="messageBusy" (click)="message()">
                  {{ messageBusy ? 'Opening…' : 'Message' }}
                </button>
                <button type="button" class="text-pill compact" (click)="share()">Share</button>
              </div>
            </div>
          </div>

          <p class="bio" *ngIf="bio">{{ bio }}</p>
          <div class="country" *ngIf="p.country_name && p.country_name !== 'Unknown'">{{ p.country_name }}</div>

          <button type="button" class="text-pill emphasized channel" *ngIf="hasHubVideos" (click)="openChannel()">
            {{ hubLabel }}
          </button>

          <div class="actions mobile-actions" *ngIf="isOwner">
            <button type="button" class="text-pill" (click)="goOwnerEdit()">Edit profile</button>
            <button type="button" class="text-pill" (click)="goOwnerSettings()">Settings</button>
          </div>
          <div class="actions mobile-actions" *ngIf="!isOwner">
            <button type="button" class="text-pill emphasized compact" [disabled]="messageBusy" (click)="message()">
              {{ messageBusy ? 'Opening…' : 'Message' }}
            </button>
            <button type="button" class="text-pill compact" (click)="share()">Share</button>
          </div>
          <div class="hint error" *ngIf="actionError">{{ actionError }}</div>
        </section>

        <section class="posts">
          <div class="section-kicker">Posts</div>
          <div class="section-title">Shared with the world</div>
          <div class="state" *ngIf="loadingPosts">Loading posts…</div>
          <div class="state" *ngIf="!loadingPosts && !posts.length">No posts yet.</div>

          <div class="posts-cards">
            <app-matterya-post-card
              *ngFor="let post of posts; trackBy: trackById"
              [post]="post"
              [edgeToEdge]="true"
            ></app-matterya-post-card>
          </div>

          <div class="posts-grid" *ngIf="!loadingPosts && posts.length">
            <button
              type="button"
              class="post-tile"
              *ngFor="let post of posts; trackBy: trackById"
              (click)="openPost(post)"
            >
              <img
                *ngIf="postThumb(post) as thumb"
                [src]="thumb"
                alt=""
                loading="lazy"
                (error)="onThumbError($event)"
              />
              <div class="post-tile-fallback" *ngIf="!postThumb(post)">
                <span>{{ postExcerpt(post) }}</span>
              </div>
              <span class="post-tile-badge" *ngIf="postIsVideo(post)" aria-hidden="true">▶</span>
            </button>
          </div>
        </section>
      </main>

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
      .shell {
        min-height: 100vh;
        padding-bottom: calc(var(--tabs-safe, 49px) + 16px);
        width: 100%;
      }
      .nav {
        display: grid;
        grid-template-columns: 44px 1fr auto;
        align-items: center;
        height: calc(44px + env(safe-area-inset-top));
        padding: env(safe-area-inset-top) 8px 0;
        background: var(--m-canvas, #f8f6f2);
        border-bottom: 0.5px solid var(--m-divider, #e2ded8);
        position: sticky;
        top: 0;
        z-index: 20;
      }
      .nav-title {
        text-align: center;
        font-size: 16px;
        font-weight: 650;
        white-space: nowrap;
        overflow: hidden;
        text-overflow: ellipsis;
      }
      .nav-trailing {
        display: flex;
        align-items: center;
        justify-content: flex-end;
        min-width: 44px;
      }
      .nav-btn {
        border: 0;
        background: transparent;
        width: 44px;
        height: 44px;
        font-size: 18px;
        color: var(--m-ink, #2c2825);
        cursor: pointer;
      }
      .overflow-wrap {
        position: relative;
      }
      .overflow-menu {
        position: absolute;
        top: calc(100% - 4px);
        right: 4px;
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
      .profile-retry {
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
      .header {
        padding: 8px var(--m-page-padding, 16px) 20px;
        display: flex;
        flex-direction: column;
        gap: 16px;
      }
      .identity {
        display: flex;
        gap: 20px;
        align-items: center;
      }
      .avatar {
        width: var(--m-avatar-lg, 86px);
        height: var(--m-avatar-lg, 86px);
        max-width: 86px;
        max-height: 86px;
        border-radius: 999px;
        overflow: hidden;
        background: var(--m-canvas-deep, #edeae5);
        border: 0.5px solid var(--m-border, #ddd8d1);
        display: grid;
        place-items: center;
        font-weight: 700;
        flex-shrink: 0;
      }
      .avatar img {
        width: 100%;
        height: 100%;
        object-fit: cover;
      }
      .name-row {
        display: flex;
        align-items: center;
        gap: 10px;
        flex-wrap: wrap;
      }
      .name-badge {
        display: inline-flex;
        align-items: center;
        gap: 5px;
        min-width: 0;
      }
      .display-name {
        font-family: var(--m-serif);
        font-size: 24px;
        font-weight: 400;
        line-height: 1.15;
      }
      .follow-pill {
        border: 0;
        border-radius: 999px;
        padding: 7px 14px;
        font-size: 12px;
        font-weight: 700;
        background: var(--m-ink, #2c2825);
        color: var(--m-paper, #f8f6f2);
        cursor: pointer;
      }
      .follow-pill.on {
        background: var(--m-surface-muted, var(--m-canvas-muted, #f2f0ec));
        color: var(--m-ink-secondary, #6b645d);
        border: 0.5px solid var(--m-border, #ddd8d1);
      }
      .handle {
        font-size: 14px;
        color: var(--m-ink-muted, #948b82);
        margin-top: 4px;
      }
      .stats {
        /* In-flow under name/handle — never the old globe fixed float pill. */
        position: static;
        display: flex;
        gap: 18px;
        margin-top: 10px;
        left: auto;
        right: auto;
        bottom: auto;
        width: auto;
        min-width: 0;
        max-width: none;
        padding: 0;
        border: 0;
        border-radius: 0;
        background: transparent;
        box-shadow: none;
        backdrop-filter: none;
        -webkit-backdrop-filter: none;
        z-index: auto;
      }
      .stat-val {
        font-weight: 700;
        font-size: 15px;
      }
      .stat-lab {
        font-size: 11px;
        color: var(--m-ink-muted, #948b82);
      }
      .bio {
        margin: 0;
        font-size: 15px;
        line-height: 1.45;
        color: var(--m-ink-secondary, #6b645d);
        white-space: pre-wrap;
      }
      .country {
        font-size: 14px;
        font-weight: 500;
        color: var(--m-ink-secondary, #6b645d);
      }
      .actions {
        display: flex;
        gap: 8px;
      }
      .desktop-actions {
        display: none;
      }
      .text-pill {
        flex: 1;
        border: 0.5px solid var(--m-border, #ddd8d1);
        background: var(--m-matte, #f6f3ef);
        border-radius: var(--m-control-radius, 8px);
        padding: 12px 14px;
        font-size: 14px;
        font-weight: 650;
        color: var(--m-ink, #2c2825);
        cursor: pointer;
        text-align: center;
      }
      .text-pill.emphasized {
        border: 0;
        background: var(--m-ink, #2c2825);
        color: var(--m-paper, #f8f6f2);
      }
      .text-pill.compact {
        flex: 0 0 auto;
        padding: 8px 14px;
        font-size: 12px;
      }
      .text-pill.channel {
        flex: none;
        width: 100%;
      }
      .text-pill:disabled {
        opacity: 0.55;
        cursor: not-allowed;
      }
      .posts {
        padding-bottom: 24px;
      }
      .section-kicker {
        font-family: var(--m-serif);
        font-size: 13px;
        font-weight: 650;
        letter-spacing: 2px;
        text-transform: uppercase;
        color: var(--m-ink-muted, #948b82);
        padding: 0 var(--m-page-padding, 16px);
      }
      .section-title {
        font-family: var(--m-serif);
        font-size: 28px;
        font-weight: 400;
        padding: 4px var(--m-page-padding, 16px) 16px;
      }
      .posts-grid {
        display: none;
      }
      .state {
        padding: 40px 16px;
        text-align: center;
        color: var(--m-ink-muted, #948b82);
      }
      .state.error,
      .hint.error {
        color: var(--m-danger, #ea000b);
      }
      .hint {
        font-size: 12px;
      }
      /* Desktop: IG-style public profile */
      @media (min-width: 900px) {
        .shell {
          background: var(--m-paper, #f8f6f2);
          padding-bottom: 40px;
        }
        .body {
          max-width: var(--m-content-max-wide, 980px);
          margin: 0 auto;
          padding: 0 var(--m-page-padding, 16px);
          width: 100%;
          box-sizing: border-box;
        }
        .nav {
          max-width: var(--m-content-max-wide, 980px);
          margin: 0 auto;
          width: 100%;
          box-sizing: border-box;
          padding-left: var(--m-page-padding, 16px);
          padding-right: var(--m-page-padding, 16px);
        }
        .header {
          margin: 0;
          padding: 28px 0 24px;
          gap: 18px;
          border: 0;
          border-bottom: 0.5px solid var(--m-divider, #e2ded8);
          background: transparent;
        }
        .identity {
          gap: 48px;
          align-items: flex-start;
        }
        .avatar {
          width: var(--m-avatar-xl, 150px);
          height: var(--m-avatar-xl, 150px);
          max-width: none;
          max-height: none;
          font-size: 42px;
        }
        .identity-text {
          flex: 1;
          min-width: 0;
          padding-top: 8px;
        }
        .display-name {
          font-size: 28px;
        }
        .stats {
          gap: 36px;
          margin-top: 16px;
        }
        .stat-val {
          font-size: 18px;
        }
        .stat-lab {
          font-size: 13px;
        }
        .mobile-actions {
          display: none;
        }
        .desktop-actions {
          display: flex;
          margin-top: 18px;
          gap: 10px;
        }
        .desktop-actions .text-pill {
          flex: 0 0 auto;
          min-width: 110px;
        }
        .text-pill.channel {
          max-width: 280px;
        }
        .section-kicker,
        .section-title {
          padding-left: 0;
          padding-right: 0;
        }
        .posts-cards {
          display: none;
        }
        .posts-grid {
          display: grid;
          grid-template-columns: repeat(3, minmax(0, 1fr));
          gap: 4px;
          padding: 0 0 24px;
        }
        .post-tile {
          position: relative;
          aspect-ratio: 1;
          border: 0;
          padding: 0;
          margin: 0;
          background: var(--m-canvas-deep, #edeae5);
          overflow: hidden;
          cursor: pointer;
          color: inherit;
        }
        .post-tile img {
          width: 100%;
          height: 100%;
          object-fit: cover;
          display: block;
        }
        .post-tile-fallback {
          width: 100%;
          height: 100%;
          display: grid;
          place-items: center;
          padding: 16px;
          box-sizing: border-box;
          background: var(--m-matte, #f6f3ef);
          border: 0.5px solid var(--m-border, #ddd8d1);
        }
        .post-tile-fallback span {
          font-size: 13px;
          line-height: 1.35;
          color: var(--m-ink-secondary, #6b645d);
          display: -webkit-box;
          -webkit-line-clamp: 5;
          -webkit-box-orient: vertical;
          overflow: hidden;
          text-align: left;
          width: 100%;
        }
        .post-tile-badge {
          position: absolute;
          top: 8px;
          right: 8px;
          width: 22px;
          height: 22px;
          border-radius: 999px;
          background: rgba(44, 40, 37, 0.72);
          color: var(--m-paper, #f8f6f2);
          font-size: 10px;
          display: grid;
          place-items: center;
        }
        .post-tile:hover {
          opacity: 0.92;
        }
      }
    `,
  ],
})
export class PublicProfilePageComponent implements OnInit {
  profile: Profile | null = null;
  posts: CountryPost[] = [];
  loading = true;
  loadingPosts = false;
  error = '';
  actionError = '';
  meId: string | null = null;
  isOwner = false;
  canFollow = false;
  viewerFollowing = false;
  followBusy = false;
  messageBusy = false;
  followers = 0;
  following = 0;
  overflowOpen = false;
  private static readonly BLOCKED_KEY = 'matterya.blocked.authors';

  constructor(
    private route: ActivatedRoute,
    private router: Router,
    private auth: AuthService,
    private profiles: ProfileService,
    private postsService: PostsService,
    private follow: FollowService,
    private messages: MessagesService,
    private catalog: HubsCatalogService,
    private cdr: ChangeDetectorRef
  ) {}

  async ngOnInit(): Promise<void> {
    const slug = this.route.snapshot.paramMap.get('slug') || '';
    await this.load(slug);
  }

  @HostListener('document:click')
  onDocClick(): void {
    if (!this.overflowOpen) return;
    this.overflowOpen = false;
  }

  @HostListener('document:keydown.escape', ['$event'])
  onEscape(event: Event): void {
    if (!this.overflowOpen) return;
    event.preventDefault();
    this.overflowOpen = false;
  }

  toggleOverflow(event: Event): void {
    event.stopPropagation();
    this.overflowOpen = !this.overflowOpen;
  }

  retryProfile(): void {
    const slug = this.route.snapshot.paramMap.get('slug') || this.profile?.username || '';
    void this.load(slug);
  }

  async copyProfileLink(): Promise<void> {
    this.overflowOpen = false;
    if (!this.profile) return;
    const slug = this.profile.username || this.profile.user_id;
    const url = `${window.location.origin}/user/${slug}`;
    try {
      await navigator.clipboard.writeText(url);
    } catch {
      // ignore
    }
  }

  reportProfile(): void {
    this.overflowOpen = false;
    if (!this.profile) return;
    const reason = window.prompt('Report this profile', 'spam')?.trim();
    if (!reason) return;
    this.actionError = 'Thanks — we received your report.';
    this.paint();
  }

  blockProfile(): void {
    this.overflowOpen = false;
    if (!this.profile?.user_id) return;
    try {
      const raw = localStorage.getItem(PublicProfilePageComponent.BLOCKED_KEY);
      const ids = new Set<string>(raw ? (JSON.parse(raw) as string[]) : []);
      ids.add(this.profile.user_id);
      localStorage.setItem(
        PublicProfilePageComponent.BLOCKED_KEY,
        JSON.stringify([...ids])
      );
    } catch {
      // ignore
    }
    this.actionError = 'Blocked. Their posts will be hidden where possible.';
    this.paint();
  }

  get avatar(): string | null {
    if (!this.profile) return null;
    return resolveAvatarUrl(this.profile.avatar_url, this.profile.username || this.profile.user_id) || null;
  }

  get initials(): string {
    const n = this.profile?.display_name || this.profile?.username || 'U';
    return n.slice(0, 2).toUpperCase();
  }

  get bio(): string {
    return String(this.profile?.bio || '')
      .replace(/__living_channel__\|[^\n]*/g, '')
      .trim();
  }

  get verified(): boolean {
    return showsVerifiedBadge(this.profile);
  }

  get hubLabel(): string {
    if (!this.profile) return MatteryaCopy.watchOnHubs;
    if (this.isOwner) return MatteryaCopy.yourChannelOnHubs;
    return MatteryaCopy.personsHubTitle(this.profile.display_name, this.profile.username);
  }

  get hasHubVideos(): boolean {
    return this.posts.some((p) => this.catalog.isPlayEligible(p));
  }

  trackById(_: number, p: CountryPost): string {
    return p.id;
  }

  postThumb(post: CountryPost): string | null {
    const thumb = resolveMediaUrl(post.thumb_url || '');
    if (thumb) return thumb;
    const media = resolveMediaUrl(post.media_url || '');
    const t = String(post.media_type || '').toLowerCase();
    if (t === 'image' || t === 'photo' || t === 'gif') return media || null;
    if (media && /\.(jpe?g|png|webp|gif)(\?|#|$)/i.test(media)) return media;
    return null;
  }

  postIsVideo(post: CountryPost): boolean {
    if (this.postsService.isSpark(post)) return true;
    const t = String(post.media_type || '').toLowerCase();
    return t === 'video' || t === 'reel' || t === 'spark';
  }

  postExcerpt(post: CountryPost): string {
    const body = displayText(post.body || post.title || '');
    return body || 'Post';
  }

  onThumbError(event: Event): void {
    const img = event.target as HTMLImageElement | null;
    if (img) img.style.display = 'none';
  }

  openPost(post: CountryPost): void {
    if (!post?.id) return;
    if (this.postsService.isSpark(post)) {
      const country = post.country_code || 'WORLD';
      void this.router.navigate(['/sparks', country], {
        queryParams: { post: post.id },
        state: { seedPosts: [post], seedCountry: country, fromFeed: false },
      });
      return;
    }
    if (this.catalog.isPlayEligible(post)) {
      void this.router.navigate(['/hubs', 'watch', post.id], {
        state: { post, seedPost: post },
      });
      return;
    }
    void this.router.navigate(['/post', post.id]);
  }

  back(): void {
    if (window.history.length > 1) window.history.back();
    else void this.router.navigate(['/feed']);
  }

  goOwnerEdit(): void {
    void this.router.navigate(['/edit-profile']);
  }

  goOwnerSettings(): void {
    void this.router.navigate(['/settings']);
  }

  openChannel(): void {
    if (!this.profile) return;
    void this.router.navigate(['/hubs', 'channel', this.profile.user_id]);
  }

  async share(): Promise<void> {
    if (!this.profile) return;
    const slug = this.profile.username || this.profile.user_id;
    const url = `${window.location.origin}/user/${slug}`;
    try {
      if (navigator.share) await navigator.share({ title: this.profile.display_name || slug, url });
      else await navigator.clipboard.writeText(url);
    } catch {
      // cancelled
    }
  }

  async toggleFollow(): Promise<void> {
    if (!this.meId || !this.profile || !this.canFollow || this.followBusy) return;
    this.followBusy = true;
    this.actionError = '';
    try {
      if (this.viewerFollowing) {
        await this.follow.unfollow(this.meId, this.profile.user_id);
        this.viewerFollowing = false;
        this.followers = Math.max(0, this.followers - 1);
      } else {
        await this.follow.follow(this.meId, this.profile.user_id);
        this.viewerFollowing = true;
        this.followers += 1;
      }
    } catch (e: any) {
      this.actionError = e?.message || 'Follow failed';
    } finally {
      this.followBusy = false;
      this.paint();
    }
  }

  async message(): Promise<void> {
    if (!this.profile || this.messageBusy) return;
    this.messageBusy = true;
    this.actionError = '';
    try {
      const convo = await this.messages.startConversation(this.profile.user_id);
      const id = (convo as any)?.id || (convo as any)?.conversation_id;
      void this.router.navigate(['/messages'], { queryParams: id ? { c: id } : {} });
    } catch (e: any) {
      this.actionError = e?.message || 'Could not open chat';
    } finally {
      this.messageBusy = false;
      this.paint();
    }
  }

  private paint(): void {
    try {
      this.cdr.detectChanges();
    } catch {
      // destroyed
    }
  }

  private async load(slugRaw: string): Promise<void> {
    this.loading = true;
    this.error = '';
    this.profile = null;
    this.paint();
    try {
      const user = await this.auth.getUser().catch(() => null);
      this.meId = user?.id ?? null;
      const slug = slugRaw.trim().replace(/^@/, '');
      if (!slug) throw new Error('Profile not found.');

      let profile: Profile | null = null;
      const byUsername = await this.profiles.profileByUsername(slug);
      profile = byUsername.profileByUsername ?? null;
      if (!profile) {
        const byId = await this.profiles.profileById(slug);
        profile = byId.profileById ?? null;
      }
      if (!profile) throw new Error('Profile not found.');

      // If this is me, send to owner tab layout.
      if (this.meId && profile.user_id === this.meId) {
        void this.router.navigateByUrl('/profile');
        return;
      }

      this.profile = profile;
      this.isOwner = !!this.meId && profile.user_id === this.meId;
      this.canFollow = !!this.meId && !this.isOwner && !String(profile.user_id).startsWith('user_');
      this.loading = false;
      this.paint();

      this.loadingPosts = true;
      this.paint();
      const [posts, counts, following] = await Promise.all([
        this.postsService.listForAuthor(profile.user_id, 40).catch(() => [] as CountryPost[]),
        this.follow.counts(profile.user_id).catch(() => ({ followers: 0, following: 0 })),
        this.meId && this.canFollow
          ? this.follow.isFollowing(this.meId, profile.user_id).catch(() => false)
          : Promise.resolve(false),
      ]);
      this.posts = (posts || []).filter(
        (p) => !this.postsService.isMoment(p) && !isAdultPost(p)
      );
      this.followers = counts.followers;
      this.following = counts.following;
      this.viewerFollowing = !!following;
    } catch (e: any) {
      this.error = e?.message || 'Profile unavailable';
    } finally {
      this.loading = false;
      this.loadingPosts = false;
      this.paint();
    }
  }
}
