import { CommonModule } from '@angular/common';
import {
  AfterViewChecked,
  ChangeDetectorRef,
  Component,
  ElementRef,
  HostListener,
  OnDestroy,
  OnInit,
  ViewChild,
} from '@angular/core';
import { FormsModule } from '@angular/forms';
import { Router } from '@angular/router';

import { BottomTabsComponent } from '../components/bottom-tabs.component';
import { VideoPlayerComponent } from '../components/video-player.component';
import { MatteryaCopy } from '../core/copy/matterya-copy';
import {
  AnonymousComment,
  AnonymousNotification,
  AnonymousPost,
  AnonymousProfile,
  AnonymousPublicProfilePayload,
  AnonymousService,
  AnonymousSession,
  AnonymousSpace,
  AnonymousSpaceFilter,
  type AnonymousApiError,
} from '../core/services/anonymous.service';
import { Conversation, Message } from '../core/models/messages.model';
import { AuthService } from '../core/services/auth.service';
import { MessagesService } from '../core/services/messages.service';
import { NotificationsUiService } from '../core/services/notifications-ui.service';
import {
  isShareBody,
  parseShare,
  sharePreviewLabel,
} from '../core/utils/message-share.util';
import { displayText } from '../core/utils/content-sanitize';
import { postLooksLikeVideo, resolveMediaUrl } from '../core/utils/media-url.util';

type Phase =
  | 'loading'
  | 'unauthenticated'
  | 'under18'
  | 'missing_birthdate'
  | 'need_attest'
  | 'need_username'
  | 'welcomeLetter'
  | 'pickSpaces'
  | 'suspended'
  | 'offline'
  | 'ready';

type ShellTab = 'spaces' | 'feed' | 'inbox' | 'me';
type View =
  | { kind: 'shell' }
  | { kind: 'space'; slug: string }
  | { kind: 'post'; id: string; spaceSlug?: string }
  | { kind: 'profile'; username: string }
  | { kind: 'dm'; conversationId: string }
  | { kind: 'create_space' };

const SPACE_FILTERS: Array<{ id: AnonymousSpaceFilter; title: string }> = [
  { id: 'for_you', title: 'For You' },
  { id: 'popular', title: 'Popular' },
  { id: 'newest', title: 'Newest' },
  { id: 'joined', title: 'Joined' },
  { id: 'free', title: 'Free' },
  { id: 'paid', title: 'Paid' },
];

/** iOS AnonymousStore UserDefaults keys (exact names). */
const WILDE_SEEN_KEY = 'matterya.anonymous.wildeSeen.v1';
const WELCOME_LETTER_SEEN_KEY = 'matterya.anonymous.welcomeLetterSeen.v1';
const SPACES_ONBOARDING_SEEN_KEY = 'matterya.anonymous.spacesOnboardingSeen.v1';

