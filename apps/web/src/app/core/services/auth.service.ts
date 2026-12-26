import { Injectable } from '@angular/core';
import { supabase } from '../../supabase/supabase.client';
import type { User } from '@supabase/supabase-js';
import { environment } from '../../../envirnoments/envirnoment';
import {
  validatePasswordPresent,
  validateStrongPassword,
} from '../utils/password-policy';

@Injectable({ providedIn: 'root' })
export class AuthService {
  private apiBase = (environment as any).apiBaseUrl || 'https://api.matterya.com';
  /** Last resolved user — sync peek for Instagram-class tab guards (no await). */
  private peekedUser: User | null = null;
  /** Last access token — avoid re-awaiting getSession on every Feed/Sparks fetch. */
  private peekedAccessToken: string | null = null;

  async login(email: string, password: string): Promise<void> {
    const emailTrim = (email ?? '').trim();
    if (!emailTrim) throw new Error('Email is required. Enter your email address.');
    const present = validatePasswordPresent(password);
    if (!present.ok) throw new Error(present.message);
    const { data, error } = await supabase.auth.signInWithPassword({
      email: emailTrim,
      password,
    });
    if (error) throw error;
    // Seed peek immediately so the next tab (Masquerade) does not race a cold getUser.
    this.peekedUser = data.user ?? null;
    this.peekedAccessToken = data.session?.access_token ?? null;
  }

  /**
   * Matterya-owned signup: API creates an unconfirmed Auth user and emails a
   * branded confirmation link to https://matterya.com/confirm-email?token=…
   * (not Supabase's default confirm page).
   */
  async register(
    email: string,
    password: string,
    birthdate: string
  ): Promise<{ isExistingEmail: boolean; needsEmailConfirm: boolean; message?: string }> {
    const emailTrim = (email ?? '').trim();
    if (!emailTrim) throw new Error('Email is required. Enter your email address.');
    const strength = validateStrongPassword(password);
    if (!strength.ok) throw new Error(strength.message);
    const birthTrim = (birthdate ?? '').trim();
    if (!birthTrim) throw new Error('Birthdate is required. Enter your date of birth.');
    if (!/^\d{4}-\d{2}-\d{2}$/.test(birthTrim)) {
      throw new Error('Birthdate must be YYYY-MM-DD.');
    }

    const res = await fetch(`${this.apiBase}/auth/signup`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', accept: 'application/json' },
      body: JSON.stringify({ email: emailTrim, password, birthdate: birthTrim }),
    });
    const json = await res.json().catch(() => ({}));

    if (!res.ok) {
      if (json?.isExistingEmail || json?.error === 'EMAIL_EXISTS') {
        return { isExistingEmail: true, needsEmailConfirm: false };
      }
      throw new Error(json?.message || json?.error || `Signup failed (HTTP ${res.status}).`);
    }

