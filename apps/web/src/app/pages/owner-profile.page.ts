import { CommonModule } from '@angular/common';
import { ChangeDetectorRef, Component, HostListener, OnInit } from '@angular/core';
import { Router } from '@angular/router';

import { BottomTabsComponent } from '../components/bottom-tabs.component';
import { MatteryaPostCardComponent } from '../components/matterya-post-card.component';
import { MatteryaTopbarComponent } from '../components/matterya-topbar.component';
import { VerifiedBadgeComponent } from '../components/verified-badge.component';
import { MatteryaCopy } from '../core/copy/matterya-copy';
import type { CountryPost } from '../core/models/post.model';
import { AuthService } from '../core/services/auth.service';
import { FollowService } from '../core/services/follow.service';
import { PostsService } from '../core/services/posts.service';
import {
  ProfileService,
  showsVerifiedBadge,
  type Profile,
} from '../core/services/profile.service';
import { displayText, isAdultPost } from '../core/utils/content-sanitize';
import { resolveAvatarUrl, resolveMediaUrl } from '../core/utils/media-url.util';
import { NotificationsUiService } from '../core/services/notifications-ui.service';
import { HubsCatalogService } from '../hubs/hubs-catalog.service';

type LibrarySection = 'posts' | 'savedPosts' | 'savedVideos' | 'savedReels';

/**
 * Pixel port of iOS ProfileView (owner tab) — not the overloaded public profile page.
 */
