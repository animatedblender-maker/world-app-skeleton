import { Component, OnDestroy, OnInit } from '@angular/core';
import { CommonModule } from '@angular/common';
import { Router } from '@angular/router';

import { AuthService } from '../core/services/auth.service';
import { ProfileService } from '../core/services/profile.service';

@Component({
  selector: 'app-me-page',
  standalone: true,
  imports: [CommonModule],
  template: `
    <div class="redirect">
      <div class="card">
        <div class="title">Loading your profile…</div>
        <div class="sub">{{ status }}</div>
        <button
          *ngIf="canRetry"
          type="button"
          class="retry"
          (click)="retry()"
        >
          Try again
        </button>
        <button
          *ngIf="canRetry"
          type="button"
          class="ghost"
          (click)="goHome()"
        >
          Go to Feed
        </button>
      </div>
    </div>
  `,
  styles: [
    `
      :host,
      .redirect {
        position: fixed;
        inset: 0;
        display: grid;
        place-items: center;
        background: var(--m-paper, #f8f6f2);
        color: var(--m-ink, #2c2825);
      }
      .card {
        border-radius: 16px;
        padding: 20px;
        background: var(--m-surface, #fefdfb);
        border: 0.5px solid var(--m-border, #ddd8d1);
        text-align: center;
        width: min(420px, 90vw);
        display: grid;
        gap: 10px;
      }
      .title {
        font-weight: 650;
      }
      .sub {
        font-size: 13px;
        color: var(--m-ink-muted, #948b82);
      }
      .retry,
      .ghost {
        border-radius: 999px;
        padding: 10px 16px;
        font: inherit;
        font-weight: 600;
        cursor: pointer;
      }
      .retry {
        border: 0;
        background: var(--m-ink, #2c2825);
        color: var(--m-paper, #f8f6f2);
      }
      .ghost {
        border: 0.5px solid var(--m-border, #ddd8d1);
        background: transparent;
        color: var(--m-ink, #2c2825);
      }
    `,
  ],
})
export class MePageComponent implements OnInit, OnDestroy {
  status = 'Resolving slug…';
  canRetry = false;
  private cancelled = false;
  private readonly BUDGET_MS = 4000;

  constructor(
    private auth: AuthService,
    private profiles: ProfileService,
    private router: Router
  ) {}

  ngOnInit(): void {
    void this.resolve();
  }

  ngOnDestroy(): void {
    this.cancelled = true;
  }

  retry(): void {
    this.canRetry = false;
    this.status = 'Resolving slug…';
    void this.resolve();
  }

  goHome(): void {
    void this.router.navigateByUrl('/');
  }

  private async resolve(): Promise<void> {
    try {
      const user = await this.withTimeout(
        this.auth.getUser(),
        this.BUDGET_MS,
        null
      );
      if (this.cancelled) return;
      const userId = user?.id;
      if (!userId) {
        this.status = 'Not authenticated. Redirecting to login…';
        await this.router.navigateByUrl('/auth');
        return;
      }

      const { meProfile } = await this.withTimeout(
        this.profiles.meProfile().catch(() => ({ meProfile: null as any })),
        this.BUDGET_MS,
        { meProfile: null }
      );
      if (this.cancelled) return;

      const slug = meProfile?.username?.trim() || userId;
      await this.router.navigate(['/user', slug]);
    } catch (e: any) {
      if (this.cancelled) return;
      this.status = e?.message ?? String(e) ?? 'Could not open your profile.';
      this.canRetry = true;
    }
  }

  private withTimeout<T>(
    promise: Promise<T>,
    ms: number,
    fallback: T
  ): Promise<T> {
    return Promise.race([
      promise,
      new Promise<T>((resolve) => setTimeout(() => resolve(fallback), ms)),
    ]);
  }
}
