/**
 * Sync R2 prefix → Bunny Storage (same keys). Wave 1: ShortForm.
 *
 * Usage:
 *   cd apps/api
 *   npm run media:bunny-sync-r2 -- --prefix=ShortForm/ --concurrency=3
 *   npm run media:bunny-sync-r2 -- --prefix=ShortForm/ --dry-run
 *   npm run media:bunny-sync-r2 -- --prefix=LongForm/   # wave 2
 *   npm run media:bunny-sync-r2 -- --country-root --concurrency=2  # wave 3 TikTok
 *   npm run media:bunny-sync-r2 -- --prefix=RedditPosts/ --all-objects --concurrency=4
 *
 * Default: lists R2 objects ending in /video.mp4 under the prefix.
 * `--all-objects`: every key under the prefix (images + json + video) — Masquerade packs.
 * `--country-root`: `<Country>/<id>/video.mp4` only (excludes ShortForm/LongForm/Posts/…).
 * Skips keys already on Bunny.
 */
import 'dotenv/config';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'fs';
import { join } from 'path';
import { ListObjectsV2Command } from '@aws-sdk/client-s3';
import { createR2Client, getBucket, r2Configured } from '../content-pipeline/r2.js';
import {
  bunnyConfigured,
  bunnyMediaBase,
  bunnyObjectExists,
  syncR2KeyToBunny,
} from './bunny.js';

function arg(name: string, fallback?: string): string | undefined {
  const hit = process.argv.find((a) => a.startsWith(`--${name}=`));
  if (hit) return hit.slice(name.length + 3);
  if (process.argv.includes(`--${name}`)) return 'true';
  return fallback;
}

const CHECKPOINT_DIR =
  process.env.BUNNY_SYNC_CHECKPOINT_DIR?.trim() ||
  '/Volumes/MatteryaSSD/Development/Projects/World_App/archives/bunny-sync-checkpoints';

type Checkpoint = {
  waveId: string;
  prefix: string;
  countryRoot: boolean;
  allObjects: boolean;
  listedTotal: number;
  failedKeys: string[];
  updatedAt: string;
  complete?: boolean;
};