@Component({
  selector: 'app-owner-profile-page',
  standalone: true,
  imports: [
    CommonModule,
    BottomTabsComponent,
    MatteryaTopbarComponent,
    MatteryaPostCardComponent,
    VerifiedBadgeComponent,
  ],
  template: `
    <div class="profile-shell">
      <app-matterya-topbar
        title="Matterya"
        (search)="openSearch()"
        (notifications)="openNotifications()"
      ></app-matterya-topbar>

      <main class="profile-body" *ngIf="profile; else loadingTpl">
        <section class="header">
          <div class="identity">
            <div class="avatar">
              <img *ngIf="avatar" [src]="avatar" alt="" />
              <span *ngIf="!avatar">{{ initials }}</span>
            </div>
            <div class="identity-text">
              <div class="name-row">
                <div class="name-badge">
                  <div class="display-name" *ngIf="profile.display_name">{{ profile.display_name }}</div>
                  <app-verified-badge *ngIf="verified" [size]="18"></app-verified-badge>
                </div>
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
                    <button type="button" role="menuitem" class="overflow-item" (click)="copyProfileLink()">
                      Copy link
                    </button>
                    <button type="button" role="menuitem" class="overflow-item" (click)="shareProfile()">
                      Share
                    </button>
                    <button type="button" role="menuitem" class="overflow-item" (click)="openSettings(); closeOverflow()">
                      Settings
                    </button>
                  </div>
                </div>
              </div>
              <div class="handle" *ngIf="profile.username">@{{ profile.username }}</div>
              <div class="stats">
                <div class="stat">
                  <div class="stat-val">{{ posts.length }}</div>
                  <div class="stat-lab">Posts</div>
                </div>
                <div class="stat">
                  <div class="stat-val">{{ followers }}</div>
                  <div class="stat-lab">Followers</div>
                </div>
                <div class="stat">
                  <div class="stat-val">{{ following }}</div>
                  <div class="stat-lab">Following</div>
                </div>
              </div>
              <div class="actions desktop-actions">
                <button type="button" class="text-pill" (click)="openEdit()">Edit profile</button>
                <button type="button" class="text-pill" (click)="openSettings()">Settings</button>
                <button type="button" class="text-pill emphasized" (click)="openStudio()">Studio</button>
              </div>
            </div>
          </div>

          <div class="actions mobile-actions">
            <button type="button" class="text-pill" (click)="openEdit()">Edit profile</button>
            <button type="button" class="text-pill" (click)="openSettings()">Settings</button>
            <button type="button" class="text-pill emphasized" (click)="openStudio()">Studio</button>
          </div>

          <p class="bio" *ngIf="bio">{{ bio }}</p>
          <div class="country" *ngIf="profile.country_name && profile.country_name !== 'Unknown'">
            {{ profile.country_name }}
          </div>

          <button type="button" class="text-pill emphasized channel" *ngIf="hasHubVideos" (click)="openMyChannel()">
            {{ hubsChannelLabel }}
          </button>
        </section>

        <div class="lib-chips">
          <button
            type="button"
            class="chip"
            *ngFor="let s of sections"
            [class.active]="section === s.id"
            (click)="setSection(s.id)"
          >
            {{ s.title }}
          </button>
        </div>

        <section class="lib">
          <div class="lib-head">
            <div class="lib-kicker">{{ sectionKicker }}</div>
            <div class="lib-title">{{ sectionTitle }}</div>
          </div>

          <div class="state" *ngIf="loadingPosts">Loading…</div>
          <div class="state" *ngIf="!loadingPosts && !sectionPosts.length">{{ emptyMessage }}</div>

          <!-- Mobile: full post cards -->
          <div class="lib-cards">
            <app-matterya-post-card
              *ngFor="let post of sectionPosts; trackBy: trackById"
              [post]="post"
              [edgeToEdge]="true"
            ></app-matterya-post-card>
          </div>

          <!-- Desktop: IG-style 3-col grid -->
          <div class="posts-grid" *ngIf="!loadingPosts && sectionPosts.length">
            <button
              type="button"
              class="post-tile"
              *ngFor="let post of sectionPosts; trackBy: trackById"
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

      <ng-template #loadingTpl>
        <div class="state">Loading your profile…</div>
      </ng-template>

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
      .profile-shell {
        min-height: 100vh;
        padding-bottom: calc(var(--tabs-safe, 49px) + 16px);
        width: 100%;
      }
      .header {
        padding: 12px var(--m-page-padding, 16px) 18px;
        display: flex;
        flex-direction: column;
        gap: 18px;
      }
      .identity {
        display: flex;
        gap: 22px;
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
        font-size: 22px;
        font-weight: 650;
        flex-shrink: 0;
      }
      .avatar img {
        width: 100%;
        height: 100%;
        object-fit: cover;
      }
      .identity-text {
        flex: 1;
        min-width: 0;
      }
      .name-row {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 8px;
        width: 100%;
      }
      .name-badge {
        display: inline-flex;
        align-items: center;
        gap: 5px;
        min-width: 0;
      }
      .icon-ghost {
        border: 0;
        background: transparent;
        width: 36px;
        height: 36px;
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
        flex-shrink: 0;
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
      .display-name {
        font-family: var(--m-serif);
        font-size: 26px;
        font-weight: 400;
        line-height: 1.15;
        color: var(--m-ink, #2c2825);
      }
      .handle {
        margin-top: 4px;
        font-size: 14px;
        color: var(--m-ink-muted, #948b82);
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
        font-size: 15px;
        font-weight: 700;
      }
      .stat-lab {
        font-size: 11px;
        color: var(--m-ink-muted, #948b82);
        margin-top: 1px;
      }
      .actions {
        display: flex;
        gap: 10px;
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
      .text-pill.channel {
        flex: none;
        width: 100%;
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
      .lib-chips {
        display: flex;
        gap: 8px;
        overflow-x: auto;
        padding: 0 var(--m-page-padding, 16px) 16px;
        scrollbar-width: none;
      }
      .lib-chips::-webkit-scrollbar {
        display: none;
      }
      .chip {
        flex-shrink: 0;
        border: 0;
        background: transparent;
        color: var(--m-ink-muted, #948b82);
        font-size: 12px;
        font-weight: 650;
        text-transform: uppercase;
        padding: 8px 12px;
        cursor: pointer;
        position: relative;
      }
      .chip.active {
        color: var(--m-ink, #2c2825);
      }
      .chip.active::after {
        content: '';
        position: absolute;
        left: 12px;
        right: 12px;
        bottom: 0;
        height: 1px;
        background: var(--m-ink, #2c2825);
      }
      .lib {
        padding-bottom: 24px;
      }
      .lib-head {
        padding: 0 var(--m-page-padding, 16px) 16px;
      }
      .lib-kicker {
        font-family: var(--m-serif);
        font-size: 13px;
        font-weight: 650;
        letter-spacing: 2px;
        text-transform: uppercase;
        color: var(--m-ink-muted, #948b82);
      }
      .lib-title {
        margin-top: 4px;
        font-family: var(--m-serif);
        font-size: 28px;
        font-weight: 400;
        color: var(--m-ink, #2c2825);
      }
      .posts-grid {
        display: none;
      }
      .state {
        padding: 40px 16px;
        text-align: center;
        color: var(--m-ink-muted, #948b82);
      }
      /* Desktop: IG-style profile (~935–980 content) */
      @media (min-width: 900px) {
        .profile-shell {
          background: var(--m-paper, #f8f6f2);
          padding-bottom: 40px;
        }
        .profile-body {
          max-width: var(--m-content-max-wide, 980px);
          margin: 0 auto;
          padding: 0 var(--m-page-padding, 16px);
          width: 100%;
          box-sizing: border-box;
        }
        .header {
          padding: 28px 0 24px;
          gap: 18px;
          border-bottom: 0.5px solid var(--m-divider, #e2ded8);
          background: transparent;
          margin: 0;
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
        .handle {
          font-size: 15px;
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
          max-width: 420px;
        }
        .desktop-actions .text-pill {
          flex: 0 0 auto;
          min-width: 110px;
          padding: 8px 16px;
        }
        .text-pill.channel {
          max-width: 280px;
        }
        .lib-chips {
          padding: 12px 0 0;
          border-bottom: 0.5px solid var(--m-divider, #e2ded8);
          margin: 0;
        }
        .lib {
          display: block;
          background: transparent;
          border: 0;
          border-radius: 0;
          padding-bottom: 48px;
          max-width: none;
          margin: 0;
        }
        .lib-head {
          padding: 20px 0 16px;
        }
        .lib-title {
          font-size: 28px;
        }
        .lib-cards {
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
export class OwnerProfilePageComponent implements OnInit {
  profile: Profile | null = null;
  posts: CountryPost[] = [];
  followers = 0;
  following = 0;
  loadingPosts = false;
  overflowOpen = false;
  section: LibrarySection = 'posts';
  sections: { id: LibrarySection; title: string }[] = [
    { id: 'posts', title: 'Posts' },
    { id: 'savedPosts', title: 'Saved' },
    { id: 'savedVideos', title: 'Videos' },
    { id: 'savedReels', title: 'Sparks' },
  ];

  constructor(
    private auth: AuthService,
    private profiles: ProfileService,
    private postsService: PostsService,
    private follow: FollowService,
    private catalog: HubsCatalogService,
    private router: Router,
    private notificationsUi: NotificationsUiService,
    private cdr: ChangeDetectorRef
  ) {}

  async ngOnInit(): Promise<void> {
    await this.load();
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

  closeOverflow(): void {
    this.overflowOpen = false;
  }

  async copyProfileLink(): Promise<void> {
    this.closeOverflow();
    if (!this.profile) return;
    const slug = this.profile.username || this.profile.user_id;
    const url = `${window.location.origin}/user/${slug}`;
    try {
      await navigator.clipboard.writeText(url);
    } catch {
      // ignore
    }
  }

  async shareProfile(): Promise<void> {
    this.closeOverflow();
    if (!this.profile) return;
    const slug = this.profile.username || this.profile.user_id;
    const url = `${window.location.origin}/user/${slug}`;
    try {
      if (navigator.share) {
        await navigator.share({ title: this.profile.display_name || slug, url });
      } else {
        await navigator.clipboard.writeText(url);
      }
    } catch {
      // cancelled
    }
  }

  readonly hubsChannelLabel = MatteryaCopy.yourChannelOnHubs;

  get avatar(): string | null {
    if (!this.profile) return null;
    return resolveAvatarUrl(this.profile.avatar_url, this.profile.username || this.profile.user_id) || null;
  }

  get initials(): string {
    const n = this.profile?.display_name || this.profile?.username || 'ME';
    return n.slice(0, 2).toUpperCase();
  }

  get verified(): boolean {
    return showsVerifiedBadge(this.profile);
  }

  get bio(): string {
    const raw = String(this.profile?.bio || '');
    // Strip iOS living channel marker if present
    return raw.replace(/__living_channel__\|[^\n]*/g, '').trim();
  }

  get hasHubVideos(): boolean {
    return this.posts.some((p) => this.catalog.isPlayEligible(p));
  }

  setSection(id: LibrarySection): void {
    if (this.section === id) return;
    this.section = id;
    this.paint();
  }

  get sectionPosts(): CountryPost[] {
    switch (this.section) {
      case 'posts':
        return this.posts;
      case 'savedPosts':
        return this.catalog
          .savedVideos(
            this.catalog.currentCatalog.length ? this.catalog.currentCatalog : this.posts
          )
          .filter((p) => !this.catalog.isPlayEligible(p));
      case 'savedVideos':
        return this.catalog.savedVideos(
          this.catalog.currentCatalog.length ? this.catalog.currentCatalog : this.posts
        );
      case 'savedReels':
        return this.catalog
          .reels(this.catalog.currentCatalog.length ? this.catalog.currentCatalog : this.posts)
          .filter((p) => this.catalog.isSaved(p.id));
      default:
        return [];
    }
  }

  get sectionKicker(): string {
    switch (this.section) {
      case 'posts':
        return 'Posts';
      case 'savedPosts':
        return 'Saved posts';
      case 'savedVideos':
        return 'Saved videos';
      case 'savedReels':
        return 'Saved sparks';
    }
  }

  get sectionTitle(): string {
    switch (this.section) {
      case 'posts':
        return "Everything you've shared";
      case 'savedPosts':
        return 'Bookmarks from your feed';
      case 'savedVideos':
        return 'Videos you bookmarked';
      case 'savedReels':
        return 'Sparks you saved';
    }
  }

  get emptyMessage(): string {
    switch (this.section) {
      case 'posts':
        return 'Nothing shared yet. Use Create to post.';
      case 'savedPosts':
        return 'Save posts from the feed to revisit them here.';
      case 'savedVideos':
        return 'Save videos from the feed to watch them later.';
      case 'savedReels':
        return 'Save Sparks to keep them here.';
    }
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
    // Video tiles: prefer any resolvable media URL as a still if thumb missing.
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

  openSearch(): void {
    void this.router.navigate(['/search']);
  }

  openNotifications(): void {
    this.notificationsUi.open();
  }

  openEdit(): void {
    void this.router.navigate(['/edit-profile']);
  }

  openSettings(): void {
    void this.router.navigate(['/settings']);
  }

  openStudio(): void {
    void this.router.navigate(['/studio']);
  }

  openMyChannel(): void {
    if (!this.profile?.user_id) return;
    void this.router.navigate(['/hubs', 'channel', this.profile.user_id]);
  }

  private paint(): void {
    try {
      this.cdr.detectChanges();
    } catch {
      // destroyed
    }
  }

  private async load(): Promise<void> {
    try {
      const user = await this.auth.getUser();
      if (!user?.id) {
        void this.router.navigate(['/auth']);
        return;
      }
      const { meProfile } = await this.profiles.meProfile();
      this.profile = meProfile;
      if (!this.profile) {
        void this.router.navigate(['/profile-setup']);
        return;
      }
      this.paint();

      this.loadingPosts = true;
      this.paint();
      const [posts, counts] = await Promise.all([
        this.postsService.listForAuthor(this.profile.user_id, 40).catch(() => [] as CountryPost[]),
        this.follow.counts(this.profile.user_id).catch(() => ({ followers: 0, following: 0 })),
      ]);
      // Keep Sparks/reels in the Posts grid — filtering them left many profiles empty.
      this.posts = (posts || []).filter(
        (p) => !this.postsService.isMoment(p) && !isAdultPost(p)
      );
      this.followers = counts.followers;
      this.following = counts.following;
    } catch {
      // keep empty
    } finally {
      this.loadingPosts = false;
      this.paint();
    }
  }
}
