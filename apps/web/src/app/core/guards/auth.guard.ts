import { inject } from '@angular/core';
import { CanActivateFn, Router } from '@angular/router';
import { AuthService } from '../services/auth.service';
import { ProfileService } from '../services/profile.service';

/**
 * Once the user has passed a full profile gate this session, primary tab
 * navigations return immediately (Instagram / iOS tab feel). A hung
 * meProfile must never block Feed ↔ Hubs ↔ Masquerade again.
 */
let sessionProfileOk = false;
let sessionUserId: string | null = null;

function isPrimaryChromeUrl(url: string): boolean {
  const path = (url || '/').split('?')[0].split('#')[0] || '/';
  if (path === '/' || path === '/feed') return true;
  return (
    path.startsWith('/hubs') ||
    path.startsWith('/anonymous') ||
    path.startsWith('/masquerade') ||
    path.startsWith('/messages') ||
    path.startsWith('/me') ||
    path.startsWith('/sparks') ||
    path.startsWith('/reels') ||
    path.startsWith('/search') ||
    path.startsWith('/post/') ||
    path.startsWith('/user/')
  );
}

export const authGuard: CanActivateFn = async (_route, state) => {
  const auth = inject(AuthService);
  const profiles = inject(ProfileService);
  const router = inject(Router);

  const url = state.url || '/';

  if (url.startsWith('/auth') || url.startsWith('/reset-password')) {
    return true;
  }

  // Instagram-class: after first successful gate, skip network on chrome navigations.
  const peeked = auth.peekUser();
  if (sessionProfileOk && peeked && peeked.id === sessionUserId && isPrimaryChromeUrl(url)) {
    return true;
  }

  // Hard budget so a hung Supabase call never freezes every tab navigation.
  // Prefer local session (AuthService.getUser) so slow phones do not false-logout.
  const user = await auth.getUser(4500);
  if (!user) {
    sessionProfileOk = false;
    sessionUserId = null;
    const next = AuthService.safeNextPath(url, '/feed');
    return router.parseUrl(`/auth?next=${encodeURIComponent(next)}`);
  }

  if (url.startsWith('/profile-setup')) return true;

  // Already validated this user this session — no meProfile round-trip.
  if (sessionProfileOk && sessionUserId === user.id) {
    return true;
  }

  try {
    const profileRace = Promise.race([
      profiles.meProfile(),
      new Promise<{ meProfile: null }>((resolve) =>
        setTimeout(() => resolve({ meProfile: null }), 3500)
      ),
    ]);
    const { meProfile } = await profileRace;
    if (meProfile) {
      if (!profiles.isComplete(meProfile)) {
        return router.parseUrl('/profile-setup');
      }
      sessionProfileOk = true;
      sessionUserId = user.id;
      return true;
    }

    const byId = await Promise.race([
      profiles.profileById(user.id),
      new Promise<{ profileById: null }>((resolve) =>
        setTimeout(() => resolve({ profileById: null }), 2500)
      ),
    ]);
    if (byId.profileById) {
      if (!profiles.isComplete(byId.profileById)) {
        return router.parseUrl('/profile-setup');
      }
      sessionProfileOk = true;
      sessionUserId = user.id;
      return true;
    }

    // Timed out or no row — allow through rather than trapping the user.
    // Incomplete profiles still hit /profile-setup on next successful profile read.
    // Do not set sessionProfileOk — retry full gate next cold navigation.
    return true;
  } catch (e) {
    console.warn('[authGuard] meProfile failed, allowing navigation:', e);
    return true;
  }
};

/** Clear session gate on logout so the next login re-validates. */
export function clearAuthGuardSession(): void {
  sessionProfileOk = false;
  sessionUserId = null;
}
