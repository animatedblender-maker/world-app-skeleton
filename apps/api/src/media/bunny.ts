/**
 * Bunny Storage (S3) + CDN helpers for progressive MP4 playback.
 *
 * R2 stays the archive. Bunny holds a hot copy under the same object key.
 * Stable CDN URL (no signed query string) so edge cache actually hits:
 *   `${BUNNY_MEDIA_BASE}/${key}`  e.g. https://Matterya-Storage.b-cdn.net/ShortForm/…/video.mp4
 *
 * Env (local apps/api/.env + Render — never commit secrets):
 *   BUNNY_S3_ACCESS_KEY_ID / BUNNY_STORAGE_ZONE
 *   BUNNY_S3_SECRET_ACCESS_KEY
 *   BUNNY_S3_ENDPOINT=https://de-s3.storage.bunnycdn.com
 *   BUNNY_S3_REGION=de
 *   BUNNY_CDN_HOST=Matterya-Storage.b-cdn.net
 *   BUNNY_MEDIA_BASE=https://Matterya-Storage.b-cdn.net
 *   (optional later) BUNNY_MEDIA_BASE=https://media.matterya.com once SSL verifies
 */
import {
  GetObjectCommand,
  HeadObjectCommand,
  PutObjectCommand,
  S3Client,
} from '@aws-sdk/client-s3';
import {
  createR2Client,
  getBucket as getR2Bucket,
  r2Configured,
} from '../content-pipeline/r2.js';

let bunnyClient: S3Client | null = null;
let r2Client: S3Client | null = null;

/** Positive hits live longer; misses expire fast so a just-synced object is seen soon. */
const presentCache = new Map<string, { present: boolean; staleAt: number }>();
const PRESENT_TTL_MS = 30 * 60 * 1000;
const ABSENT_TTL_MS = 45 * 1000;

export function bunnyConfigured(): boolean {
  const access =
    process.env.BUNNY_S3_ACCESS_KEY_ID?.trim() ||
    process.env.BUNNY_STORAGE_ZONE?.trim() ||
    '';
  const secret = process.env.BUNNY_S3_SECRET_ACCESS_KEY?.trim() || '';
  const endpoint = process.env.BUNNY_S3_ENDPOINT?.trim() || '';
  return !!(access && secret && endpoint);
}

export function bunnyStorageZone(): string {
  return (
    process.env.BUNNY_STORAGE_ZONE?.trim() ||
    process.env.BUNNY_S3_ACCESS_KEY_ID?.trim() ||
    'matterya-storage'
  );
}

/** Public CDN origin with no trailing slash. Prefers BUNNY_MEDIA_BASE. */
export function bunnyMediaBase(): string | null {
  const raw =
    process.env.BUNNY_MEDIA_BASE?.trim() ||
    (process.env.BUNNY_CDN_HOST?.trim()
      ? `https://${process.env.BUNNY_CDN_HOST.trim()}`
      : '');
  if (!raw) return null;
  return raw.replace(/\/+$/, '');
}

export function bunnyPublicUrl(key: string): string | null {
  const base = bunnyMediaBase();
  if (!base) return null;
  const clean = key.replace(/^\/+/, '').trim();
  if (!clean) return null;
  return `${base}/${clean}`;
}

export function createBunnyClient(): S3Client {
  const access =
    process.env.BUNNY_S3_ACCESS_KEY_ID?.trim() ||
    process.env.BUNNY_STORAGE_ZONE?.trim() ||
    '';
  const secret = process.env.BUNNY_S3_SECRET_ACCESS_KEY?.trim() || '';
  const endpoint = process.env.BUNNY_S3_ENDPOINT?.trim() || '';
  const region = process.env.BUNNY_S3_REGION?.trim() || 'de';
  if (!access || !secret || !endpoint) {
    throw new Error(
      'Bunny S3 incomplete (BUNNY_S3_ACCESS_KEY_ID / BUNNY_S3_SECRET_ACCESS_KEY / BUNNY_S3_ENDPOINT)'
    );
  }
  return new S3Client({
    region,
    endpoint,
    credentials: { accessKeyId: access, secretAccessKey: secret },
    forcePathStyle: true,
  });
}

function getBunny(): S3Client | null {
  if (!bunnyConfigured()) return null;
  if (!bunnyClient) {
    try {
      bunnyClient = createBunnyClient();
    } catch {
      return null;
    }
  }
  return bunnyClient;
}

function getR2(): S3Client | null {
  if (!r2Configured()) return null;
  if (!r2Client) {
    try {
      r2Client = createR2Client();
    } catch {
      return null;
    }
  }
  return r2Client;
}

function cacheGet(key: string): boolean | null {
  const hit = presentCache.get(key);
  if (!hit) return null;
  if (hit.staleAt <= Date.now()) {
    presentCache.delete(key);
    return null;
  }
  return hit.present;
}

function cacheSet(key: string, present: boolean): void {
  presentCache.set(key, {
    present,
    staleAt: Date.now() + (present ? PRESENT_TTL_MS : ABSENT_TTL_MS),
  });
  if (presentCache.size > 40_000) {
    const first = presentCache.keys().next().value;
    if (first) presentCache.delete(first);
  }
}

/** Mark a key present after a successful sync (skip waiting for HEAD). */
export function markBunnyPresent(key: string): void {
  const clean = key.replace(/^\/+/, '').trim();
  if (clean) cacheSet(clean, true);
}