@Component({
  selector: 'app-anonymous-page',
  standalone: true,
  imports: [CommonModule, FormsModule, BottomTabsComponent, VideoPlayerComponent],
  template: `
    <div class="anon-shell m-social-shell">
      <ng-template #masqMedia let-p="post" let-detail="detail">
        <div
          class="post-media"
          *ngIf="postMediaSrc(p) as src"
          [class.is-detail]="detail"
          [class.is-image]="postHasImage(p)"
          [class.is-video]="postHasVideo(p)"
          [class.is-playing]="postHasVideo(p) && (detail ? playingMasqPostId === p.id : playingMasqPostId === p.id)"
          (click)="$event.stopPropagation()"
        >
          <img
            *ngIf="postHasImage(p)"
            class="post-media-img"
            [class.zoomable]="true"
            [src]="src"
            alt=""
            loading="lazy"
            decoding="async"
            (error)="onPostMediaError(p, $event)"
            (click)="openImageLightbox(src); $event.stopPropagation()"
          />
          <ng-container *ngIf="postHasVideo(p)">
            <!-- Feed + detail: poster until Play — mounting the player must not grow the card. -->
            <app-video-player
              *ngIf="playingMasqPostId === p.id"
              class="masq-inline-player"
              [src]="src"
              [poster]="postPosterSrc(p)"
              [adPlacement]="'video'"
              [adPostId]="p.id"
              [tapBehavior]="'toggle'"
              [showsControls]="true"
              [showSparkTimeline]="true"
              [showPlaybackRate]="true"
              [allowsFullscreen]="true"
              [loop]="true"
              [pauseWhenOutOfView]="true"
              [initialMuted]="false"
            ></app-video-player>
            <button
              *ngIf="playingMasqPostId !== p.id"
              type="button"
              class="masq-video-poster"
              (click)="playMasqVideo(p); $event.stopPropagation()"
              aria-label="Play video"
            >
              <img
                *ngIf="postPosterSrc(p) as poster"
                [src]="poster"
                alt=""
                loading="lazy"
                (error)="onPostMediaError(p, $event)"
              />
              <span class="masq-video-play" aria-hidden="true">▶</span>
            </button>
          </ng-container>
        </div>
      </ng-template>

      <header class="anon-top">
        <div class="anon-top-row">
          <!-- Leading slot always reserved so brand stays centered and actions never overlay. -->
          <div class="anon-top-leading">
            <button
              *ngIf="view.kind !== 'shell'"
              type="button"
              class="icon-btn"
              aria-label="Back"
              (click)="goBack()"
            >
              ‹
            </button>
          </div>
          <div class="anon-brand">
            <!-- iOS MasqueradeBrandMark: logo + wordmark; chip sits to the right of the title. -->
            <div class="anon-title-row" *ngIf="view.kind === 'shell' && phase === 'ready'; else plainTitle">
              <svg class="masquerade-logo" viewBox="0 0 100 100" aria-hidden="true" width="26" height="26">
                <path
                  d="M6 46 Q5 28 22 22 Q34 12 50 16 Q66 12 78 22 Q95 28 94 46 Q96 58 78 64 Q66 78 50 72 Q34 78 22 64 Q4 58 6 46 Z"
                  fill="rgba(254,253,251,0.97)"
                  stroke="currentColor"
                  stroke-width="6.5"
                  stroke-linejoin="round"
                />
                <path d="M21 44 Q32 33 43 44 Q32 54 21 44 Z" fill="currentColor" opacity="0.9" />
                <path d="M57 44 Q68 33 79 44 Q68 54 57 44 Z" fill="currentColor" opacity="0.9" />
                <path
                  d="M46 36 Q50 32 54 36"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="3.5"
                  stroke-linecap="round"
                  opacity="0.45"
                />
              </svg>
              <div class="anon-title">{{ headerTitle }}</div>
              <span class="anon-chip" *ngIf="phase === 'ready'">{{ copy.anonymousModeChip }}</span>
            </div>
            <ng-template #plainTitle>
              <div class="anon-title">{{ headerTitle }}</div>
            </ng-template>
          </div>
          <div class="anon-top-actions" *ngIf="phase === 'ready'; else topActionsSpacer">
            <button
              *ngIf="view.kind === 'shell'"
              type="button"
              class="icon-btn"
              aria-label="Search"
              [attr.aria-expanded]="searchPanelOpen"
              (click)="toggleSearchPanel()"
            >
              <svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="1.6" aria-hidden="true">
                <circle cx="11" cy="11" r="6.5" />
                <path d="M16.5 16.5L21 21" stroke-linecap="round" />
              </svg>
            </button>
            <button
              *ngIf="view.kind === 'shell'"
              type="button"
              class="icon-btn"
              aria-label="Create"
              (click)="toggleMasqueradeCreate()"
            >
              +
            </button>
            <button
              type="button"
              class="icon-btn"
              aria-label="Notifications"
              (click)="openNotifications()"
            >
              <svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="1.5">
                <path d="M6 9a6 6 0 0 1 12 0c0 4 1.5 5.5 1.5 5.5H4.5S6 13 6 9z" stroke-linejoin="round" />
                <path d="M10 18.5a2 2 0 0 0 4 0" stroke-linecap="round" />
              </svg>
              <span class="icon-dot" *ngIf="inboxUnreadTotal > 0"></span>
            </button>
          </div>
          <ng-template #topActionsSpacer>
            <div class="anon-top-actions" aria-hidden="true"></div>
          </ng-template>
        </div>

        <div class="wilde" *ngIf="showWildeEpigraph">
          <p class="wilde-quote">{{ copy.anonymousWildeQuote }}</p>
          <p class="wilde-attr">{{ copy.anonymousWildeAttribution }}</p>
        </div>

        <nav class="shell-tabs" *ngIf="phase === 'ready' && view.kind === 'shell'">
          <button
            type="button"
            class="shell-tab"
            *ngFor="let t of shellTabs"
            [class.active]="shellTab === t.id && !searchPanelOpen"
            (click)="setShellTab(t.id)"
          >
            {{ t.title }}
            <span class="tab-dot" *ngIf="t.id === 'inbox' && inboxUnreadTotal > 0"></span>
          </button>
        </nav>

        <div
          class="masq-search-panel"
          *ngIf="phase === 'ready' && view.kind === 'shell' && searchPanelOpen"
        >
          <label class="masq-search-field">
            <span class="sr-only">{{ copy.anonymousSearchTitle }}</span>
            <input
              #masqSearchInput
              type="search"
              [(ngModel)]="searchQuery"
              (ngModelChange)="onSearchQueryChange($event)"
              placeholder="Search people, Spaces, posts"
              autocomplete="off"
              enterkeyhint="search"
            />
            <button
              type="button"
              class="masq-search-clear"
              *ngIf="searchQuery.trim()"
              aria-label="Clear search"
              (click)="clearSearchQuery()"
            >
              ×
            </button>
          </label>
        </div>
      </header>

      <div class="masq-create-sheet" *ngIf="masqueradeCreateOpen" role="menu" aria-label="Create">
        <button type="button" class="masq-create-backdrop" aria-label="Close" (click)="masqueradeCreateOpen = false"></button>
        <div class="masq-create-panel">
          <div class="masq-create-title">{{ copy.anonymousCreateMenuTitle }}</div>
          <button type="button" class="masq-create-row" (click)="masqueradeCreateOpen = false; openCreateSpace()">
            {{ copy.anonymousCreateSpace }}
          </button>
          <button type="button" class="masq-create-row" (click)="startMasqueradeCreatePost()">
            {{ copy.anonymousCreatePost }}
          </button>
        </div>
      </div>

      <!-- Phases -->
      <main class="anon-body" *ngIf="phase === 'loading'">
        <div class="skeleton" *ngFor="let i of skeletonSlots"></div>
      </main>

      <main class="anon-body gate" *ngIf="phase === 'unauthenticated'">
        <div class="gate-icon" aria-hidden="true">⛨</div>
        <h1>Sign in for {{ copy.anonymous }}</h1>
        <p>
          {{ copy.anonymous }} is 18+ and requires a Matterya account so we can confirm age eligibility before
          showing Spaces or posts.
        </p>
        <button type="button" class="btn primary" (click)="goAuth()">Sign in</button>
        <p class="muted">{{ copy.anonymousAgeGateHint }}</p>
      </main>

      <main class="anon-body gate" *ngIf="phase === 'under18'">
        <div class="gate-icon" aria-hidden="true">⛨</div>
        <h1>{{ copy.anonymousUnder18Title }}</h1>
        <p>{{ copy.anonymousUnder18Body }}</p>
        <p class="muted">{{ copy.anonymousAgeGateHint }}</p>
      </main>

      <main class="anon-body gate" *ngIf="phase === 'missing_birthdate'">
        <div class="gate-icon" aria-hidden="true">⛨</div>
        <h1>{{ copy.anonymousMissingBirthdateTitle }}</h1>
        <p>{{ copy.anonymousMissingBirthdateBody }}</p>
        <button type="button" class="btn primary" (click)="goProfileSetup()">Open profile settings</button>
        <p class="muted">{{ copy.anonymousAgeGateHint }}</p>
      </main>

      <main class="anon-body gate" *ngIf="phase === 'need_attest'">
        <div class="gate-icon" aria-hidden="true">✓</div>
        <h1>{{ copy.anonymousAttestTitle }}</h1>
        <p>{{ copy.anonymousAttestBody }}</p>
        <div class="privacy-card">{{ copy.anonymousPrivacyBoundary }}</div>
        <button
          type="button"
          class="btn primary"
          [disabled]="busy"
          (click)="attest()"
        >
          {{ busy ? 'Confirming…' : 'I confirm I am 18 or older' }}
        </button>
        <p class="muted">{{ copy.anonymousAttestFinePrint }}</p>
        <p class="error" *ngIf="error">{{ error }}</p>
      </main>

      <main class="anon-body gate" *ngIf="phase === 'need_username'">
        <h1>{{ copy.anonymousClaimTitle }}</h1>
        <p>{{ copy.anonymousClaimBody }}</p>
        <div class="username-card">
          <div class="label">Generated username</div>
          <div class="username">{{ previewUsername || '…' }}</div>
        </div>
        <div class="warn-card">
          <strong>{{ copy.anonymousClaimIrreversible }}</strong>
          <p>{{ copy.anonymousPrivacyBoundary }}</p>
        </div>
        <button
          type="button"
          class="btn primary"
          [disabled]="busy"
          (click)="claimUsername()"
        >
          {{ busy ? 'Claiming…' : 'Confirm username' }}
        </button>
        <p class="muted">{{ copy.anonymousClaimGeneratedOnly }}</p>
        <p class="error" *ngIf="error">{{ error }}</p>
      </main>

      <main class="anon-body gate" *ngIf="phase === 'suspended'">
        <div class="gate-icon" aria-hidden="true">!</div>
        <h1>{{ copy.anonymousSuspendedTitle }}</h1>
        <p>{{ copy.anonymousSuspendedBody }}</p>
      </main>

      <main class="anon-body gate" *ngIf="phase === 'offline'">
        <div class="gate-icon" aria-hidden="true">⌀</div>
        <h1>{{ copy.anonymousOfflineTitle }}</h1>
        <p>{{ copy.anonymousOfflineBody }}</p>
        <button type="button" class="btn primary" (click)="bootstrap()">Try again</button>
        <p class="error" *ngIf="error">{{ error }}</p>
      </main>

      <!-- iOS AnonymousWelcomeLetterView — once after claiming a name -->
      <main class="anon-body welcome-letter" *ngIf="phase === 'welcomeLetter'">
        <div class="letter-scroll">
          <h1>{{ copy.anonymousWelcomeLetterTitle }}</h1>
          <div class="letter-body">
            <p *ngFor="let block of welcomeLetterBlocks" [class.letter-strong]="block.strong">
              {{ block.text }}
            </p>
          </div>
          <p class="wilde-quote letter-quote">{{ copy.anonymousWildeQuote }}</p>
          <p class="wilde-attr">{{ copy.anonymousWildeAttribution }}</p>
        </div>
        <div class="letter-footer">
          <button type="button" class="btn primary" (click)="completeWelcomeLetter()">Continue</button>
        </div>
      </main>

      <!-- iOS AnonymousSpacesOnboardingView — pick Spaces or Skip -->
      <main class="anon-body spaces-onboarding" *ngIf="phase === 'pickSpaces'">
        <div class="onboard-header">
          <h1>{{ copy.anonymousSpacesOnboardingTitle }}</h1>
          <p>{{ copy.anonymousSpacesOnboardingBody }}</p>
        </div>
        <div class="onboard-scroll">
          <div class="skeleton" *ngIf="onboardingLoading && !onboardingSpaces.length"></div>
          <div class="skeleton" *ngIf="onboardingLoading && !onboardingSpaces.length"></div>
          <div class="state" *ngIf="!onboardingLoading && !onboardingSpaces.length">
            <strong>{{ copy.anonymousNoSpaces }}</strong>
            <p>{{ copy.anonymousNoSpacesBody }}</p>
          </div>
          <div class="onboard-card" *ngFor="let s of onboardingSpaces; trackBy: trackSpace">
            <div class="space-card onboard-space">
              <div class="space-card-top">
                <div class="space-title">{{ s.title }}</div>
                <span class="pill soft" *ngIf="s.joined">Joined</span>
              </div>
              <div class="space-slug">a/{{ s.slug }}</div>
              <p class="space-desc" *ngIf="s.description">{{ s.description }}</p>
              <div class="space-meta">
                <span>{{ s.member_count || 0 }} members</span>
                <span>·</span>
                <span>{{ s.post_count || 0 }} posts</span>
              </div>
            </div>
            <button
              type="button"
              class="btn primary onboard-join"
              [class.joined]="s.joined"
              [disabled]="s.joined || joiningIds[s.id]"
              (click)="joinOnboardingSpace(s)"
            >
              {{ s.joined ? 'Joined' : joiningIds[s.id] ? 'Joining…' : 'Join' }}
            </button>
          </div>
        </div>
        <div class="onboard-footer">
          <button type="button" class="btn ghost skip" (click)="completeSpacesOnboarding()">Skip</button>
        </div>
      </main>

      <!-- Ready: Spaces directory -->
      <main class="anon-body" *ngIf="phase === 'ready' && view.kind === 'shell' && shellTab === 'spaces' && !searchPanelOpen">
        <div class="chips">
          <button
            type="button"
            class="chip"
            *ngFor="let f of spaceFilters"
            [class.active]="spaceFilter === f.id"
            (click)="setSpaceFilter(f.id)"
          >
            {{ f.title }}
          </button>
          <button type="button" class="chip create" (click)="openCreateSpace()">+ Space</button>
        </div>

        <div class="state" *ngIf="spacesLoading && !spaces.length">Loading Spaces…</div>
        <div class="state error" *ngIf="!spacesLoading && spacesError">{{ spacesError }}</div>
        <div class="state" *ngIf="!spacesLoading && !spacesError && !spaces.length">
          <ng-container [ngSwitch]="spaceFilter">
            <ng-container *ngSwitchCase="'joined'">
              <strong>{{ copy.anonymousNoJoinedSpaces }}</strong>
              <p>{{ copy.anonymousNoJoinedSpacesBody }}</p>
            </ng-container>
            <ng-container *ngSwitchCase="'paid'">
              <strong>{{ copy.anonymousPaidComingSoonTitle }}</strong>
              <p>{{ copy.anonymousPaidComingSoonBody }}</p>
            </ng-container>
            <ng-container *ngSwitchDefault>
              <strong>{{ copy.anonymousNoSpaces }}</strong>
              <p>{{ copy.anonymousNoSpacesBody }}</p>
            </ng-container>
          </ng-container>
        </div>

        <button
          type="button"
          class="space-card"
          *ngFor="let s of spaces; trackBy: trackSpace"
          (click)="openSpace(s)"
        >
          <div class="space-card-top">
            <div class="space-title">{{ s.title }}</div>
            <span class="pill" *ngIf="s.admission !== 'free' || s.billing_mode !== 'free'">Paid</span>
            <span class="pill soft" *ngIf="s.joined">Joined</span>
          </div>
          <div class="space-slug">a/{{ s.slug }}</div>
          <p class="space-desc" *ngIf="s.description">{{ s.description }}</p>
          <div class="space-meta">
            <span>{{ s.member_count || 0 }} members</span>
            <span>·</span>
            <span>{{ s.post_count || 0 }} posts</span>
            <span *ngIf="s.category">· {{ s.category }}</span>
          </div>
        </button>

        <button
          type="button"
          class="btn ghost load-more"
          *ngIf="spacesCursor"
          [disabled]="spacesLoading"
          (click)="loadMoreSpaces()"
        >
          {{ spacesLoading ? 'Loading…' : 'Load more' }}
        </button>
      </main>

      <!-- Ready: Feed -->
      <main class="anon-body" *ngIf="phase === 'ready' && view.kind === 'shell' && shellTab === 'feed' && !searchPanelOpen">
        <div class="feed-rank-bar" *ngIf="feedSurface || feedModelVersion">
          <span class="feed-rank-title">For you</span>
          <span class="feed-rank-meta" *ngIf="feedModelVersion">{{ feedModelVersion }}</span>
          <span class="feed-rank-meta" *ngIf="feedMixLabel">{{ feedMixLabel }}</span>
        </div>
        <div class="state" *ngIf="feedLoading && !feedPosts.length">Loading feed…</div>
        <div class="state error" *ngIf="!feedLoading && feedError">{{ feedError }}</div>
        <div class="state" *ngIf="!feedLoading && !feedError && !feedPosts.length">
          <strong>{{ copy.anonymousFeedEmptyTitle }}</strong>
          <p>{{ copy.anonymousFeedEmptyBody }}</p>
        </div>

        <article class="post-card" *ngFor="let p of feedPosts; trackBy: trackPost" (click)="openPost(p)">
          <div class="post-meta">
            <button type="button" class="linkish" (click)="openSpaceSlug(p.space_slug, $event)">
              a/{{ p.space_slug || 'space' }}
            </button>
            <span>·</span>
            <button type="button" class="linkish" (click)="openAuthorProfile(p.author.username, $event)">
              @{{ p.author.username }}
            </button>
            <span>·</span>
            <span>{{ relativeTime(p.created_at) }}</span>
          </div>
          <h2 class="post-title" *ngIf="displayBody(p.title)">{{ displayBody(p.title) }}</h2>
          <p class="post-body" *ngIf="displayBody(p.body)">{{ displayBody(p.body) }}</p>
          <ng-container
            *ngTemplateOutlet="masqMedia; context: { post: p, detail: false }"
          ></ng-container>
          <div class="post-actions" (click)="$event.stopPropagation()">
            <button type="button" class="vote" [class.on]="p.my_vote === 1" (click)="votePost(p, 1)" aria-label="Like">
              <svg class="thumb" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M2 21h4V9H2v12zm20-11h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L15.17 3 8.59 9.58C8.22 9.95 8 10.45 8 11v8c0 1.1.9 2 2 2h7c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73v-2c0-1.1-.9-2-2-2z"/></svg>
            </button>
            <span class="score">{{ p.score || 0 }}</span>
            <button type="button" class="vote" [class.on]="p.my_vote === -1" (click)="votePost(p, -1)" aria-label="Dislike">
              <svg class="thumb thumb-down" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M2 21h4V9H2v12zm20-11h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L15.17 3 8.59 9.58C8.22 9.95 8 10.45 8 11v8c0 1.1.9 2 2 2h7c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73v-2c0-1.1-.9-2-2-2z"/></svg>
            </button>
            <span class="comments">{{ p.comment_count || 0 }} comments</span>
          </div>
        </article>

        <!-- Endless sentinel — IntersectionObserver (body scroll can miss window:scroll). -->
        <div
          class="feed-endless-sentinel"
          #feedEndlessSentinel
          aria-hidden="true"
          *ngIf="feedPosts.length"
        ></div>
        <div class="feed-state soft" *ngIf="feedLoading && feedPosts.length">Loading more…</div>
        <button
          type="button"
          class="btn ghost load-more"
          *ngIf="feedHasMore && !feedLoading && feedPosts.length"
          (click)="loadMoreFeed()"
        >
          {{ showManualLoadMore ? 'Load more' : 'See more posts' }}
        </button>
      </main>

      <!-- Ready: Search (opened from top-bar icon; field lives under shell tabs) -->
      <main class="anon-body" *ngIf="phase === 'ready' && view.kind === 'shell' && searchPanelOpen">
        <div class="state" *ngIf="searchLoading">Searching…</div>
        <div class="state" *ngIf="!searchLoading && !searchQuery.trim()">
          <strong>{{ copy.anonymousSearchTitle }}</strong>
          <p>{{ copy.anonymousSearchHint }}</p>
        </div>
        <div
          class="state"
          *ngIf="!searchLoading && searchQuery.trim() && !searchPeople.length && !searchSpaces.length && !searchPosts.length"
        >
          <strong>{{ copy.anonymousSearchEmptyTitle }}</strong>
          <p>{{ copy.anonymousSearchEmptyBody }}</p>
        </div>
        <section class="search-section" *ngIf="searchPeople.length">
          <h2>People</h2>
          <button
            type="button"
            class="search-row"
            *ngFor="let p of searchPeople"
            (click)="openSearchProfile(p)"
          >
            @{{ p.username }}
          </button>
        </section>
        <section class="search-section" *ngIf="searchSpaces.length">
          <h2>Spaces</h2>
          <button
            type="button"
            class="search-row"
            *ngFor="let s of searchSpaces"
            (click)="openSpaceSlug(s.slug)"
          >
            <strong>{{ s.title }}</strong>
            <span class="muted">a/{{ s.slug }}</span>
          </button>
        </section>
        <section class="search-section" *ngIf="searchPosts.length">
          <h2>Posts</h2>
          <article
            class="post-card"
            *ngFor="let p of searchPosts; trackBy: trackPost"
            (click)="openPost(p)"
          >
            <div class="post-meta">
              <span>a/{{ p.space_slug || 'space' }}</span>
              <span>·</span>
              <span>@{{ p.author.username }}</span>
            </div>
            <h2 class="post-title" *ngIf="displayBody(p.title)">{{ displayBody(p.title) }}</h2>
            <p class="post-body" *ngIf="displayBody(p.body)">{{ displayBody(p.body) }}</p>
            <ng-container
              *ngTemplateOutlet="masqMedia; context: { post: p, detail: false }"
            ></ng-container>
          </article>
        </section>
      </main>

      <!-- Ready: Inbox (Masquerade DMs + alerts) -->
      <main class="anon-body" *ngIf="phase === 'ready' && view.kind === 'shell' && shellTab === 'inbox' && !searchPanelOpen">
        <div class="inbox-split">
          <section class="inbox-pane">
            <div class="inbox-pane-head">
              <h2>Messages</h2>
              <span class="muted">Official Matterya only</span>
            </div>
            <div class="state" *ngIf="dmLoading && !dmThreads.length">Loading inbox…</div>
            <div class="state" *ngIf="!dmLoading && dmError && !dmThreads.length">{{ dmError }}</div>
            <div class="state" *ngIf="!dmLoading && !dmError && !dmThreads.length">
              <strong>{{ copy.anonymousMessagesInboxTitle }}</strong>
              <p>{{ copy.anonymousMessagesInboxBody }}</p>
            </div>
            <button
              type="button"
              class="dm-row"
              *ngFor="let c of dmThreads; trackBy: trackConversation"
              [class.active]="activeDmId === c.id"
              (click)="openMasqueradeThread(c)"
            >
              <div class="dm-title">{{ dmTitle(c) }}</div>
              <div class="dm-preview">{{ dmPreview(c) }}</div>
            </button>
          </section>
          <section class="inbox-pane">
            <div class="inbox-pane-head">
              <h2>Alerts</h2>
              <button
                type="button"
                class="btn ghost tiny"
                *ngIf="notifUnread > 0"
                (click)="markAllNotifsRead()"
              >
                Mark all read
              </button>
            </div>
            <div class="state" *ngIf="notifLoading && !notifications.length">Loading alerts…</div>
            <div class="state" *ngIf="!notifLoading && !notifications.length">
              <strong>{{ copy.anonymousNotificationsTitle }}</strong>
              <p>{{ copy.anonymousNotificationsBody }}</p>
            </div>
            <button
              type="button"
              class="notif-row"
              *ngFor="let n of notifications; trackBy: trackNotif"
              [class.unread]="!n.read_at"
              (click)="openNotification(n)"
            >
              <strong>{{ displayBody(n.title) || notifTitle(n) }}</strong>
              <span>{{ displayBody(n.body) }}</span>
            </button>
          </section>
        </div>
      </main>

      <!-- Ready: Me -->
      <main class="anon-body me" *ngIf="phase === 'ready' && view.kind === 'shell' && shellTab === 'me' && !searchPanelOpen">
        <div class="me-card" *ngIf="session?.profile as profile">
          <div class="me-handle">@{{ profile.username }}</div>
          <p class="muted">{{ copy.anonymousMeHint }}</p>
        </div>
        <div class="privacy-card">{{ copy.anonymousPrivacyBoundary }}</div>
        <button type="button" class="btn ghost" (click)="setSpaceFilter('joined')">
          View joined Spaces
        </button>
        <button type="button" class="btn ghost" (click)="openMasqueradeDataPrivacy()">
          Export Masquerade data
        </button>
        <button type="button" class="btn ghost" (click)="toastMePlaceholder(copy.anonymousDeletePlaceholder)">
          Delete Masquerade identity
        </button>
        <p class="muted" *ngIf="meHint">{{ meHint }}</p>
      </main>

      <!-- Public Masquerade profile (search → deep-link) -->
      <main class="anon-body" *ngIf="phase === 'ready' && view.kind === 'profile'">
        <div class="state" *ngIf="profileLoading && !publicProfile">Loading profile…</div>
        <div class="state error" *ngIf="!profileLoading && profileError && !publicProfile">
          {{ profileError }}
        </div>
        <ng-container *ngIf="publicProfile as payload">
          <div class="me-card">
            <div class="me-handle">@{{ payload.profile.username }}</div>
            <p class="muted">
              {{ payload.post_count ?? profilePosts.length }} posts ·
              {{ payload.space_count ?? 0 }} spaces
            </p>
            <p class="muted">{{ copy.anonymousMeHint }}</p>
          </div>
          <div class="state" *ngIf="profilePostsLoading && !profilePosts.length">Loading posts…</div>
          <div class="state" *ngIf="!profilePostsLoading && !profilePosts.length">
            No public posts yet.
          </div>
          <article
            class="post-card"
            *ngFor="let p of profilePosts; trackBy: trackPost"
            (click)="openPost(p)"
          >
            <div class="post-meta">
              <button type="button" class="linkish" (click)="openSpaceSlug(p.space_slug, $event)">
                a/{{ p.space_slug || 'space' }}
              </button>
              <span>·</span>
              <span>{{ relativeTime(p.created_at) }}</span>
            </div>
            <h2 *ngIf="displayBody(p.title)">{{ displayBody(p.title) }}</h2>
            <p *ngIf="displayBody(p.body)">{{ displayBody(p.body) }}</p>
            <ng-container
              *ngTemplateOutlet="masqMedia; context: { post: p, detail: false }"
            ></ng-container>
            <div class="post-actions" (click)="$event.stopPropagation()">
              <button type="button" class="vote" [class.on]="p.my_vote === 1" (click)="votePost(p, 1)" aria-label="Like">
                <svg class="thumb" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M2 21h4V9H2v12zm20-11h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L15.17 3 8.59 9.58C8.22 9.95 8 10.45 8 11v8c0 1.1.9 2 2 2h7c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73v-2c0-1.1-.9-2-2-2z"/></svg>
              </button>
              <span class="score">{{ p.score || 0 }}</span>
              <button type="button" class="vote" [class.on]="p.my_vote === -1" (click)="votePost(p, -1)" aria-label="Dislike">
                <svg class="thumb thumb-down" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M2 21h4V9H2v12zm20-11h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L15.17 3 8.59 9.58C8.22 9.95 8 10.45 8 11v8c0 1.1.9 2 2 2h7c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73v-2c0-1.1-.9-2-2-2z"/></svg>
              </button>
              <span class="muted">{{ p.comment_count || 0 }} comments</span>
            </div>
          </article>
        </ng-container>
      </main>

      <!-- In-shell Masquerade DM thread -->
      <main class="anon-body dm-thread" *ngIf="phase === 'ready' && view.kind === 'dm'">
        <div class="state" *ngIf="dmThreadLoading && !dmMessages.length">Loading conversation…</div>
        <div class="state error" *ngIf="!dmThreadLoading && dmThreadError && !dmMessages.length">
          {{ dmThreadError }}
        </div>
        <div class="dm-thread-list" *ngIf="dmMessages.length || (!dmThreadLoading && !dmThreadError)">
          <div class="state" *ngIf="!dmThreadLoading && !dmMessages.length">
            <strong>No messages yet</strong>
            <p>Official Matterya notes appear here.</p>
          </div>
          <div
            class="dm-bubble"
            *ngFor="let m of dmMessages; trackBy: trackMessage"
            [class.me]="m.sender_id === meId"
          >
            <div class="dm-bubble-body">{{ dmMessageText(m) }}</div>
            <div class="dm-bubble-time">{{ relativeTime(m.created_at) }}</div>
          </div>
        </div>
        <form class="dm-composer" (ngSubmit)="sendDmMessage()">
          <input
            class="field"
            [(ngModel)]="dmComposeBody"
            name="dmComposeBody"
            placeholder="Message Matterya…"
            autocomplete="off"
            maxlength="2000"
          />
          <button
            type="submit"
            class="btn primary"
            [disabled]="dmSendBusy || !dmComposeBody.trim()"
          >
            {{ dmSendBusy ? '…' : 'Send' }}
          </button>
        </form>
        <p class="error" *ngIf="dmComposeError">{{ dmComposeError }}</p>
      </main>

      <!-- Space detail -->
      <main class="anon-body" *ngIf="phase === 'ready' && view.kind === 'space'">
        <div class="state" *ngIf="spaceLoading && !currentSpace">Loading Space…</div>
        <div class="state error" *ngIf="!spaceLoading && spaceError && !currentSpace">
          <strong>{{ copy.anonymousSpaceMissing }}</strong>
          <p>{{ spaceError || copy.anonymousSpaceMissingBody }}</p>
        </div>

        <ng-container *ngIf="currentSpace as space">
          <div class="space-detail-head">
            <h1>{{ space.title }}</h1>
            <div class="space-slug">a/{{ space.slug }}</div>
            <p *ngIf="space.description">{{ space.description }}</p>
            <div class="space-meta">
              <span>{{ space.member_count || 0 }} members</span>
              <span>·</span>
              <span>{{ space.post_count || 0 }} posts</span>
            </div>
            <div class="space-actions">
              <button
                type="button"
                class="btn primary"
                *ngIf="!space.joined && isFreeSpace(space)"
                [disabled]="busy"
                (click)="joinCurrent()"
              >
                Join
              </button>
              <button
                type="button"
                class="btn ghost"
                *ngIf="space.joined"
                [disabled]="busy"
                (click)="leaveCurrent()"
              >
                Leave
              </button>
              <button
                type="button"
                class="btn ghost"
                *ngIf="!isFreeSpace(space)"
                (click)="tryPaidCheckout()"
              >
                {{ copy.anonymousPaidJoinDisabled }}
              </button>
            </div>
            <div class="rules" *ngIf="space.rules?.length">
              <div class="label">Rules</div>
              <ol>
                <li *ngFor="let r of space.rules">{{ r.text }}</li>
              </ol>
            </div>
          </div>

          <div class="composer" *ngIf="space.joined || isFreeSpace(space)">
            <div class="label">New post</div>
            <input class="field" [(ngModel)]="composeTitle" name="composeTitle" placeholder="Title (optional)" />
            <textarea
              class="field area"
              [(ngModel)]="composeBody"
              name="composeBody"
              rows="4"
              placeholder="Write something (text only)"
            ></textarea>
            <p class="muted tiny">{{ copy.anonymousComposerPrivacyNudge }}</p>
            <button
              type="button"
              class="btn primary"
              [disabled]="busy || !composeBody.trim()"
              (click)="submitPost()"
            >
              {{ busy ? 'Posting…' : 'Post' }}
            </button>
            <p class="error" *ngIf="composeError">{{ composeError }}</p>
          </div>

          <div class="state" *ngIf="spacePostsLoading && !spacePosts.length">Loading posts…</div>
          <div class="state" *ngIf="!spacePostsLoading && !spacePosts.length">
            {{ copy.anonymousSpaceEmptyPosts }}
          </div>

          <article
            class="post-card"
            *ngFor="let p of spacePosts; trackBy: trackPost"
            (click)="openPost(p, space.slug)"
          >
            <div class="post-meta">
              <span>@{{ p.author.username }}</span>
              <span>·</span>
              <span>{{ relativeTime(p.created_at) }}</span>
            </div>
            <h2 class="post-title" *ngIf="displayBody(p.title)">{{ displayBody(p.title) }}</h2>
            <p class="post-body" *ngIf="displayBody(p.body)">{{ displayBody(p.body) }}</p>
            <ng-container
              *ngTemplateOutlet="masqMedia; context: { post: p, detail: false }"
            ></ng-container>
            <div class="post-actions" (click)="$event.stopPropagation()">
              <button type="button" class="vote" [class.on]="p.my_vote === 1" (click)="votePost(p, 1)" aria-label="Like">
                <svg class="thumb" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M2 21h4V9H2v12zm20-11h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L15.17 3 8.59 9.58C8.22 9.95 8 10.45 8 11v8c0 1.1.9 2 2 2h7c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73v-2c0-1.1-.9-2-2-2z"/></svg>
              </button>
              <span class="score">{{ p.score || 0 }}</span>
              <button type="button" class="vote" [class.on]="p.my_vote === -1" (click)="votePost(p, -1)" aria-label="Dislike">
                <svg class="thumb thumb-down" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M2 21h4V9H2v12zm20-11h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L15.17 3 8.59 9.58C8.22 9.95 8 10.45 8 11v8c0 1.1.9 2 2 2h7c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73v-2c0-1.1-.9-2-2-2z"/></svg>
              </button>
              <span class="comments">{{ p.comment_count || 0 }} comments</span>
            </div>
          </article>

          <button
            type="button"
            class="btn ghost load-more"
            *ngIf="spacePostsCursor"
            [disabled]="spacePostsLoading"
            (click)="loadMoreSpacePosts()"
          >
            {{ spacePostsLoading ? 'Loading…' : 'Load more' }}
          </button>
        </ng-container>
      </main>

      <!-- Post detail -->
      <main class="anon-body" *ngIf="phase === 'ready' && view.kind === 'post'">
        <div class="state" *ngIf="postLoading && !currentPost">Loading post…</div>
        <div class="state error" *ngIf="!postLoading && postError && !currentPost">{{ postError }}</div>

        <ng-container *ngIf="currentPost as post">
          <article class="post-card detail">
            <div class="post-meta">
              <button
                type="button"
                class="linkish"
                *ngIf="post.space_slug"
                (click)="openSpaceSlug(post.space_slug)"
              >
                a/{{ post.space_slug }}
              </button>
              <span *ngIf="post.space_slug">·</span>
              <span>@{{ post.author.username }}</span>
              <span>·</span>
              <span>{{ relativeTime(post.created_at) }}</span>
            </div>
            <h1 class="post-title" *ngIf="displayBody(post.title)">{{ displayBody(post.title) }}</h1>
            <p class="post-body detail-body" *ngIf="displayBody(post.body)">{{ displayBody(post.body) }}</p>
            <ng-container
              *ngTemplateOutlet="masqMedia; context: { post: post, detail: true }"
            ></ng-container>
            <div class="post-actions">
              <button type="button" class="vote" [class.on]="post.my_vote === 1" (click)="votePost(post, 1)" aria-label="Like">
                <svg class="thumb" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M2 21h4V9H2v12zm20-11h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L15.17 3 8.59 9.58C8.22 9.95 8 10.45 8 11v8c0 1.1.9 2 2 2h7c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73v-2c0-1.1-.9-2-2-2z"/></svg>
              </button>
              <span class="score">{{ post.score || 0 }}</span>
              <button type="button" class="vote" [class.on]="post.my_vote === -1" (click)="votePost(post, -1)" aria-label="Dislike">
                <svg class="thumb thumb-down" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M2 21h4V9H2v12zm20-11h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L15.17 3 8.59 9.58C8.22 9.95 8 10.45 8 11v8c0 1.1.9 2 2 2h7c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73v-2c0-1.1-.9-2-2-2z"/></svg>
              </button>
            </div>
          </article>

          <section class="comments">
            <div class="label">Comments</div>
            <div class="state soft" *ngIf="!commentsLoading && !flatComments.length">
              {{ copy.anonymousNoComments }}
            </div>
            <div
              class="comment"
              *ngFor="let row of flatComments; trackBy: trackFlatComment"
              [style.padding-left.px]="row.depth * 16"
            >
              <div class="post-meta">
                <span>@{{ row.comment.author.username }}</span>
                <span>·</span>
                <span>{{ relativeTime(row.comment.created_at) }}</span>
              </div>
              <p>{{ displayBody(row.comment.body) }}</p>
              <div class="post-actions">
                <button type="button" class="vote" [class.on]="row.comment.my_vote === 1" (click)="voteComment(row.comment, 1)" aria-label="Like">
                  <svg class="thumb" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M2 21h4V9H2v12zm20-11h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L15.17 3 8.59 9.58C8.22 9.95 8 10.45 8 11v8c0 1.1.9 2 2 2h7c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73v-2c0-1.1-.9-2-2-2z"/></svg>
                </button>
                <span class="score">{{ row.comment.score || 0 }}</span>
                <button type="button" class="vote" [class.on]="row.comment.my_vote === -1" (click)="voteComment(row.comment, -1)" aria-label="Dislike">
                  <svg class="thumb thumb-down" viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="M2 21h4V9H2v12zm20-11h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L15.17 3 8.59 9.58C8.22 9.95 8 10.45 8 11v8c0 1.1.9 2 2 2h7c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73v-2c0-1.1-.9-2-2-2z"/></svg>
                </button>
                <button
                  type="button"
                  class="linkish reply-btn"
                  *ngIf="row.depth < 8"
                  (click)="startReply(row.comment)"
                >
                  Reply
                </button>
              </div>
            </div>

            <div class="composer">
              <div class="reply-banner" *ngIf="replyParent as parent">
                <span>Replying to @{{ parent.author.username }}</span>
                <button type="button" class="linkish" (click)="cancelReply()">Cancel</button>
              </div>
              <textarea
                class="field area"
                [(ngModel)]="commentBody"
                name="commentBody"
                rows="3"
                [placeholder]="replyParent ? 'Write your reply…' : 'Add a comment'"
              ></textarea>
              <button
                type="button"
                class="btn primary"
                [disabled]="busy || !commentBody.trim()"
                (click)="submitComment()"
              >
                {{ busy ? 'Sending…' : (replyParent ? 'Reply' : 'Comment') }}
              </button>
              <p class="error" *ngIf="composeError">{{ composeError }}</p>
            </div>
          </section>
        </ng-container>
      </main>

      <!-- Create Space -->
      <main class="anon-body" *ngIf="phase === 'ready' && view.kind === 'create_space'">
        <h1>{{ copy.anonymousCreateSpace }}</h1>
        <p class="muted">{{ copy.anonymousPaidComingSoonBody }}</p>
        <label class="label">Title</label>
        <input class="field" [(ngModel)]="newSpaceTitle" name="newSpaceTitle" maxlength="80" />
        <label class="label">Description</label>
        <textarea class="field area" [(ngModel)]="newSpaceDesc" name="newSpaceDesc" rows="4" maxlength="500"></textarea>
        <label class="label">Category (optional)</label>
        <input class="field" [(ngModel)]="newSpaceCategory" name="newSpaceCategory" maxlength="40" />
        <button
          type="button"
          class="btn primary"
          [disabled]="busy || !newSpaceTitle.trim()"
          (click)="submitCreateSpace()"
        >
          {{ busy ? 'Creating…' : 'Create Space' }}
        </button>
        <p class="error" *ngIf="composeError">{{ composeError }}</p>
      </main>

      <app-bottom-tabs></app-bottom-tabs>

      <div class="lightbox" *ngIf="lightboxUrl" (click)="closeImageLightbox()">
        <div class="lightbox-frame" (click)="$event.stopPropagation()">
          <img [src]="lightboxUrl" alt="Full size" />
        </div>
        <button
          class="lightbox-close"
          type="button"
          aria-label="Close"
          (click)="closeImageLightbox()"
        >
          ×
        </button>
      </div>
    </div>
  `,
  styles: [
    `
      :host {
        display: block;
        min-height: 100%;
        background: var(--m-paper, #f8f6f2);
        color: var(--m-ink, #2c2825);
        /* Content width relative to pane beside the left rail */
        --masq-pane: calc(100vw - var(--m-sidebar-w, 0px));
        --masq-col: 100%;
        --masq-pad: clamp(0.875rem, 3vw, 1.25rem);
        --masq-title: clamp(1.35rem, 4.5vw, 1.625rem);
        --masq-body: clamp(1.0625rem, 2.8vw, 1.125rem);
        --masq-meta: clamp(0.75rem, 2.1vw, 0.875rem);
        --masq-card-pad-y: clamp(1.25rem, 3vw, 1.625rem);
        --masq-card-pad-x: clamp(1.125rem, 2.5vw, 1.375rem);
        --masq-card-pad: var(--masq-card-pad-y) var(--masq-card-pad-x);
        --masq-card-radius: clamp(0.875rem, 1.8vw, 1.125rem);
        --masq-card-min-h: 0;
        --masq-gap: clamp(0.75rem, 1.8vw, 1rem);
        --masq-tab: clamp(0.75rem, 2.2vw, 0.8125rem);
        --masq-post-title: clamp(1.0625rem, 2.8vw, 1.1875rem);
      }
      .anon-shell {
        min-height: 100vh;
        padding-bottom: calc(var(--tabs-safe, 72px) + 1.25rem);
        background: var(--m-paper, #f8f6f2);
      }
      .anon-top {
        position: sticky;
        top: 0;
        z-index: 40;
        width: 100%;
        max-width: var(--masq-col);
        margin: 0 auto;
        background: rgba(254, 253, 251, 0.94);
        border-bottom: 0.5px solid var(--m-divider, #e2ded8);
        backdrop-filter: blur(14px);
        -webkit-backdrop-filter: blur(14px);
        box-sizing: border-box;
      }
      .anon-top-row {
        display: flex;
        align-items: center;
        gap: clamp(0.35rem, 1vw, 0.6rem);
        padding: 0.5rem var(--masq-pad);
        padding-top: calc(0.5rem + env(safe-area-inset-top));
        min-height: clamp(3rem, 8vw, 3.5rem);
        box-sizing: border-box;
      }
      .anon-top-leading,
      .anon-top-actions {
        flex: 0 0 auto;
        width: clamp(4.5rem, 18vw, 7.5rem);
        min-height: 2.5rem;
        display: inline-flex;
        align-items: center;
        gap: 0.125rem;
      }
      .anon-top-leading {
        justify-content: flex-start;
      }
      .anon-top-actions {
        justify-content: flex-end;
      }
      .icon-dot,
      .tab-dot {
        position: absolute;
        top: 6px;
        right: 6px;
        width: 7px;
        height: 7px;
        border-radius: 999px;
        background: var(--m-danger, #ea000b);
      }
      .shell-tab .tab-dot {
        top: 4px;
        right: 2px;
      }
      .masq-create-sheet {
        position: fixed;
        inset: 0;
        z-index: 80;
        pointer-events: none;
      }
      .masq-create-backdrop {
        position: absolute;
        inset: 0;
        border: 0;
        background: rgba(44, 40, 37, 0.28);
        pointer-events: auto;
      }
      .masq-create-panel {
        position: absolute;
        top: calc(env(safe-area-inset-top) + 56px);
        right: 12px;
        width: min(280px, calc(100vw - 24px));
        background: var(--m-paper, #f8f6f2);
        border: 0.5px solid var(--m-border, #ddd8d1);
        border-radius: 14px;
        box-shadow: 0 16px 40px rgba(44, 40, 37, 0.18);
        padding: 10px;
        pointer-events: auto;
      }
      .masq-create-title {
        font-size: 12px;
        font-weight: 700;
        letter-spacing: 0.04em;
        text-transform: uppercase;
        color: var(--m-ink-muted, #948b82);
        padding: 6px 8px 10px;
      }
      .masq-create-row {
        display: block;
        width: 100%;
        text-align: left;
        border: 0;
        background: transparent;
        color: var(--m-ink, #2c2825);
        font-size: 15px;
        font-weight: 600;
        padding: 12px 10px;
        border-radius: 10px;
        cursor: pointer;
      }
      .masq-create-row:hover {
        background: var(--m-canvas-muted, #f2f0ec);
      }
      .anon-brand {
        flex: 1 1 auto;
        display: flex;
        justify-content: center;
        align-items: center;
        text-align: center;
        min-width: 0;
        overflow: hidden;
      }
      .anon-title-row {
        display: inline-flex;
        align-items: center;
        justify-content: center;
        gap: 0.4rem;
        max-width: 100%;
        color: var(--m-ink, #2c2825);
      }
      .masquerade-logo {
        flex: 0 0 auto;
        display: block;
        color: var(--m-ink, #2c2825);
      }
      .anon-title {
        font-family: 'Iowan Old Style', Palatino, Georgia, serif;
        font-size: var(--masq-title);
        color: var(--m-ink, #2c2825);
        line-height: 1.15;
        min-width: 0;
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
      }
      /* Smaller capsule, nudged right of the wordmark, vertically centered */
      .anon-chip {
        flex: 0 0 auto;
        display: inline-flex;
        align-items: center;
        margin: 0 0 0 0.35rem;
        font-size: 0.5rem;
        font-weight: 700;
        letter-spacing: 0.05em;
        text-transform: uppercase;
        line-height: 1;
        color: var(--m-ink-muted, #948b82);
        padding: 0.2rem 0.45rem;
        border-radius: 999px;
        border: 0.5px solid var(--m-border, #ddd8d1);
        background: var(--m-canvas-muted, #f2f0ec);
        white-space: nowrap;
        transform: translateY(1px);
      }
      .wilde {
        padding: 0 var(--masq-pad) 0.625rem;
        text-align: left;
      }
      .wilde-quote {
        margin: 0;
        font-family: 'Iowan Old Style', Palatino, Georgia, serif;
        font-size: clamp(0.75rem, 2.2vw, 0.875rem);
        font-style: italic;
        color: var(--m-ink-secondary, #6b645d);
        line-height: 1.4;
      }
      .wilde-attr {
        margin: 0.25rem 0 0;
        font-size: var(--masq-meta);
        color: var(--m-ink-muted, #948b82);
      }
      .icon-btn {
        position: relative;
        border: 0;
        background: transparent;
        color: var(--m-ink, #2c2825);
        width: clamp(2.25rem, 6vw, 2.5rem);
        height: clamp(2.25rem, 6vw, 2.5rem);
        border-radius: 0.75rem;
        cursor: pointer;
        font-size: clamp(1.5rem, 4vw, 1.75rem);
        line-height: 1;
        display: grid;
        place-items: center;
      }
      .shell-tabs {
        display: flex;
        gap: 0.35rem;
        overflow-x: auto;
        padding: 0 var(--masq-pad) 0.75rem;
        scrollbar-width: none;
      }
      .shell-tabs::-webkit-scrollbar {
        display: none;
      }
      .masq-search-panel {
        padding: 0 var(--masq-pad) 0.85rem;
        box-sizing: border-box;
        animation: masq-search-in 160ms ease;
      }
      @keyframes masq-search-in {
        from {
          opacity: 0;
          transform: translateY(-4px);
        }
        to {
          opacity: 1;
          transform: translateY(0);
        }
      }
      .masq-search-field {
        display: flex;
        align-items: center;
        gap: 0.35rem;
        width: 100%;
        box-sizing: border-box;
        border: 1px solid var(--m-border, #ddd8d1);
        background: var(--m-surface, #fefdfb);
        border-radius: 999px;
        padding: 0.15rem 0.35rem 0.15rem 0.85rem;
        box-shadow: 0 6px 18px rgba(44, 40, 37, 0.05);
      }
      .masq-search-field input {
        flex: 1;
        min-width: 0;
        border: 0;
        outline: none;
        background: transparent;
        color: var(--m-ink, #2c2825);
        font: inherit;
        font-size: var(--masq-body);
        padding: 0.55rem 0.25rem;
      }
      .masq-search-field input::placeholder {
        color: var(--m-ink-muted, #948b82);
      }
      .masq-search-clear {
        border: 0;
        background: rgba(44, 40, 37, 0.08);
        color: var(--m-ink-secondary, #6b645d);
        width: 28px;
        height: 28px;
        border-radius: 999px;
        cursor: pointer;
        font-size: 1.1rem;
        line-height: 1;
        flex-shrink: 0;
      }
      .shell-tab {
        flex: 0 0 auto;
        border: 0;
        background: transparent;
        color: var(--m-ink-muted, #948b82);
        font-size: var(--masq-tab);
        font-weight: 700;
        letter-spacing: 0.04em;
        text-transform: uppercase;
        padding: 0.55rem 0.85rem;
        cursor: pointer;
        position: relative;
      }
      .shell-tab.active {
        color: var(--m-ink, #2c2825);
      }
      .shell-tab.active::after {
        content: '';
        position: absolute;
        left: 0.85rem;
        right: 0.85rem;
        bottom: 0.125rem;
        height: 1.5px;
        background: var(--m-ink, #2c2825);
      }
      .anon-body {
        /* Horizontal pad 0 so post cards align with the Matterya Masquerade top box. */
        width: 100%;
        max-width: var(--masq-col);
        margin: 0 auto;
        padding: clamp(0.875rem, 2vw, 1.25rem) 0 clamp(1.25rem, 3vw, 1.75rem);
        box-sizing: border-box;
      }
      .anon-body.gate,
      .anon-body.welcome-letter,
      .anon-body.spaces-onboarding,
      .anon-body.me,
      .anon-body.dm-thread {
        padding-left: var(--masq-pad);
        padding-right: var(--masq-pad);
      }
      .anon-body > .state,
      .anon-body > .feed-rank-bar,
      .anon-body > .space-filters,
      .anon-body > .btn,
      .anon-body > .inbox-split,
      .anon-body > .search-section,
      .anon-body > h1,
      .anon-body > .privacy-card,
      .anon-body > .composer,
      .anon-body > .feed-state {
        margin-left: var(--masq-pad);
        margin-right: var(--masq-pad);
      }
      .space-card,
      .post-card {
        border-left: 0;
        border-right: 0;
        border-radius: 0;
      }
      @media (min-width: 900px) {
        .space-card,
        .post-card {
          border-left: 1px solid var(--m-border, #ddd8d1);
          border-right: 1px solid var(--m-border, #ddd8d1);
          border-radius: var(--masq-card-radius);
        }
      }
      .anon-body.gate {
        padding-top: 36px;
      }
      .anon-body.welcome-letter,
      .anon-body.spaces-onboarding {
        display: flex;
        flex-direction: column;
        min-height: calc(100vh - 120px);
        padding-top: 28px;
        padding-bottom: 0;
        max-width: min(560px, var(--m-feed-col-px, 680px));
      }
      .letter-scroll,
      .onboard-scroll {
        flex: 1 1 auto;
        overflow-y: auto;
        padding-bottom: 16px;
      }
      .letter-body p {
        color: var(--m-ink-secondary, #6b645d);
        line-height: 1.55;
        margin: 0 0 14px;
        white-space: pre-wrap;
      }
      .letter-body p.letter-strong {
        color: var(--m-ink, #2c2825);
        font-weight: 700;
      }
      .letter-quote {
        margin-top: 8px !important;
        font-family: 'Iowan Old Style', Palatino, Georgia, serif;
        font-size: 15px;
        font-style: italic;
        color: var(--m-ink-secondary, #6b645d) !important;
      }
      .letter-footer,
      .onboard-footer {
        flex: 0 0 auto;
        padding: 12px 0 24px;
        background: color-mix(in srgb, var(--m-paper, #f8f6f2) 96%, transparent);
        border-top: 0.5px solid var(--m-divider, #e2ded8);
      }
      .onboard-header {
        flex: 0 0 auto;
        margin-bottom: 8px;
      }
      .onboard-card {
        display: flex;
        flex-direction: column;
        gap: 10px;
        margin-bottom: 12px;
      }
      .onboard-space {
        margin: 0;
        cursor: default;
      }
      .onboard-join {
        margin: 0;
      }
      .onboard-join.joined {
        background: var(--m-matte-deep, #f0ede8);
        color: var(--m-ink-muted, #948b82);
        border: 0.5px solid var(--m-border, #ddd8d1);
      }
      .onboard-footer .btn.skip {
        width: auto;
        margin-left: auto;
        display: block;
        border: 0;
        font-weight: 650;
      }
      .anon-body.gate h1,
      .anon-body h1 {
        font-family: 'Iowan Old Style', Palatino, Georgia, serif;
        font-size: 28px;
        font-weight: 400;
        margin: 0 0 12px;
      }
      .anon-body.gate p,
      .anon-body p {
        color: var(--m-ink-secondary, #6b645d);
        line-height: 1.5;
        margin: 0 0 14px;
      }
      .gate-icon {
        font-size: 36px;
        color: var(--m-ink-muted, #948b82);
        margin-bottom: 16px;
      }
      .muted {
        color: var(--m-ink-muted, #948b82) !important;
        font-size: 13px;
      }
      .muted.tiny {
        font-size: 12px;
      }
      .error {
        color: var(--m-danger, #ea000b) !important;
        font-size: 14px;
      }
      .privacy-card,
      .warn-card,
      .username-card,
      .me-card {
        background: var(--m-surface, #fefdfb);
        border: 0.5px solid var(--m-border, #ddd8d1);
        border-radius: 14px;
        padding: 16px;
        margin: 0 0 16px;
        color: var(--m-ink-secondary, #6b645d);
        line-height: 1.45;
      }
      .warn-card strong,
      .me-handle {
        display: block;
        color: var(--m-ink, #2c2825);
        margin-bottom: 8px;
      }
      .me-handle {
        font-family: 'Iowan Old Style', Palatino, Georgia, serif;
        font-size: 26px;
      }
      .username-card .label,
      .label {
        font-size: 11px;
        font-weight: 700;
        letter-spacing: 0.06em;
        text-transform: uppercase;
        color: var(--m-ink-muted, #948b82);
        margin-bottom: 8px;
      }
      .username {
        font-family: 'Iowan Old Style', Palatino, Georgia, serif;
        font-size: 26px;
        color: var(--m-ink, #2c2825);
      }
      .btn {
        border: 0;
        border-radius: 12px;
        padding: 14px 18px;
        font-size: 15px;
        font-weight: 650;
        cursor: pointer;
        width: 100%;
        margin: 8px 0;
      }
      .btn:disabled {
        opacity: 0.55;
        cursor: default;
      }
      .btn.primary {
        background: var(--m-ink, #2c2825);
        color: var(--m-surface, #fefdfb);
      }
      .btn.ghost {
        background: transparent;
        color: var(--m-ink, #2c2825);
        border: 0.5px solid var(--m-border, #ddd8d1);
      }
      .btn.load-more {
        margin-top: 12px;
      }
      .feed-endless-sentinel {
        height: 1px;
        width: 100%;
        pointer-events: none;
      }
      .feed-state.soft {
        margin: 10px 0 4px;
        text-align: center;
        color: var(--m-ink-muted, #948b82);
        font-size: 13px;
      }
      .skeleton {
        height: 96px;
        border-radius: 14px;
        background: var(--m-surface, #fefdfb);
        border: 0.5px solid var(--m-border, #ddd8d1);
        margin-bottom: 12px;
      }
      .chips {
        display: flex;
        gap: 4px;
        overflow-x: auto;
        margin: 0 -16px 12px;
        padding: 0 16px 8px;
        scrollbar-width: none;
      }
      .chips::-webkit-scrollbar {
        display: none;
      }
      .chip {
        flex: 0 0 auto;
        border: 0;
        background: transparent;
        color: var(--m-ink-muted, #948b82);
        font-size: 12px;
        font-weight: 700;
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
        bottom: 2px;
        height: 1px;
        background: var(--m-ink, #2c2825);
      }
      .chip.create {
        margin-left: auto;
        color: var(--m-ink, #2c2825);
      }
      .feed-rank-bar {
        display: flex;
        flex-wrap: wrap;
        align-items: center;
        gap: 8px;
        padding: 4px 2px 12px;
      }
      .feed-rank-title {
        font-family: ui-serif, Georgia, serif;
        font-size: 18px;
        font-weight: 500;
        color: var(--m-ink, #2c2825);
      }
      .feed-rank-meta {
        font-size: 11px;
        font-weight: 650;
        color: var(--m-ink-muted, #948b82);
        padding: 4px 8px;
        border-radius: 999px;
        background: rgba(44, 40, 37, 0.06);
        border: 0.5px solid var(--m-border, #ddd8d1);
      }
      .space-card,
      .post-card {
        display: flex;
        flex-direction: column;
        width: 100%;
        text-align: left;
        border-top: 1px solid var(--m-border, #ddd8d1);
        border-bottom: 1px solid var(--m-border, #ddd8d1);
        border-left: 0;
        border-right: 0;
        background: var(--m-surface, #fefdfb);
        border-radius: 0;
        padding: var(--masq-card-pad);
        margin: 0 0 var(--masq-gap);
        font-size: var(--masq-body);
        box-sizing: border-box;
        color: inherit;
        cursor: pointer;
        box-shadow: 0 10px 28px rgba(44, 40, 37, 0.06);
        /* Content-sized — min-height was stretching short text/image cards unevenly. */
        min-height: 0;
      }
      .space-card .space-desc {
        flex: 1 1 auto;
      }
      /* Actions (and space meta) pin to the card foot — post handle stays at the top. */
      .post-card .post-actions,
      .space-card .space-meta {
        margin-top: auto;
        padding-top: 0.75rem;
      }
      .post-card > .post-meta {
        margin-top: 0;
        margin-bottom: 0.85rem;
        padding-top: 0;
      }
      .post-card > .post-title {
        margin-top: 0;
      }
      .post-card > .post-body {
        margin-top: 0.55rem;
      }
      .post-card > .post-title + .post-body {
        margin-top: 0.45rem;
      }
      .space-card-top {
        display: flex;
        align-items: center;
        gap: 0.5rem;
      }
      .space-title,
      .post-title {
        font-size: var(--masq-post-title);
        font-weight: 650;
        color: var(--m-ink, #2c2825);
        margin: 0;
      }
      .space-slug {
        font-size: var(--masq-meta);
        color: var(--m-ink-muted, #948b82);
        margin-top: 0.125rem;
      }
      .space-desc,
      .post-body {
        margin: 0.75rem 0 0;
        color: var(--m-ink, #2c2825);
        font-size: clamp(1.0625rem, 2.6vw, 1.125rem); /* ~17–18px */
        line-height: 1.58;
        letter-spacing: 0.01em;
        display: -webkit-box;
        -webkit-line-clamp: 5;
        -webkit-box-orient: vertical;
        overflow: hidden;
      }
      .detail-body {
        -webkit-line-clamp: unset;
        display: block;
        font-size: clamp(1.125rem, 1.2vw, 1.1875rem); /* ~18–19px */
        line-height: 1.6;
        letter-spacing: 0.01em;
        white-space: pre-wrap;
      }
      .post-media {
        margin: 0.75rem 0 0;
        width: calc(100% + (var(--masq-card-pad-x) * 2));
        margin-left: calc(-1 * var(--masq-card-pad-x));
        margin-right: calc(-1 * var(--masq-card-pad-x));
        overflow: hidden;
        background: #111;
        position: relative;
      }
      .post-media.is-detail {
        border-radius: 10px;
        width: 100%;
        margin-left: 0;
        margin-right: 0;
      }
      /* Shared 16:9 media frame — images + videos keep the same card height. */
      .post-media.is-image,
      .post-media.is-video {
        aspect-ratio: 16 / 9;
        max-height: min(52vh, 480px);
        width: calc(100% + (var(--masq-card-pad-x) * 2));
      }
      .post-media.is-detail.is-image,
      .post-media.is-detail.is-video {
        width: 100%;
        max-height: min(64vh, 560px);
      }
      .post-media-img {
        display: block;
        width: 100%;
        height: 100%;
        max-height: none;
        object-fit: contain;
        object-position: center center;
        background: #111;
        cursor: zoom-in;
        position: absolute;
        inset: 0;
      }
      .masq-video-poster {
        position: absolute;
        inset: 0;
        display: block;
        width: 100%;
        height: 100%;
        border: 0;
        padding: 0;
        margin: 0;
        background: #111;
        cursor: pointer;
      }
      .masq-video-poster img {
        display: block;
        width: 100%;
        height: 100%;
        object-fit: cover;
        background: #111;
      }
      .masq-video-play {
        position: absolute;
        inset: 0;
        display: grid;
        place-items: center;
        color: #fff;
        font-size: 28px;
        text-shadow: 0 2px 12px rgba(0, 0, 0, 0.55);
        background: radial-gradient(circle at center, rgba(0, 0, 0, 0.28), transparent 62%);
        pointer-events: none;
      }
      /* Keep the player inside the same 16:9 frame — play must not grow the card. */
      :host ::ng-deep .post-media.is-video app-video-player.masq-inline-player,
      :host ::ng-deep .post-media.is-video app-video-player.masq-inline-player .video-shell {
        position: absolute !important;
        inset: 0 !important;
        width: 100% !important;
        height: 100% !important;
        max-height: none !important;
        display: block !important;
        overflow: hidden !important;
        background: #000 !important;
      }
      :host ::ng-deep .post-media.is-video app-video-player.masq-inline-player video {
        position: absolute !important;
        inset: 0 !important;
        width: 100% !important;
        height: 100% !important;
        max-height: none !important;
        object-fit: contain !important;
        background: #000 !important;
        z-index: 0 !important;
      }
      /* Timeline / chrome must sit above the video and stay tappable. */
      :host ::ng-deep .post-media.is-video app-video-player.masq-inline-player .matterya-controls,
      :host ::ng-deep .post-media.is-video app-video-player.masq-inline-player .spark-timeline {
        z-index: 40 !important;
        pointer-events: auto !important;
      }
      :host ::ng-deep .post-media.is-video app-video-player.masq-inline-player .spark-timeline {
        opacity: 1 !important;
      }
      :host ::ng-deep .post-media.is-video app-video-player.masq-inline-player .mc-scrub,
      :host ::ng-deep .post-media.is-video app-video-player.masq-inline-player .spark-scrub {
        touch-action: none;
        cursor: pointer;
      }
      .lightbox {
        position: fixed;
        inset: 0;
        z-index: 12000;
        background: rgba(10, 10, 12, 0.92);
        display: grid;
        place-items: center;
        padding: 24px;
        box-sizing: border-box;
      }
      .lightbox-frame {
        max-width: min(96vw, 1200px);
        max-height: 92vh;
        display: grid;
        place-items: center;
      }
      .lightbox-frame img {
        max-width: 96vw;
        max-height: 92vh;
        width: auto;
        height: auto;
        object-fit: contain;
        border-radius: 8px;
      }
      .lightbox-close {
        position: fixed;
        top: 16px;
        right: 16px;
        width: 44px;
        height: 44px;
        border-radius: 999px;
        border: 0;
        background: rgba(255, 255, 255, 0.14);
        color: #fff;
        font-size: 28px;
        line-height: 1;
        cursor: pointer;
      }
      .space-meta,
      .post-meta {
        display: flex;
        flex-wrap: wrap;
        align-items: center;
        gap: 6px;
        margin-top: 0;
        font-size: 12px;
        color: var(--m-ink-muted, #948b82);
      }
      .pill {
        font-size: 10px;
        font-weight: 700;
        text-transform: uppercase;
        padding: 2px 8px;
        border-radius: 999px;
        background: rgba(44, 40, 37, 0.08);
        color: var(--m-ink, #2c2825);
      }
      .pill.soft {
        background: var(--m-canvas-muted, #f2f0ec);
        color: var(--m-ink-muted, #948b82);
      }
      .post-actions {
        display: flex;
        align-items: center;
        gap: 0.5rem;
        margin-top: 0.75rem;
      }
      .vote {
        border: 0;
        background: transparent;
        color: var(--m-ink-muted, #948b82);
        cursor: pointer;
        font-size: var(--masq-body);
        padding: 0.35rem 0.45rem;
        display: inline-flex;
        align-items: center;
        justify-content: center;
        min-width: 2.25rem;
        min-height: 2.25rem;
      }
      .vote.on {
        color: var(--m-ink, #2c2825);
      }
      /* iOS MatteryaThumbIcon — hand.thumbsup / rotated for dislike */
      .vote .thumb {
        width: 1.25rem;
        height: 1.25rem;
        display: block;
      }
      .vote .thumb-down {
        transform: rotate(180deg);
      }
      .score,
      .comments {
        font-size: var(--masq-meta);
        color: var(--m-ink-secondary, #6b645d);
      }
      .linkish {
        border: 0;
        background: transparent;
        color: var(--m-ink, #2c2825);
        cursor: pointer;
        padding: 0;
        font: inherit;
        font-weight: 650;
      }
      .state {
        padding: 36px 8px;
        text-align: center;
        color: var(--m-ink-muted, #948b82);
        font-size: 14px;
        line-height: 1.45;
      }
      .state strong {
        display: block;
        color: var(--m-ink, #2c2825);
        font-size: 16px;
        margin-bottom: 6px;
      }
      .state.error {
        color: var(--m-danger, #ea000b);
      }
      .state.soft {
        padding: 16px 0;
      }
      .space-detail-head h1 {
        margin-bottom: 4px;
      }
      .space-actions {
        display: flex;
        gap: 8px;
        margin: 12px 0;
      }
      .space-actions .btn {
        width: auto;
        flex: 1;
        margin: 0;
      }
      .rules {
        margin: 12px 0 20px;
        padding: 12px 14px;
        border-radius: 12px;
        background: var(--m-canvas-muted, #f2f0ec);
      }
      .rules ol {
        margin: 0;
        padding-left: 18px;
        color: var(--m-ink-secondary, #6b645d);
        font-size: 13px;
      }
      .composer {
        margin: 16px 0 20px;
        padding: 14px;
        border-radius: 14px;
        border: 0.5px solid var(--m-border, #ddd8d1);
        background: var(--m-surface, #fefdfb);
      }
      .field {
        width: 100%;
        box-sizing: border-box;
        border: 0.5px solid var(--m-border, #ddd8d1);
        border-radius: 10px;
        padding: 12px 14px;
        margin: 0 0 10px;
        background: var(--m-paper, #f8f6f2);
        color: var(--m-ink, #2c2825);
        font: inherit;
      }
      .field.area {
        resize: vertical;
        min-height: 96px;
      }
      .comments .comment {
        padding: 12px 0;
        border-bottom: 0.5px solid var(--m-divider, #e2ded8);
        box-sizing: border-box;
      }
      .comments .comment p {
        margin: 6px 0 0;
        color: var(--m-ink, #2c2825);
        white-space: pre-wrap;
      }
      .comments .reply-btn {
        margin-left: 0.35rem;
        font-size: var(--masq-meta);
        font-weight: 650;
        color: var(--m-ink-secondary, #6b645d);
      }
      .comments .reply-banner {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 0.75rem;
        margin: 0 0 10px;
        padding: 8px 10px;
        border-radius: 10px;
        background: var(--m-canvas-muted, #f2f0ec);
        color: var(--m-ink-secondary, #6b645d);
        font-size: 13px;
      }
      .search-field input {
        width: 100%;
        box-sizing: border-box;
        border: 0.5px solid var(--m-border, #ddd8d1);
        border-radius: 12px;
        padding: 12px 14px;
        margin: 0 0 14px;
        background: var(--m-paper, #f8f6f2);
        color: var(--m-ink, #2c2825);
        font: inherit;
      }
      .sr-only {
        position: absolute;
        width: 1px;
        height: 1px;
        padding: 0;
        margin: -1px;
        overflow: hidden;
        clip: rect(0, 0, 0, 0);
        border: 0;
      }
      .search-section {
        margin: 0 0 18px;
      }
      .search-section h2 {
        margin: 0 0 8px;
        font-size: 13px;
        letter-spacing: 0.04em;
        text-transform: uppercase;
        color: var(--m-ink-muted, #8a8278);
      }
      .search-row,
      .dm-row,
      .notif-row {
        display: flex;
        flex-direction: column;
        gap: 4px;
        width: 100%;
        text-align: left;
        border: 0.5px solid var(--m-border, #ddd8d1);
        border-radius: 14px;
        background: var(--m-surface, #fffcf8);
        padding: 12px 14px;
        margin: 0 0 8px;
        cursor: pointer;
        color: inherit;
        font: inherit;
      }
      .search-row .muted {
        font-size: 12px;
      }
      .dm-title {
        font-weight: 700;
      }
      .dm-preview {
        font-size: 12px;
        color: var(--m-ink-muted, #8a8278);
      }
      .dm-row.active {
        border-color: rgba(44, 40, 37, 0.35);
        background: rgba(44, 40, 37, 0.06);
      }
      .dm-thread {
        display: flex;
        flex-direction: column;
        gap: 12px;
        min-height: min(60vh, 640px);
      }
      .dm-thread-list {
        flex: 1;
        display: flex;
        flex-direction: column;
        gap: 10px;
        padding: 4px 0 12px;
      }
      .dm-bubble {
        align-self: flex-start;
        max-width: min(86%, 420px);
        padding: 10px 12px;
        border-radius: 14px 14px 14px 4px;
        background: var(--m-surface, #fffcf8);
        border: 0.5px solid var(--m-border, #ddd8d1);
      }
      .dm-bubble.me {
        align-self: flex-end;
        border-radius: 14px 14px 4px 14px;
        background: rgba(44, 40, 37, 0.08);
        border-color: rgba(44, 40, 37, 0.2);
      }
      .dm-bubble-body {
        color: var(--m-ink, #2c2825);
        white-space: pre-wrap;
        word-break: break-word;
        font-size: 14px;
        line-height: 1.4;
      }
      .dm-bubble-time {
        margin-top: 4px;
        font-size: 11px;
        color: var(--m-ink-muted, #8a8278);
      }
      .dm-composer {
        display: flex;
        gap: 10px;
        align-items: center;
        position: sticky;
        bottom: calc(var(--tabs-safe, 72px) + 8px);
        padding-top: 8px;
        background: linear-gradient(180deg, transparent, var(--m-canvas, #f5f2ed) 28%);
      }
      .dm-composer .field {
        flex: 1;
        margin: 0;
      }
      .notif-row.unread {
        border-color: rgba(180, 50, 50, 0.35);
        background: rgba(180, 50, 50, 0.06);
      }
      .inbox-split {
        display: flex;
        flex-direction: column;
        gap: 22px;
      }
      .inbox-pane-head {
        display: flex;
        align-items: baseline;
        justify-content: space-between;
        gap: 12px;
        margin-bottom: 10px;
      }
      .inbox-pane-head h2 {
        margin: 0;
        font-size: 16px;
      }
      .btn.tiny {
        padding: 6px 10px;
        font-size: 11px;
      }
      /* Desktop: centered, wider column + larger chrome/cards/type */
      @media (min-width: 900px) {
        :host {
          --masq-pane: calc(100vw - var(--m-sidebar-w, 244px));
          /* Wider centered column in the content pane */
          --masq-col: min(100%, clamp(44rem, calc(var(--masq-pane) * 0.88), 56rem));
          --masq-pad: clamp(1.125rem, 1.5vw, 1.75rem);
          --masq-title: clamp(1.5rem, 1.5vw, 1.75rem);
          --masq-body: clamp(1.0625rem, 1.1vw, 1.125rem);
          --masq-meta: clamp(0.8125rem, 0.9vw, 0.9375rem);
          --masq-card-pad-y: clamp(1.375rem, 1.5vw, 1.75rem);
          --masq-card-pad-x: clamp(1.25rem, 1.4vw, 1.625rem);
          --masq-card-pad: var(--masq-card-pad-y) var(--masq-card-pad-x);
          --masq-card-radius: 1.125rem;
          --masq-card-min-h: clamp(9rem, 14vw, 11.5rem);
          --masq-gap: clamp(0.875rem, 1.1vw, 1.125rem);
          --masq-tab: clamp(0.8125rem, 0.9vw, 0.875rem);
          --masq-post-title: clamp(1.125rem, 1.15vw, 1.25rem);
        }
        .anon-shell {
          padding-bottom: 3rem;
          background: transparent;
        }
        .anon-top {
          max-width: var(--masq-col);
          margin-left: auto;
          margin-right: auto;
          border-radius: 0 0 0.75rem 0.75rem;
          border-left: 0.5px solid var(--m-divider, #e2ded8);
          border-right: 0.5px solid var(--m-divider, #e2ded8);
        }
        .anon-body {
          padding-top: 1.25rem;
          max-width: var(--masq-col);
          margin-left: auto;
          margin-right: auto;
        }
        .anon-title {
          font-size: var(--masq-title);
        }
        .anon-top-leading,
        .anon-top-actions {
          width: clamp(6.5rem, 12vw, 8.5rem);
        }
        .inbox-split {
          display: grid;
          grid-template-columns: 1fr 1fr;
          gap: clamp(1.125rem, 1.5vw, 1.75rem);
          align-items: start;
        }
      }
      @media (min-width: 1280px) {
        :host {
          --masq-col: min(100%, clamp(48rem, calc(var(--masq-pane) * 0.85), 60rem));
          --masq-post-title: 1.25rem;
          --masq-body: 1.125rem;
        }
      }
      @media (min-width: 1600px) {
        :host {
          --masq-col: min(100%, clamp(52rem, calc(var(--masq-pane) * 0.8), 64rem));
          --masq-pad: clamp(1.25rem, 1.4vw, 2rem);
          --masq-title: 1.875rem;
          --masq-post-title: 1.3125rem;
          --masq-body: 1.125rem;
        }
      }
      @media (min-width: 1920px) {
        :host {
          --masq-col: min(100%, clamp(56rem, calc(var(--masq-pane) * 0.72), 68rem));
        }
      }
    `,
  ],
})
export class AnonymousPageComponent implements OnInit, AfterViewChecked, OnDestroy {
  readonly copy = MatteryaCopy;
  phase: Phase = 'loading';
  session: AnonymousSession | null = null;
  error = '';
  meHint = '';
  busy = false;
  previewUsername = '';

