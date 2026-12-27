import { CommonModule } from '@angular/common';
import {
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
import { feedPhotoUrl } from '../core/utils/feed-media.util';

/**
 * Ports iOS SparksHorizontalStrip — same chrome on Feed and Hubs.
 * Thumbs are honest Matterya/CDN URLs only — never YouTube hqdefault or Frame0.
 */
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
        margin-top: 2px;
        font-size: var(--m-text-sm, 13px);
        color: var(--m-ink-muted, #6b6560);
        line-height: 1.3;
      }
      .brand {
        border: 0;
        background: transparent;
        color: var(--m-ink-muted, #6b6560);
        font-size: 12px;
        font-weight: 500;
        cursor: pointer;
        padding: 4px 0;
        white-space: nowrap;
      }
      .brand b {
        color: var(--m-ink, #2c2825);
        font-weight: 700;
      }
      .scroll-btns {
        display: none;
        gap: 4px;
      }
      @media (min-width: 900px) {
        .scroll-btns {
          display: flex;
        }
      }
      .scroll-btn {
        width: 32px;
        height: 32px;
        border-radius: 999px;
        border: 1px solid var(--m-border, rgba(44, 40, 37, 0.12));
        background: var(--m-surface, #fefdfb);
        color: var(--m-ink, #2c2825);
        display: inline-flex;
        align-items: center;
        justify-content: center;
        cursor: pointer;
        padding: 0;
      }
      .rail-wrap {
        position: relative;
      }
      .rail {
        display: flex;
        gap: 12px;
        overflow-x: auto;
        padding: 0 var(--m-feed-text-inset, 16px) 4px;
        scroll-snap-type: x mandatory;
        -webkit-overflow-scrolling: touch;
        scrollbar-width: none;
      }
      .rail::-webkit-scrollbar {
        display: none;
      }
      .tile {
        flex: 0 0 auto;
        width: 132px;
        height: 196px;
        border: 0;
        border-radius: 14px;
        padding: 0;
        overflow: hidden;
        position: relative;
        background: #1a1714;
        scroll-snap-align: start;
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
        display: flex;
        align-items: center;
        justify-content: center;
        font-size: 42px;
        font-weight: 700;
        color: rgba(254, 253, 251, 0.35);
        background: linear-gradient(160deg, #2c2825 0%, #1a1714 100%);
      }
      .tile-play {
        position: absolute;
        left: 50%;
        top: 50%;
        transform: translate(-50%, -50%);
        width: 36px;
        height: 36px;
        border-radius: 999px;
        background: rgba(0, 0, 0, 0.45);
        color: #fff;
        display: flex;
        align-items: center;
        justify-content: center;
        pointer-events: none;
      }
      @media (min-width: 720px) {
        .tile {
          width: 148px;
          height: 220px;
        }
      }
      @media (min-width: 1100px) {
        .tile {
          width: 168px;
        }
      }
    `,
  ],
})
export class SparksStripComponent implements OnChanges {
  @Input() posts: CountryPost[] = [];
  @Input() title = MatteryaCopy.sparks;
  @Input() subtitle = 'Swipe the world on Matterya';
  @Input() showsBrand = true;
  @Output() open = new EventEmitter<CountryPost>();
  @Output() brandTap = new EventEmitter<void>();
  @ViewChild('rail') rail?: ElementRef<HTMLElement>;

  /** Broken API thumb_urls we already skipped — never invent Frame0/hqdefault. */
  private brokenThumbs = new Set<string>();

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
      const live = new Set(this.posts.map((p) => p.id));
      for (const id of [...this.brokenThumbs]) {
        if (!live.has(id)) this.brokenThumbs.delete(id);
      }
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

  /** Real thumb only — letter tile when missing. Never YouTube/Frame0. */
  thumb(p: CountryPost): string | null {
    const id = p?.id;
    if (!id || this.brokenThumbs.has(id)) return null;
    const url = feedPhotoUrl(p);
    return url || null;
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
  }
}
