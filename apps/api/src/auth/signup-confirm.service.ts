import crypto from 'node:crypto';
import { pool } from '../db.js';
import {
  createAuthUser,
  setAuthUserEmailConfirmed,
  supabaseAdminConfigured,
} from '../supabase-admin.js';
import {
  buildConfirmEmailHtml,
  buildConfirmEmailText,
  buildOpsNewUserEmailHtml,
  buildOpsNewUserEmailText,
  mailConfigured,
  mailFromAddress,
  publicWebOrigin,
  sendMail,
} from '../mail/mail.service.js';
import { assertStrongPassword, PASSWORD_REQUIREMENTS_HINT } from './password-policy.js';
import { normalizeBirthdate } from '../graphql/modules/profiles/profiles.service.js';

const TOKEN_BYTES = 32;
const EXPIRES_HOURS = Number(process.env.EMAIL_CONFIRM_EXPIRES_HOURS ?? 48);
const resendCooldownMs = 60_000;
const lastResendByEmail = new Map<string, number>();

/** Ops inbox for new-account alerts (override with OPS_NEW_USER_EMAIL). */
function opsNewUserEmail(): string {
  const raw = (process.env.OPS_NEW_USER_EMAIL ?? '').trim();
  return raw || 'info@matterya.com';
}

/**
 * Fire-and-forget ops notice to info@matterya.com when a brand-new user is created.
 * Never throws into the signup path.
 */
export async function notifyOpsNewUser(opts: {
  userId: string;
  email: string;
  birthdate?: string | null;
  countryName?: string | null;
  displayName?: string | null;
  username?: string | null;
}): Promise<{ emailed: boolean }> {
  if (!mailConfigured()) {
    console.warn('[auth] ops new-user notice skipped — RESEND_API_KEY missing');
    return { emailed: false };
  }
  const to = opsNewUserEmail();
  const createdAt = new Date().toISOString();
  try {
    const send = await sendMail({
      to,
      subject: `New Matterya user: ${opts.email}`,
      html: buildOpsNewUserEmailHtml({
        userId: opts.userId,
        email: opts.email,
        birthdate: opts.birthdate ?? null,
        countryName: opts.countryName ?? null,
        displayName: opts.displayName ?? null,
        username: opts.username ?? null,
        createdAt,
        adminUrl: 'https://api.matterya.com/mind',
      }),
      text: buildOpsNewUserEmailText({
        userId: opts.userId,
        email: opts.email,
        birthdate: opts.birthdate ?? null,
        countryName: opts.countryName ?? null,
        displayName: opts.displayName ?? null,
        username: opts.username ?? null,
        createdAt,
        adminUrl: 'https://api.matterya.com/mind',
      }),
    });
    return { emailed: !send.skipped };
  } catch (err) {
    console.warn('[auth] ops new-user notice failed', err instanceof Error ? err.message : err);
    return { emailed: false };
  }
}

export type SignupResult = {
  ok: true;
  needsEmailConfirm: true;
  isExistingEmail: false;
  email: string;
  emailSent: boolean;
  message: string;
  from?: string;
  /** Only present when mail is skipped in local dev — never show in production UI. */
  devConfirmUrl?: string;
};

export type ConfirmResult = {
  ok: true;
  email: string;
  alreadyConfirmed?: boolean;
};

function normalizeEmail(email: string): string {
  return email.trim().toLowerCase();
}

type AuthUserRow = {
  id: string;
  email?: string | null;
  email_confirmed_at?: string | null;
};

async function findAuthUserByEmail(email: string): Promise<AuthUserRow | null> {
  try {
    const { rows } = await pool.query(
      `
      select id::text as id, email, email_confirmed_at
      from auth.users
      where lower(email) = lower($1)
      limit 1
      `,
      [email]
    );
    return (rows[0] as AuthUserRow | undefined) ?? null;
  } catch (err) {
    console.warn('[auth] auth.users lookup failed:', (err as Error)?.message ?? err);
    return null;
  }
}