  /** iOS AnonymousRootView defaults to Feed as the primary Masquerade surface. */
  shellTab: ShellTab = 'feed';
  shellTabs: Array<{ id: ShellTab; title: string }> = [
    { id: 'feed', title: 'Feed' },
    { id: 'spaces', title: 'Spaces' },
    { id: 'inbox', title: 'Inbox' },
    { id: 'me', title: 'Me' },
  ];
  /** Top-bar search icon → themed field under shell tabs. */
  searchPanelOpen = false;
  view: View = { kind: 'shell' };
  private viewStack: View[] = [];
  @ViewChild('masqSearchInput') masqSearchInput?: ElementRef<HTMLInputElement>;

  spaceFilters = SPACE_FILTERS;
  spaceFilter: AnonymousSpaceFilter = 'for_you';
  spaces: AnonymousSpace[] = [];
  spacesCursor: string | null = null;
  spacesLoading = false;
  spacesError = '';

  feedPosts: AnonymousPost[] = [];
  /** Single Masquerade feed/space video mount — posters elsewhere stay silent. */
  playingMasqPostId: string | null = null;
  lightboxUrl: string | null = null;
  /** Hide broken media tiles after img error (expired signed URL, etc.). */
  private mediaBrokenIds = new Set<string>();
  feedCursor: string | null = null;
  /** Always true for soft-recycle endless (iOS AnonymousStore.feedHasMore). */
  feedHasMore = true;
  feedLoading = false;
  feedError = '';
  feedSurface: string | null = null;
  feedModelVersion: string | null = null;
  feedMixLabel: string | null = null;
  masqueradeCreateOpen = false;

