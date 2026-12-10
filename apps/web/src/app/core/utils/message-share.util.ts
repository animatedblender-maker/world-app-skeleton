/**
 * Chat share payloads — wire format matches iOS Message.ShareInfo / parseShare.
 * `__share__|v=1|kind=reel|id=…|title=<b64>|body=<b64>|…||optional note`
 */

export type MessageShareKind = 'post' | 'hub' | 'reel';

export interface MessageShareInfo {
  kind: MessageShareKind;
  postId: string;
  title: string | null;
  bodyText: string | null;
  authorName: string | null;
  authorId: string | null;
  mediaUrl: string | null;
  posterUrl: string | null;
  mediaType: string | null;
  /** Optional caption the sender typed with the share. */
  note: string;
}

export const SHARE_PREFIX = '__share__|';

export function isShareBody(body: string | null | undefined): boolean {
  const t = String(body || '').trim();
  return t.startsWith(SHARE_PREFIX) || t.startsWith('__share__');
}

export function parseShare(body: string | null | undefined): MessageShareInfo | null {
  const raw = String(body || '').trim();
  if (!raw) return null;

  if (raw.startsWith(SHARE_PREFIX) || raw.startsWith('__share__|')) {
    return parseShareV1(raw);
  }
  // Bare prefix without trailing pipe (defensive).
  if (raw.startsWith('__share__')) {
    return parseShareV1(raw.replace(/^__share__\|?/, SHARE_PREFIX));
  }
  return null;
}

function parseShareV1(raw: string): MessageShareInfo | null {
  // Split note: meta ends at "||"
  const withoutPrefix = raw.startsWith(SHARE_PREFIX)
    ? raw.slice(SHARE_PREFIX.length)
    : raw.replace(/^__share__\|?/, '');
  const noteSep = withoutPrefix.indexOf('||');
  const meta = noteSep >= 0 ? withoutPrefix.slice(0, noteSep) : withoutPrefix;
  const note = noteSep >= 0 ? withoutPrefix.slice(noteSep + 2).trim() : '';

  const id = metaValue(meta, 'id');
  if (!id) return null;

  const kindRaw = metaValue(meta, 'kind').toLowerCase();
  const kind: MessageShareKind =
    kindRaw === 'hub' || kindRaw === 'reel' || kindRaw === 'post' ? kindRaw : 'post';

  return {
    kind,
    postId: id,
    title: nonEmpty(decodeBase64(metaValue(meta, 'title'))),
    bodyText: nonEmpty(decodeBase64(metaValue(meta, 'body'))),
    authorName: nonEmpty(decodeBase64(metaValue(meta, 'author'))),
    authorId: nonEmpty(metaValue(meta, 'authorId')),
    mediaUrl: nonEmpty(decodeBase64(metaValue(meta, 'media'))),
    posterUrl: nonEmpty(decodeBase64(metaValue(meta, 'poster'))),
    mediaType:
      nonEmpty(metaValue(meta, 'type')) || nonEmpty(metaValue(meta, 'mediaType')),
    note,
  };
}

/** Inbox / notification preview label (never the raw pipe string). */
export function sharePreviewLabel(share: MessageShareInfo): string {
  if (share.kind === 'reel') return share.title?.trim() || 'Shared a Spark';
  if (share.kind === 'hub' || isVideoShare(share)) {
    return share.title?.trim() || 'Shared a video';
  }
  return share.title?.trim() || 'Shared a post';
}

export function shareHeadline(share: MessageShareInfo): string | null {
  const t = share.title?.trim();
  if (t) return t.slice(0, 100);
  const b = share.bodyText?.trim();
  if (b) return b.slice(0, 100);
  return null;
}

export function isVideoShare(share: MessageShareInfo): boolean {
  const type = (share.mediaType || '').toLowerCase();
  if (type === 'video' || type === 'reel' || type === 'spark') return true;
  if (share.kind === 'hub' || share.kind === 'reel') return true;
  const media = (share.mediaUrl || '').toLowerCase();
  return (
    media.includes('.mp4') ||
    media.includes('.m3u8') ||
    media.includes('.webm') ||
    media.includes('video')
  );
}

export function isSparkShare(share: MessageShareInfo): boolean {
  if (share.kind === 'reel') return true;
  const type = (share.mediaType || '').toLowerCase();
  return type === 'reel' || type === 'spark';
}

function metaValue(meta: string, key: string): string {
  // Fields are pipe-separated key=value; values may contain '=' (b64).
  const parts = meta.split('|');
  const prefix = `${key}=`;
  for (const part of parts) {
    if (part.startsWith(prefix)) return part.slice(prefix.length);
  }
  return '';
}

function nonEmpty(value: string | null | undefined): string | null {
  const t = String(value ?? '').trim();
  return t ? t : null;
}

function decodeBase64(value: string): string {
  if (!value) return '';
  try {
    return decodeURIComponent(escape(atob(value)));
  } catch {
    try {
      return atob(value);
    } catch {
      return value;
    }
  }
}

function encodeBase64(value: string): string {
  try {
    return btoa(unescape(encodeURIComponent(value)));
  } catch {
    try {
      return btoa(value);
    } catch {
      return '';
    }
  }
}

/** Build iOS-compatible `__share__|…||note` body for chat. */
export function buildShareBody(input: {
  kind?: MessageShareKind;
  postId: string;
  title?: string | null;
  bodyText?: string | null;
  authorName?: string | null;
  authorId?: string | null;
  mediaUrl?: string | null;
  posterUrl?: string | null;
  mediaType?: string | null;
  note?: string | null;
}): string {
  const kind: MessageShareKind = input.kind || 'post';
  const parts: string[] = ['v=1', `kind=${kind}`, `id=${input.postId}`];
  const title = String(input.title || '').trim();
  const bodyText = String(input.bodyText || '').trim();
  const author = String(input.authorName || '').trim();
  const authorId = String(input.authorId || '').trim();
  const media = String(input.mediaUrl || '').trim();
  const poster = String(input.posterUrl || '').trim();
  const mediaType = String(input.mediaType || '').trim();

  if (title) parts.push(`title=${encodeBase64(title.slice(0, 180))}`);
  if (bodyText) parts.push(`body=${encodeBase64(bodyText.slice(0, 280))}`);
  if (author) parts.push(`author=${encodeBase64(author.slice(0, 80))}`);
  if (authorId) parts.push(`authorId=${authorId}`);
  if (media && !media.startsWith('{')) parts.push(`media=${encodeBase64(media)}`);
  if (poster && !poster.startsWith('{')) parts.push(`poster=${encodeBase64(poster)}`);
  if (mediaType) parts.push(`type=${mediaType}`);

  const note = String(input.note || '').trim();
  return `${SHARE_PREFIX}${parts.join('|')}||${note}`;
}