function validateEmail(email: string): void {
  if (!email || email.trim().length === 0) {
    throw Object.assign(new Error('Email is required. Enter your email address.'), {
      code: 'INVALID_EMAIL',
      status: 400,
    });
  }
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email.trim())) {
    throw Object.assign(new Error('Enter a valid email address.'), {
      code: 'INVALID_EMAIL',
      status: 400,
    });
  }
}

function newToken(): string {
  return crypto.randomBytes(TOKEN_BYTES).toString('hex');
}

function confirmUrlForToken(token: string): string {
  return `${publicWebOrigin()}/confirm-email?token=${encodeURIComponent(token)}`;
}

/**
 * Issue a Matterya confirmation token and email from MAIL_FROM
 * (default: no-reply@matterya.com via Resend).
 */
async function issueConfirmation(userId: string, email: string): Promise<{
  token: string;
  confirmUrl: string;
  mailSkipped: boolean;
  mailId?: string;
  from: string;
}> {
  const token = newToken();
  const expiresAt = new Date(Date.now() + EXPIRES_HOURS * 3600_000);
  const from = mailFromAddress();

  try {
    await pool.query(
      `
      insert into public.email_confirmations (user_id, email, token, expires_at)
      values ($1, $2, $3, $4)
      `,
      [userId, email, token, expiresAt.toISOString()]
    );
  } catch (err: any) {
    const msg = String(err?.message ?? err);
    if (err?.code === '42P01' || msg.includes('email_confirmations')) {
      throw Object.assign(
        new Error(
          'Email confirmation table is missing. Apply migration 20260805140000_email_confirmations.sql on Supabase.'
        ),
        { code: 'MIGRATION_REQUIRED', status: 503 }
      );
    }
    throw err;
  }

  const confirmUrl = confirmUrlForToken(token);
  const send = await sendMail({
    to: email,
    subject: 'Confirm your Matterya account',
    html: buildConfirmEmailHtml({ email, confirmUrl, expiresHours: EXPIRES_HOURS }),
    text: buildConfirmEmailText({ email, confirmUrl, expiresHours: EXPIRES_HOURS }),
  });

  if (send.skipped) {
    console.info('[auth] confirmation link (mail skipped / dev):', confirmUrl);
  }

  return {
    token,
    confirmUrl,
    mailSkipped: !!send.skipped,
    mailId: send.id,
    from,
  };
}