  @ViewChild('feedEndlessSentinel') feedEndlessSentinel?: ElementRef<HTMLElement>;
  private endlessObserver: IntersectionObserver | null = null;
  private bodyScrollListener: (() => void) | null = null;
  /** Session-seen ids — cleared to recent suffix on soft-recycle (iOS parity). */
  private sessionSeenFeedIds = new Set<string>();
  /** Avoid IO/scroll busy-loop when soft-recycle returns only on-screen dupes. */
  private feedMoreCooldownUntil = 0;
  private static readonly FEED_SOFT_CAP = 120;

  currentSpace: AnonymousSpace | null = null;
  spaceLoading = false;
  spaceError = '';
  spacePosts: AnonymousPost[] = [];
  spacePostsCursor: string | null = null;
  spacePostsLoading = false;

  currentPost: AnonymousPost | null = null;
  postLoading = false;
  postError = '';
  comments: AnonymousComment[] = [];
  commentsLoading = false;

  composeTitle = '';
  composeBody = '';
  commentBody = '';
  /** When set, composer posts a reply under this comment (iOS replyParentId). */
  replyParentId: string | null = null;
  composeError = '';
  newSpaceTitle = '';
  newSpaceDesc = '';
  newSpaceCategory = '';

  searchQuery = '';
  searchLoading = false;
  searchPeople: AnonymousProfile[] = [];
  searchSpaces: AnonymousSpace[] = [];
  searchPosts: AnonymousPost[] = [];
  private searchTimer: ReturnType<typeof setTimeout> | null = null;

