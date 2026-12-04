/**
 * Sync R2 prefix → Bunny Storage (same keys). Wave 1: ShortForm.
 *
 * Usage:
 *   cd apps/api
 *   npm run media:bunny-sync-r2 -- --prefix=ShortForm/ --concurrency=3
 *   npm run media:bunny-sync-r2 -- --prefix=ShortForm/ --dry-run
 *   npm run media:bunny-sync-r2 -- --prefix=LongForm/   # wave 2 later
 *
 * Lists R2 objects ending in /video.mp4 under the prefix; skips keys already on Bunny.
 */
import 'dotenv/config';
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

async function listVideoKeys(prefix: string): Promise<string[]> {
  const client = createR2Client();
  const bucket = getBucket();
  const keys: string[] = [];
  let token: string | undefined;
  do {
    const out = await client.send(
      new ListObjectsV2Command({
        Bucket: bucket,
        Prefix: prefix,
        ContinuationToken: token,
        MaxKeys: 1000,
      })
    );
    for (const obj of out.Contents ?? []) {
      const key = obj.Key;
      if (!key) continue;
      if (!/\/video\.mp4$/i.test(key)) continue;
      keys.push(key);
    }
    token = out.IsTruncated ? out.NextContinuationToken : undefined;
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

  const prefix = (arg('prefix', 'ShortForm/') || 'ShortForm/').replace(/^\/+/, '');
  const concurrency = Math.min(Math.max(Number(arg('concurrency', '3')) || 3, 1), 6);
  const dry = arg('dry-run') === 'true' || process.argv.includes('--dry-run');
  const max = Math.max(0, Number(arg('max', '0')) || 0); // 0 = all

  console.log(
    JSON.stringify(
      { phase: 'list', prefix, concurrency, dry, mediaBase: bunnyMediaBase() },
      null,
      2
    )
  );

  let keys = await listVideoKeys(prefix.endsWith('/') ? prefix : `${prefix}/`);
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

  async function worker() {
    while (idx < keys.length) {
      const i = idx++;
      const key = keys[i];
      // Fast skip without download when already on Bunny.
      if (await bunnyObjectExists(key)) {
        skip += 1;
        if (skip % 50 === 0 || i < 5) {
          console.log(`[bunny] skip ${i + 1}/${keys.length} ${key}`);
        }
        continue;
      }
      const result = await syncR2KeyToBunny(key);
      if (result.ok && result.skipped) {
        skip += 1;
      } else if (result.ok) {
        ok += 1;
        console.log(`[bunny] ok ${ok} ${result.url}`);
      } else {
        fail += 1;
        console.warn(`[bunny] fail ${key} err=${result.error}`);
      }
      if ((ok + skip + fail) % 25 === 0) {
        const elapsed = ((Date.now() - t0) / 1000).toFixed(0);
        console.log(
          JSON.stringify({
            progress: ok + skip + fail,
            total: keys.length,
            ok,
            skip,
            fail,
            elapsedSec: Number(elapsed),
          })
        );
      }
    }
  }

  await Promise.all(Array.from({ length: concurrency }, () => worker()));
  console.log(
    JSON.stringify(
      {
        done: true,
        ok,
        skip,
        fail,
        total: keys.length,
        elapsedSec: Math.round((Date.now() - t0) / 1000),
        prefix,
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