export async function signupWithMatteryaEmail(
  rawEmail: string,
  password: unknown,
  rawBirthdate?: unknown
): Promise<SignupResult> {
  if (!supabaseAdminConfigured()) {
    throw Object.assign(new Error('Signup is temporarily unavailable (admin not configured).'), {
      code: 'ADMIN_NOT_CONFIGURED',
      status: 503,
    });
  }

  const email = normalizeEmail(rawEmail);
  validateEmail(email);
  assertStrongPassword(password);
  const strongPassword = String(password);
  const birthdate = normalizeBirthdate(rawBirthdate);
  if (!birthdate) {
    throw Object.assign(new Error('Birthdate is required. Enter your date of birth.'), {
      code: 'BIRTHDATE_REQUIRED',
      status: 400,
    });
  }

  // Matterya branded mail from no-reply@matterya.com requires RESEND_API_KEY
  // (+ domain verified on Resend). Without it we fail clearly — Supabase’s
  // default from-address cannot be no-reply@matterya.com.
  if (!mailConfigured() && (process.env.ALLOW_SKIP_EMAIL ?? '').trim() !== 'true') {
    throw Object.assign(
      new Error(
        'Cannot send from no-reply@matterya.com yet: set RESEND_API_KEY on Render and verify matterya.com in Resend (DNS). MAIL_FROM should be: Matterya <no-reply@matterya.com>'
      ),
      { code: 'MAIL_NOT_CONFIGURED', status: 503 }
    );
  }

  const existing = await findAuthUserByEmail(email);
  if (existing) {
    if (existing.email_confirmed_at) {
      throw Object.assign(new Error('This email is already registered.'), {
        code: 'EMAIL_EXISTS',
        status: 409,
        isExistingEmail: true,
      });
    }
    // Keep birthdate current if they retry signup before confirming.
    try {
      await pool.query(
        `
        update public.profiles
           set birthdate = $2::date,
               updated_at = now()
         where user_id = $1::uuid
        `,
        [existing.id, birthdate]
      );
    } catch (err: any) {
      console.warn('[auth] profiles birthdate refresh failed:', String(err?.message ?? err));
    }
    const reissued = await issueConfirmation(existing.id, email);
    return {
      ok: true,
      needsEmailConfirm: true,
      isExistingEmail: false,
      email,
      emailSent: !reissued.mailSkipped,
      from: reissued.from,
      message: reissued.mailSkipped
        ? 'Account ready (email send skipped in dev).'
        : `We sent a confirmation email from ${reissued.from}. Open the link to activate your account.`,
    };
  }

  let created;
  try {
    created = await createAuthUser({
      email,
      password: strongPassword,
      emailConfirm: false,
      userMetadata: { birthdate },
    });
  } catch (err: any) {
    const msg = String(err?.message ?? err);
    if (/already|exists|registered|duplicate/i.test(msg)) {
      throw Object.assign(new Error('This email is already registered.'), {
        code: 'EMAIL_EXISTS',
        status: 409,
        isExistingEmail: true,
      });
    }
    throw err;
  }

  // Ensure profiles.birthdate even if the Auth trigger ran before migration.
  try {
    await pool.query(
      `
      insert into public.profiles (user_id, email, country_name, birthdate)
      values ($1::uuid, $2, 'Unknown', $3::date)
      on conflict (user_id) do update
        set birthdate = coalesce(excluded.birthdate, public.profiles.birthdate),
            email = coalesce(excluded.email, public.profiles.email),
            updated_at = now()
      `,
      [created.id, email, birthdate]
    );
  } catch (err: any) {
    const msg = String(err?.message ?? err);
    if (err?.code === '42703' || msg.includes('birthdate')) {
      console.warn('[auth] profiles.birthdate column missing — apply migration 20261021120000');
    } else {
      console.warn('[auth] profiles birthdate upsert failed:', msg);
    }
  }

  // Ops alert to info@matterya.com — only on real create, never on confirm reissue.
  void notifyOpsNewUser({
    userId: created.id,
    email,
    birthdate,
    countryName: 'Unknown',
  }).catch((err) =>
    console.warn('[auth] ops new-user notify threw', err instanceof Error ? err.message : err)
  );

  const issued = await issueConfirmation(created.id, email);
  return {
    ok: true,
    needsEmailConfirm: true,
    isExistingEmail: false,
    email,
    emailSent: !issued.mailSkipped,
    from: issued.from,
    message: issued.mailSkipped
      ? 'Account ready (email send skipped in dev).'
      : `We sent a confirmation email from ${issued.from}. Open the link to activate your account.`,
    ...(issued.mailSkipped && process.env.NODE_ENV !== 'production'
      ? { devConfirmUrl: issued.confirmUrl }
      : {}),
  };
}

