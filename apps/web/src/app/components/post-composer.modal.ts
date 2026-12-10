import { CommonModule } from '@angular/common';
import {
  ChangeDetectorRef,
  Component,
  ElementRef,
  EventEmitter,
  HostListener,
  Input,
  OnDestroy,
  Output,
  ViewChild,
} from '@angular/core';
import { FormsModule } from '@angular/forms';
import { Router } from '@angular/router';

import { AuthService } from '../core/services/auth.service';
import { MediaService } from '../core/services/media.service';
import { PostsService } from '../core/services/posts.service';
import { ProfileService } from '../core/services/profile.service';

/**
 * iOS PostComposerView — paper sheet for Create → Post.
 * Text and/or image/video → PostsService.createPost.
 */
@Component({
  selector: 'app-post-composer-modal',
  standalone: true,
  imports: [CommonModule, FormsModule],
  template: `
    <div class="backdrop" *ngIf="open" (click)="requestClose()" role="presentation"></div>
    <section
      class="sheet"
      *ngIf="open"
      role="dialog"
      aria-modal="true"
      [attr.aria-label]="mode === 'hub' ? 'Upload to Hubs' : 'Create post'"
      (click)="$event.stopPropagation()"
    >
      <header class="sheet-head">
        <button type="button" class="ghost" (click)="requestClose()" [disabled]="busy">Cancel</button>
        <div class="sheet-title">{{ mode === 'hub' ? 'Hubs video' : 'New post' }}</div>
        <button
          type="button"
          class="post-btn"
          (click)="submit()"
          [disabled]="busy || !canSubmit"
        >
          {{ busy ? (mode === 'hub' ? 'Uploading…' : 'Posting…') : mode === 'hub' ? 'Publish' : 'Post' }}
        </button>
      </header>

      <div class="sheet-body">
        <div class="meta" *ngIf="countryLabel">
          {{ mode === 'hub' ? 'Publishing to Hubs · ' : 'Posting to ' }}<b>{{ countryLabel }}</b>
        </div>
        <div class="quote-banner" *ngIf="quotePostId">
          Quoting{{ quoteTitle ? ': ' + quoteTitle : ' a post' }}
        </div>
        <div class="state error" *ngIf="error">{{ error }}</div>
        <div class="state ok" *ngIf="feedback">{{ feedback }}</div>

        <textarea
          class="body-input"
          [(ngModel)]="body"
          rows="5"
          maxlength="4000"
          [placeholder]="
            mode === 'hub'
              ? 'Title or description for your video…'
              : quotePostId
                ? 'Add a comment…'
                : 'What is happening in your world?'
          "
          [disabled]="busy"
        ></textarea>

        <div class="media-row">
          <input
            #mediaInput
            type="file"
            [attr.accept]="mode === 'hub' ? 'video/*' : 'image/*,video/*'"
            hidden
            (change)="onMediaPicked($event)"
          />
          <button type="button" class="media-btn" (click)="mediaInput.click()" [disabled]="busy">
            {{ mode === 'hub' ? 'Choose video' : 'Add photo or video' }}
          </button>
          <button
            type="button"
            class="ghost"
            *ngIf="mediaFile"
            (click)="clearMedia()"
            [disabled]="busy"
          >
            Remove
          </button>
        </div>
        <div class="media-error" *ngIf="mediaError">{{ mediaError }}</div>
        <div class="media-preview" *ngIf="mediaPreview">
          <img *ngIf="mediaType === 'image'" [src]="mediaPreview" alt="" />
          <video *ngIf="mediaType === 'video'" [src]="mediaPreview" controls playsinline></video>
          <div class="media-name" *ngIf="mediaFile">{{ mediaFile.name }}</div>
        </div>
      </div>
    </section>
  `,
  styles: [
    `
      .backdrop {
        position: fixed;
        inset: 0;
        z-index: 14000;
        background: rgba(12, 10, 9, 0.45);
      }
      .sheet {
        position: fixed;
        left: 50%;
        top: 50%;
        transform: translate(-50%, -50%);
        z-index: 14001;
        width: min(520px, calc(100vw - 24px));
        max-height: min(88dvh, 720px);
        display: flex;
        flex-direction: column;
        border-radius: 18px;
        background: var(--m-surface, #fefdfb);
        color: var(--m-ink, #2c2825);
        border: 0.5px solid var(--m-border, #ddd8d1);
        box-shadow: 0 24px 64px rgba(44, 40, 37, 0.22);
        overflow: hidden;
      }
      .sheet-head {
        display: grid;
        grid-template-columns: 72px 1fr 72px;
        align-items: center;
        gap: 8px;
        padding: 12px 14px;
        border-bottom: 0.5px solid var(--m-divider, #e2ded8);
      }
      .sheet-title {
        text-align: center;
        font-weight: 700;
        font-size: 16px;
      }
      .ghost,
      .post-btn,
      .media-btn {
        border: 0;
        border-radius: 999px;
        font: inherit;
        font-weight: 650;
        cursor: pointer;
      }
      .ghost {
        background: transparent;
        color: var(--m-ink-muted, #948b82);
        padding: 8px 10px;
      }
      .post-btn {
        background: var(--m-ink, #2c2825);
        color: var(--m-paper, #f8f6f2);
        padding: 8px 12px;
      }
      .post-btn:disabled,
      .media-btn:disabled,
      .ghost:disabled {
        opacity: 0.5;
        cursor: default;
      }
      .sheet-body {
        padding: 14px 16px 18px;
        overflow: auto;
        display: grid;
        gap: 12px;
      }
      .meta {
        font-size: 13px;
        color: var(--m-ink-muted, #948b82);
      }
      .meta b {
        color: var(--m-ink, #2c2825);
        font-weight: 650;
      }
      .quote-banner {
        font-size: 13px;
        font-weight: 650;
        padding: 10px 12px;
        border-radius: 12px;
        background: var(--m-matte, #f0ebe4);
        border: 0.5px solid var(--m-border, #ddd8d1);
        color: var(--m-ink, #2c2825);
      }
      .state {
        font-size: 13px;
      }
      .state.error {
        color: var(--m-danger, #ea000b);
      }
      .state.ok {
        color: var(--m-ink, #2c2825);
      }
      .body-input {
        width: 100%;
        min-height: 120px;
        resize: vertical;
        border-radius: 14px;
        border: 0.5px solid var(--m-border, #ddd8d1);
        background: var(--m-paper, #f8f6f2);
        color: inherit;
        font: inherit;
        font-size: 16px;
        line-height: 1.4;
        padding: 12px 14px;
        box-sizing: border-box;
      }
      .media-row {
        display: flex;
        gap: 8px;
        align-items: center;
        flex-wrap: wrap;
      }
      .media-btn {
        background: var(--m-matte, #f0ebe4);
        color: var(--m-ink, #2c2825);
        padding: 10px 14px;
      }
      .media-error {
        font-size: 12px;
        color: var(--m-danger, #ea000b);
      }
      .media-preview {
        border-radius: 12px;
        overflow: hidden;
        border: 0.5px solid var(--m-border, #ddd8d1);
        background: #111;
      }
      .media-preview img,
      .media-preview video {
        display: block;
        width: 100%;
        max-height: 280px;
        object-fit: contain;
        background: #111;
      }
      .media-name {
        padding: 8px 10px;
        font-size: 12px;
        color: var(--m-ink-muted, #948b82);
        background: var(--m-paper, #f8f6f2);
      }
      @media (max-width: 899px) {
        .sheet {
          left: 0;
          right: 0;
          top: auto;
          bottom: 0;
          transform: none;
          width: 100%;
          max-height: min(92dvh, 860px);
          border-radius: 18px 18px 0 0;
        }
      }
    `,
  ],
})
export class PostComposerModalComponent implements OnDestroy {
  @Input() open = false;
  /** `post` = feed post; `hub` = long-form Hubs upload. */
  @Input() mode: 'post' | 'hub' = 'post';
  @Output() openChange = new EventEmitter<boolean>();
  @Output() posted = new EventEmitter<void>();
  @ViewChild('mediaInput') mediaInput?: ElementRef<HTMLInputElement>;