    return {
      isExistingEmail: false,
      needsEmailConfirm: true,
      message:
        'We sent a confirmation email from Matterya. Open the link to activate your account, then log in.',
    };
  }

  async resendConfirmation(email: string): Promise<string> {
    const res = await fetch(`${this.apiBase}/auth/resend-confirmation`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', accept: 'application/json' },
      body: JSON.stringify({ email: email.trim() }),
    });
    const json = await res.json().catch(() => ({}));
    if (!res.ok) {
      throw new Error(json?.message || 'Could not resend confirmation email.');
    }
    return json?.message || 'If that email needs confirmation, we sent a new Matterya link.';
  }

  async logout(): Promise<void> {
    this.peekedUser = null;
    this.peekedAccessToken = null;
    try {
      const { clearAuthGuardSession } = await import('../guards/auth.guard');
      clearAuthGuardSession();
    } catch {
      // ignore
    }
    const { error } = await supabase.auth.signOut();
    if (error) throw error;
  }

  /** Sync session peek — used by authGuard fast-path on tab switches. */
  peekUser(): User | null {
    return this.peekedUser;
  }

  /**
   * Never hang navigation on a slow Auth round-trip.
   * Prefer local session first — phone Safari often makes network getUser miss a
   * short race and used to look "logged out", bouncing Masquerade → /auth forever.
   */
  async getUser(timeoutMs = 4000): Promise<User | null> {
    if (this.peekedUser) return this.peekedUser;
    try {
      // Local persisted session first (no network). Give Safari storage time to unlock.
      const local = await this.sessionUser(Math.max(2500, timeoutMs));
      if (local) {
        this.peekedUser = local;
        // Soft network validate in the background — never clear peek on transient failure.
        void supabase.auth.getUser().then(({ data, error }) => {
          if (!error && data.user) this.peekedUser = data.user;
        });
        return local;
      }
      const raced = await Promise.race([
        supabase.auth.getUser().then(({ data, error }) => (error ? null : data.user ?? null)),
        new Promise<null>((resolve) => setTimeout(() => resolve(null), Math.max(1200, timeoutMs))),
      ]);
      if (raced) {
        this.peekedUser = raced;
        return raced;
      }
      const fallback = await this.sessionUser(Math.max(2000, timeoutMs));
      if (fallback) this.peekedUser = fallback;
      return fallback;
    } catch {
      const fallback = await this.sessionUser(2500);
      if (fallback) this.peekedUser = fallback;
      return fallback;
    }
  }

  async getAccessToken(timeoutMs = 2500): Promise<string | null> {
    if (this.peekedAccessToken) return this.peekedAccessToken;
    try {
      const session = await Promise.race([
        supabase.auth.getSession().then(({ data }) => data.session ?? null),
        new Promise<null>((resolve) => setTimeout(() => resolve(null), Math.max(600, timeoutMs))),
      ]);
      if (session?.access_token) {
        this.peekedAccessToken = session.access_token;
        if (session.user) this.peekedUser = session.user;
        return session.access_token;
      }
      // One short retry — never stack multi-second waits on every Feed/Sparks fetch.
      const again = await Promise.race([
        supabase.auth.getSession().then(({ data }) => data.session ?? null),
        new Promise<null>((resolve) => setTimeout(() => resolve(null), 1200)),
      ]);
      if (again?.access_token) {
        this.peekedAccessToken = again.access_token;
        if (again.user) this.peekedUser = again.user;
        return again.access_token;
      }
      return null;
    } catch {
      return null;
    }
  }

  private async sessionUser(timeoutMs: number): Promise<User | null> {
    try {
      const session = await Promise.race([
        supabase.auth.getSession().then(({ data }) => data.session ?? null),
        new Promise<null>((resolve) => setTimeout(() => resolve(null), Math.max(800, timeoutMs))),
      ]);
      return session?.user ?? null;
    } catch {
      return null;
    }
  }

  /** Safe in-app return path from `/auth?next=…` (same-origin path only). */
  static safeNextPath(raw: string | null | undefined, fallback = '/feed'): string {
    const next = String(raw || '').trim();
    if (!next.startsWith('/') || next.startsWith('//')) return fallback;
    if (next.startsWith('/auth') || next.startsWith('/reset-password')) return fallback;
    return next;
  }

  /**
   * Matterya-owned forgot password — API emails a branded link from
   * no-reply@matterya.com (never Supabase Auth recovery mail).
   */
  async resetPassword(email: string): Promise<string> {
    const emailTrim = (email ?? '').trim();
    if (!emailTrim) throw new Error('Email is required. Enter your email address.');
    const res = await fetch(`${this.apiBase}/auth/forgot-password`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', accept: 'application/json' },
      body: JSON.stringify({ email: emailTrim }),
    });
    const json = await res.json().catch(() => ({}));
    if (!res.ok) {
      throw new Error(json?.message || 'Could not send password reset email.');
    }
    return (
      json?.message ||
      'If an account exists for that email, we sent a Matterya password reset link from no-reply@matterya.com.'
    );
  }

  /**
   * Complete a Matterya reset link (`/reset-password?token=…`).
   * Sets the password via API admin — no Supabase recovery session.
   */
  async resetPasswordWithToken(token: string, newPassword: string): Promise<void> {
    const strength = validateStrongPassword(newPassword);
    if (!strength.ok) throw new Error(strength.message);
    const clean = (token ?? '').trim();
    if (!clean) throw new Error('Missing password reset link. Open the link from your email again.');

    const res = await fetch(`${this.apiBase}/auth/reset-password`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', accept: 'application/json' },
      body: JSON.stringify({ token: clean, password: newPassword }),
    });
    const json = await res.json().catch(() => ({}));
    if (!res.ok) {
      throw new Error(json?.message || 'Could not reset password.');
    }
  }
}