export async function confirmEmailWithToken(token: string): Promise<ConfirmResult> {
  const clean = (token ?? '').trim();
  if (!clean || clean.length < 16) {
    throw Object.assign(new Error('Invalid or missing confirmation link.'), {
      code: 'INVALID_TOKEN',
      status: 400,
    });
  }

  let rows: any[];
  try {
    const result = await pool.query(
      `
      select id, user_id, email, expires_at, confirmed_at
      from public.email_confirmations
      where token = $1
      limit 1
      `,
      [clean]
    );
    rows = result.rows;
  } catch (err: any) {
    if (err?.code === '42P01') {
      throw Object.assign(
        new Error(
          'Email confirmation table is missing. Apply migration 20260805140000_email_confirmations.sql on Supabase.'
        ),
        { code: 'MIGRATION_REQUIRED', status: 503 }
      );
    }
    throw err;
  }

  const row = rows[0] as
    | {
        id: string;
        user_id: string;
        email: string;
        expires_at: string;
        confirmed_at: string | null;
      }
    | undefined;

  if (!row) {
    throw Object.assign(new Error('This confirmation link is invalid.'), {
      code: 'TOKEN_NOT_FOUND',
      status: 404,
    });
  }

  if (row.confirmed_at) {
    return { ok: true, email: row.email, alreadyConfirmed: true };
  }

  if (new Date(row.expires_at).getTime() < Date.now()) {
    throw Object.assign(
      new Error('This confirmation link has expired. Request a new one from Sign Up.'),
      { code: 'TOKEN_EXPIRED', status: 410 }
    );
  }

  if (!supabaseAdminConfigured()) {
    throw Object.assign(new Error('Confirmation is temporarily unavailable.'), {
      code: 'ADMIN_NOT_CONFIGURED',
      status: 503,
    });
  }

  await setAuthUserEmailConfirmed(row.user_id, true);
  await pool.query(`update public.email_confirmations set confirmed_at = now() where id = $1`, [
    row.id,
  ]);

  // Official Matterya welcome DM (normal Messages inbox) — best-effort.
  void import('../matterya-official.js')
    .then(({ sendMatteryaWelcomeMessage }) => sendMatteryaWelcomeMessage(row.user_id))
    .catch((err) =>
      console.warn(
        '[auth] welcome DM failed',
        row.user_id,
        err instanceof Error ? err.message : err
      )
    );

  return { ok: true, email: row.email };
}

export async function resendConfirmation(
  rawEmail: string
): Promise<{ ok: true; email: string; emailSent: boolean; message: string; from?: string }> {
  if (!supabaseAdminConfigured()) {
    throw Object.assign(new Error('Resend is temporarily unavailable.'), {
      code: 'ADMIN_NOT_CONFIGURED',
      status: 503,
    });
  }

  if (!mailConfigured() && (process.env.ALLOW_SKIP_EMAIL ?? '').trim() !== 'true') {
    throw Object.assign(
      new Error(
        'Cannot send from no-reply@matterya.com yet: set RESEND_API_KEY on Render and verify matterya.com in Resend (DNS).'
      ),
      { code: 'MAIL_NOT_CONFIGURED', status: 503 }
    );
  }

  const email = normalizeEmail(rawEmail);
  validateEmail(email);

  const now = Date.now();
  const last = lastResendByEmail.get(email) ?? 0;
  if (now - last < resendCooldownMs) {
    throw Object.assign(new Error('Please wait a minute before requesting another email.'), {
      code: 'RATE_LIMITED',
      status: 429,
    });
  }

  const user = await findAuthUserByEmail(email);
  if (!user || user.email_confirmed_at) {
    lastResendByEmail.set(email, now);
    return {
      ok: true,
      email,
      emailSent: false,
      message:
        'If that address still needs confirmation, check your inbox (and spam). You can request another email in a minute.',
    };
  }

  const issued = await issueConfirmation(user.id, email);
  lastResendByEmail.set(email, now);
  return {
    ok: true,
    email,
    emailSent: !issued.mailSkipped,
    from: issued.from,
    message: issued.mailSkipped
      ? 'Confirmation reissued (email send skipped in dev).'
      : `We sent a new confirmation email from ${issued.from}. Open the link to activate your account.`,
  };
}

export function authMailStatus() {
  return {
    mailConfigured: mailConfigured(),
    adminConfigured: supabaseAdminConfigured(),
    publicWebOrigin: publicWebOrigin(),
    mailFrom: mailFromAddress(),
    expiresHours: EXPIRES_HOURS,
    passwordPolicy: PASSWORD_REQUIREMENTS_HINT,
    /** What is required for no-reply@matterya.com */
    requiredForMatteryaFrom: {
      RESEND_API_KEY: 'Create at resend.com → API Keys (starts with re_)',
      MAIL_FROM: 'Matterya <no-reply@matterya.com>',
      domain: 'Verify matterya.com in Resend → Domains (DNS SPF/DKIM)',
    },
  };
}
