import { CommonModule } from '@angular/common';
import {
  ChangeDetectorRef,
  Component,
  ElementRef,
  EventEmitter,
  Input,
  OnChanges,
  Output,
  SimpleChanges,
  ViewChild,
} from '@angular/core';

import { MatteryaCopy } from '../core/copy/matterya-copy';
import type { CountryPost } from '../core/models/post.model';
import { Frame0PosterService } from '../core/services/frame0-poster.service';
import { resolveMediaUrl } from '../core/utils/media-url.util';
import {
  extractMediaObjectKey,
  looksLikeBunnyCDNUrl,
} from '../core/utils/bunny-media.util';

/** Ports iOS SparksHorizontalStrip — same chrome on Feed and Hubs. */
@Component({
  selector: 'app-sparks-strip',
  standalone: true,
  imports: [CommonModule],
  template: `
    <section class="sparks-strip" *ngIf="posts.length">
      <div class="head">
        <div>
          <div class="title">{{ title }}</div>
          <div class="sub">{{ subtitle }}</div>
        </div>
        <div class="head-actions">
          <div class="scroll-btns" aria-hidden="false">
            <button
              type="button"
              class="scroll-btn"
              (click)="scrollRail(-1)"
              aria-label="Scroll sparks left"
            >
              <svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true">
                <path
                  fill="currentColor"
                  d="M15.41 7.41 14 6l-6 6 6 6 1.41-1.41L10.83 12z"
                />
              </svg>
            </button>
            <button
              type="button"
              class="scroll-btn"
              (click)="scrollRail(1)"
              aria-label="Scroll sparks right"
            >
              <svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true">
                <path
                  fill="currentColor"
                  d="M8.59 16.59 10 18l6-6-6-6-1.41 1.41L13.17 12z"
                />
              </svg>
            </button>
          </div>
          <button type="button" class="brand" *ngIf="showsBrand" (click)="brandTap.emit()">
            Matterya&nbsp;<b>Hubs</b>
          </button>
        </div>
      </div>
      <div class="rail-wrap">
        <div class="rail" #rail>
          <button
            type="button"
            class="tile"
            *ngFor="let p of posts; trackBy: track"
            (click)="open.emit(p)"
          >
            <img
              *ngIf="thumb(p) as src"
              [src]="src"
              alt=""
              loading="lazy"
              decoding="async"
              (error)="onThumbError(p, $event)"
            />
            <span class="tile-fallback" *ngIf="!thumb(p)" aria-hidden="true">{{ tileInitial(p) }}</span>
            <span class="tile-play" aria-hidden="true">
              <svg viewBox="0 0 24 24" width="18" height="18">
                <path fill="currentColor" d="M8 5.5v13l11-6.5L8 5.5z" />
              </svg>
            </span>
          </button>
        </div>
      </div>
    </section>
  `,
  styles: [
    `
      .sparks-strip {
        padding: 8px 0 16px;
      }
      .head {
        display: flex;
        align-items: flex-start;
        justify-content: space-between;
        gap: 12px;
        padding: 0 var(--m-feed-text-inset, 16px) 10px;
      }
      .head-actions {
        display: flex;
        align-items: center;
        gap: 8px;
        flex-shrink: 0;
      }
      .title {
        font-size: var(--m-text-lg, 18px);
        font-weight: 650;
        color: var(--m-ink, #2c2825);
        line-height: 1.2;
      }
      .sub {
        font-size: var(--m-text-xs, 11px);
        color: var(--m-ink-muted, #948b82);
        margin-top: 2px;
      }
      .brand {
        border: 0;
        background: transparent;
        font-family: 'Iowan Old Style', Palatino, Georgia, serif;
        font-size: var(--m-text-sm, 13px);
        color: var(--m-ink, #2c2825);
        cursor: pointer;
        white-space: nowrap;
        padding: 0;
        min-height: var(--m-control-h, 44px);
      }
      .brand b {
        font-family: system-ui, -apple-system, sans-serif;
        font-weight: 700;
      }
      .scroll-btns {
        display: none;
        gap: 6px;
      }
      .scroll-btn {
        width: 36px;
        height: 36px;
        border-radius: 999px;
        border: 1px solid var(--m-border, #ddd8d1);
        background: var(--m-surface, #fefdfb);
        color: var(--m-ink, #2c2825);
        display: grid;
        place-items: center;
        cursor: pointer;
        padding: 0;
        box-shadow: 0 4px 12px rgba(44, 40, 37, 0.08);
      }
      .scroll-btn:hover {
        background: var(--m-canvas-muted, #f2f0ec);
      }
      .rail-wrap {
        position: relative;
      }
      .rail {
        display: flex;
        gap: 10px;
        overflow-x: auto;
        padding: 0 var(--m-feed-text-inset, 16px);
        scrollbar-width: none;
        -webkit-overflow-scrolling: touch;
        scroll-behavior: smooth;
      }
      .rail::-webkit-scrollbar {
        display: none;
      }
      .tile {
        flex: 0 0 108px;
        width: 108px;
        aspect-ratio: 9 / 16;
        border: 0;
        padding: 0;
        border-radius: var(--m-card-radius, 12px);
        overflow: hidden;
        background: #171412;
        position: relative;
        cursor: pointer;
      }
      .tile img {
        width: 100%;
        height: 100%;
        object-fit: cover;
        display: block;
      }
      .tile-fallback {
        position: absolute;
        inset: 0;
        display: grid;
        place-items: center;
        background: linear-gradient(160deg, #2c2825 0%, #171412 100%);
        color: rgba(255, 255, 255, 0.72);
        font-size: 28px;
        font-weight: 700;
        letter-spacing: 0.02em;
      }
      .tile-play {
        position: absolute;
        left: 8px;
        bottom: 8px;
        width: 28px;
        height: 28px;
        border-radius: 999px;
        background: rgba(12, 10, 9, 0.55);
        color: #fff;
        display: grid;
        place-items: center;
        pointer-events: none;
      }
      .tile-play svg {
        margin-left: 2px;
      }
      @media (min-width: 900px) {
        .sparks-strip {
          padding: 4px 0 8px;
        }
        .head,
        .rail {
          padding-left: 0;
          padding-right: 0;
        }
        .title {
          font-size: var(--m-text-lg, 20px);
        }
        .sub {
          font-size: var(--m-text-sm, 13px);
        }
        .scroll-btns {
          display: flex;
        }
        .rail {
          gap: 12px;
        }
        .tile {
          flex: 0 0 156px;
          width: 156px;
          border-radius: var(--m-card-radius, 12px);
        }
      }
      @media (min-width: 1280px) {
        .tile {
          flex: 0 0 168px;
          width: 168px;
        }
      }
    `,
  ],
})
export class SparksStripComponent implements OnChanges {
  @Input() posts: CountryPost[] = [];
  @Input() title = MatteryaCopy.sparksForYou;
  @Input() subtitle = 'Swipe the world on Matterya';
  @Input() showsBrand = true;
  @Output() open = new EventEmitter<CountryPost>();
  @Output() brandTap = new EventEmitter<void>();
  @ViewChild('rail') rail?: ElementRef<HTMLElement>;