function waveIdFor(opts: {
  prefix: string;
  countryRoot: boolean;
  allObjects: boolean;
}): string {
  if (opts.countryRoot) return 'tiktok-country-root';
  const p = (opts.prefix || 'root').replace(/\/+$/, '').replace(/\//g, '_') || 'root';
  return opts.allObjects ? `${p}-all` : `${p}-video`;
}

function checkpointPath(waveId: string): string {
  return join(CHECKPOINT_DIR, `${waveId}.json`);
}

function loadCheckpoint(waveId: string): Checkpoint | null {
  const path = checkpointPath(waveId);
  if (!existsSync(path)) return null;
  try {
    return JSON.parse(readFileSync(path, 'utf8')) as Checkpoint;
  } catch {
    return null;
  }
}

function saveCheckpoint(cp: Checkpoint): void {
  mkdirSync(CHECKPOINT_DIR, { recursive: true });
  cp.updatedAt = new Date().toISOString();
  writeFileSync(checkpointPath(cp.waveId), JSON.stringify(cp, null, 2));
}

function isTransientNetError(err: string | undefined): boolean {
  if (!err) return false;
  const e = err.toLowerCase();
  return (
    e.includes('enotfound') ||
    e.includes('etimedout') ||
    e.includes('econnreset') ||
    e.includes('econnrefused') ||
    e.includes('epipe') ||
    e.includes('socket') ||
    e.includes('network') ||
    e.includes('tls') ||
    e.includes('disconnected') ||
    e.includes('timeout') ||
    e.includes('getaddrinfo')
  );
}

async function sleep(ms: number): Promise<void> {
  await new Promise((r) => setTimeout(r, ms));
}

const DEFAULT_COUNTRY_ROOT_EXCLUDE = [
  'ShortForm/',
  'LongForm/',
  'Posts/',
  // Non-country top-level packs (images/meta) — listing them stalls country-root sync.
  'FacebookPosts/',
  'RedditPosts/',
  'Masquerade/',
  'SecretsStrange/',
];

function isCountryRootVideoKey(key: string, exclude: string[]): boolean {
  if (!/\/video\.mp4$/i.test(key)) return false;
  for (const p of exclude) {
    if (key.startsWith(p)) return false;
  }
  // `<Country>/<packId>/video.mp4` — exactly two path segments before the file.
  const parts = key.split('/');
  return parts.length === 3 && parts[0].length > 0 && parts[1].length > 0;
}

/** Top-level folder prefixes via Delimiter — avoids scanning all 400k objects. */
async function listTopLevelPrefixes(exclude: string[]): Promise<string[]> {
  const client = createR2Client();
  const bucket = getBucket();
  const out: string[] = [];
  let token: string | undefined;
  do {
    const res = await client.send(
      new ListObjectsV2Command({
        Bucket: bucket,
        Delimiter: '/',
        ContinuationToken: token,
        MaxKeys: 1000,
      })
    );
    for (const cp of res.CommonPrefixes ?? []) {
      const p = cp.Prefix;
      if (!p) continue;
      if (exclude.some((e) => p === e || p.startsWith(e))) continue;
      out.push(p);
    }
    token = res.IsTruncated ? res.NextContinuationToken : undefined;
  } while (token);
  return out.sort();
}

async function listAllKeys(prefix: string): Promise<string[]> {
  const client = createR2Client();
  const bucket = getBucket();
  const keys: string[] = [];
  let token: string | undefined;
  let pages = 0;
  do {
    const out = await client.send(
      new ListObjectsV2Command({
        Bucket: bucket,
        ...(prefix ? { Prefix: prefix } : {}),
        ContinuationToken: token,
        MaxKeys: 1000,
      })
    );
    pages++;
    for (const obj of out.Contents ?? []) {
      const key = obj.Key;
      if (!key || key.endsWith('/')) continue;
      keys.push(key);
    }
    token = out.IsTruncated ? out.NextContinuationToken : undefined;
    if (pages % 25 === 0) {
      console.log(
        JSON.stringify({
          phase: 'list-pages',
          prefix,
          pages,
          objectsSoFar: keys.length,
          mode: 'all-objects',
        })
      );
    }
  } while (token);
  return keys;
}

async function listVideoKeys(
  prefix: string,
  opts?: { countryRoot?: boolean; excludePrefixes?: string[]; allObjects?: boolean }
): Promise<string[]> {
  const client = createR2Client();
  const bucket = getBucket();
  const exclude = opts?.excludePrefixes ?? DEFAULT_COUNTRY_ROOT_EXCLUDE;

  if (opts?.allObjects) {
    return listAllKeys(prefix);
  }

  // Country-root: list each country prefix (fast) instead of paginating the whole bucket.
  if (opts?.countryRoot) {
    const countries = await listTopLevelPrefixes(exclude);
    console.log(
      JSON.stringify({
        phase: 'list-countries',
        countries: countries.length,
        sample: countries.slice(0, 8),
      })
    );
    const keys: string[] = [];
    for (let i = 0; i < countries.length; i++) {
      const country = countries[i];
      const before = keys.length;
      const part = await listVideoKeys(country);
      for (const k of part) {
        if (isCountryRootVideoKey(k, exclude)) keys.push(k);
      }
      console.log(
        JSON.stringify({
          phase: 'list-country',
          i: i + 1,
          totalCountries: countries.length,
          country: country.replace(/\/$/, ''),
          videos: keys.length - before,
          listedSoFar: keys.length,
        })
      );
    }
    return keys;
  }

  const keys: string[] = [];
  let token: string | undefined;
  let pages = 0;
  do {
    const out = await client.send(
      new ListObjectsV2Command({
        Bucket: bucket,
        ...(prefix ? { Prefix: prefix } : {}),
        ContinuationToken: token,
        MaxKeys: 1000,
      })
    );
    pages++;
    for (const obj of out.Contents ?? []) {
      const key = obj.Key;
      if (!key) continue;
      if (!/\/video\.mp4$/i.test(key)) continue;
      keys.push(key);
    }
    token = out.IsTruncated ? out.NextContinuationToken : undefined;
    // Image-only folders (RedditPosts etc.) can be 100k+ objects with 0 videos —
    // bail after a few empty pages so country-root sync does not stall.
    if (keys.length === 0 && pages >= 3 && token) {
      console.log(
        JSON.stringify({
          phase: 'list-skip-empty',
          prefix,
          pages,
          reason: 'no video.mp4 in first pages',
        })
      );
      break;
    }
    if (pages % 25 === 0) {
      console.log(
        JSON.stringify({
          phase: 'list-pages',
          prefix,
          pages,
          videosSoFar: keys.length,
        })
      );
    }
  } while (token);
  return keys;
}

async function main() {
  if (!bunnyConfigured() || !bunnyMediaBase()) {
    console.error('Missing Bunny env (BUNNY_S3_* + BUNNY_MEDIA_BASE)');
    process.exit(1);
  }
  if (!r2Configured()) {
    console.error('Missing R2 env');
    process.exit(1);
  }

  const countryRoot =
    arg('country-root') === 'true' || process.argv.includes('--country-root');
  const allObjects =
    arg('all-objects') === 'true' || process.argv.includes('--all-objects');
  const prefixRaw = arg('prefix', countryRoot ? '' : 'ShortForm/') ?? '';
  const prefix = prefixRaw.replace(/^\/+/, '');
  const concurrency = Math.min(Math.max(Number(arg('concurrency', '3')) || 3, 1), 8);
  const dry = arg('dry-run') === 'true' || process.argv.includes('--dry-run');
  const max = Math.max(0, Number(arg('max', '0')) || 0); // 0 = all
  // Default: resume failed keys from checkpoint when present (avoid full re-walk).
  // Pass --full to re-list everything and ignore the fail list.
  const forceFull =
    arg('full') === 'true' || process.argv.includes('--full');
  const resume =
    !forceFull &&
    (arg('resume') === 'true' ||
      process.argv.includes('--resume') ||
      arg('resume') !== 'false');
  const excludeArg = arg('exclude-prefix', '');
  const excludePrefixes = excludeArg
    ? excludeArg.split(',').map((s) => s.trim()).filter(Boolean).map((s) => (s.endsWith('/') ? s : `${s}/`))
    : DEFAULT_COUNTRY_ROOT_EXCLUDE;

  const waveId = waveIdFor({ prefix, countryRoot, allObjects });
  const prev = loadCheckpoint(waveId);
  const resumeFails =
    resume &&
    !forceFull &&
    prev &&
    !prev.complete &&
    Array.isArray(prev.failedKeys) &&
    prev.failedKeys.length > 0;

  console.log(
    JSON.stringify(
      {
        phase: 'list',
        prefix: countryRoot ? '(country-root)' : prefix,
        countryRoot,
        allObjects,
        waveId,
        resume: !!resumeFails,
        resumeFailCount: resumeFails ? prev!.failedKeys.length : 0,
        forceFull,
        excludePrefixes: countryRoot ? excludePrefixes : undefined,
        concurrency,
        dry,
        mediaBase: bunnyMediaBase(),
        checkpoint: checkpointPath(waveId),
      },
      null,
      2
    )
  );

  let keys: string[];
  if (resumeFails) {
    // Only retry what failed last run — already-on-Bunny keys are skipped inside.
    keys = [...new Set(prev!.failedKeys)];
    console.log(
      JSON.stringify({
        phase: 'resume-fails',
        count: keys.length,
        from: checkpointPath(waveId),
      })
    );
  } else {
    const listPrefix = prefix ? (prefix.endsWith('/') ? prefix : `${prefix}/`) : '';
    keys = await listVideoKeys(listPrefix, {
      countryRoot: countryRoot || undefined,
      excludePrefixes: countryRoot ? excludePrefixes : undefined,
      allObjects: allObjects || undefined,
    });
  }
  if (max > 0) keys = keys.slice(0, max);

  console.log(JSON.stringify({ phase: 'listed', count: keys.length }, null, 2));

  if (!keys.length || dry) {
    if (dry) {
      for (const k of keys.slice(0, 20)) console.log(`[dry] ${k}`);
      if (keys.length > 20) console.log(`[dry] … +${keys.length - 20} more`);
    }
    return;
  }

  let ok = 0;
  let skip = 0;
  let fail = 0;
  let idx = 0;
  const t0 = Date.now();
  const failedKeys: string[] = [];
  let consecutiveTransient = 0;
  let pauseUntil = 0;

  const cp: Checkpoint = {
    waveId,
    prefix: countryRoot ? '(country-root)' : prefix,
    countryRoot,
    allObjects,
    listedTotal: resumeFails ? prev!.listedTotal || keys.length : keys.length,
    failedKeys: [],
    updatedAt: new Date().toISOString(),
    complete: false,
  };
  saveCheckpoint(cp);

  async function waitOutageGate(): Promise<void> {
    const wait = pauseUntil - Date.now();
    if (wait > 0) {
      console.warn(
        JSON.stringify({
          phase: 'net-pause',
          waitMs: wait,
          reason: 'transient network errors — holding workers',
        })
      );
      await sleep(wait);
    }
  }

  async function syncWithRetries(key: string): Promise<{
    ok: boolean;
    skipped?: boolean;
    url?: string | null;
    error?: string;
  }> {
    // Fast skip when already on Bunny.
    if (await bunnyObjectExists(key)) {
      return { ok: true, skipped: true };
    }
    let lastErr = '';
    for (let attempt = 1; attempt <= 6; attempt++) {
      await waitOutageGate();
      const result = await syncR2KeyToBunny(key);
      if (result.ok) {
        consecutiveTransient = 0;
        return result;
      }
      lastErr = result.error || 'unknown';
      if (!isTransientNetError(lastErr) || attempt === 6) {
        return { ok: false, error: lastErr };
      }
      consecutiveTransient += 1;
      // After a burst of DNS/pipe failures, pause the whole wave so we do not
      // mark tens of thousands of keys failed while the network is down.
      if (consecutiveTransient >= 8) {
        pauseUntil = Date.now() + 45_000;
        consecutiveTransient = 0;
        console.warn(
          JSON.stringify({
            phase: 'net-circuit-open',
            pauseSec: 45,
            lastErr,
          })
        );
      }
      const backoff = Math.min(30_000, 1_000 * 2 ** (attempt - 1));
      console.warn(
        `[bunny] retry ${attempt}/6 ${key} err=${lastErr} backoffMs=${backoff}`
      );
      await sleep(backoff);
    }
    return { ok: false, error: lastErr };
  }

  async function worker() {
    while (idx < keys.length) {
      const i = idx++;
      const key = keys[i];
      // LongForm hubs are large — log start so the UI does not look "stuck at 0".
      if (i < 8 || i % 25 === 0) {
        console.log(`[bunny] start ${i + 1}/${keys.length} ${key}`);
      }
      const result = await syncWithRetries(key);
      if (result.ok && result.skipped) {
        skip += 1;
        if (skip % 50 === 0 || i < 5) {
          console.log(`[bunny] skip ${i + 1}/${keys.length} ${key}`);
        }
      } else if (result.ok) {
        ok += 1;
        console.log(`[bunny] ok ${ok} ${result.url}`);
      } else {
        fail += 1;
        failedKeys.push(key);
        console.warn(`[bunny] fail ${key} err=${result.error}`);
      }
      const progress = ok + skip + fail;
      if (progress % 25 === 0) {
        const elapsed = ((Date.now() - t0) / 1000).toFixed(0);
        console.log(
          JSON.stringify({
            progress,
            total: keys.length,
            ok,
            skip,
            fail,
            elapsedSec: Number(elapsed),
          })
        );
        // Persist fail list so a kill/restart can --resume without re-walking.
        cp.failedKeys = [...failedKeys];
        cp.complete = false;
        saveCheckpoint(cp);
      }
    }
  }

  await Promise.all(Array.from({ length: concurrency }, () => worker()));

  cp.failedKeys = [...failedKeys];
  cp.complete = fail === 0;
  saveCheckpoint(cp);

  // Append-only fail list for humans / one-shot retry tools.
  if (failedKeys.length) {
    mkdirSync(CHECKPOINT_DIR, { recursive: true });
    const failPath = join(CHECKPOINT_DIR, `${waveId}.fails.txt`);
    writeFileSync(failPath, failedKeys.join('\n') + '\n');
    console.log(JSON.stringify({ phase: 'wrote-fails', path: failPath, count: failedKeys.length }));
  }

  console.log(
    JSON.stringify(
      {
        // Only mark done when nothing left to retry — otherwise UI shows "needs retry".
        done: fail === 0,
        incomplete: fail > 0,
        ok,
        skip,
        fail,
        total: keys.length,
        elapsedSec: Math.round((Date.now() - t0) / 1000),
        prefix: countryRoot ? '(country-root)' : prefix,
        waveId,
        resumeNext: fail > 0 ? `npm run … -- --resume` : undefined,
        checkpoint: checkpointPath(waveId),
      },
      null,
      2
    )
  );
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