  body = '';
  busy = false;
  error = '';
  feedback = '';
  countryCode = '';
  countryName = '';
  cityName: string | null = null;
  meId: string | null = null;

  mediaFile: File | null = null;
  mediaPreview = '';
  mediaType: 'image' | 'video' | null = null;
  mediaError = '';

  /** Hubs / Feed “Repost with quote” draft. */
  quotePostId: string | null = null;
  quoteTitle: string | null = null;

  private readonly QUOTE_DRAFT_KEY = 'matterya.share.quote';

  constructor(
    private auth: AuthService,
    private profiles: ProfileService,
    private posts: PostsService,
    private media: MediaService,
    private router: Router,
    private cdr: ChangeDetectorRef
  ) {}

  get countryLabel(): string {
    return this.countryName || this.countryCode || '';
  }

  get canSubmit(): boolean {
    if (!this.meId || !this.countryCode) return false;
    if (this.mode === 'hub') return !!this.mediaFile && this.mediaType === 'video';
    return !!(this.body.trim() || this.mediaFile || this.quotePostId);
  }

  ngOnDestroy(): void {
    this.clearMedia();
  }

  async prepare(nextMode: 'post' | 'hub' = this.mode): Promise<void> {
    this.mode = nextMode;
    this.error = '';
    this.feedback = '';
    this.body = '';
    this.quotePostId = null;
    this.quoteTitle = null;
    this.clearMedia();
    if (this.mode === 'post') this.consumeQuoteDraft();
    try {
      const user = await this.auth.getUser();
      this.meId = user?.id ?? null;
      if (!this.meId) {
        this.error = 'Sign in to post.';
        this.paint();
        return;
      }
      const { meProfile } = await this.profiles.meProfile().catch(() => ({ meProfile: null as any }));
      this.countryCode = String(meProfile?.country_code || '').trim().toUpperCase();
      this.countryName = String(meProfile?.country_name || this.countryCode || '').trim();
      this.cityName = meProfile?.city_name ? String(meProfile.city_name) : null;
      if (!this.countryCode) {
        this.error = 'Finish profile setup (home country) before posting.';
      }
    } catch (e: any) {
      this.error = e?.message || 'Could not load profile.';
    }
    this.paint();
  }