  dmThreads: Conversation[] = [];
  dmLoading = false;
  dmError = '';
  activeDmId: string | null = null;
  activeDmConversation: Conversation | null = null;
  dmMessages: Message[] = [];
  dmThreadLoading = false;
  dmThreadError = '';
  dmComposeBody = '';
  dmComposeError = '';
  dmSendBusy = false;
  meId: string | null = null;

  publicProfile: AnonymousPublicProfilePayload | null = null;
  profilePosts: AnonymousPost[] = [];
  profileLoading = false;
  profilePostsLoading = false;
  profileError = '';

  notifications: AnonymousNotification[] = [];
  notifLoading = false;
  notifUnread = 0;

  skeletonSlots = [0, 1, 2, 3, 4];

  /** iOS AnonymousSpacesOnboardingView candidates */
  onboardingSpaces: AnonymousSpace[] = [];
  onboardingLoading = false;
  joiningIds: Record<string, boolean> = {};
  readonly welcomeLetterBlocks = AnonymousPageComponent.parseWelcomeLetter(
    MatteryaCopy.anonymousWelcomeLetterBody
  );

  private destroyed = false;

  constructor(
    private anon: AnonymousService,
    private messages: MessagesService,
    private auth: AuthService,
    private router: Router,
    private notificationsUi: NotificationsUiService,
    private cdr: ChangeDetectorRef
  ) {}

