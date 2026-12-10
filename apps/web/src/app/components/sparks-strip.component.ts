import { CommonModule } from '@angular/common';
import { ChangeDetectorRef, Component, EventEmitter, Input, OnChanges, Output, SimpleChanges } from '@angular/core';

import { MatteryaCopy } from '../core/copy/matterya-copy';
import type { CountryPost } from '../core/models/post.model';
import { Frame0PosterService } from '../core/services/frame0-poster.service';
import { resolveMediaUrl } from '../core/utils/media-url.util';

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
        <button type="button" class="brand" *ngIf="showsBrand" (click)="brandTap.emit()">
          Matterya&nbsp;<b>Hubs</b>
        </button>
      </div>
      <div class="rail">
        <button
          type="button"
          class="tile"
          *ngFor="let p of posts; trackBy: track"
          (click)="open.emit(p)"
        >
          <!-- iOS: play overlays removed — clean posters / Frame0 only -->
          <img *ngIf="thumb(p)" [src]="thumb(p)" alt="" loading="lazy" decoding="async" />
        </button>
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
      .rail {
        display: flex;
        gap: 10px;
        overflow-x: auto;
        padding: 0 var(--m-feed-text-inset, 16px);
        scrollbar-width: none;
        -webkit-overflow-scrolling: touch;
      }
      .rail::-webkit-scrollbar {
        display: none;
      }
      /* Mobile thumbs stay compact; desktop social rail ~148–168px */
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

  constructor(
    private frame0: Frame0PosterService,
    private cdr: ChangeDetectorRef
  ) {}

  ngOnChanges(changes: SimpleChanges): void {
    if (changes['posts'] && this.posts?.length) {
      void this.frame0.prefetch(this.posts.map((p) => p.id)).then(() => {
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

  /** Image poster only — never fall back to video media_url. */
  thumb(p: CountryPost): string | null {
    const raw = String(p.thumb_url || '').trim();
    if (raw && !raw.startsWith('{') && !raw.startsWith('[')) {
      const url = resolveMediaUrl(raw) || raw;
      if (url && !/\.(mp4|webm|mov|m4v)(\?|#|$)/i.test(url)) return url;
    }
    return this.frame0.url(p.id);
  }
}