  /** Broken API thumb_urls we already skipped / are resolving via Frame0. */
  private brokenThumbs = new Set<string>();
  private resolving = new Set<string>();

  constructor(
    private frame0: Frame0PosterService,
    private cdr: ChangeDetectorRef
  ) {}

  tileInitial(p: CountryPost): string {
    const name =
      p?.author?.display_name ||
      p?.author?.username ||
      p?.country_name ||
      'M';
    return String(name).trim().slice(0, 1).toUpperCase() || 'M';
  }

  ngOnChanges(changes: SimpleChanges): void {
    if (changes['posts'] && this.posts?.length) {
      // Drop stale broken marks for ids no longer in the rail.
      const live = new Set(this.posts.map((p) => p.id));
      for (const id of [...this.brokenThumbs]) {
        if (!live.has(id)) this.brokenThumbs.delete(id);
      }
      // Skip pack-key Sparks — Bunny frame0 404 until synced (no /v1/poster storm).
      const needPoster = this.posts
        .filter((p) => p?.id && !extractMediaObjectKey(p.media_url))
        .map((p) => p.id);
      void this.frame0.prefetch(needPoster).then(() => {
        try {
          this.cdr.detectChanges();
        } catch {
          // destroyed
        }
      });
    }
  }

  track(_: number, p: CountryPost): string {
    return p.id;
  }

  scrollRail(direction: -1 | 1): void {
    const el = this.rail?.nativeElement;
    if (!el) return;
    const tile = el.querySelector('.tile') as HTMLElement | null;
    const step = (tile?.offsetWidth || 156) + 12;
    el.scrollBy({ left: direction * step * 2, behavior: 'smooth' });
  }