export async function bunnyObjectExists(key: string): Promise<boolean> {
  const clean = key.replace(/^\/+/, '').trim();
  if (!clean) return false;
  const cached = cacheGet(clean);
  if (cached != null) return cached;

  const client = getBunny();
  if (!client) return false;
  try {
    // Cap HEAD so /v1/playback never stalls on a slow Bunny S3 round-trip.
    // Feed freshen must not call this — use optimistic bunnyPublicUrl instead.
    await Promise.race([
      client.send(
        new HeadObjectCommand({
          Bucket: bunnyStorageZone(),
          Key: clean,
        })
      ),
      new Promise((_, reject) =>
        setTimeout(() => reject(new Error('bunny head timeout')), 800)
      ),
    ]);
    cacheSet(clean, true);
    return true;
  } catch {
    cacheSet(clean, false);
    return false;
  }
}

/**
 * Authoritative check for what AVPlayer will hit: HTTP HEAD on the public CDN URL.
 * S3 HeadObject / presentCache can disagree with pull-zone 404s (stale markBunnyPresent),
 * which made `/v1/playback` return dead `media.matterya.com` URLs → Hubs "Can't play".
 */
export async function bunnyCdnReachable(key: string): Promise<boolean> {
  const clean = key.replace(/^\/+/, '').trim();
  const url = bunnyPublicUrl(clean);
  if (!clean || !url) return false;
  try {
    const ac = new AbortController();
    const timer = setTimeout(() => ac.abort(), 900);
    const res = await fetch(url, {
      method: 'HEAD',
      redirect: 'follow',
      signal: ac.signal,
    });
    clearTimeout(timer);
    if (res.status === 200 || res.status === 206) {
      cacheSet(clean, true);
      return true;
    }
    // Missing / forbidden on the edge — never hand this URL to clients.
    if (res.status === 404 || res.status === 403 || res.status === 410) {
      cacheSet(clean, false);
      return false;
    }
    // HEAD not allowed / odd status — fall back to S3 HeadObject.
    return bunnyObjectExists(clean);
  } catch {
    cacheSet(clean, false);
    return false;
  }
}

/**
 * Prefer Bunny CDN when the object is already synced; else null (caller falls back to R2).
 * Does not upload — sync is a separate CLI / hot path.
 * @param verifyCdn When true (playback path), HTTP-HEAD the public CDN URL so stale
 *   S3 presentCache cannot return a 404 URL to Hubs/AVPlayer.
 */
export async function resolveBunnyPlayUrlForKey(
  key: string,
  opts?: { verifyCdn?: boolean }
): Promise<string | null> {
  const clean = key.replace(/^\/+/, '').trim();
  if (!clean || !bunnyMediaBase()) return null;
  if (opts?.verifyCdn) {
    if (!(await bunnyCdnReachable(clean))) return null;
  } else if (!(await bunnyObjectExists(clean))) {
    return null;
  }
  return bunnyPublicUrl(clean);
}

/**
 * Copy one R2 object → Bunny Storage under the same key.
 * Returns the public CDN URL on success.
 */
export async function syncR2KeyToBunny(key: string): Promise<{
  ok: boolean;
  key: string;
  url: string | null;
  skipped?: boolean;
  error?: string;
}> {
  const clean = key.replace(/^\/+/, '').trim();
  if (!clean) return { ok: false, key: '', url: null, error: 'empty key' };

  if (!bunnyConfigured()) {
    return { ok: false, key: clean, url: null, error: 'bunny not configured' };
  }
  if (!r2Configured()) {
    return { ok: false, key: clean, url: null, error: 'r2 not configured' };
  }

  if (await bunnyObjectExists(clean)) {
    return {
      ok: true,
      key: clean,
      url: bunnyPublicUrl(clean),
      skipped: true,
    };
  }

  const r2 = getR2();
  const bunny = getBunny();
  if (!r2 || !bunny) {
    return { ok: false, key: clean, url: null, error: 's3 client missing' };
  }

  try {
    const got = await r2.send(
      new GetObjectCommand({
        Bucket: getR2Bucket(),
        Key: clean,
      })
    );
    const body = got.Body;
    if (!body) {
      return { ok: false, key: clean, url: null, error: 'empty r2 body' };
    }

    // AWS SDK v3 Body is a Readable / ReadableStream / Blob — PutObject accepts it.
    const bytes = await body.transformToByteArray();
    await bunny.send(
      new PutObjectCommand({
        Bucket: bunnyStorageZone(),
        Key: clean,
        Body: bytes,
        ContentType: got.ContentType || guessContentType(clean),
        ContentLength: bytes.byteLength,
      })
    );
    markBunnyPresent(clean);
    return { ok: true, key: clean, url: bunnyPublicUrl(clean) };
  } catch (err: any) {
    return {
      ok: false,
      key: clean,
      url: null,
      error: err?.message ? String(err.message) : String(err),
    };
  }
}

function guessContentType(key: string): string {
  const lower = key.toLowerCase();
  if (lower.endsWith('.mp4')) return 'video/mp4';
  if (lower.endsWith('.webm')) return 'video/webm';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  if (lower.endsWith('.png')) return 'image/png';
  return 'application/octet-stream';
}
