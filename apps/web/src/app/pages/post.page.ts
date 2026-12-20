import { CommonModule } from '@angular/common';
import { ChangeDetectorRef, Component, OnDestroy, OnInit } from '@angular/core';
import { ActivatedRoute, Router } from '@angular/router';

import { BottomTabsComponent } from '../components/bottom-tabs.component';
import { MatteryaPostCardComponent } from '../components/matterya-post-card.component';
import type { CountryPost } from '../core/models/post.model';
import { PostDetailWarmService } from '../core/services/post-detail-warm.service';
import { PostsService } from '../core/services/posts.service';

/**
 * iOS PostDetailView parity: Matterya chrome + same feed card (not legacy post shell).
 */
@Component({
  selector: 'app-post-page',
  standalone: true,
  imports: [CommonModule, MatteryaPostCardComponent, BottomTabsComponent],
  template: `
    <div class="shell m-social-shell">
      <header class="nav">
        <button type="button" class="nav-btn" (click)="goBack()" aria-label="Back">←</button>
        <div class="nav-title">Post</div>
        <span class="nav-spacer"></span>
      </header>

      <main class="body">
        <div class="state" *ngIf="loading && !post">Loading post…</div>
        <div class="state error" *ngIf="!loading && error && !post">{{ error }}</div>
        <div class="state" *ngIf="!loading && !error && !post">Post not found.</div>

        <div class="banners" *ngIf="post">
          <button
            type="button"
            class="banner"
            *ngIf="isHubVideo"
            (click)="openInHubs()"
          >
            Watch on Hubs
          </button>
          <button
            type="button"
            class="banner"
            *ngIf="isSpark"
            (click)="openInSparks()"
          >
            Open in Sparks
          </button>
        </div>

        <app-matterya-post-card
          *ngIf="post"
          [post]="post"
          [edgeToEdge]="true"
          [playGate]="isVideo && !isSpark && !isHubVideo"
          (changed)="onChanged($event)"
          (openSpark)="openInSparks()"
        ></app-matterya-post-card>
      </main>

      <app-bottom-tabs></app-bottom-tabs>
    </div>
  `,
  styles: [
    `
      :host {
        display: block;
        min-height: 100dvh;
        background: var(--m-paper, #f8f6f2);
        color: var(--m-ink, #2c2825);
      }
      .shell {
        min-height: 100dvh;
        display: flex;
        flex-direction: column;
        background: var(--m-paper, #f8f6f2);
      }
      .nav {
        position: sticky;
        top: 0;
        z-index: 20;
        display: grid;
        grid-template-columns: 44px 1fr 44px;
        align-items: center;
        gap: 8px;
        min-height: 52px;
        padding: 8px 12px;
        padding-top: max(8px, env(safe-area-inset-top));
        background: color-mix(in srgb, var(--m-paper, #f8f6f2) 92%, transparent);
        border-bottom: 0.5px solid var(--m-divider, #e2ded8);
        backdrop-filter: blur(14px);
        -webkit-backdrop-filter: blur(14px);
      }
      .nav-btn {
        width: 40px;
        height: 40px;
        border: 0;
        border-radius: 999px;
        background: transparent;
        color: var(--m-ink, #2c2825);
        font: inherit;
        font-size: 22px;
        cursor: pointer;
      }
      .nav-btn:hover {
        background: var(--m-matte, #f0ebe4);
      }
      .nav-title {
        text-align: center;
        font-weight: 700;
        font-size: 16px;
      }
      .nav-spacer {
        width: 40px;
        height: 40px;
      }
      .body {
        flex: 1;
        width: min(100%, var(--m-feed-col-px, 680px));
        margin: 0 auto;
        padding-bottom: calc(72px + env(safe-area-inset-bottom));
      }
      .state {
        padding: 40px 20px;
        text-align: center;
        color: var(--m-ink-muted, #948b82);
        font-size: 14px;
      }
      .state.error {
        color: var(--m-danger, #ea000b);
      }
      .banners {
        display: grid;
        gap: 8px;
        padding: 12px 16px 0;
      }
      .banner {
        border: 0.5px solid var(--m-border, #ddd8d1);
        border-radius: 12px;
        background: var(--m-surface, #fefdfb);
        color: var(--m-ink, #2c2825);
        font: inherit;
        font-weight: 650;
        font-size: 14px;
        padding: 12px 14px;
        cursor: pointer;
        text-align: left;
      }
      .banner:hover {
        background: var(--m-matte, #f0ebe4);
      }
      @media (min-width: 900px) {
        .body {
          padding-bottom: 32px;
        }
      }
    `,
  ],
})
export class PostPageComponent implements OnInit, OnDestroy {
  post: CountryPost | null = null;
  loading = true;
  error = '';
  private cancelled = false;