  /**
   * Strip tile thumbs: YouTube hqdefault from pack path first (private R2 403 /
   * Bunny frame0 404). Then live signed R2. Rail stays image-light.
   */
  thumb(p: CountryPost): string | null {
    const id = p?.id;
    if (!id) return null;

    const yt = this.youtubePackPoster(p);
    if (yt) return yt;

    const fresh = this.frame0.url(id);
    if (fresh && !this.isDeadBunnyFrame0(fresh) && !isExpiredSignedUrl(fresh)) return fresh;

    if (this.brokenThumbs.has(id)) return null;

    const raw = String(p.thumb_url || '').trim();
    if (raw && !raw.startsWith('{') && !raw.startsWith('[')) {
      if (this.isDeadBunnyFrame0(raw) || isExpiredSignedUrl(raw)) {
        this.brokenThumbs.add(id);
        return null;
      }
      // Unsigned bare R2 account host 403s — only accept signed query URLs.
      if (/r2\.cloudflarestorage\.com/i.test(raw) && !/X-Amz-|Signature=/i.test(raw)) {
        this.brokenThumbs.add(id);
        return null;
      }
      const url = resolveMediaUrl(raw) || raw;
      if (
        url &&
        !/\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(url) &&
        !this.isDeadBunnyFrame0(url) &&
        !isExpiredSignedUrl(url)
      ) {
        return url;
      }
      this.brokenThumbs.add(id);
      return null;
    }

    void this.ensureFrame0(id);
    return null;
  }

  private youtubePackPoster(p: CountryPost): string | null {
    const blob =
      typeof p?.media_url === 'object' && p?.media_url
        ? JSON.stringify(p.media_url)
        : String(p?.media_url || p?.thumb_url || '');
    if (!blob) return null;
    const m =
      blob.match(/(?:ShortForm|LongForm)\/[^/"'\s]+\/([a-zA-Z0-9_-]{11})\//i) ||
      blob.match(/\/([a-zA-Z0-9_-]{11})\/video\.mp4/i);
    const ytId = m?.[1];
    if (!ytId || /^\d{10,}$/.test(ytId)) return null;
    return `https://i.ytimg.com/vi/${ytId}/hqdefault.jpg`;
  }

  onThumbError(p: CountryPost, ev: Event): void {
    const id = p?.id;
    if (!id) return;
    this.brokenThumbs.add(id);
    const img = ev.target as HTMLImageElement | null;
    if (img) {
      img.removeAttribute('src');
      img.style.display = 'none';
    }
    // Do not storm /v1/poster for pack-key Sparks (Bunny frame0 404).
    if (extractMediaObjectKey(p.media_url)) return;
    void this.ensureFrame0(id).then((url) => {
      if (!url || !img || this.isDeadBunnyFrame0(url)) return;
      img.style.display = '';
      img.src = url;
      try {
        this.cdr.detectChanges();
      } catch {
        // destroyed
      }
    });
  }

  private isDeadBunnyFrame0(url: string): boolean {
    const u = String(url || '');
    return looksLikeBunnyCDNUrl(u) && /frame0_/i.test(u);
  }

  private async ensureFrame0(postId: string): Promise<string | null> {
    if (this.resolving.has(postId)) return this.frame0.url(postId);
    const cached = this.frame0.url(postId);
    if (cached && !this.isDeadBunnyFrame0(cached)) return cached;
    this.resolving.add(postId);
    try {
      const url = await this.frame0.resolve(postId);
      if (url && this.isDeadBunnyFrame0(url)) return null;
      try {
        this.cdr.detectChanges();
      } catch {
        // destroyed
      }
      return url;
    } finally {
      this.resolving.delete(postId);
    }
  }
}

/** True when an AWS/R2 signed URL is past X-Amz-Expires (or unparsable → treat as stale). */
function isExpiredSignedUrl(url: string): boolean {
  const u = String(url || '');
  if (!/X-Amz-Algorithm=/i.test(u) && !/Signature=/i.test(u)) return false;
  try {
    const parsed = new URL(u);
    const dateRaw =
      parsed.searchParams.get('X-Amz-Date') || parsed.searchParams.get('x-amz-date') || '';
    const expiresRaw =
      parsed.searchParams.get('X-Amz-Expires') || parsed.searchParams.get('Expires') || '';
    if (!dateRaw) {
      // Signed R2 without date — API thumbs are almost always stale; skip.
      return /r2\.cloudflarestorage\.com/i.test(u);
    }
    // X-Amz-Date is YYYYMMDDTHHMMSSZ
    const m = dateRaw.match(
      /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$/i
    );
    if (!m) return /r2\.cloudflarestorage\.com/i.test(u);
    const signedAt = Date.UTC(
      Number(m[1]),
      Number(m[2]) - 1,
      Number(m[3]),
      Number(m[4]),
      Number(m[5]),
      Number(m[6])
    );
    const ttlSec = Math.max(0, Number(expiresRaw) || 0);
    // 60s skew — if past expiry, skip.
    if (ttlSec > 0 && Date.now() > signedAt + ttlSec * 1000 - 60_000) return true;
    // Signed R2 older than 12h without usable expires → skip (common dead thumbs).
    if (!ttlSec && /r2\.cloudflarestorage\.com/i.test(u) && Date.now() - signedAt > 12 * 3600_000) {
      return true;
    }
    return false;
  } catch {
    return /r2\.cloudflarestorage\.com/i.test(u);
  }
}
