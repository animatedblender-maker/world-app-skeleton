/**
 * Sync Feed-head ShortForm video.mp4 from R2 → Bunny Storage (same key).
 *
 * Usage:
 *   cd apps/api
 *   npm run media:bunny-sync -- --feed-head --limit=40
 *   npm run media:bunny-sync -- --feed-head --limit=40 --dry-run
 *   npm run media:bunny-sync -- --limit=20   # newest ShortForm without feed-head bias
 *
 * Requires BUNNY_* + R2_* + DATABASE_URL in apps/api/.env
 */
import 'dotenv/config';
import { pool } from '../db.js';
import { streamVideoKeyFromPost } from './cloudflare-stream.js';
import { bunnyConfigured, bunnyMediaBase, syncR2KeyToBunny } from './bunny.js';

type Row = {
  id: string;
  title: string | null;
  media_url: string | null;
  media_path: string | null;
};

function arg(name: string, fallback?: string): string | undefined {
  const hit = process.argv.find((a) => a.startsWith(`--${name}=`));
  if (hit) return hit.slice(name.length + 3);
  if (process.argv.includes(`--${name}`)) return 'true';
  return fallback;
}

async function main() {
  if (!bunnyConfigured() || !bunnyMediaBase()) {
    console.error(
      'Missing Bunny env — need BUNNY_S3_* / BUNNY_STORAGE_ZONE + BUNNY_MEDIA_BASE (or BUNNY_CDN_HOST)'
    );
    process.exit(1);
  }

  const limit = Math.min(Math.max(Number(arg('limit', '40')) || 40, 1), 300);
  const concurrency = Math.min(Math.max(Number(arg('concurrency', '2')) || 2, 1), 4);
  const dry = arg('dry-run') === 'true' || process.argv.includes('--dry-run');
  const feedHead = process.argv.includes('--feed-head');

  const { rows } = await pool.query<Row>(
    feedHead
      ? `
    select
      p.id,
      p.title,
      p.media_url,
      p.media_path
    from public.posts p
    where coalesce(p.moderation_status, 'active') in ('active', 'sensitive')
      and coalesce(p.media_path, '') not like '%/LongForm/%'
      and (
        coalesce(p.media_path, '') like '%/ShortForm/%'
        or p.media_url ilike '%ShortForm%'
        or p.media_type in ('video', 'reel', 'spark')
      )
      and (p.media_url is not null or p.media_path is not null)
    order by
      case when coalesce(p.media_path, '') like '%/ShortForm/%' then 0 else 1 end,
      greatest(p.updated_at, p.created_at) desc nulls last
    limit $1
    `
      : `
    select
      p.id,
      p.title,
      p.media_url,
      p.media_path
    from public.posts p
    where coalesce(p.moderation_status, 'active') in ('active', 'sensitive')
      and (
        coalesce(p.media_path, '') like '%/ShortForm/%'
        or p.media_url ilike '%ShortForm%'
      )
      and (p.media_url is not null or p.media_path is not null)
    order by greatest(p.updated_at, p.created_at) desc nulls last
    limit $1
    `,
    [limit]
  );

  const jobs: Array<{ postId: string; key: string }> = [];
  const seen = new Set<string>();
  for (const row of rows) {
    const key = streamVideoKeyFromPost(row);
    if (!key || seen.has(key)) continue;
    seen.add(key);
    jobs.push({ postId: row.id, key });
  }

  console.log(
    JSON.stringify(
      {
        ok: true,
        candidates: rows.length,
        uniqueKeys: jobs.length,
        limit,
        concurrency,
        dry,
        feedHead,
        mediaBase: bunnyMediaBase(),
      },
      null,
      2
    )
  );

  if (!jobs.length || dry) {
    if (dry) {
      for (const j of jobs.slice(0, 12)) {
        console.log(`[dry] ${j.postId} → ${j.key}`);
      }
    }
    await pool.end();
    return;
  }

  let ok = 0;
  let skip = 0;
  let fail = 0;
  let idx = 0;

  async function worker() {
    while (idx < jobs.length) {
      const i = idx++;
      const job = jobs[i];
      const result = await syncR2KeyToBunny(job.key);
      if (result.ok && result.skipped) {
        skip += 1;
        console.log(`[bunny] skip post=${job.postId} key=${job.key.slice(0, 72)}`);
      } else if (result.ok) {
        ok += 1;
        console.log(`[bunny] ok post=${job.postId} url=${result.url}`);
      } else {
        fail += 1;
        console.warn(`[bunny] fail post=${job.postId} err=${result.error}`);
      }
    }
  }

  await Promise.all(Array.from({ length: concurrency }, () => worker()));
  console.log(JSON.stringify({ ok, skip, fail, total: jobs.length }, null, 2));
  await pool.end();
}

main().catch(async (err) => {
  console.error(err);
  try {
    await pool.end();
  } catch {
    /* ignore */
  }
  process.exit(1);
});
