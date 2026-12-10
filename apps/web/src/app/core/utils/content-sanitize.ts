/** Same competitor rebrand as iOS ContentSanitizer — longer tokens first. */
export function rebrandCompetitorNames(value: string | null | undefined): string {
  if (value == null) return '';
  let out = String(value);
  // Longer first: Arabic TikTok spellings + spaced brands + Latin brands.
  for (const token of [
    'تيك توك',
    'تيك\u200cتوك',
    'تيك-توك',
    'تيكتوك',
    'tik tok',
    'you tube',
    'subreddit',
    'instagram',
    'facebook',
    'youtube',
    'reddit',
    'tiktok',
  ]) {
    if (!out.toLowerCase().includes(token.toLowerCase()) && !out.includes(token)) continue;
    const escaped = token.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const replacement =
      token === 'subreddit' ? 'space' : token === 'reddit' ? 'masquerade' : 'matterya';
    out = out.replace(new RegExp(escaped, 'gi'), replacement);
  }
  // Reddit shorthand " sub " (spaces required) → Masquerade " space ".
  out = out
    .replace(/ SUB /g, ' SPACE ')
    .replace(/ Sub /g, ' Space ')
    .replace(/ sub /g, ' space ');
  // Reddit path / user shorthand.
  out = out.replace(/\bu\//gi, '@').replace(/\br\//gi, 'space/');
  return out;
}

/** Same simple 18+ keyword gate as API moderation/nsfw.ts (whole words). */
const ADULT_KEYWORD_RE =
  /\b(?:nsfw|sex|sexy|sexual|porn|porno|pornography|xxx|onlyfans|hentai|erotic|nude|nudes|naked|blowjob|handjob|cumshot|orgasm|masturbate|masturbation|masturbating|gooning|milf|incest)\b/i;

export function textLooksNsfw(value: string | null | undefined): boolean {
  if (!value) return false;
  return ADULT_KEYWORD_RE.test(String(value));
}

export function isAdultPost(post: {
  title?: string | null;
  body?: string | null;
  media_caption?: string | null;
  is_adult?: boolean | null;
  moderation_status?: string | null;
}): boolean {
  if (post.is_adult === true) return true;
  if (String(post.moderation_status || '').toLowerCase() === 'sensitive') return true;
  return (
    textLooksNsfw(post.title) || textLooksNsfw(post.body) || textLooksNsfw(post.media_caption)
  );
}

/**
 * iOS ContentSanitizer.stripInternalMarkers + rebrand — never paint raw protocol
 * stamps (`__hub_origin__|sid=…`, `__spark__|…`, etc.) in feed / search / sparks.
 */
export function stripInternalMarkers(value: string | null | undefined): string {
  const raw = String(value ?? '');
  if (!raw) return '';

  const markerPrefixes = [
    '__story__|',
    '__hub_channel__|',
    '__hub_channel__',
    '__hub_origin__|',
    '__hub_origin__',
    '__spark_share__|',
    '__spark__|',
    '__reel__|',
    '__hub__|',
  ];

  const fakeShareCaptions = new Set([
    'this one 🔥',
    'need this on loop',
    'sending this to everyone',
    'no notes',
    'how is this real',
    'ok wait',
    'the audio though',
    "i'm obsessed",
    'more of this please',
    'mood',
    'saw this and had to share',
    'too good',
    'watch till the end',
    '😂😂😂',
    '//',
  ]);

  const kept = raw.split(/\r?\n/).flatMap((rawLine) => {
    let line = rawLine.trim();
    if (!line) return [];

    for (const prefix of markerPrefixes) {
      if (!line.startsWith(prefix)) continue;
      line = line.slice(prefix.length).trim();
      if (!line || isControlFieldLine(line)) return [];
      break;
    }

    if (!line) return [];
    if (line.startsWith('__') && line.includes('|')) return [];
    if (isControlFieldLine(line)) return [];
    if (/__hub_origin__\|/i.test(line) || /__spark_share__\|/i.test(line)) return [];
    if (fakeShareCaptions.has(line.toLowerCase())) return [];
    return [line];
  });

  return kept.join('\n');
}

/** True for internal stamp payloads like `sid=uuid|aid=…|an=Name`. */
export function isControlFieldLine(line: string): boolean {
  const trimmed = String(line || '').trim();
  if (!trimmed) return false;
  if (/^sid\s*=/i.test(trimmed)) return true;
  if (/^(aid|an|au)\s*=/i.test(trimmed)) return true;
  const parts = trimmed.split('|').map((p) => p.trim()).filter(Boolean);
  if (!parts.length) return false;
  const controlKeys = new Set(['sid', 'aid', 'an', 'au', 'cid', 'oid', 'uid']);
  let controlCount = 0;
  let otherCount = 0;
  for (const part of parts) {
    const eq = part.indexOf('=');
    if (eq < 0) {
      otherCount += 1;
      continue;
    }
    const key = part.slice(0, eq).trim().toLowerCase();
    if (controlKeys.has(key)) controlCount += 1;
    else otherCount += 1;
  }
  return controlCount >= 1 && otherCount === 0;
}

/** Caption-safe display: strip markers then competitor rebrand. */
export function displayText(value: string | null | undefined): string {
  return rebrandCompetitorNames(stripInternalMarkers(value)).trim();
}

/** Escape HTML entities so user text is safe before injecting markup. */
export function escapeHtml(value: string | null | undefined): string {
  return String(value ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

/**
 * Render lightweight inline markup:
 * - line-leading `# heading` → `<strong class="md-h">` (marker removed)
 * - `**bold**` → `<strong>`
 * - `*italic*` → `<em>`
 * Escapes HTML first. Composer rich-text controls can come later.
 */
export function formatInlineBold(value: string | null | undefined): string {
  let out = escapeHtml(value);
  // `# Title` at start of a line → header (bold, larger via CSS).
  out = out.replace(/(^|\n)[ \t]*#[ \t]+([^\n]+)/g, '$1<strong class="md-h">$2</strong>');
  if (out.includes('**')) {
    out = out.replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
  }
  if (out.includes('*')) {
    out = out.replace(/\*([^*]+)\*/g, '<em>$1</em>');
  }
  return out;
}

/** Strip `#` / `**…**` / `*…*` markers for previews / plain display. */
export function stripInlineBold(value: string | null | undefined): string {
  return String(value ?? '')
    .replace(/(^|\n)[ \t]*#[ \t]+([^\n]+)/g, '$1$2')
    .replace(/\*\*([^*]+)\*\*/g, '$1')
    .replace(/\*([^*]+)\*/g, '$1');
}