  get headerTitle(): string {
    if (this.view.kind === 'create_space') return this.copy.anonymousCreateSpace;
    if (this.view.kind === 'space') return this.currentSpace?.title || 'Space';
    if (this.view.kind === 'post') return 'Post';
    if (this.view.kind === 'profile') {
      return this.publicProfile?.profile?.username
        ? `@${this.publicProfile.profile.username}`
        : 'Profile';
    }
    if (this.view.kind === 'dm') {
      return this.activeDmConversation
        ? this.dmTitle(this.activeDmConversation)
        : 'Messages';
    }
    return this.copy.matteryaMasquerade;
  }

  /**
   * Wilde epigraph — header only on attest / claim gates (iOS AnonymousRootView),
   * and again inside the welcome letter body. Never on pickSpaces / ready.
   */
  get showWildeEpigraph(): boolean {
    if (this.phase !== 'need_attest' && this.phase !== 'need_username') return false;
    return !this.hasSeenWilde();
  }

  private static parseWelcomeLetter(body: string): Array<{ text: string; strong: boolean }> {
    return String(body || '')
      .split(/\n\n+/)
      .map((chunk) => chunk.trim())
      .filter(Boolean)
      .map((chunk) => {
        const m = /^\*\*(.+)\*\*$/s.exec(chunk);
        if (m) return { text: m[1].trim(), strong: true };
        return { text: chunk.replace(/\*\*/g, ''), strong: false };
      });
  }

  private storageFlag(key: string): boolean {
    try {
      const v = localStorage.getItem(key);
      return v === '1' || v === 'true';
    } catch {
      return false;
    }
  }

  private setStorageFlag(key: string): void {
    try {
      localStorage.setItem(key, '1');
    } catch {
      // ignore quota / private mode
    }
  }

  private hasSeenWilde(): boolean {
    return this.storageFlag(WILDE_SEEN_KEY);
  }

  /** iOS markWildeSeenIfReady — dismiss header Wilde once past claim. */
  private markWildeSeenIfReady(): void {
    if (
      this.phase !== 'ready' &&
      this.phase !== 'welcomeLetter' &&
      this.phase !== 'pickSpaces' &&
      !this.session?.profile
    ) {
      return;
    }
    this.setStorageFlag(WILDE_SEEN_KEY);
  }

  private hasCompletedWelcomeLetter(): boolean {
    return this.storageFlag(WELCOME_LETTER_SEEN_KEY);
  }

  private hasCompletedSpacesOnboarding(): boolean {
    return this.storageFlag(SPACES_ONBOARDING_SEEN_KEY);
  }

  toastMePlaceholder(message: string): void {
    this.meHint = message;
    this.paint();
    window.setTimeout(() => {
      if (this.destroyed) return;
      if (this.meHint === message) {
        this.meHint = '';
        this.paint();
      }
    }, 3200);
  }

  ngOnInit(): void {
    // Soft re-entry: paint last ready shell instantly, then quiet refresh (iOS keep-shell).
    if (typeof document !== 'undefined') {
      this.bodyScrollListener = () => this.maybeLoadMoreFromScroll();
      document.body.addEventListener('scroll', this.bodyScrollListener, { passive: true });
    }
    if (this.tryRestoreShell()) {
      void this.quietRefreshAfterSoftEntry();
      return;
    }
    void this.bootstrap();
  }

  ngAfterViewChecked(): void {
    this.ensureEndlessObserver();
  }

  ngOnDestroy(): void {
    this.persistShellSnapshot();
    this.destroyed = true;
    if (this.searchTimer) clearTimeout(this.searchTimer);
    this.endlessObserver?.disconnect();
    this.endlessObserver = null;
    if (this.bodyScrollListener && typeof document !== 'undefined') {
      document.body.removeEventListener('scroll', this.bodyScrollListener);
      this.bodyScrollListener = null;
    }
  }

  /** Restore ready Masquerade shell from in-memory snapshot — no loading gate flash. */
  private tryRestoreShell(): boolean {
    const snap = this.anon.getShellSnapshot();
    if (!snap?.session?.profile || !snap.session.age_attested) return false;
    this.session = snap.session;
    this.phase = 'ready';
    this.view = { kind: 'shell' };
    this.viewStack = [];
    const restoredTab = snap.shellTab || 'feed';
    if (restoredTab === 'search') {
      this.shellTab = 'feed';
      this.searchPanelOpen = true;
    } else {
      this.shellTab = restoredTab as ShellTab;
      this.searchPanelOpen = false;
    }
    this.feedPosts = snap.feedPosts?.slice() || [];
    this.feedCursor = snap.feedCursor;
    this.feedHasMore = true;
    for (const p of this.feedPosts) {
      if (p?.id) this.sessionSeenFeedIds.add(p.id);
    }
    this.feedSurface = snap.feedSurface;
    this.feedModelVersion = snap.feedModelVersion;
    this.feedMixLabel = snap.feedMixLabel;
    this.spaces = snap.spaces?.slice() || [];
    this.spacesCursor = snap.spacesCursor;
    this.paint();
    return true;
  }

  private persistShellSnapshot(): void {
    if (this.phase !== 'ready' || !this.session) return;
    this.anon.saveShellSnapshot({
      session: this.session,
      shellTab: this.shellTab,
      feedPosts: this.feedPosts,
      feedCursor: this.feedCursor,
      feedSurface: this.feedSurface,
      feedModelVersion: this.feedModelVersion,
      feedMixLabel: this.feedMixLabel,
      spaces: this.spaces,
      spacesCursor: this.spacesCursor,
    });
  }

  /** Background freshen after soft re-entry — keep painted cards. */
  private async quietRefreshAfterSoftEntry(): Promise<void> {
    try {
      const res = await this.anon.session();
      if (this.destroyed) return;
      if (!res || (res as any).ok === false) return;
      this.applySessionSoft(res as AnonymousSession);
      if (this.shellTab === 'feed') {
        // reset=true with painted cards soft-merges (no blank flash).
        void this.loadFeed(true);
      } else if (this.shellTab === 'spaces' && !this.spaces.length) {
        void this.loadSpaces(true);
      }
    } catch {
      // keep snapshot
    }
  }

  /** Soft apply: never drop ready → loading when already painted. */
  private applySessionSoft(session: AnonymousSession): void {
    this.session = session;
    if (!session.eligible || session.profile?.state === 'suspended') {
      this.applySession(session);
      return;
    }
    if (!session.age_attested || !session.profile) {
      this.applySession(session);
      return;
    }
    this.phase = 'ready';
    this.persistShellSnapshot();
    this.paint();
  }

  private paint(): void {
    if (this.destroyed) return;
    try {
      this.cdr.detectChanges();
    } catch {
      // destroyed
    }
  }

  async bootstrap(): Promise<void> {
    this.phase = 'loading';
    this.error = '';
    this.paint();
    let res = await this.anon.session();
    if (this.destroyed) return;
    // Phone Safari: token race can 401 while the app session is still valid — retry once.
    if (
      res &&
      (res as AnonymousApiError).ok === false &&
      ((res as AnonymousApiError).code === 'unauthenticated' ||
        (res as AnonymousApiError).status === 401)
    ) {
      const stillIn = this.auth.peekUser() || (await this.auth.getUser(4500));
      if (stillIn) {
        await new Promise((r) => setTimeout(r, 350));
        res = await this.anon.session();
        if (this.destroyed) return;
      }
    }
    if (!res || (res as AnonymousApiError).ok === false) {
      const err = res as AnonymousApiError;
      this.error = this.anon.errorMessage(err);
      if (err?.code === 'unauthenticated' || err?.status === 401) {
        this.phase = 'unauthenticated';
      } else if (err?.code === 'under_18') {
        this.phase = 'under18';
      } else if (err?.code === 'missing_birthdate') {
        this.phase = 'missing_birthdate';
      } else {
        this.phase = 'offline';
      }
      this.paint();
      return;
    }
    this.applySession(res as AnonymousSession);
  }

  private applySession(session: AnonymousSession): void {
    this.session = session;
    if (!session.eligible) {
      if (session.code === 'missing_birthdate') {
        this.phase = 'missing_birthdate';
      } else if (session.code === 'under_18') {
        this.phase = 'under18';
      } else {
        this.phase = 'under18';
      }
      this.paint();
      return;
    }
    if (session.profile?.state === 'suspended') {
      this.phase = 'suspended';
      this.paint();
      return;
    }
    if (!session.age_attested) {
      this.phase = 'need_attest';
      this.paint();
      return;
    }
    if (!session.profile) {
      this.phase = 'need_username';
      this.previewUsername = this.localPreviewUsername();
      this.paint();
      return;
    }
    // iOS: claim/attest → welcome letter → Space picker → Feed.
    if (!this.hasCompletedWelcomeLetter()) {
      this.phase = 'welcomeLetter';
      this.markWildeSeenIfReady();
      this.paint();
      return;
    }
    if (!this.hasCompletedSpacesOnboarding()) {
      this.phase = 'pickSpaces';
      this.markWildeSeenIfReady();
      this.paint();
      void this.loadOnboardingSpaces();
      return;
    }
    this.phase = 'ready';
    this.markWildeSeenIfReady();
    this.shellTab = 'feed';
    this.paint();
    void this.loadSpaces(true);
    void this.loadFeed(true);
    this.persistShellSnapshot();
  }

  completeWelcomeLetter(): void {
    this.setStorageFlag(WELCOME_LETTER_SEEN_KEY);
    this.markWildeSeenIfReady();
    if (!this.hasCompletedSpacesOnboarding()) {
      this.phase = 'pickSpaces';
      this.paint();
      void this.loadOnboardingSpaces();
      return;
    }
    this.completeSpacesOnboarding();
  }

  completeSpacesOnboarding(): void {
    this.setStorageFlag(SPACES_ONBOARDING_SEEN_KEY);
    this.markWildeSeenIfReady();
    this.phase = 'ready';
    this.shellTab = 'feed';
    this.view = { kind: 'shell' };
    this.viewStack = [];
    this.paint();
    void this.loadFeed(true);
    void this.loadSpaces(true);
  }

  async loadOnboardingSpaces(): Promise<void> {
    if (this.onboardingLoading) return;
    this.onboardingLoading = true;
    this.paint();
    try {
      // iOS: forYou + popular, then free fill (AnonymousStore.spacesOnboardingCandidates).
      const [forYou, popular, free] = await Promise.all([
        this.anon.listSpaces('for_you', null, 24),
        this.anon.listSpaces('popular', null, 24),
        this.anon.listSpaces('free', null, 24),
      ]);
      if (this.destroyed) return;
      const merged: AnonymousSpace[] = [];
      const seen = new Set<string>();
      const packs = [forYou, popular, free];
      for (const res of packs) {
        if ((res as AnonymousApiError).ok === false) continue;
        for (const space of (res as { spaces: AnonymousSpace[] }).spaces || []) {
          if (this.isPaidSpace(space)) continue;
          if (seen.has(space.id)) continue;
          seen.add(space.id);
          merged.push(space);
          if (merged.length >= 24) break;
        }
        if (merged.length >= 24) break;
      }
      this.onboardingSpaces = merged;
    } finally {
      this.onboardingLoading = false;
      this.paint();
    }
  }

  async joinOnboardingSpace(space: AnonymousSpace): Promise<void> {
    if (!space || space.joined || this.joiningIds[space.id]) return;
    this.joiningIds = { ...this.joiningIds, [space.id]: true };
    this.paint();
    const res = await this.anon.join(space.id);
    this.joiningIds = { ...this.joiningIds, [space.id]: false };
    if ((res as AnonymousApiError).ok === false) {
      this.paint();
      return;
    }
    this.onboardingSpaces = this.onboardingSpaces.map((s) =>
      s.id === space.id ? { ...s, joined: true } : s
    );
    this.paint();
  }