  constructor(
    private route: ActivatedRoute,
    private router: Router,
    private posts: PostsService,
    private postWarm: PostDetailWarmService,
    private cdr: ChangeDetectorRef
  ) {}

  get isSpark(): boolean {
    return !!this.post && this.posts.isSpark(this.post);
  }

  get isHubVideo(): boolean {
    if (!this.post) return false;
    if (this.isSpark) return false;
    const id = String(this.post.id || '').toLowerCase();
    const type = String(this.post.media_type || '').toLowerCase();
    if (id.startsWith('hub_') || id.startsWith('ia_')) return true;
    if (type === 'video' && (this.post as any).external_ref_type === 'hub') return true;
    return false;
  }

  get isVideo(): boolean {
    if (!this.post) return false;
    const type = String(this.post.media_type || '').toLowerCase();
    return type === 'video' || type === 'reel' || type === 'spark' || !!this.post.media_url;
  }

  ngOnInit(): void {
    const id = (this.route.snapshot.paramMap.get('id') || '').trim();
    void this.load(id);
  }

  ngOnDestroy(): void {
    this.cancelled = true;
  }

  goBack(): void {
    if (window.history.length > 1) {
      window.history.back();
      return;
    }
    void this.router.navigateByUrl('/');
  }

  onChanged(post: CountryPost): void {
    this.post = post;
    this.paint();
  }

  openInSparks(): void {
    if (!this.post) return;
    const country = this.post.country_code || 'WORLD';
    void this.router.navigate(['/sparks', country], {
      queryParams: { post: this.post.id },
      state: { seedPosts: [this.post], seedPost: this.post },
    });
  }

  openInHubs(): void {
    if (!this.post) return;
    void this.router.navigate(['/hubs', 'watch', this.post.id], {
      state: { post: this.post, seedPost: this.post },
    });
  }

  private async load(id: string): Promise<void> {
    if (!id) {
      this.loading = false;
      this.error = 'Missing post id.';
      this.paint();
      return;
    }
    this.loading = true;
    this.error = '';
    this.paint();

    // Instant paint from router state, dwell warm cache, or history.
    const nav = this.router.getCurrentNavigation();
    const statePost =
      (nav?.extras?.state?.['post'] as CountryPost | undefined) ||
      (nav?.extras?.state?.['seedPost'] as CountryPost | undefined) ||
      ((window.history.state || {}) as any)?.post ||
      ((window.history.state || {}) as any)?.seedPost ||
      this.postWarm.peek(id);
    if (statePost?.id && String(statePost.id) === id) {
      this.post = statePost;
      this.postWarm.remember(statePost);
      this.loading = false;
      this.paint();
    }

    try {
      const fetched = await Promise.race([
        this.posts.getPostById(id),
        new Promise<null>((resolve) => setTimeout(() => resolve(null), 12000)),
      ]);
      if (this.cancelled) return;
      if (fetched) {
        this.post = fetched;
        this.postWarm.remember(fetched);
        this.error = '';
      } else if (!this.post) {
        this.error = 'Post not found or couldn’t be loaded.';
      }
    } catch (e: any) {
      if (this.cancelled) return;
      if (!this.post) this.error = e?.message || 'Post unavailable.';
    } finally {
      if (!this.cancelled) {
        this.loading = false;
        this.paint();
      }
    }
  }

  private paint(): void {
    try {
      this.cdr.detectChanges();
    } catch {
      // destroyed
    }
  }
}