  private consumeQuoteDraft(): void {
    try {
      const raw = sessionStorage.getItem(this.QUOTE_DRAFT_KEY);
      if (!raw) return;
      const parsed = JSON.parse(raw) as {
        postId?: string;
        title?: string;
        at?: number;
      };
      if (parsed.at && Date.now() - Number(parsed.at) > 30 * 60 * 1000) {
        sessionStorage.removeItem(this.QUOTE_DRAFT_KEY);
        return;
      }
      if (!parsed.postId) return;
      this.quotePostId = String(parsed.postId);
      this.quoteTitle = parsed.title ? String(parsed.title) : null;
      sessionStorage.removeItem(this.QUOTE_DRAFT_KEY);
    } catch {
      // ignore
    }
  }

  @HostListener('document:keydown.escape', ['$event'])
  onEscape(event: Event): void {
    if (!this.open || this.busy) return;
    event.preventDefault();
    this.requestClose();
  }

  requestClose(): void {
    if (this.busy) return;
    this.openChange.emit(false);
  }

  onMediaPicked(ev: Event): void {
    const input = ev.target as HTMLInputElement | null;
    const file = input?.files?.[0] || null;
    if (input) input.value = '';
    if (!file) return;

    const isImage = file.type.startsWith('image/');
    const isVideo = file.type.startsWith('video/');
    if (this.mode === 'hub') {
      if (!isVideo) {
        this.mediaError = 'Hubs uploads need a video file.';
        this.paint();
        return;
      }
    } else if (!isImage && !isVideo) {
      this.mediaError = 'Only images or videos are allowed.';
      this.paint();
      return;
    }
    const maxBytes = isVideo ? 40 * 1024 * 1024 : 12 * 1024 * 1024;
    if (file.size > maxBytes) {
      this.mediaError = `File too large. Max ${isVideo ? '40MB' : '12MB'}.`;
      this.paint();
      return;
    }

    this.clearMedia();
    this.mediaFile = file;
    this.mediaType = isVideo ? 'video' : 'image';
    this.mediaPreview = URL.createObjectURL(file);
    this.mediaError = '';
    this.paint();
  }

  clearMedia(): void {
    if (this.mediaPreview) {
      try {
        URL.revokeObjectURL(this.mediaPreview);
      } catch {
        // ignore
      }
    }
    this.mediaFile = null;
    this.mediaPreview = '';
    this.mediaType = null;
    this.mediaError = '';
  }

  async submit(): Promise<void> {
    if (!this.canSubmit || this.busy || !this.meId) return;
    const body = this.body.trim();
    if (this.mode === 'hub') {
      if (!this.mediaFile || this.mediaType !== 'video') {
        this.error = 'Choose a video to publish on Hubs.';
        this.paint();
        return;
      }
    } else if (!body && !this.mediaFile && !this.quotePostId) {
      this.error = 'Add text or media before posting.';
      this.paint();
      return;
    }
    if (!this.countryCode || !this.countryName) {
      this.error = 'Home country missing. Finish profile setup.';
      this.paint();
      return;
    }

    this.busy = true;
    this.error = '';
    this.feedback = '';
    this.paint();

    try {
      let mediaType: string | null = null;
      let mediaUrl: string | null = null;
      if (this.mediaFile) {
        const upload = await this.media.uploadPostMedia(this.mediaFile);
        mediaUrl = upload.publicUrl;
        mediaType =
          this.mediaType ||
          (this.mediaFile.type.startsWith('video/') ? 'video' : 'image');
      }

      const isHub = this.mode === 'hub';
      const created = await this.posts.createPost({
        authorId: this.meId,
        title: isHub ? body.slice(0, 120) || null : null,
        body:
          body ||
          (this.quotePostId
            ? ' '
            : mediaType === 'video'
              ? 'Video'
              : 'Photo'),
        countryCode: this.countryCode,
        countryName: this.countryName,
        cityName: this.cityName,
        mediaType: isHub ? 'video' : mediaType,
        mediaUrl,
        sharedPostId: isHub ? null : this.quotePostId,
        externalRefType: isHub ? 'hub' : null,
        externalRefId: isHub ? 'uploads' : null,
      });

      this.feedback = isHub ? 'Published to Hubs.' : 'Posted.';
      this.quotePostId = null;
      this.quoteTitle = null;
      this.posted.emit();
      this.paint();
      setTimeout(() => {
        this.openChange.emit(false);
        if (isHub) {
          void this.router.navigate(['/hubs', 'watch', created.id], {
            state: { post: created, seedPost: created },
          });
        } else {
          void this.router.navigate(['/post', created.id], {
            state: { post: created, seedPost: created },
          });
        }
      }, 350);
    } catch (e: any) {
      this.error = e?.message || (this.mode === 'hub' ? 'Could not publish.' : 'Could not post.');
    } finally {
      this.busy = false;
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
}
