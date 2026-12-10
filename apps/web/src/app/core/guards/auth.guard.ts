import { inject } from '@angular/core';
import { CanActivateFn, Router } from '@angular/router';
import { AuthService } from '../services/auth.service';
import { ProfileService } from '../services/profile.service';

export const authGuard: CanActivateFn = async (_route, state) => {
  const auth = inject(AuthService);
  const profiles = inject(ProfileService);
  const router = inject(Router);

  const url = state.url || '/';

  if (url.startsWith('/auth') || url.startsWith('/reset-password')) {
    return true;
  }

  // Hard budget so a hung Supabase call never freezes every tab navigation.
  const user = await auth.getUser(2500);
  if (!user) return router.parseUrl('/auth');

  if (url.startsWith('/profile-setup')) return true;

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
      return true;
    }

    // Timed out or no row — allow through rather than trapping the user.
    // Incomplete profiles still hit /profile-setup on next successful profile read.
    return true;
  } catch (e) {
    console.warn('[authGuard] meProfile failed, allowing navigation:', e);
    return true;
  }
};