  async attest(): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    this.error = '';
    this.paint();
    const res = await this.anon.attest();
    this.busy = false;
    if ((res as AnonymousApiError).ok === false) {
      this.error = this.anon.errorMessage(res as AnonymousApiError);
      this.paint();
      return;
    }
    const next = await this.anon.session();
    if ((next as AnonymousApiError).ok === false) {
      // Attest succeeded; advance locally.
      this.applySession({
        ok: true,
        eligible: true,
        profile: (res as any).profile ?? null,
        age_attested: true,
        paid_enabled: this.session?.paid_enabled ?? false,
      });
      return;
    }
    this.applySession(next as AnonymousSession);
  }

  async claimUsername(): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    this.error = '';
    this.paint();
    const res = await this.anon.claimProfile();
    this.busy = false;
    if ((res as AnonymousApiError).ok === false) {
      this.error = this.anon.errorMessage(res as AnonymousApiError);
      this.paint();
      return;
    }
    const profile = (res as { profile: any }).profile;
    this.applySession({
      ok: true,
      eligible: true,
      profile,
      age_attested: true,
      paid_enabled: this.session?.paid_enabled ?? false,
    });
  }

  setShellTab(tab: ShellTab): void {
    this.shellTab = tab;
    this.searchPanelOpen = false;
    this.view = { kind: 'shell' };
    this.viewStack = [];
    if (tab !== 'feed') {
      this.endlessObserver?.disconnect();
      this.endlessObserver = null;
    }
    if (tab === 'feed' && !this.feedPosts.length) void this.loadFeed(true);
    if (tab === 'spaces' && !this.spaces.length) void this.loadSpaces(true);
    if (tab === 'inbox') {
      void this.loadMasqueradeInbox(true);
      void this.loadNotifications(true);
    }
    this.paint();
  }

  toggleSearchPanel(): void {
    this.searchPanelOpen = !this.searchPanelOpen;
    if (this.searchPanelOpen) {
      if (this.searchQuery.trim()) void this.runSearch();
      queueMicrotask(() => this.masqSearchInput?.nativeElement?.focus());
    }
    this.paint();
  }

  clearSearchQuery(): void {
    this.searchQuery = '';
    this.searchPeople = [];
    this.searchSpaces = [];
    this.searchPosts = [];
    this.searchLoading = false;
    this.paint();
    queueMicrotask(() => this.masqSearchInput?.nativeElement?.focus());
  }

  setSpaceFilter(filter: AnonymousSpaceFilter): void {
    this.spaceFilter = filter;
    this.shellTab = 'spaces';
    void this.loadSpaces(true);
  }

  async loadSpaces(reset: boolean): Promise<void> {
    if (this.spacesLoading) return;
    this.spacesLoading = true;
    if (reset) {
      this.spaces = [];
      this.spacesCursor = null;
      this.spacesError = '';
    }
    this.paint();
    const res = await this.anon.listSpaces(
      this.spaceFilter,
      reset ? null : this.spacesCursor,
      24
    );
    this.spacesLoading = false;
    if ((res as AnonymousApiError).ok === false) {
      this.spacesError = this.anon.errorMessage(res as AnonymousApiError, 'Couldn’t load Spaces.');
      this.paint();
      return;
    }
    const ok = res as { spaces: AnonymousSpace[]; next_cursor: string | null };
    this.spaces = reset ? ok.spaces : [...this.spaces, ...ok.spaces];
    this.spacesCursor = ok.next_cursor;
    this.paint();
  }

  loadMoreSpaces(): void {
    if (!this.spacesCursor) return;
    void this.loadSpaces(false);
  }

  async loadFeed(reset: boolean): Promise<void> {
    if (this.feedLoading) return;
    this.feedLoading = true;
    const keepPainted = reset && this.feedPosts.length > 0;
    if (reset) {
      this.mediaBrokenIds.clear();
      this.playingMasqPostId = null;
    }
    if (reset && !keepPainted) {
      this.feedPosts = [];
      this.feedCursor = null;
      this.sessionSeenFeedIds.clear();
      this.feedError = '';
      this.feedSurface = null;
      this.feedModelVersion = null;
      this.feedMixLabel = null;
    }
    this.paint();
    // Smaller first page for fast paint; endless sentinel tops up immediately after.
    const res = await this.anon.feed({
      sort: 'for_you',
      cursor: reset ? null : this.feedCursor,
      limit: reset ? 12 : 24,
    });
    this.feedLoading = false;
    if ((res as AnonymousApiError).ok === false) {
      this.feedError = this.anon.errorMessage(res as AnonymousApiError, 'Couldn’t load feed.');
      this.feedHasMore = true;
      this.paint();
      return;
    }
    const ok = res as {
      posts: AnonymousPost[];
      next_cursor: string | null;
      surface: string | null;
      modelVersion: string | null;
      candidateMix: Array<{ lane: string; count: number }>;
    };
    // Preserve MIND masquerade_for_you order — append only, never reshuffle.
    // Soft reset: merge newcomers under painted head (tab hop / quiet refresh).
    // Do NOT slice(0, N) after append — that drops newcomers when the head is already full.
    if (reset && keepPainted && ok.posts?.length) {
      const seen = new Set(this.feedPosts.map((p) => p.id));
      const newcomers = ok.posts.filter((p) => p?.id && !seen.has(p.id));
      this.feedPosts = [...this.feedPosts, ...newcomers];
    } else if (reset) {
      this.feedPosts = ok.posts || [];
    } else {
      const seen = new Set(this.feedPosts.map((p) => p.id));
      const newcomers = (ok.posts || []).filter((p) => p?.id && !seen.has(p.id));
      this.feedPosts = [...this.feedPosts, ...newcomers];
    }
    for (const p of ok.posts || []) {
      if (p?.id) this.sessionSeenFeedIds.add(p.id);
    }
    this.trimFeedSoftCap();
    this.feedCursor = ok.next_cursor;
    this.feedHasMore = true;
    if (ok.surface) this.feedSurface = ok.surface;
    if (ok.modelVersion) this.feedModelVersion = ok.modelVersion;
    if (ok.candidateMix?.length) {
      this.feedMixLabel = ok.candidateMix
        .slice(0, 3)
        .map((row) => row.lane.replace(/_/g, ' '))
        .filter(Boolean)
        .join(' · ');
    }
    this.persistShellSnapshot();
    this.paint();
    // Immediately top up so first paint stays light without a short feed cliff.
    if (reset && this.feedPosts.length && this.feedPosts.length < 20) {
      void this.loadMoreFeed();
    } else {
      requestAnimationFrame(() => this.maybeLoadMoreFromScroll());
    }
  }

  /**
   * Endless append — multi-hop dedupe + soft-recycle when cursor/ledger thin
   * (iOS AnonymousStore.loadMoreFeed).
   */
  async loadMoreFeed(): Promise<void> {
    if (this.feedLoading) return;
    if (Date.now() < this.feedMoreCooldownUntil) return;
    if (this.phase !== 'ready' || this.view.kind !== 'shell' || this.shellTab !== 'feed') {
      return;
    }
    this.trimFeedSoftCap();
    this.feedLoading = true;
    this.paint();
    let didAppend = false;
    try {
      let hops = 0;
      while (hops < 4 && !this.destroyed) {
        hops += 1;
        const cursor = this.feedCursor;
        const res = await this.anon.feed({
          sort: 'for_you',
          cursor: cursor || null,
          limit: 24,
        });
        if ((res as AnonymousApiError).ok === false) {
          this.feedHasMore = true;
          this.feedMoreCooldownUntil = Date.now() + 2000;
          return;
        }
        const ok = res as {
          posts: AnonymousPost[];
          next_cursor: string | null;
        };
        const seen = new Set(this.feedPosts.map((p) => p.id));
        const appended: AnonymousPost[] = [];
        for (const item of ok.posts || []) {
          if (!item?.id || seen.has(item.id)) continue;
          seen.add(item.id);
          this.sessionSeenFeedIds.add(item.id);
          appended.push(item);
        }
        this.feedCursor = ok.next_cursor;
        if (appended.length) {
          this.feedPosts = [...this.feedPosts, ...appended];
          this.trimFeedSoftCap();
          this.feedHasMore = true;
          this.persistShellSnapshot();
          didAppend = true;
          return;
        }
        // All duplicates — advance cursor, or soft-recycle from a fresh ranked page.
        if (ok.next_cursor && ok.next_cursor !== cursor) {
          this.feedCursor = ok.next_cursor;
          this.feedHasMore = true;
          continue;
        }
        // Cursor exhausted — clear suppress so soft-recycle can refill endlessly.
        if (hops >= 2) {
          this.sessionSeenFeedIds = new Set(
            this.feedPosts.slice(-24).map((p) => p.id).filter(Boolean)
          );
          this.feedCursor = null;
        }
        this.feedHasMore = true;
      }
      // Soft-recycle spun with only on-screen dupes — brief cooldown, stay endless.
      this.feedHasMore = true;
      this.feedMoreCooldownUntil = Date.now() + 2500;
    } finally {
      this.feedLoading = false;
      this.paint();
      if (didAppend) {
        requestAnimationFrame(() => this.maybeLoadMoreFromScroll());
      }
    }
  }

  /** Trim oldest painted cards so RAM stays light while scroll stays endless. */
  private trimFeedSoftCap(): void {
    const cap = AnonymousPageComponent.FEED_SOFT_CAP;
    if (this.feedPosts.length <= cap) return;
    this.feedPosts = this.feedPosts.slice(-90);
  }

  /** Only when the page is shorter than the viewport (scroll never fires). */
  get showManualLoadMore(): boolean {
    if (typeof document === 'undefined' || typeof window === 'undefined') return false;
    return document.documentElement.scrollHeight <= window.innerHeight + 240;
  }

  private ensureEndlessObserver(): void {
    if (this.shellTab !== 'feed' || this.view.kind !== 'shell') return;
    const el = this.feedEndlessSentinel?.nativeElement;
    if (!el || typeof IntersectionObserver === 'undefined') return;
    if (!this.endlessObserver) {
      this.endlessObserver = new IntersectionObserver(
        (entries) => {
          for (const entry of entries) {
            if (entry.isIntersecting) {
              void this.loadMoreFeed();
              break;
            }
          }
        },
        { root: null, rootMargin: '1200px 0px', threshold: 0 }
      );
    }
    this.endlessObserver.observe(el);
  }

  private maybeLoadMoreFromScroll(): void {
    if (
      this.destroyed ||
      this.phase !== 'ready' ||
      this.view.kind !== 'shell' ||
      this.shellTab !== 'feed' ||
      this.feedLoading ||
      !this.feedHasMore ||
      !this.feedPosts.length
    ) {
      return;
    }
    const doc = document.documentElement;
    const body = document.body;
    const scrollY = window.scrollY || doc.scrollTop || body.scrollTop || 0;
    const height = Math.max(doc.scrollHeight, body.scrollHeight);
    const view = window.innerHeight || doc.clientHeight;
    const remaining = height - (scrollY + view);
    if (remaining < 1600) void this.loadMoreFeed();
  }

  @HostListener('document:keydown.escape', ['$event'])
  onEscape(event: Event): void {
    if (this.lightboxUrl) {
      event.preventDefault();
      this.closeImageLightbox();
    }
  }

  postMediaSrc(post: AnonymousPost | null | undefined): string | null {
    if (!post?.id || this.mediaBrokenIds.has(post.id)) return null;
    const media = resolveMediaUrl(post.media_url || '');
    if (media) return media;
    const thumb = resolveMediaUrl(post.thumb_url || '');
    return thumb || null;
  }

  postPosterSrc(post: AnonymousPost | null | undefined): string | null {
    if (!post) return null;
    const thumb = resolveMediaUrl(post.thumb_url || '');
    if (thumb) return thumb;
    return null;
  }

  postHasImage(post: AnonymousPost | null | undefined): boolean {
    if (!post || !this.postMediaSrc(post)) return false;
    if (this.postHasVideo(post)) return false;
    const t = String(post.media_type || '').toLowerCase();
    if (t === 'image' || t === 'gif' || t === 'photo') return true;
    if (!t || t === 'none') {
      // URL present without type — treat as image when it does not look like video.
      return !postLooksLikeVideo(post);
    }
    return false;
  }

  postHasVideo(post: AnonymousPost | null | undefined): boolean {
    if (!post || !this.postMediaSrc(post)) return false;
    const t = String(post.media_type || '').toLowerCase();
    if (t === 'video' || t === 'reel' || t === 'gifv') return true;
    return postLooksLikeVideo(post);
  }

  playMasqVideo(post: AnonymousPost): void {
    if (!post?.id) return;
    this.playingMasqPostId = post.id;
    this.paint();
  }

  openImageLightbox(url: string | null | undefined): void {
    const next = String(url || '').trim();
    if (!next) return;
    this.lightboxUrl = next;
    this.paint();
  }

  closeImageLightbox(): void {
    if (!this.lightboxUrl) return;
    this.lightboxUrl = null;
    this.paint();
  }

  onPostMediaError(post: AnonymousPost, event?: Event): void {
    if (!post?.id) return;
    this.mediaBrokenIds.add(post.id);
    const img = event?.target as HTMLImageElement | null;
    if (img?.style) img.style.display = 'none';
    this.paint();
  }

  @HostListener('window:scroll')
  onWindowScroll(): void {
    this.maybeLoadMoreFromScroll();
  }

  get inboxUnreadTotal(): number {
    // Alerts + any DM threads the API marks unread (best-effort).
    const dmUnread = (this.dmThreads || []).reduce((n, c) => {
      const u = Number((c as any).unread_count ?? (c as any).unreadCount ?? 0);
      return n + (Number.isFinite(u) ? u : 0);
    }, 0);
    return dmUnread + (this.notifUnread || 0);
  }

  toggleMasqueradeCreate(): void {
    this.masqueradeCreateOpen = !this.masqueradeCreateOpen;
    this.paint();
  }

  startMasqueradeCreatePost(): void {
    this.masqueradeCreateOpen = false;
    const joined = (this.spaces || []).find((s) => s.joined);
    if (joined) {
      this.openSpace(joined);
      this.toastMePlaceholder('Write your post below');
      return;
    }
    this.setShellTab('spaces');
    this.toastMePlaceholder('Join a Space, then post');
  }

  openCreateSpace(): void {
    this.pushView({ kind: 'create_space' });
    this.composeError = '';
    this.newSpaceTitle = '';
    this.newSpaceDesc = '';
    this.newSpaceCategory = '';
  }

  openSpace(space: AnonymousSpace): void {
    this.pushView({ kind: 'space', slug: space.slug });
    void this.loadSpace(space.slug);
  }

  openSpaceSlug(slug: string | undefined | null, event?: Event): void {
    event?.stopPropagation();
    if (!slug) return;
    this.pushView({ kind: 'space', slug });
    void this.loadSpace(slug);
  }

  async loadSpace(slug: string): Promise<void> {
    this.spaceLoading = true;
    this.spaceError = '';
    this.currentSpace = null;
    this.spacePosts = [];
    this.spacePostsCursor = null;
    this.composeTitle = '';
    this.composeBody = '';
    this.composeError = '';
    this.paint();
    const res = await this.anon.space(slug);
    this.spaceLoading = false;
    if ((res as AnonymousApiError).ok === false) {
      this.spaceError = this.anon.errorMessage(
        res as AnonymousApiError,
        'This Space may be private, removed, or temporarily unavailable.'
      );
      this.paint();
      return;
    }
    this.currentSpace = (res as { space: AnonymousSpace }).space;
    this.paint();
    void this.loadSpacePosts(true);
  }

  async loadSpacePosts(reset: boolean): Promise<void> {
    if (!this.currentSpace || this.spacePostsLoading) return;
    this.spacePostsLoading = true;
    if (reset) {
      this.spacePosts = [];
      this.spacePostsCursor = null;
    }
    this.paint();
    const res = await this.anon.listPosts(this.currentSpace.id, {
      sort: 'new',
      cursor: reset ? null : this.spacePostsCursor,
      limit: 24,
    });
    this.spacePostsLoading = false;
    if ((res as AnonymousApiError).ok === false) {
      this.spaceError = this.anon.errorMessage(res as AnonymousApiError, 'Couldn’t load posts.');
      this.paint();
      return;
    }
    const ok = res as { posts: AnonymousPost[]; next_cursor: string | null };
    this.spacePosts = reset ? ok.posts : [...this.spacePosts, ...ok.posts];
    this.spacePostsCursor = ok.next_cursor;
    this.paint();
  }

  loadMoreSpacePosts(): void {
    if (!this.spacePostsCursor) return;
    void this.loadSpacePosts(false);
  }

  openPost(post: AnonymousPost, spaceSlug?: string): void {
    this.pushView({
      kind: 'post',
      id: post.id,
      spaceSlug: spaceSlug || post.space_slug,
    });
    void this.loadPost(post.id);
  }

  async loadPost(id: string): Promise<void> {
    this.postLoading = true;
    this.postError = '';
    this.currentPost = null;
    this.comments = [];
    this.commentBody = '';
    this.replyParentId = null;
    this.composeError = '';
    this.paint();
    const res = await this.anon.getPost(id);
    this.postLoading = false;
    if ((res as AnonymousApiError).ok === false) {
      this.postError = this.anon.errorMessage(res as AnonymousApiError, 'Post unavailable.');
      this.paint();
      return;
    }
    this.currentPost = (res as { post: AnonymousPost }).post;
    this.paint();
    await this.reloadComments(id);
  }

  private async reloadComments(postId: string): Promise<void> {
    this.commentsLoading = true;
    this.paint();
    const commentsRes = await this.anon.listComments(postId);
    this.commentsLoading = false;
    if ((commentsRes as AnonymousApiError).ok !== false) {
      this.comments = (commentsRes as { comments: AnonymousComment[] }).comments || [];
    }
    this.paint();
  }

  /** Flatten nested API tree for indented thread rows (matches iOS walk). */
  get flatComments(): Array<{ rowId: string; comment: AnonymousComment; depth: number }> {
    const out: Array<{ rowId: string; comment: AnonymousComment; depth: number }> = [];
    const walk = (items: AnonymousComment[], depth: number, prefix: string) => {
      items.forEach((item, index) => {
        const rowId = `${prefix}${item.id}#${depth}-${index}`;
        out.push({ rowId, comment: item, depth });
        const kids = item.replies || [];
        if (kids.length) walk(kids, depth + 1, `${rowId}/`);
      });
    };
    walk(this.comments || [], 0, '');
    return out;
  }

  get replyParent(): AnonymousComment | null {
    if (!this.replyParentId) return null;
    const hit = this.flatComments.find((r) => r.comment.id === this.replyParentId);
    return hit?.comment ?? null;
  }

  startReply(comment: AnonymousComment): void {
    if (!comment?.id) return;
    this.replyParentId = comment.id;
    this.composeError = '';
    this.paint();
  }

  cancelReply(): void {
    this.replyParentId = null;
    this.paint();
  }

  async joinCurrent(): Promise<void> {
    if (!this.currentSpace || this.busy) return;
    if (!this.isFreeSpace(this.currentSpace)) {
      this.tryPaidCheckout();
      return;
    }
    this.busy = true;
    this.paint();
    const res = await this.anon.join(this.currentSpace.id);
    this.busy = false;
    if ((res as AnonymousApiError).ok === false) {
      this.spaceError = this.anon.errorMessage(res as AnonymousApiError);
      this.paint();
      return;
    }
    this.currentSpace = { ...this.currentSpace, joined: true };
    this.paint();
  }

  async leaveCurrent(): Promise<void> {
    if (!this.currentSpace || this.busy) return;
    this.busy = true;
    this.paint();
    const res = await this.anon.leave(this.currentSpace.id);
    this.busy = false;
    if ((res as AnonymousApiError).ok === false) {
      this.spaceError = this.anon.errorMessage(res as AnonymousApiError);
      this.paint();
      return;
    }
    this.currentSpace = { ...this.currentSpace, joined: false };
    this.paint();
  }

  async tryPaidCheckout(): Promise<void> {
    const res = await this.anon.checkoutStart({});
    this.composeError = this.anon.errorMessage(
      res,
      'Paid Spaces are coming soon. Join free Spaces for now.'
    );
    this.spaceError = this.composeError;
    this.paint();
  }

  async submitPost(): Promise<void> {
    if (!this.currentSpace || this.busy) return;
    const body = this.composeBody.trim();
    if (!body) return;
    this.busy = true;
    this.composeError = '';
    this.paint();
    const res = await this.anon.createPost(this.currentSpace.id, {
      title: this.composeTitle.trim() || undefined,
      body,
    });
    this.busy = false;
    if ((res as AnonymousApiError).ok === false) {
      this.composeError = this.anon.errorMessage(res as AnonymousApiError);
      this.paint();
      return;
    }
    const post = (res as { post: AnonymousPost }).post;
    this.composeTitle = '';
    this.composeBody = '';
    this.spacePosts = [post, ...this.spacePosts];
    this.currentSpace = {
      ...this.currentSpace,
      post_count: (this.currentSpace.post_count || 0) + 1,
      joined: true,
    };
    this.paint();
  }

  async submitComment(): Promise<void> {
    if (!this.currentPost || this.busy) return;
    const body = this.commentBody.trim();
    if (!body) return;
    const parentId = this.replyParentId;
    this.busy = true;
    this.composeError = '';
    this.paint();
    const res = await this.anon.createComment(this.currentPost.id, {
      body,
      parent_id: parentId || null,
    });
    this.busy = false;
    if ((res as AnonymousApiError).ok === false) {
      this.composeError = this.anon.errorMessage(res as AnonymousApiError);
      this.paint();
      return;
    }
    this.commentBody = '';
    this.replyParentId = null;
    this.currentPost = {
      ...this.currentPost,
      comment_count: (this.currentPost.comment_count || 0) + 1,
    };
    // Reload tree so sibling replies nest under the correct parent.
    await this.reloadComments(this.currentPost.id);
  }

  async submitCreateSpace(): Promise<void> {
    if (this.busy) return;
    const title = this.newSpaceTitle.trim();
    if (!title) return;
    this.busy = true;
    this.composeError = '';
    this.paint();
    const res = await this.anon.createSpace({
      title,
      description: this.newSpaceDesc.trim() || undefined,
      category: this.newSpaceCategory.trim() || undefined,
    });
    this.busy = false;
    if ((res as AnonymousApiError).ok === false) {
      this.composeError = this.anon.errorMessage(res as AnonymousApiError);
      this.paint();
      return;
    }
    const space = (res as { space: AnonymousSpace }).space;
    this.spaces = [space, ...this.spaces];
    this.viewStack = [];
    this.view = { kind: 'space', slug: space.slug };
    this.currentSpace = space;
    this.spacePosts = [];
    this.paint();
  }

  async votePost(post: AnonymousPost, value: 1 | -1): Promise<void> {
    const next = post.my_vote === value ? 0 : value;
    const res = await this.anon.vote('post', post.id, next as -1 | 0 | 1);
    if ((res as AnonymousApiError).ok === false) return;
    const ok = res as { value: number; score: number };
    post.my_vote = ok.value;
    post.score = ok.score;
    this.paint();
  }

  async voteComment(comment: AnonymousComment, value: 1 | -1): Promise<void> {
    const next = comment.my_vote === value ? 0 : value;
    const res = await this.anon.vote('comment', comment.id, next as -1 | 0 | 1);
    if ((res as AnonymousApiError).ok === false) return;
    const ok = res as { value: number; score: number };
    comment.my_vote = ok.value;
    comment.score = ok.score;
    this.paint();
  }

  goBack(): void {
    const prev = this.viewStack.pop();
    if (prev) {
      this.view = prev;
      this.paint();
      return;
    }
    this.view = { kind: 'shell' };
    this.paint();
  }

  private pushView(next: View): void {
    this.viewStack.push(this.view);
    this.view = next;
    this.paint();
  }

  openNotifications(): void {
    // Bell badge is Masquerade DM/alerts unread — open Masquerade inbox, not social notifications.
    if (this.view.kind !== 'shell') {
      this.view = { kind: 'shell' };
    }
    this.setShellTab('inbox');
  }

  goProfileSetup(): void {
    void this.router.navigate(['/settings']);
  }

  goAuth(): void {
    void this.router.navigate(['/auth'], { queryParams: { next: '/masquerade' } });
  }

  /** iOS AnonymousSpace.isPaid — admission paid / paid_plus_approval. */
  isPaidSpace(space: AnonymousSpace): boolean {
    const admission = String(space?.admission || '').toLowerCase();
    return admission === 'paid' || admission === 'paid_plus_approval';
  }

  isFreeSpace(space: AnonymousSpace): boolean {
    if (this.isPaidSpace(space)) return false;
    const admission = String(space?.admission || 'free').toLowerCase();
    if (admission && admission !== 'free') return false;
    const billing = String(space?.billing_mode || 'free').toLowerCase();
    return !billing || billing === 'free';
  }

  relativeTime(iso: string): string {
    const t = Date.parse(iso);
    if (!Number.isFinite(t)) return '';
    const sec = Math.max(0, Math.floor((Date.now() - t) / 1000));
    if (sec < 60) return 'just now';
    if (sec < 3600) return `${Math.floor(sec / 60)}m`;
    if (sec < 86400) return `${Math.floor(sec / 3600)}h`;
    if (sec < 86400 * 7) return `${Math.floor(sec / 86400)}d`;
    return new Date(t).toLocaleDateString();
  }

  trackSpace(_: number, s: AnonymousSpace): string {
    return s.id;
  }
  trackPost(_: number, p: AnonymousPost): string {
    return p.id;
  }
  trackComment(_: number, c: AnonymousComment): string {
    return c.id;
  }
  trackFlatComment(_: number, row: { rowId: string }): string {
    return row.rowId;
  }
  trackConversation(_: number, c: Conversation): string {
    return c.id;
  }
  trackNotif(_: number, n: AnonymousNotification): string {
    return n.id;
  }

  onSearchQueryChange(_value: string): void {
    if (this.searchTimer) clearTimeout(this.searchTimer);
    this.searchTimer = setTimeout(() => void this.runSearch(), 280);
  }

  async runSearch(): Promise<void> {
    const q = this.searchQuery.trim();
    if (!q) {
      this.searchPeople = [];
      this.searchSpaces = [];
      this.searchPosts = [];
      this.searchLoading = false;
      this.paint();
      return;
    }
    this.searchLoading = true;
    this.paint();
    const res = await this.anon.search(q);
    this.searchLoading = false;
    if ((res as AnonymousApiError).ok === false) {
      this.searchPeople = [];
      this.searchSpaces = [];
      this.searchPosts = [];
      this.paint();
      return;
    }
    const ok = res as { people: AnonymousProfile[]; spaces: AnonymousSpace[]; posts: AnonymousPost[] };
    this.searchPeople = ok.people || [];
    this.searchSpaces = ok.spaces || [];
    this.searchPosts = ok.posts || [];
    this.paint();
  }

  openSearchProfile(profile: AnonymousProfile): void {
    this.openAuthorProfile(profile?.username);
  }

  openAuthorProfile(username: string | null | undefined, event?: Event): void {
    event?.stopPropagation?.();
    const handle = String(username || '')
      .trim()
      .replace(/^@+/, '');
    if (!handle) return;
    if (this.view.kind === 'profile' && this.view.username === handle) return;
    this.pushView({ kind: 'profile', username: handle });
    void this.loadPublicProfile(handle);
  }

  async loadPublicProfile(username: string): Promise<void> {
    const handle = username.trim().replace(/^@+/, '');
    this.profileLoading = true;
    this.profilePostsLoading = true;
    this.profileError = '';
    this.publicProfile = null;
    this.profilePosts = [];
    this.paint();
    const [profileRes, postsRes] = await Promise.all([
      this.anon.publicProfile(handle),
      this.anon.authorPosts(handle, { limit: 24 }),
    ]);
    if (this.destroyed) return;
    this.profileLoading = false;
    this.profilePostsLoading = false;
    if ((profileRes as AnonymousApiError).ok === false) {
      this.profileError = this.anon.errorMessage(
        profileRes as AnonymousApiError,
        'Profile unavailable'
      );
      this.paint();
      return;
    }
    this.publicProfile = (profileRes as { payload: AnonymousPublicProfilePayload }).payload;
    if ((postsRes as AnonymousApiError).ok === false) {
      this.profilePosts = [];
    } else {
      this.profilePosts = (postsRes as { posts: AnonymousPost[] }).posts || [];
    }
    this.paint();
  }

  async loadMasqueradeInbox(force = false): Promise<void> {
    if (!force && this.dmThreads.length) return;
    this.dmLoading = true;
    this.dmError = '';
    this.paint();
    try {
      const page = await this.messages.listConversations(40, 'masquerade');
      const me = (await this.auth.getUser())?.id || '';
      this.dmThreads = page.filter((c) => {
        const other = (c.members || []).find((m: any) => m.user_id !== me);
        if (!other) return false;
        const handle = String((other as any).username || '')
          .trim()
          .toLowerCase();
        return (other as any).is_verified === true || handle === 'matterya';
      });
    } catch (e: any) {
      if (!this.dmThreads.length) {
        this.dmError = e?.message || 'Inbox unavailable';
      }
    } finally {
      this.dmLoading = false;
      this.paint();
    }
  }

  dmTitle(c: Conversation): string {
    const other = (c.members || [])[0];
    const peer =
      (c.members || []).find((m: any) => {
        const handle = String(m?.username || '')
          .trim()
          .toLowerCase();
        return m?.is_verified === true || handle === 'matterya';
      }) || other;
    return (peer as any)?.display_name || (peer as any)?.username || 'Matterya';
  }

  /** Never paint raw __hub__/__spark__/__share__ stamps in Masquerade UI. */
  displayBody(value: string | null | undefined): string {
    return displayText(value);
  }

  openMasqueradeDataPrivacy(): void {
    void this.router.navigate(['/privacy']);
  }

  /** Never paint raw __share__/__react__ pipes in Masquerade inbox. */
  dmPreview(c: Conversation): string {
    const body = String(c.last_message?.body || '').trim();
    if (!body) return 'No messages yet';
    const share = parseShare(body);
    if (share) return share.note?.trim() || sharePreviewLabel(share);
    if (isShareBody(body)) return 'Shared a post';
    if (body.startsWith('__react__|')) return 'Liked a message';
    const cleaned = displayText(body);
    return cleaned || (c.last_message?.media_url ? 'Attachment' : 'Message');
  }

  dmMessageText(m: Message): string {
    const body = String(m?.body || '').trim();
    if (!body) return m?.media_url ? '📎 Attachment' : '';
    const share = parseShare(body);
    if (share) return share.note?.trim() || sharePreviewLabel(share);
    if (isShareBody(body)) return 'Shared a post';
    if (body.startsWith('__react__|')) return '❤️';
    const cleaned = displayText(body);
    return cleaned || (m.media_url ? '📎 Attachment' : '');
  }

  openMasqueradeThread(c: Conversation): void {
    this.activeDmId = c.id;
    this.activeDmConversation = c;
    this.dmComposeBody = '';
    this.dmComposeError = '';
    this.pushView({ kind: 'dm', conversationId: c.id });
    void this.loadDmThread(c.id);
  }

  async loadDmThread(conversationId: string): Promise<void> {
    this.dmThreadLoading = true;
    this.dmThreadError = '';
    this.dmMessages = [];
    this.paint();
    try {
      if (!this.meId) {
        this.meId = (await this.auth.getUser())?.id || null;
      }
      const rows = await this.messages.listMessages(conversationId, 60);
      // API returns newest-first; show oldest → newest in thread.
      this.dmMessages = [...rows].reverse();
    } catch (e: any) {
      this.dmThreadError = e?.message || 'Conversation unavailable';
    } finally {
      this.dmThreadLoading = false;
      this.paint();
    }
  }

  async sendDmMessage(): Promise<void> {
    const id = this.activeDmId;
    const body = this.dmComposeBody.trim();
    if (!id || !body || this.dmSendBusy) return;
    this.dmSendBusy = true;
    this.dmComposeError = '';
    this.paint();
    try {
      if (!this.meId) {
        this.meId = (await this.auth.getUser())?.id || null;
      }
      const sent = await this.messages.sendMessage(id, body);
      this.dmMessages = [...this.dmMessages, sent];
      this.dmComposeBody = '';
      this.dmThreads = this.dmThreads.map((c) =>
        c.id === id ? { ...c, last_message: sent } : c
      );
      if (this.activeDmConversation?.id === id) {
        this.activeDmConversation = {
          ...this.activeDmConversation,
          last_message: sent,
        };
      }
    } catch (e: any) {
      this.dmComposeError = e?.message || 'Could not send';
    } finally {
      this.dmSendBusy = false;
      this.paint();
    }
  }

  trackMessage(_: number, m: Message): string {
    return m.id;
  }

  async loadNotifications(force = false): Promise<void> {
    if (!force && this.notifications.length) return;
    this.notifLoading = true;
    this.paint();
    const res = await this.anon.notifications({ limit: 40 });
    this.notifLoading = false;
    if ((res as AnonymousApiError).ok === false) {
      this.paint();
      return;
    }
    const ok = res as {
      notifications: AnonymousNotification[];
      unread_count: number;
    };
    this.notifications = ok.notifications || [];
    this.notifUnread = ok.unread_count || this.notifications.filter((n) => !n.read_at).length;
    this.paint();
  }

  notifTitle(n: AnonymousNotification): string {
    if (n.kind === 'reply') return 'New reply';
    if (n.kind === 'vote') return 'New vote';
    return 'Masquerade alert';
  }

  async openNotification(n: AnonymousNotification): Promise<void> {
    if (!n.read_at) {
      n.read_at = new Date().toISOString();
      this.notifUnread = Math.max(0, this.notifUnread - 1);
      void this.anon.markNotificationRead(n.id);
      this.paint();
    }
    if (n.post_id) {
      this.pushView({ kind: 'post', id: n.post_id });
      await this.loadPost(n.post_id);
    }
  }

  async markAllNotifsRead(): Promise<void> {
    const now = new Date().toISOString();
    this.notifications = this.notifications.map((n) =>
      n.read_at ? n : { ...n, read_at: now }
    );
    this.notifUnread = 0;
    this.paint();
    void this.anon.markAllNotificationsRead();
  }

  private localPreviewUsername(): string {
    const adjectives = [
      'quiet', 'bright', 'swift', 'calm', 'bold', 'keen', 'soft', 'wild',
      'clear', 'noble', 'lunar', 'misty', 'solar', 'tidal', 'velvet', 'winter',
    ];
    const nouns = [
      'orbit', 'comet', 'river', 'forest', 'harbor', 'meadow', 'nebula', 'pebble',
      'phoenix', 'quartz', 'raven', 'spark', 'summit', 'valley', 'willow', 'zenith',
    ];
    const a = adjectives[Math.floor(Math.random() * adjectives.length)];
    const n = nouns[Math.floor(Math.random() * nouns.length)];
    const num = String(Math.floor(Math.random() * 9000) + 1000);
    return `${a}_${n}_${num}`;
  }
}
