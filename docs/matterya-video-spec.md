# Matterya Video System — Bunny.net Upload, Encoding & Instant Playback Spec

Version 1.0 · 2026-12-12 · Audience: an AI coding agent implementing this system. Owner: solo founder (Germany, EU).
Companion document: `matterya-recsys-spec.md` (recommendation/telemetry SDK). Telemetry event names below extend that SDK's event envelope.

How to read this document:
- **MUST** = hard requirement (user-visible quality, correctness, security). **SHOULD** = strong default. **MAY** = optional.
- Code snippets are reference implementations: complete enough to adapt, not copy-paste-final. Names (`vz-xxxx.b-cdn.net`, `api.matterya.com`) are placeholders.
- **Verification tags**: **[V]** = checked against bunny.net documentation on 2026-12-12. **[U]** = unverified; must be confirmed in the Bunny dashboard/docs or by a test before relying on it. Section 12 lists every [U] item.
- Where a choice is open, the **Default** stated inline applies until the founder decides (section 12).

---

## 1. Goals & KPIs

Goal: a video that scrolls into view **plays instantly, with no black frame and no spinner**, like Instagram Reels, TikTok and YouTube. The trick is not a faster download; it is that the poster, the player and the first media bytes are already ready before the video is visible, and that the poster is the first frame, so the transition to moving video is invisible.

### 1.1 KPI definitions
| KPI | Definition | Measurement |
|---|---|---|
| **TTFF** (time to first frame) | time from "item >= 50% visible" to the first decoded frame shown by the video layer | iOS: `AVPlayerLayer.isReadyForDisplay`/`AVPlayerItemVideoOutput`; web: `requestVideoFrameCallback` |
| **Perceived start** | time from visible to *any* correct picture (poster counts) | first paint of poster/thumbnail |
| **Rebuffer ratio** | stall time / watch time, per playback | iOS `AVPlayerItemPlaybackStalled` + timeControlStatus; web `waiting`/`playing` |
| **Startup failure** | visible item that never renders a frame within 10 s or ends in error | events |
| **Black-frame rate** | visible item where the video area shows black (no poster and no frame) for > 100 ms | debug build pixel sampling + user reports |
| **Preload waste** | bytes prefetched that were never watched / total bytes | byte accounting in the player |
| **Quality after 2 s** | share of playbacks at >= 720p (Sparks/Feed) 2 s after start | events |

### 1.2 Targets
| KPI | Target (p50 / p95) | Phase 1 acceptable |
|---|---|---|
| Perceived start (poster/first frame shown) | 0 ms / < 100 ms | < 150 ms p95 |
| TTFF, warm (preloaded) | < 100 ms / < 250 ms | < 400 ms p95 |
| TTFF, cold (no preload, Wi-Fi) | < 400 ms / < 900 ms | < 1.2 s p95 |
| TTFF, cold, 3G | < 800 ms / < 2 s | < 2.5 s p95 |
| Rebuffer ratio | < 0.5% of watch time; < 2% of playbacks rebuffer at all | < 1% |
| Startup failure | < 0.1% | < 0.3% |
| Black-frame rate | 0 (any occurrence is a bug) | 0 |
| Preload waste | < 15% of video bytes | < 25% |

Telemetry that measures these is in section 9. Lab targets are measured on the device matrix and network profiles in section 11.

---

## 2. Upload & processing on Bunny Stream

### 2.1 Architecture
~~~text
Creator app (iOS/web)
  1. POST /v1/videos/upload-session   -> our backend creates the Bunny video object + presigned TUS credentials
  2. TUS upload directly to Bunny     (resumable, no API key in the client)
  3. Bunny encodes -> webhook -> our backend (status, thumbnail names, resolutions)
  4. Our backend extracts first-frame poster + BlurHash (2.6) and runs moderation/multimodal pipeline (recsys spec section 4)
  5. Item becomes playable -> feed API returns playback descriptor (2.9)
Playback:
  Player -> Bunny CDN pull zone (HLS playlist.m3u8 / MP4 fallback / thumbnail.jpg)  [EU edge]
~~~

### 2.2 Libraries (recommended layout)
Use **separate Bunny Stream libraries per surface** so encoding ladders, MP4 fallback and token settings can differ:
| Library | Used for | Resolutions | MP4 fallback | Notes |
|---|---|---|---|---|
| `matterya-sparks` | Sparks (vertical short) | 240p, 360p, 480p, 720p, 1080p | **on** (360p/480p/720p) | short clips, MP4 fast start |
| `matterya-feed` | Feed videos | 240p, 360p, 480p, 720p, 1080p | on (480p) | |
| `matterya-hubs` | Hubs long-form | 360p, 480p, 720p, 1080p (+1440p/2160p only if source and budget justify) | off (optional, for offline downloads) | |
| `matterya-moderation` | optional quarantine library for unreviewed uploads | 360p | off | see 2.10 |
Bunny accepts portrait input (1080x1920, 720x1280) **[V]**. Resolutions are a per-library setting; per-upload override via the TUS header `EnabledResolutions` is possible, but JIT encoding ignores it **[V]**.

### 2.3 Upload: create + presigned TUS (recommended)
Flow **[V]**:
1. Server calls **Create Video** on the library to get `videoId` (a GUID). Endpoint: `POST https://video.bunnycdn.com/library/{libraryId}/videos` with header `AccessKey: <library API key>` and body `{ "title": "..." }` **[U: exact request/response fields]**.
2. Server computes the signature `SHA256(library_id + api_key + expiration_time + video_id)` as lowercase hex; expiration is a UNIX timestamp in seconds **[V]**. Use the **library** API key for signing **[U: which key; docs say "api_key"]**.
3. Client uploads with a TUS client to `https://video.bunnycdn.com/tusupload` with headers `AuthorizationSignature, AuthorizationExpire, LibraryId, VideoId` and metadata `filetype, title` (optional `collection, thumbnailTime`) **[V]**.

Server endpoint:
~~~ts
// POST /v1/videos/upload-session  (authenticated creator)
import crypto from "node:crypto";

app.post("/v1/videos/upload-session", { preHandler: requireUser }, async (req, reply) => {
  const { surface, title, mime } = req.body as { surface: "sparks"|"feed"|"hubs"; title: string; mime: string };
  if (!["video/mp4", "video/quicktime", "video/webm"].includes(mime)) return reply.code(400).send({ error: "unsupported_type" });
  const lib = LIBRARIES[surface];                       // { id, apiKey, pullZone }
  // 1. create video object
  const created = await fetch('https://video.bunnycdn.com/library/' + lib.id + '/videos', {
    method: "POST",
    headers: { AccessKey: lib.apiKey, "content-type": "application/json", accept: "application/json" },
    body: JSON.stringify({ title }),
  }).then(r => r.json());
  const videoId: string = created.guid;
  // 2. presign (24 h)
  const expires = Math.floor(Date.now() / 1000) + 24 * 3600;
  const signature = crypto.createHash("sha256").update(String(lib.id) + lib.apiKey + expires + videoId).digest("hex");
  await db.items.insert({ id: newItemId(surface), author_id: req.user.id, bunny_library: lib.id, bunny_video_id: videoId, state: "uploading" });
  return { videoId, libraryId: lib.id, endpoint: "https://video.bunnycdn.com/tusupload",
           headers: { AuthorizationSignature: signature, AuthorizationExpire: String(expires), LibraryId: String(lib.id), VideoId: videoId },
           expiresAt: expires };
});
~~~
Security: the route is behind our own auth; never ship the library API key in the app; verify ownership before re-signing a video ID or returning its status **[V: Bunny docs warn about this]**.

Web client (`tus-js-client`):
~~~ts
import * as tus from "tus-js-client";
const s = await fetch("/v1/videos/upload-session", { method: "POST", headers: { "content-type": "application/json" },
                                                     body: JSON.stringify({ surface: "sparks", title: file.name, mime: file.type }) }).then(r => r.json());
const upload = new tus.Upload(file, {
  endpoint: s.endpoint,
  retryDelays: [0, 3000, 5000, 10000, 20000],
  headers: { ...s.headers, EnabledResolutions: "240p,360p,480p,720p,1080p", EnabledOutputCodecs: "x264" },
  metadata: { filetype: file.type, title: file.name, thumbnailTime: "0" },      // thumbnailTime in ms
  chunkSize: 8 * 1024 * 1024,
  onProgress: (sent, total) => ui.progress(sent / total),
  onError: e => ui.error(e),
  onSuccess: () => api.notifyUploaded(s.videoId),
});
const prev = await upload.findPreviousUploads();                                // resume after reload
if (prev.length) upload.resumeFromPreviousUpload(prev[0]);
upload.start();
~~~
The `thumbnailTime` metadata is in milliseconds **[V: "Time in milliseconds to extract the main video thumbnail"]**. Set it to `0` so the main thumbnail is frame 0 (see 2.6 on whether it is exactly frame 0).

iOS client: use the `TUSKit`-style approach or implement TUS directly: `POST` with `Upload-Length` and `Upload-Metadata` to create, then `PATCH` chunks with `Upload-Offset`, using a background `URLSession` so uploads survive app suspension. Persist `upload URL + offset` per item to resume. Ready-made: `TUSKit` (community) — **[U: choose and verify maintenance]**.
~~~swift
// TUS chunk upload sketch (foreground/background URLSession)
func tusPatch(uploadURL: URL, offset: Int64, chunk: Data, headers: [String: String]) async throws -> Int64 {
    var req = URLRequest(url: uploadURL)
    req.httpMethod = "PATCH"
    req.setValue("application/offset+octet-stream", forHTTPHeaderField: "Content-Type")
    req.setValue("1.0.0", forHTTPHeaderField: "Tus-Resumable")
    req.setValue(String(offset), forHTTPHeaderField: "Upload-Offset")
    headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }      // Bunny auth headers on every request
    let (_, resp) = try await URLSession.shared.upload(for: req, from: chunk)
    guard let http = resp as? HTTPURLResponse, http.statusCode == 204,
          let newOffset = http.value(forHTTPHeaderField: "Upload-Offset").flatMap(Int64.init) else { throw UploadError.badResponse }
    return newOffset
}
~~~
Client-side prep (SHOULD): export from the photo library as H.264/HEVC MP4, cap to 1080x1920 for Sparks, 30 or 60 fps (output is capped at 60 fps **[V, Premium]**), progressive (interlaced is not de-interlaced **[V]**). Limits: 230 GB per file, 72 h duration, max 2160p **[V]**.

### 2.4 Encoding ladder per surface
Bunny's default H.264 bitrates (Premium tier table, **[V]**): 240p 600 kbps, 360p 800 kbps, 480p 1.4 Mbps, 720p 2.8 Mbps, 1080p 5 Mbps (audio AAC 96–256 kbps). Bitrates can be tuned per resolution in library encoding settings **[V]**. Whether the free standard tier uses the same defaults is **[U]**.

| Surface | Ladder (Default) | Rationale |
|---|---|---|
| Sparks | 240p, 360p, 480p, 720p, 1080p | 240p/360p for the fastest possible start on weak mobile; 1080p for the best on Wi-Fi |
| Feed | 240p, 360p, 480p, 720p, 1080p | same |
| Hubs | 360p, 480p, 720p, 1080p (+ 1440p/2160p for premium sources) | long-form; no 240p unless TV-less low-end demand shows up |

Codecs: **x264 (H.264) is the default** and works everywhere including older iPhones and Safari. HEVC/VP9/AV1 need the Premium encoding tier **[V]**; they cut bandwidth ~30–40% but add storage and complexity. MAY be added in Phase 3 as an additional codec ladder (AV1 for web/newer devices with H.264 fallback).

### 2.5 Segments, containers, keyframes
- **Short segments (~2 s)** make the first segment small and let players start fast and switch renditions quickly. **Whether Bunny Stream lets you configure HLS segment duration is [U]**: the encoding settings pages I checked list resolutions, bitrates, MP4 fallback, keep-original, early-play, watermark and tagging, but no segment-length option. **Action**: (a) ask Bunny support or inspect a real `playlist.m3u8` (read `#EXTINF` values) on a test upload; (b) if segment length is fixed at a longer value (e.g. 4–6 s), the MP4-fallback path (below) and low starting renditions become more important; (c) if configurable, set 2 s for Sparks/Feed and 4 s for Hubs (fewer requests).
- Segment container: HLS segments may be MPEG-TS or fMP4 (CMAF). **Which one Bunny outputs is [U]**. Both work with AVPlayer and hls.js; fMP4 is preferred for lower overhead and byte-range caching, but not required.
- Keyframes at segment boundaries are required for clean switching; Bunny handles this **[U for details]**.
- **MP4 fallback** (`play_360p.mp4`, `play_480p.mp4`, `play_720p.mp4` ...; one per enabled resolution up to 1080p; must be enabled before upload; not available with MediaCage DRM) **[V]**. For Sparks, a progressive MP4 has a single request and no playlist round-trip, which can start faster than HLS. For the fastest start, MP4 files must be encoded with the `moov` atom at the front ("faststart"). **Whether Bunny's MP4 fallback is faststart is [U]**; test by checking if the first bytes contain `moov` (`ffprobe -v trace` or a hex dump) before relying on it. MP4 fallback adds storage **[V]**.
- **Early-Play** plays the original file before encoding finishes and exposes it publicly **[V]**; keep **off**.
- JIT encoding (Premium tier) makes videos playable within ~10–15 s after upload, preparing segments on demand **[V]**; optional for fast creator feedback.
- Keep original files: needed to re-encode later **[V]**; Default on for Hubs (re-encodes, rights), off for Sparks if storage matters.

### 2.6 Thumbnails, first-frame poster, sprites, preview
Bunny URLs **[V]** (`{pull_zone}` = the library's pull zone hostname):
~~~text
HLS:              https://{pull_zone}.b-cdn.net/{video_id}/playlist.m3u8
Default thumbnail https://{pull_zone}.b-cdn.net/{video_id}/thumbnail.jpg   (+ thumbnail_1.jpg .. thumbnail_5.jpg)
MP4 fallback      https://{pull_zone}.b-cdn.net/{video_id}/play_{240|360|720|1080}p.mp4
Seek sprites      https://{pull_zone}.b-cdn.net/{video_id}/seek/_0.jpg ...   (6x6 grid, up to 36 frames, every 2 s)
Preview animation https://{pull_zone}.b-cdn.net/{video_id}/preview.webp | preview.gif | preview_hq.webm | preview_hq.mp4
Captions          https://{pull_zone}.b-cdn.net/{video_id}/captions/{lang}.vtt
~~~
**Poster = exact frame 0 (MUST).** The poster is what the user sees until the video renders; if it differs from frame 0, the user sees a visible jump. Plan:
1. Request the thumbnail at time 0 (`thumbnailTime: 0` on upload). Whether Bunny's thumbnail is *exactly* frame 0, or the nearest keyframe, or a frame chosen by scene detection, is **[U]**.
2. **Own first-frame extraction (robust, Default):** after encoding finishes (webhook status 3), a worker downloads the lowest MP4 (or the HLS first segment) and extracts frame 0 with ffmpeg:
   ~~~bash
   ffmpeg -ss 0 -i play_360p.mp4 -frames:v 1 -q:v 3 poster_first.jpg        # -ss 0 before -i is fast and exact enough
   ffmpeg -ss 0 -i play_360p.mp4 -frames:v 1 -vf scale=1080:-2 -q:v 3 poster_1080.jpg   # full-size poster for Sparks
   ~~~
   Store it in our own object storage/CDN (Bunny Storage + pull zone, EU) as `posters/{item_id}.jpg`, and generate a BlurHash (next).
3. Use Bunny's `thumbnail.jpg` as a fallback if extraction fails.
4. Encode posters as JPEG (quality ~80) or WebP/AVIF; target < 60 KB for a 1080x1920 poster.

**BlurHash placeholder** (a ~20–30 char string stored in the DB and returned with the feed item; decoded on the client into a blurred image in < 1 ms, so even before the poster image arrives the area is never black):
~~~ts
// server: npm i blurhash sharp
import { encode } from "blurhash"; import sharp from "sharp";
export async function blurhashOf(jpeg: Buffer) {
  const { data, info } = await sharp(jpeg).resize(32, 32, { fit: "inside" }).ensureAlpha().raw().toBuffer({ resolveWithObject: true });
  return encode(new Uint8ClampedArray(data), info.width, info.height, 4, 4);
}
~~~
Clients: `blurhash` Swift package / npm `blurhash`. Store alongside a dominant colour as a last-resort fallback.

**Sprites** (seek thumbnails, 6x6 grid, every 2 s **[V]**) are used for Hubs scrubbing previews (section 8). **Preview animations** (`preview.webp`) MAY be used on Hubs shelf cards on hover/focus, never as a substitute for the poster.

### 2.7 Webhooks (encode status)
Bunny sends a `POST` with `{ VideoLibraryId, VideoGuid, Status, EventId, Timestamp, ... }` **[V]**. Statuses **[V]**: 0 queued, 1 processing, 2 encoding, 3 finished, 4 resolution finished (first one = playable), 5 failed, 6/7/8 presigned upload started/finished/failed, 9 captions generated, 11 caption generation failed, 12 chapters generated, 32 deleted.
Signature: headers `X-BunnyStream-Signature-Version: v1`, `X-BunnyStream-Signature-Algorithm: hmac-sha256`, `X-BunnyStream-Signature` = lowercase hex HMAC-SHA256 of the **raw** body keyed with the library's Read-Only API key **[V]**. Deliveries retry (30 s ... 2 h) and can arrive out of order; dedupe on `EventId` and order by `Timestamp` **[V]**. Respond 2xx fast.
~~~ts
import crypto from "node:crypto";
app.post("/webhooks/bunny/:library", { config: { rawBody: true } }, async (req, reply) => {
  const raw: Buffer = req.rawBody;                                   // exact bytes
  const secret = LIB_READONLY_KEY[req.params.library];
  const expected = crypto.createHmac("sha256", secret).update(raw).digest("hex");
  const got = String(req.headers["x-bunnystream-signature"] ?? "");
  if (got.length !== expected.length || !crypto.timingSafeEqual(Buffer.from(got), Buffer.from(expected))) return reply.code(401).send();
  const e = JSON.parse(raw.toString());
  reply.code(200).send();                                            // ack first
  if (await seen(e.EventId)) return;
  await jobs.enqueue("bunny.status", e);                             // process async; ignore if e.Timestamp older than stored
});
~~~
Processing: status 4/3 -> fetch video details (`GET /library/{id}/videos/{videoId}`: `availableResolutions, hasMP4Fallback, status` **[V]**), extract poster/BlurHash, run moderation and multimodal pipeline, mark item `processing -> live` only after safety checks pass. Status 5/8 -> mark failed, notify the creator. Also poll every 5 min for items stuck in `processing` > 30 min (webhook loss).

### 2.8 Token authentication / signed URLs
- Bunny CDN advanced token authentication uses HMAC-SHA256 tokens; query form: `?token=HS256-...&expires=<unix>&token_path=%2F{video_id}%2F`. **Directory tokens** (`token_path`) authorise every file under a path prefix, which is required for HLS because the player requests many segment files **[V]**.
- Token formula **[V, partial]**: `token = "HS256-" + flags + Base64URL(HMAC-SHA256(security_key, signature_path + expires + user_ip + signing_data))`. Use Bunny's official reference implementations (github.com/BunnyWay/BunnyCDN.TokenAuthentication) rather than re-deriving.
- Player constraint: relative segment URLs in playlists do **not** inherit query-string tokens. Options: (a) use the **path-based** token form `/bcdn_token=HS256-...&expires=...&token_path=%2F{video_id}%2F/{video_id}/playlist.m3u8` **[V: path-based format exists]**; (b) on iOS, use `AVAssetResourceLoaderDelegate` to rewrite segment requests and append the token; (c) on web with hls.js, use `xhrSetup`/a custom loader to append the token to every request. Default: (a) for both platforms; verify that HLS playlists/segments resolve under it.
- Which pull zone serves a Stream library and whether token authentication can be enabled on it is **[U]**; check the library's "security/embedding" settings (allowed referrers, embed token auth).
- Token lifetime: 6 h for feed sessions (long enough for a session, short enough to limit link sharing); refresh via `GET /v1/videos/{id}/playback` when expired. IP locking is **not** recommended (breaks on mobile networks that change IP) **[V: docs note mobile IP changes]**.
- Tokens protect against hotlinking, not against a determined downloader. For paid Hubs content consider DRM (10.6).
- **Token signing and caching conflict**: signed URLs vary per user, defeating CDN cache sharing if the token is part of the cache key. Bunny validates tokens before caching **[U]**; verify cache hit ratio after enabling.

### 2.9 Playback descriptor returned by the feed API
~~~json
{
  "type": "spark",
  "id": "sp_8841",
  "video": {
    "hls_url": "https://vz-xxxx.b-cdn.net/bcdn_token=HS256-abc&expires=1797100000&token_path=%2F657b...%2F/657b.../playlist.m3u8",
    "mp4": { "360p": "https://vz-xxxx.b-cdn.net/.../play_360p.mp4", "480p": "https://vz-xxxx.b-cdn.net/.../play_480p.mp4", "720p": "https://vz-xxxx.b-cdn.net/.../play_720p.mp4" },
    "poster_url": "https://cdn.matterya.com/posters/sp_8841.jpg",
    "blurhash": "LEHV6nWB2yk8pyo0adR*.7kCMdnj",
    "dominant_color": "#1b1f2a",
    "width": 1080, "height": 1920, "duration_ms": 21000,
    "captions": [{ "lang": "de", "url": "https://.../captions/de.vtt" }],
    "sprite": { "url": "https://.../seek/_0.jpg", "interval_s": 2, "cols": 6, "rows": 6 },
    "expires_at": 1797100000
  }
}
~~~

### 2.10 Regions, privacy, moderation
- Storage: Bunny Stream default storage region Europe - Frankfurt (DE) **[V]**. Keep it single-region (EU) unless latency outside Europe matters. Bunny CDN has EU edge locations.
- Moderation: run safety checks (recsys spec 4.6) on frames/audio extracted after encoding, before the item goes `live`. Use a separate library or block playback via token/visibility until approved.
- Bunny is a processor: sign a DPA and list it in the privacy policy.

### 2.11 Cost notes (from Bunny pricing page **[V]**, USD)
| Item | Price |
|---|---|
| Standard encoding | free (adds storage per resolution) |
| Premium encoding | 240–480p $0.025/min; 720–1080p $0.05/min; 1440–2160p $0.15/min, per output codec |
| Storage (Frankfurt) | $0.01/GB/month; extra replication regions add cost |
| CDN Standard, Europe & NA | $0.010/GB |
| CDN Volume | $0.005/GB up to 500 TB/month |
| AI transcription | $0.10 per language-minute |
| MediaCage Enterprise DRM | $99/month per library + $0.005/licence (first 20k) |
| Account minimum | $1/month |

Rough example: 100k DAU x 40 Sparks views/day x ~4 MB average per view ≈ 16 TB/day ≈ 480 TB/month ≈ **$2,400/month** on Volume (0.005 $/GB) or ~$4,800 on Standard EU. Storage for 10k Sparks (30 s each, 5 renditions + MP4s ≈ 60–100 MB each) ≈ 0.6–1 TB ≈ $6–10/month. Preloading wastes bandwidth: budget 10–20% extra delivery for prefetch. Costs are dominated by delivery, so tune preload depth (4.5) and starting rendition (5.2).

---

## 3. Poster-first rendering (never a black screen)

### 3.1 Layering rule (both platforms)
Every video cell is a stack, bottom to top:
~~~text
[0] dominant colour / BlurHash decoded image   (available instantly from the feed JSON, 0 network)
[1] poster image (exact frame 0), fades in over the blur when loaded
[2] video layer (AVPlayerLayer / <video>), INVISIBLE until its first frame is rendered, then cross-fades in (~0 ms–120 ms)
~~~
Rules:
1. The video layer starts with `opacity = 0` (or `isHidden`) and is only revealed when the first frame is actually on screen. Never show an empty video layer.
2. The poster stays visible underneath until then; it is never removed early.
3. Cross-fade video in over 0–120 ms. If the poster equals frame 0, a 0 ms swap is also fine and avoids a ghosting double image; **Default: 80 ms**.
4. When a cell is recycled or scrolled away, reset: hide the video layer, show the poster again.
5. If playback fails, keep the poster and show a small "tap to retry" affordance — never a black box.
6. Show a spinner only if the video has not started **and** 800 ms have passed since it became visible (and even then, on top of the poster).

### 3.2 iOS (Swift, AVFoundation)
~~~swift
import UIKit
import AVFoundation

final class VideoCell: UICollectionViewCell {
    let posterView = UIImageView()
    let playerLayer = AVPlayerLayer()
    private var readyObservation: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .black            // replaced immediately by blurhash/dominant colour
        posterView.contentMode = .scaleAspectFill
        posterView.clipsToBounds = true
        contentView.addSubview(posterView)
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.opacity = 0                          // hidden until first frame
        contentView.layer.addSublayer(playerLayer)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        posterView.frame = contentView.bounds
        CATransaction.begin(); CATransaction.setDisableActions(true)
        playerLayer.frame = contentView.bounds
        CATransaction.commit()
    }

    func configure(poster: UIImage?, blurhash: UIImage?, dominant: UIColor) {
        contentView.backgroundColor = dominant
        posterView.image = poster ?? blurhash
        resetVideoLayer()
    }

    func attach(player: AVPlayer) {
        playerLayer.player = player
        // Reveal the video only when the layer has a frame to show.
        readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { self?.revealVideo() }
        }
    }

    private func revealVideo() {
        guard playerLayer.opacity == 0 else { return }
        let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = 0; a.toValue = 1; a.duration = 0.08
        playerLayer.opacity = 1
        playerLayer.add(a, forKey: "fade")
    }

    func resetVideoLayer() {
        readyObservation = nil
        CATransaction.begin(); CATransaction.setDisableActions(true)
        playerLayer.opacity = 0
        playerLayer.player = nil
        CATransaction.commit()
    }
    override func prepareForReuse() { super.prepareForReuse(); resetVideoLayer() }
}
~~~
Notes:
- `AVPlayerLayer.isReadyForDisplay` is true once the layer has the first frame ready; it is the right trigger.
- Alternative with exact control: `AVPlayerItemVideoOutput` + `CADisplayLink` to detect the first pixel buffer.
- Poster loading: use a memory + disk image cache (e.g. our own `NSCache` of ~100 posters, or a library such as Nuke/Kingfisher). Pre-decode posters off the main thread. Prefetch posters for the next ~6 items together with the feed page.
- Keep the player layer attached to a player that is pre-rolled (section 4) so the first frame is already decoded when the cell appears; then `isReadyForDisplay` may already be true at attach time (`options: .initial` handles that).
- SwiftUI: wrap `AVPlayerLayer` in `UIViewRepresentable` and use the same KVO logic; `VideoPlayer` from AVKit does not give fine control over the first frame.

### 3.3 Web (TypeScript)
~~~ts
type Cell = { root: HTMLElement; poster: HTMLImageElement; blur: HTMLCanvasElement; video: HTMLVideoElement };

function setupCell(cell: Cell, item: FeedItem) {
  // 1. blurhash -> canvas (instant)
  drawBlurhash(cell.blur, item.video.blurhash);
  cell.root.style.backgroundColor = item.video.dominant_color;
  // 2. poster
  cell.poster.src = item.video.poster_url;
  cell.poster.decoding = "async";
  // 3. video hidden until first frame
  const v = cell.video;
  v.poster = item.video.poster_url;            // native poster as extra safety
  v.muted = true; v.playsInline = true; v.setAttribute("playsinline", ""); v.setAttribute("webkit-playsinline", "");
  v.preload = "auto";
  v.style.opacity = "0";
  v.style.transition = "opacity 80ms linear";
  const reveal = () => { v.style.opacity = "1"; };
  if ("requestVideoFrameCallback" in HTMLVideoElement.prototype) {
    (v as any).requestVideoFrameCallback(() => reveal());     // fires when a frame is presented
  } else {
    v.addEventListener("playing", () => requestAnimationFrame(reveal), { once: true });
    v.addEventListener("loadeddata", () => { if (v.readyState >= 2 && !v.paused) reveal(); }, { once: true });
  }
}

function resetCell(cell: Cell) { cell.video.style.opacity = "0"; cell.video.pause(); }
~~~
Notes:
- `requestVideoFrameCallback` is supported in current Safari, Chrome and Firefox; keep the `playing` fallback.
- Safari on iOS shows its own poster until playback starts; set `video.poster` to the same frame-0 image.
- Never set `display:none` on the video (some browsers stop loading); use opacity.
- Use `object-fit: cover` for Sparks (9:16 full screen) and `contain` for Hubs letterboxing.

---

## 4. Preloading strategy

### 4.1 Principle
The feed API returns the next 5–10 items per page and the recommender already knows what comes next, so the client can prepare upcoming videos **before** they scroll into view. Priorities: current item > next 1 > next 2 > previous 1 > next 3. Cancel work for items that are no longer near.

### 4.2 Player pool
Keep a small fixed pool of players and move them between cells, instead of creating a player per cell (creation is slow and memory-hungry).
| Pool slot | Role | State |
|---|---|---|
| 0 | previous item | paused, buffered, kept for scroll-back |
| 1 | current item | playing |
| 2 | next item | pre-rolled: loaded, first frame decoded, paused at 0 |
| 3 (optional) | next+2 | loaded to first segment, paused |

Default: **3 players** on iOS (previous, current, next) and **3 recycled `<video>` elements** on web; add a 4th on high-end devices (RAM >= 6 GB, Wi-Fi).

### 4.3 iOS: pool + pre-roll
~~~swift
import AVFoundation

enum NetProfile { case wifi, cellular, lowData, offline }

final class PlayerPool {
    private(set) var players: [AVPlayer] = (0..<3).map { _ in
        let p = AVPlayer()
        p.automaticallyWaitsToMinimizeStalling = false      // start as soon as possible
        p.actionAtItemEnd = .none
        return p
    }
    private var assignment: [String: AVPlayer] = [:]        // item id -> player
    private var order: [String] = []                        // current window of item ids
    private var items: [String: FeedItem] = [:]
    var profile: NetProfile = .wifi

    func updateWindow(currentIndex: Int, feed: [FeedItem]) {
        feed.forEach { items[$0.id] = $0 }
        let wanted = [currentIndex, currentIndex + 1, currentIndex - 1, currentIndex + 2]
            .filter { $0 >= 0 && $0 < feed.count }
            .map { feed[$0].id }
        let keep = Set(wanted.prefix(players.count))
        // release players whose item left the window
        for (id, p) in assignment where !keep.contains(id) { p.pause(); p.replaceCurrentItem(with: nil); assignment[id] = nil }
        let free = players.filter { p in !assignment.values.contains(where: { $0 === p }) }
        var freeIter = free.makeIterator()
        for id in wanted.prefix(players.count) where assignment[id] == nil {
            guard let p = freeIter.next(), let item = items[id] else { break }
            let pi = makePlayerItem(for: item, profile: profile)
            p.replaceCurrentItem(with: pi)
            assignment[id] = p
            preroll(p)                                       // decode first frame ahead of time
        }
    }

    func player(for id: String) -> AVPlayer? { assignment[id] }

    private func preroll(_ p: AVPlayer) {
        // Wait until the item is ready, then preroll so the first frame is decoded and paused at start.
        guard let item = p.currentItem else { return }
        Task { @MainActor in
            for await status in item.publisher(for: \.status).values {      // use Combine or KVO
                if status == .readyToPlay { p.preroll(atRate: 1.0) { _ in }; break }
                if status == .failed { break }
            }
        }
    }
}
~~~
(`publisher(for:)` needs `import Combine`; plain KVO works too.)
Pre-roll details:
- `preroll(atRate:)` requires `status == .readyToPlay`; it prepares the pipeline so `play()` starts immediately.
- For items that are preloaded, keep them paused at `.zero`; on activation call `play()`.
- Sparks loop: observe `AVPlayerItemDidPlayToEndTime` and `seek(to: .zero)` then play.
- Memory: each player holds decoded buffers; watch `didReceiveMemoryWarning` (10.4).

### 4.4 Web: recycled <video> elements + HLS
~~~ts
import Hls from "hls.js";

class WebPlayerPool {
  private videos: HTMLVideoElement[] = [];
  private hls = new Map<HTMLVideoElement, Hls>();
  private assigned = new Map<string, HTMLVideoElement>();

  constructor(size = 3) {
    for (let i = 0; i < size; i++) {
      const v = document.createElement("video");
      v.muted = true; v.playsInline = true; v.preload = "auto"; v.loop = true;
      this.videos.push(v);
    }
  }

  updateWindow(currentIndex: number, feed: FeedItem[], profile: NetProfile) {
    const wanted = [currentIndex, currentIndex + 1, currentIndex - 1, currentIndex + 2]
      .filter(i => i >= 0 && i < feed.length).map(i => feed[i]);
    const keep = new Set(wanted.slice(0, this.videos.length).map(x => x.id));
    for (const [id, v] of this.assigned) if (!keep.has(id)) { this.release(v); this.assigned.delete(id); }
    for (const item of wanted.slice(0, this.videos.length)) {
      if (this.assigned.has(item.id)) continue;
      const v = this.videos.find(x => ![...this.assigned.values()].includes(x));
      if (!v) break;
      this.load(v, item, profile);
      this.assigned.set(item.id, v);
    }
  }

  get(id: string) { return this.assigned.get(id); }

  private load(v: HTMLVideoElement, item: FeedItem, profile: NetProfile) {
    const useMp4 = item.type === "spark" && item.video.mp4 && profile !== "lowData" ? false : false; // see 5.5 decision
    if (v.canPlayType("application/vnd.apple.mpegurl")) {          // Safari / iOS: native HLS
      v.src = item.video.hls_url; v.load();
    } else if (Hls.isSupported()) {
      const h = new Hls(hlsConfig(profile));
      h.loadSource(item.video.hls_url); h.attachMedia(v);
      this.hls.set(v, h);
    }
    // Pre-roll: ask the browser to buffer; muted elements can buffer without user gesture.
  }
  private release(v: HTMLVideoElement) {
    v.pause(); this.hls.get(v)?.destroy(); this.hls.delete(v);
    v.removeAttribute("src"); v.load();
  }
}
~~~
Notes:
- Browsers limit concurrent media loads and may ignore `preload="auto"` on cellular or in Low Power/Data Saver modes (Safari in particular decides itself). Treat preload as best-effort; the poster covers the gap.
- On iOS Safari, a `<video>` that has not been played by a user gesture may not buffer much; muted autoplay is allowed, and starting playback muted is the gesture-free path.
- Attach the pooled `<video>` element into the visible cell's DOM (move the node) or keep elements fixed and overlay them; moving DOM nodes can reset playback state in some browsers — test. Safer: keep three absolutely-positioned video elements and reposition them over cells.

### 4.5 Prefetch depth and byte budgets
Fetch only what is needed for an instant start: the **playlist + first 1–2 segments** (about 1–3 s of video) of upcoming items.
| Network profile | Preload ahead | Bytes per preloaded item (cap) | Previous |
|---|---|---|---|
| Wi-Fi | next 3 | ~1.5 MB (first 2 segments at start rendition + poster) | 1 |
| Cellular (4G/5G) | next 2 | ~0.8 MB | 1 |
| Low Data Mode / Data Saver / 3G / 2G | next 1 (poster only if very slow) | ~0.3 MB | 0 |
| Low Power Mode / battery < 20% | next 1 | ~0.5 MB | 0 |

Detection:
- iOS: `NWPathMonitor` (`path.usesInterfaceType(.wifi)`, `path.isConstrained` = Low Data Mode, `path.isExpensive` = cellular/hotspot); `ProcessInfo.processInfo.isLowPowerModeEnabled`.
- Web: `navigator.connection` (`effectiveType`, `saveData`, `downlink`) — Chromium only; Safari lacks it, so default to "cellular-like" conservative settings on mobile Safari and use measured throughput from hls.js bandwidth estimates.

### 4.6 Feed-driven prefetch
The feed response (recsys spec 11.4) returns the next items with playback descriptors. On receiving a page:
1. Prefetch **posters** for all items in the page (small, ~40–60 KB each).
2. Prefetch **playlists** and first segments for the first N items per 4.5.
3. When the user is within 3 items of the end of the loaded list, request the next page early.
4. Prefetch priority follows the ranking order; ads are prefetched like content.

### 4.7 Fast-scroll cancellation and velocity heuristics
- Track scroll velocity (iOS: `scrollViewWillEndDragging` velocity, or delta/time in `scrollViewDidScroll`; web: scroll delta per frame).
- If velocity > ~3 screens/s (user is flinging), **do not** start playback or heavy preloads for passed items; only ensure posters are shown. Resume preloading for the item where the scroll settles (debounce 150 ms).
- Cancel in-flight prefetch requests for items that leave the window: iOS `URLSessionTask.cancel()`; web `AbortController`.
- Skip pre-roll for items the user skipped in < 1 s more than 3 times in a row (they are flinging): reduce preload depth by 1 for 10 s.

### 4.8 Memory limits
| Platform | Budget | Action over budget |
|---|---|---|
| iOS | app memory footprint < ~300 MB for the video subsystem (3–4 players) | drop to 2 players, release previous item, clear poster cache to 30 images |
| Web | <= 3 video elements; decoded posters cache <= 50 MB | drop to 2 elements |
Monitor iOS with `os_proc_available_memory()` and memory warnings.

---

## 5. Startup tuning

### 5.1 Connection warm-up
Open the connection to the CDN before the first video is needed:
~~~html
<link rel="preconnect" href="https://vz-xxxx.b-cdn.net" crossorigin>
<link rel="dns-prefetch" href="https://vz-xxxx.b-cdn.net">
<link rel="preconnect" href="https://cdn.matterya.com" crossorigin>
~~~
iOS: at app launch make a cheap `HEAD`/small `GET` (e.g. a 1 KB file) to the CDN host so DNS + TLS + HTTP/2 or HTTP/3 connection are established; keep-alive holds it. Bunny CDN supports HTTP/2 and HTTP/3 (QUIC) **[U: confirm HTTP/3 enabled on the pull zone]**; HTTP/3 helps on lossy mobile networks.

### 5.2 Start low, then go up (ABR)
Start each playback at a low rendition so the first segment is small and arrives fast; ABR switches up within 1–2 segments.
| Profile | Start rendition (Sparks/Feed) | Cap after start |
|---|---|---|
| Wi-Fi | 480p | up to 1080p |
| Cellular good | 360p | up to 1080p |
| Cellular weak / 3G | 240p | 480p |
| Low Data Mode | 240p | 480p (or 360p) |
| Hubs | 480p (Wi-Fi) / 360p | up to 1080p; user quality selector overrides |

### 5.3 iOS AVPlayerItem tuning
~~~swift
func makePlayerItem(for item: FeedItem, profile: NetProfile) -> AVPlayerItem {
    let url = URL(string: item.video.hlsUrl)!
    let asset = AVURLAsset(url: url, options: [
        // Signed/cookie headers if needed: "AVURLAssetHTTPHeaderFieldsKey": ["Referer": "https://matterya.com"]
    ])
    let pi = AVPlayerItem(asset: asset)
    switch profile {
    case .wifi:      pi.preferredPeakBitRate = 0            // no cap
                     pi.preferredMaximumResolution = CGSize(width: 1080, height: 1920)
    case .cellular:  pi.preferredPeakBitRate = 3_000_000
                     pi.preferredMaximumResolution = CGSize(width: 720, height: 1280)
    case .lowData:   pi.preferredPeakBitRate = 900_000
                     pi.preferredMaximumResolution = CGSize(width: 480, height: 854)
    case .offline:   break
    }
    // Forward buffer: small at start keeps startup fast and limits waste for short clips.
    pi.preferredForwardBufferDuration = item.type == "hub_video" ? 20 : 6
    pi.canUseNetworkResourcesForLiveStreamingWhilePaused = false
    return pi
}
~~~
- `automaticallyWaitsToMinimizeStalling = false` on the player: playback starts as soon as possible rather than waiting to build a buffer. Risk: more early stalls on very slow networks; mitigate by starting at a low rendition and pre-rolling. For Hubs long-form, keep the default (`true`) once playing, or switch after the first frame.
- `preferredPeakBitRate` (bits/s) caps the rendition; 0 means no limit. Use it to enforce start caps, and raise it after ~2 s of playback if throughput allows.
- `preferredMaximumResolution` limits by resolution.
- Startup rendition on iOS: AVPlayer chooses the initial rendition itself from its bandwidth estimate; there is no public "start at 360p" switch other than caps **[U: verify behaviour on current iOS]**. The MP4-at-fixed-resolution path gives exact control for Sparks.
- Buffer sizes: for Sparks keep `preferredForwardBufferDuration` small (4–8 s) so preloaded players do not download whole clips; for Hubs 15–30 s.

### 5.4 hls.js configuration (web, non-Safari)
~~~ts
import Hls from "hls.js";
export function hlsConfig(profile: NetProfile): Partial<Hls["config"]> {
  const lowData = profile === "lowData";
  return {
    startLevel: -1,                    // auto; or an index to force a low start (see below)
    capLevelToPlayerSize: true,        // don't fetch above the rendered element size
    maxBufferLength: 10,               // seconds ahead (short-form)
    maxMaxBufferLength: 30,
    backBufferLength: 10,
    maxBufferSize: 20 * 1000 * 1000,
    lowLatencyMode: false,             // VOD; LL-HLS not needed
    abrEwmaDefaultEstimate: profile === "wifi" ? 5_000_000 : lowData ? 700_000 : 1_500_000,  // initial bandwidth guess
    startFragPrefetch: true,           // fetch first fragment while loading the playlist
    testBandwidth: true,
    fragLoadingMaxRetry: 4,
    manifestLoadingMaxRetry: 3,
    enableWorker: true,
  };
}
~~~
- To force a low start, after `MANIFEST_PARSED` set `hls.startLevel` / `hls.nextLevel` to the index of the 360p level, then after ~2 s set `hls.autoLevelCapping = -1` to let ABR climb. Levels are sorted by bitrate; find the index by `hls.levels[i].height`.
- `startFragPrefetch` lets hls.js download the first fragment in parallel with the playlist.
- Safari uses native HLS: ABR is internal; only `video.preload` and preloading via extra hidden elements are available. Hints are limited.
- Keep hls.js updated; pin a version.

### 5.5 HLS vs MP4 decision (Sparks)
~~~text
if item.type == spark and item.video.mp4 exists and mp4_is_faststart and duration <= 90 s:
    Wi-Fi      -> play_720p.mp4   (single request, quick start, good quality)
    cellular   -> play_480p.mp4  (or 360p on weak)
    low data   -> play_360p.mp4
else:
    HLS playlist.m3u8 with ABR
Hubs, Feed long videos -> HLS always (adaptive, seeking)
~~~
Trade-off: MP4 cannot adapt mid-playback; a fixed 720p MP4 on a weak connection may stall. Use MP4 only when the estimated bandwidth is comfortably above the MP4 bitrate (e.g. >= 2x), else HLS. Because `mp4_is_faststart` is **[U]**, ship HLS as the default in Phase 1 and A/B the MP4 path.

### 5.6 Caching headers
Ensure the CDN serves playlists and segments with long `Cache-Control` (immutable content; video IDs are unique) and that byte-range requests work for MP4 (`Accept-Ranges: bytes`) **[U: verify on a test file]**. Enable the pull zone's cache and compression for playlists (gzip/brotli for `.m3u8`).

---

## 6. Visibility logic

### 6.1 Rules
1. **Play** when the video is >= **60%** visible (Default; 50–60% acceptable) and the app/tab is in the foreground.
2. **Pause** when visibility drops below **40%** (hysteresis avoids play/pause flicker around the threshold).
3. Only **one** video plays with sound at a time; in Sparks the centred/most-visible item wins.
4. Autoplay is **muted** by default on web (browser policy) and in feed autoplay on iOS; respect the user's sound preference (persist "sound on" once they unmute).
5. Off-screen: pause and keep buffered (pool retains previous item). Far off-screen: release.
6. Loop Sparks; Feed videos loop only if <= 60 s.
7. Pause on: app background, screen lock, incoming call/audio interruption, tab hidden, PiP start handled by system.

### 6.2 iOS implementation (UICollectionView)
~~~swift
extension FeedViewController: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateActiveVideo()
    }
    func updateActiveVideo() {
        let visible = collectionView.visibleCells.compactMap { $0 as? VideoCell }
        var best: (cell: VideoCell, ratio: CGFloat)?
        for cell in visible {
            let r = visibleRatio(of: cell, in: collectionView)
            if best == nil || r > best!.ratio { best = (cell, r) }
        }
        guard let b = best else { return }
        if b.ratio >= 0.6, b.cell.itemID != activeID { activate(b.cell) }
        else if let a = activeCell, visibleRatio(of: a, in: collectionView) < 0.4 { pauseActive() }
    }
    func visibleRatio(of cell: UIView, in scroll: UIScrollView) -> CGFloat {
        let rect = cell.convert(cell.bounds, to: scroll.superview)
        let inter = rect.intersection(scroll.frame)
        guard !inter.isNull, cell.bounds.height > 0 else { return 0 }
        return (inter.width * inter.height) / (cell.bounds.width * cell.bounds.height)
    }
}
~~~
For Sparks use a paging `UICollectionView` (one item per screen); the active item is the page, and activation happens in `scrollViewWillEndDragging` for the **target** page (start playback before the snap finishes).
SwiftUI alternative: `onScrollVisibilityChange(threshold: 0.6)` (iOS 18+) or a `GeometryReader` based check.

### 6.3 Web implementation
~~~ts
const io = new IntersectionObserver((entries) => {
  for (const e of entries) {
    const cell = registry.get(e.target as HTMLElement)!;
    if (e.intersectionRatio >= 0.6) activate(cell);
    else if (e.intersectionRatio < 0.4 && cell.active) deactivate(cell);
  }
}, { threshold: [0, 0.4, 0.6, 1] });

document.addEventListener("visibilitychange", () => {
  if (document.hidden) pauseAll(); else resumeActive();
});
~~~

### 6.4 Audio session (iOS)
~~~swift
// Configure once at launch. .ambient + mixWithOthers lets background music keep playing while muted autoplay runs.
try? AVAudioSession.sharedInstance().setCategory(.ambient, mode: .moviePlayback, options: [.mixWithOthers])
try? AVAudioSession.sharedInstance().setActive(true)

// When the user unmutes: take over audio, respect the silent switch (playback category ignores it -> sound plays even if muted switch on; decide per product).
func enableSound() {
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    activePlayer?.isMuted = false
}
// Handle interruptions (calls, Siri)
NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
    // pause on began; resume on ended if .shouldResume
}
~~~

### 6.5 Scroll-velocity heuristics (summary)
| Velocity | Behaviour |
|---|---|
| slow (< 1 screen/s) | normal: play at 60%, preload next 2–3 |
| medium | play at 60%, preload next 1–2 |
| fling (> 3 screens/s) | do not start playback for passed items; posters only; preload target item when settled |
| direction reversal | previous item is already in the pool, resume instantly |

---

## 7. Local caching

### 7.1 Goals
Cache the **first segments** (and posters) of videos so that re-watching, scrolling back, and revisiting the app start from disk with zero network. Full-video caching is only for Hubs offline downloads (8.5).

### 7.2 iOS options
| Option | Pros | Cons |
|---|---|---|
| **Custom scheme + `AVAssetResourceLoaderDelegate` + own HTTP cache** | full control: cache playlist + first N segments; works with HLS | must proxy every request; handle byte ranges; more code |
| **Local reverse proxy (e.g. caching HTTP server on localhost)** | transparent caching incl. HLS; used by some apps | extra dependency, battery, lifecycle |
| `AVAssetDownloadURLSession` | Apple-supported **offline HLS download** | designed for whole-asset offline downloads, background; not for partial first-segment caching |
| Rely on `URLCache` | simple | AVPlayer does not use `URLCache` for media reliably **[U]** |
**Default**: a lightweight custom cache for playlists + first segments (disk, LRU, 150 MB), plus `AVAssetDownloadURLSession` for Hubs offline downloads.

Custom-scheme approach:
~~~swift
// Wrap the CDN URL in a custom scheme so AVFoundation asks our delegate for every resource.
func cacheableAsset(for httpsURL: URL) -> AVURLAsset {
    var c = URLComponents(url: httpsURL, resolvingAgainstBaseURL: false)!
    c.scheme = "mtcache"                                   // mtcache://vz-xxxx.b-cdn.net/...
    let asset = AVURLAsset(url: c.url!)
    asset.resourceLoader.setDelegate(HLSCacheLoader.shared, queue: HLSCacheLoader.queue)
    return asset
}

final class HLSCacheLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let shared = HLSCacheLoader()
    static let queue = DispatchQueue(label: "mt.hlscache")
    let cache = DiskLRU(directory: "hls-cache", maxBytes: 150 * 1024 * 1024)

    func resourceLoader(_ loader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource req: AVAssetResourceLoadingRequest) -> Bool {
        guard let u = req.request.url, var comps = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return false }
        comps.scheme = "https"
        let real = comps.url!
        let key = cacheKey(real)                           // strip token query params so the same segment maps to one entry
        if let data = cache.read(key) { respond(req, data: data, fromCache: true); return true }
        var r = URLRequest(url: real)
        if let dr = req.dataRequest, dr.requestedOffset > 0 {  // propagate byte ranges
            let end = dr.requestsAllDataToEndOfResource ? "" : String(dr.requestedOffset + Int64(dr.requestedLength) - 1)
            r.setValue("bytes=\(dr.requestedOffset)-\(end)", forHTTPHeaderField: "Range")
        }
        URLSession.shared.dataTask(with: r) { data, resp, err in
            guard let data, let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                req.finishLoading(with: err ?? URLError(.badServerResponse)); return
            }
            if Self.shouldCache(real) { self.cache.write(key, data) }   // playlists + first segments only (see policy)
            self.respond(req, data: data, response: http)
            req.finishLoading()
        }.resume()
        return true
    }
    static func shouldCache(_ url: URL) -> Bool {
        url.pathExtension == "m3u8" || isFirstSegments(url)     // policy: playlists and segments 0..1 of each rendition
    }
    // respond(...): fill contentInformationRequest (contentType, contentLength, isByteRangeAccessSupported) and dataRequest.respond(with:)
}
~~~
Caveats: HLS playlists reference segments by relative URLs; with a custom scheme the relative resolution keeps the custom scheme, so the delegate sees segment requests too. Tokens: cache keys must ignore token/expiry query params; refetch with a fresh token on miss. Keep the implementation small and test seeking/byte-range behaviour.

Simpler Phase 1 alternative: prefetch the playlist and first segment into the same disk LRU with plain `URLSession` downloads, and have the resource loader serve them; AVPlayer still benefits because the first bytes are local.

### 7.3 Web: Service Worker + Cache API
~~~js
// sw.js — cache-first for playlists, first segments and posters
const CACHE = "mt-video-v1";
const MAX_ENTRIES = 600;
self.addEventListener("fetch", (event) => {
  const url = new URL(event.request.url);
  if (!isCacheable(url)) return;                      // let everything else pass through
  event.respondWith((async () => {
    const cache = await caches.open(CACHE);
    const key = stripTokens(event.request);           // ignore token/expires params in the key
    const hit = await cache.match(key);
    if (hit) return hit;
    const res = await fetch(event.request);
    if (res.ok && res.status === 200 && !event.request.headers.has("range")) {
      cache.put(key, res.clone()); trim(cache);
    }
    return res;
  })());
});
function isCacheable(u) {
  return /\.(m3u8|jpg|webp)$/.test(u.pathname) || /\/(segment|seg)?_?[01]\.(ts|m4s)$/.test(u.pathname) || /posters\//.test(u.pathname);
}
~~~
Notes:
- Range requests (MP4 progressive) return `206` and cannot be stored directly by `cache.put` in the simple way; cache full `200` responses of the first N bytes fetched without a Range header, or skip MP4 caching.
- Segment naming in Bunny playlists is **[U]**; adjust the `isCacheable` regex after inspecting a real playlist.
- Respect storage quota (`navigator.storage.estimate()`); LRU by insertion order, evict oldest 10% when over `MAX_ENTRIES`.
- Safari has storage limits and may evict; treat the cache as best-effort.
- Service worker needs HTTPS and a scope covering the page.

### 7.4 Eviction (LRU)
Track `key, size, last_access` in an index (SQLite on iOS, IndexedDB on web). Evict least-recently-used until under the budget. Budgets: iOS 150 MB (Wi-Fi) / 60 MB (cellular-only users); web 100 MB. Clear on logout and on "delete my data".

---

## 8. Hubs long-form specifics

1. **Resume position**: store `position_ms` per user per video. Save every 10 s during playback, on pause, on background, and on exit. Server: `PUT /v1/hubs/{id}/progress {position_ms, duration_ms}`; local fallback in `UserDefaults`/`localStorage` for offline. Resume if 5% < progress < 95%; show "Continue watching" with the resume time; start 2 s before the saved point for context. Resume from local first, then reconcile with server (latest `updated_at` wins).
2. **Startup**: poster + BlurHash as in section 3; start at 480p, ABR up; `preferredForwardBufferDuration = 20`; keep `automaticallyWaitsToMinimizeStalling = true` for smooth long playback after start **[Default]**.
3. **Chapter thumbnails / scrubbing preview**: use Bunny seek sprites (`seek/_0.jpg`, 6x6 grid, one frame every 2 s, cells 300 px wide **[V]**). On scrub, compute `frame = floor(t / 2)`, `sheet = floor(frame / 36)`, `idx = frame % 36`, `col = idx % 6`, `row = floor(idx / 6)`, and crop the sheet. Chapters: Bunny can auto-generate chapters (webhook status 12 **[V]**); MAY use them or creator-defined chapters.
4. **Quality selector**: list levels from the master playlist (hls.js `hls.levels`; on iOS there is no public level list — parse the master playlist `#EXT-X-STREAM-INF` RESOLUTION/BANDWIDTH yourself). Options: Auto, 1080p, 720p, 480p, 360p. Apply with `hls.currentLevel` / iOS `preferredPeakBitRate` + `preferredMaximumResolution`. Persist the choice.
5. **Playback speed**: 0.5x–2x; iOS `player.rate`/`defaultRate`, web `video.playbackRate`.
6. **Picture-in-Picture**: iOS `AVPictureInPictureController` (requires `AVPlayerLayer`; enable background audio mode for PiP to continue); web `video.requestPictureInPicture()` (Safari: `webkitSetPresentationMode`).
7. **AirPlay**: iOS `AVRoutePickerView`, `player.allowsExternalPlayback = true`; web Safari `video.webkitShowPlaybackTargetPicker()` where available.
8. **Fullscreen + orientation**: allow landscape for 16:9 Hubs.
9. **Subtitles**: section 10.5.
10. **Offline downloads (optional, premium)**: iOS `AVAssetDownloadURLSession` downloads HLS for offline; store in app container, manage expiry, list in "Downloads". Requires MP4 or HLS without DRM constraints; MediaCage DRM changes the approach. Android/web offline: not in scope for Phase 1–2.
11. **Ads**: pre-roll/mid-roll (recsys spec 8.2) must follow the same poster-first rule; preload the ad creative.

---

## 9. Telemetry & QoE dashboards

### 9.1 Events (added to the SDK event taxonomy in the recsys spec, section 2.4)
All use the standard envelope; consent rules apply (analytics consent). Properties:
| Event | When | Props |
|---|---|---|
| `video_impression` | video cell >= 50% visible (poster shown) | `item_id, surface, position, preloaded (bool), poster_cached (bool)` |
| `video_start` | first frame rendered | `item_id, ttff_ms, startup_rendition, network_profile, cache_hit, player_warm (bool), source (hls/mp4)` |
| `video_first_frame` | alias/optional if separated from start | same |
| `rebuffer_start` / `rebuffer_end` | stall begins/ends (ignore first 250 ms after start/seek) | `item_id, position_ms, rendition, duration_ms (on end)` |
| `quality_switch` | rendition changed | `item_id, from, to, reason (abr/user), position_ms` |
| `video_error` | fatal/non-fatal playback error | `item_id, code, message_short, http_status, fatal, retry_count` |
| `video_progress` | every 5 s played (already in recsys spec as `watch_progress`) | `watched_ms, position_ms, duration_ms` |
| `completion` | >= 95% | `item_id, loops` |
| `seek` | user scrub (Hubs) | `from_ms, to_ms` |
| `preload_stats` | per feed page / session summary | `bytes_prefetched, bytes_wasted, items_prefetched, profile` |
| `black_frame_detected` | debug/QA builds only | `item_id, duration_ms` |
| `playback_end` | item left / ended | `item_id, watched_ms, rebuffer_count, rebuffer_ms, avg_rendition, dropped_frames` |

iOS dropped frames: `AVPlayerItemAccessLogEvent.numberOfDroppedVideoFrames`; startup time: `startupTime`; observed bitrate: `observedBitrate`. Read `playerItem.accessLog()` at end of playback.
~~~swift
func reportAccessLog(_ item: AVPlayerItem, id: String) {
    guard let e = item.accessLog()?.events.last else { return }
    Matterya.shared.track("playback_end", surface: "sparks", props: [
        "item_id": id, "startup_time_s": e.startupTime, "dropped_frames": e.numberOfDroppedVideoFrames,
        "stalls": e.numberOfStalls, "observed_bitrate": e.observedBitrate, "bytes": e.numberOfBytesTransferred,
        "watched_s": e.durationWatched])
}
~~~
Web: `video.getVideoPlaybackQuality()` (dropped/total frames), hls.js events `FRAG_LOADED` (bandwidth), `ERROR`, `LEVEL_SWITCHED`.

TTFF measurement:
~~~ts
let visibleAt = 0;
function onVisible() { visibleAt = performance.now(); }
function onFirstFrame() { matterya.track("video_start", { ttff_ms: Math.round(performance.now() - visibleAt), /* ... */ }); }
~~~

### 9.2 Dashboards (ClickHouse/Postgres queries; Grafana)
- TTFF p50/p75/p95 by surface, platform, network profile, app version, preloaded vs cold, cache hit vs miss.
- Rebuffer ratio = `sum(rebuffer_ms)/sum(watched_ms)`; % playbacks with >= 1 rebuffer.
- Startup failure rate, error codes top 10, CDN HTTP status distribution.
- Start rendition distribution and rendition after 2 s / 10 s.
- Preload waste ratio and bytes per view (cost driver).
- QoE vs engagement: correlation of TTFF/rebuffer with skip rate and session length (feeds the recommender's quality signal; recsys spec).
- Alerts: p95 TTFF > 1 s for 15 min, startup failure > 0.5%, error spike after deploys; Bunny status page.

---

## 10. Edge cases

### 10.1 Slow / changing networks
- Detect throughput from recent segment downloads; lower the start rendition and preload depth.
- If a stall lasts > 3 s, drop to the lowest rendition (hls.js `hls.nextLevel = 0`; iOS lower `preferredPeakBitRate`).
- Offline: play cached items; show poster + "No connection" badge on uncached ones; retry when back online (`NWPathMonitor` / `online` event).
- Handover Wi-Fi <-> cellular: keep playing; re-evaluate profile for subsequent preloads.

### 10.2 Errors and retry
- Classify: network (timeout, 5xx) -> retry with backoff 0.5 s, 1 s, 2 s (max 3), resume from current position; 403 -> token expired: request a fresh playback descriptor and retry once; 404 -> item unavailable: show poster + "Video unavailable", skip; decode error -> try MP4 fallback or lower rendition; unsupported -> skip.
- Never leave a black screen: poster stays visible on any error.
- iOS: observe `AVPlayerItem.status == .failed` and `AVPlayerItemFailedToPlayToEndTime`; web: `video.error`, hls.js `Hls.Events.ERROR` with `data.fatal` -> `hls.recoverMediaError()` / `hls.startLoad()`.
~~~ts
hls.on(Hls.Events.ERROR, (_e, data) => {
  if (!data.fatal) return;
  switch (data.type) {
    case Hls.ErrorTypes.NETWORK_ERROR: hls.startLoad(); break;
    case Hls.ErrorTypes.MEDIA_ERROR: hls.recoverMediaError(); break;
    default: hls.destroy(); showPosterWithRetry();
  }
});
~~~

### 10.3 App background / foreground
- Background: pause, save Hubs position, cancel prefetches; keep the pool (memory permitting).
- Foreground: re-check visibility, refresh expired tokens, resume if it was playing and autoplay is allowed.
- Audio interruptions and route changes (headphones unplugged -> pause).

### 10.4 Low memory
- On memory warning: shrink pool to current + next, clear poster memory cache, drop previous-item buffers.
- Recreate players lazily.

### 10.5 Accessibility
- **Captions**: Bunny serves `captions/{lang}.vtt` **[V]**; auto-transcription costs $0.10 per language-minute **[V]** or use our own Whisper pipeline (recsys spec 4.2) and upload VTT to Bunny **[U: caption upload API]**. iOS: HLS carries captions as legible media tracks; enable with `AVMediaSelectionGroup` (`mediaSelectionGroup(forMediaCharacteristic: .legible)`) or use our own overlay rendered from parsed VTT for full styling control. Web: `<track kind="captions" srclang="de" src="...">` with hls.js subtitle support (`hls.subtitleTrack`).
- Default captions on if the device has "Closed Captions + SDH" enabled (iOS: `UIAccessibility.isClosedCaptioningEnabled`).
- VoiceOver labels for play/pause/mute, progress; Dynamic Type for controls; sufficient contrast for overlays.
- Respect **Reduce Motion**: do not autoplay previews; show poster with a play button.
- Audio description / alt text for Hubs where available.

### 10.6 DRM (optional)
- Bunny offers MediaCage (Basic) and **MediaCage Enterprise DRM** ($99/month per library + per-licence fees) **[V]**. MP4 fallback is not available with DRM **[V]**.
- Needed only for paid/licensed Hubs content. DRM adds licence round-trips at startup (hurts TTFF), so prefetch licences for upcoming Hubs items. iOS: FairPlay via `AVContentKeySession`; web: Widevine/PlayReady via EME. Defer to Phase 3 unless rights holders require it.

### 10.7 Other
- Very short videos (< 3 s): loop seamlessly; preload whole file.
- Videos with no audio track: fine.
- Orientation/aspect mismatch: Sparks letterbox non-9:16 content with a blurred poster background instead of black bars.
- Ads in feed: same pipeline and poster rules.
- Content removed/blocked after being preloaded: check item state before play.
- Token expiry mid-session: refresh proactively at 80% of lifetime.

---

## 11. Phased roadmap & test plan

### 11.1 Roadmap
**Phase 0 — Verify Bunny behaviour (2–3 days)**
- [ ] Create test libraries (Sparks/Feed/Hubs) in Frankfurt; upload sample vertical and horizontal videos via TUS.
- [ ] Inspect `playlist.m3u8`: segment duration, container (TS/fMP4), segment naming, renditions. Record results and update [U] items.
- [ ] Check MP4 fallback `moov` position (faststart) and byte-range support.
- [ ] Compare Bunny `thumbnail.jpg` (`thumbnailTime: 0`) with ffmpeg-extracted frame 0.
- [ ] Test token authentication on the pull zone, path-based tokens with HLS, cache hit ratio.
- [ ] Test webhooks: signature verification, retries, ordering.

**Phase 1 — Instant playback MVP (weeks 1–3)**
- [ ] Upload session endpoint + TUS clients (web, iOS), webhook receiver, poster/BlurHash worker.
- [ ] Playback descriptor in the feed API.
- [ ] Poster-first cells (iOS + web) with BlurHash, exact-frame poster, reveal on first frame.
- [ ] Player pools (3), pre-roll, window management, visibility thresholds with hysteresis.
- [ ] Startup tuning: preconnect, low start rendition, AVPlayer/hls.js configs.
- [ ] Network/battery-aware preload depth; fast-scroll handling.
- [ ] Telemetry events (section 9) and a basic QoE dashboard.
Exit: p95 warm TTFF < 400 ms, zero black frames in QA, rebuffer ratio < 1%.

**Phase 2 — Caching & polish (weeks 4–7)**
- [ ] Disk cache of playlists + first segments (iOS custom loader, web service worker), LRU.
- [ ] MP4 fast-start path A/B for Sparks (if faststart verified).
- [ ] Hubs: resume, sprite scrubbing preview, quality selector, speed, PiP, AirPlay.
- [ ] Captions; error recovery; token refresh.
- [ ] Preload-waste tuning against CDN cost.
Exit: p95 warm TTFF < 250 ms, preload waste < 15%.

**Phase 3 — Advanced (month 2+)**
- [ ] Offline downloads for Hubs (premium), DRM if required, HEVC/AV1 ladders, predictive preload using recommender confidence (preload the item the user is most likely to view next, not only the next in list), low-latency live (if Matterya adds live).

### 11.2 Test plan
**Device matrix**
| Class | Devices |
|---|---|
| iOS low | iPhone SE (2nd/3rd gen), iPhone XR/11 |
| iOS mid | iPhone 12/13/14 |
| iOS high | iPhone 15/16/17 Pro |
| iPad | iPad (A16/10th gen), iPad Pro |
| Android web (if web is used on Android) | mid-range Chrome |
| Desktop web | Safari, Chrome, Firefox, Edge (latest 2 versions) |
| Mobile web | Safari iOS, Chrome Android |

**Network profiles**
| Profile | Down | Up | RTT | Loss |
|---|---|---|---|---|
| Wi-Fi good | 50 Mbps | 10 Mbps | 20 ms | 0% |
| LTE | 10 Mbps | 3 Mbps | 60 ms | 0.5% |
| 3G | 1.6 Mbps | 768 kbps | 150 ms | 1% |
| Edge/bad | 240 kbps | 200 kbps | 400 ms | 3% |
| Lossy wifi | 20 Mbps | 5 Mbps | 80 ms | 5% |
| Handover | switch Wi-Fi -> LTE mid-playback | | | |
Tools: iOS **Network Link Conditioner** (Developer settings), Xcode network link conditioner; Chrome DevTools throttling; macOS Network Link Conditioner; `tc netem` on Linux.

**Test cases**
1. Cold start of the app on Sparks: first item shows poster immediately, plays with no black frame; measure TTFF.
2. Scroll through 50 Sparks at normal speed: every item shows poster instantly; record TTFF distribution, black-frame count, rebuffers.
3. Fast fling through 30 items: no playback storms, no memory growth, posters shown, settles and plays.
4. Scroll back: previous item resumes immediately.
5. Each network profile: TTFF and rebuffer metrics vs targets; start rendition appropriate.
6. Low Data Mode / Low Power Mode: reduced preload, lower rendition.
7. Background/foreground, incoming call, headphone unplug, screen lock.
8. Token expiry during a long Hubs session: playback continues after refresh.
9. Error injection: block CDN host, return 403/404/500 for segments, corrupt segment: poster stays, retry works, skip works.
10. Memory: 10-minute Sparks session; memory stays bounded; no leaks after 200 cell reuses (Instruments Leaks/Allocations).
11. Poster correctness: poster equals first frame (image diff < threshold) for 100 random videos including ones with fade-in from black at start (then poster is legitimately dark; not a bug).
12. Loop transition seamless (Sparks).
13. Captions display and sync; VoiceOver navigation; Reduce Motion.
14. Hubs: resume across devices, sprite preview accuracy, quality switching, PiP, AirPlay.
15. Web: autoplay policy compliance (muted), tab hidden, Safari native HLS vs hls.js parity, service worker caching.
16. Upload: kill network mid-upload, resume; large file; unsupported format; webhook loss recovery.
17. Accessibility and localisation of UI strings (de/en).

**Automated**: UI tests measuring TTFF via instrumentation events; snapshot pixel check for black frames (sample centre pixels of the video area after visibility; fail if near-black while poster should show); unit tests for window/pool logic, LRU, sprite index math, token signing.

**Release gates**: all KPIs in 1.2 within "Phase 1 acceptable" (MVP) or "Target" (Phase 2); crash-free sessions >= 99.8%; no regression > 10% in TTFF p95 vs previous release.

---

## 12. Unverified items & open questions

### 12.1 Unverified Bunny specifics ([U])
1. **HLS segment duration** and whether it is configurable (wanted ~2 s). Inspect a real playlist / ask Bunny support.
2. **Segment container**: MPEG-TS vs fMP4/CMAF.
3. **MP4 fallback faststart** (`moov` at front) and byte-range support.
4. Whether `thumbnailTime: 0` yields exactly frame 0 (mitigated by own ffmpeg extraction).
5. Which API key signs TUS uploads ("api_key" in docs; assumed library key) and exact Create Video request/response fields.
6. Token authentication availability on the Stream pull zone; behaviour of path-based tokens with HLS; whether tokens affect CDN cache sharing.
7. HTTP/3 availability/enabled on the pull zone.
8. Segment file naming (needed for cache rules).
9. Whether standard (free) encoding uses the same default bitrates as the Premium table.
10. Caption upload API for externally generated VTT.
11. iOS TUS client library choice/maintenance; AVPlayer `URLCache` behaviour; AVPlayer initial rendition selection.
12. Bunny webhook payload fields beyond those listed (ignore unknown fields).

### 12.2 Open questions for the founder
1. Bunny plan/tier: standard or Premium encoding? Premium adds HEVC/AV1/JIT but costs per minute. *Default*: standard (free) encoding with x264.
2. Are Hubs videos licensed/paid content needing DRM or offline downloads? *Default*: no DRM, no offline in Phase 1–2.
3. Sound default: start Sparks muted or with sound? *Default*: sound on in the app if the user hasn't muted before (native apps may autoplay with sound), muted on web; remember the user's choice.
4. Maximum durations and file sizes for Sparks/Feed/Hubs uploads. *Default*: Sparks 90 s, Feed 10 min, Hubs unlimited within Bunny limits.
5. Keep original files (enables re-encoding later, costs storage)? *Default*: on for Hubs, off for Sparks/Feed.
6. Captions: Bunny AI transcription ($0.10/language-minute) or own Whisper pipeline? *Default*: own Whisper, upload VTT.
7. Custom CDN hostname (e.g. `video.matterya.com`) for branding and first-party feel? *Default*: yes.
8. Budget ceiling for CDN delivery per month? *Default*: monitor; Volume tier when traffic qualifies.
9. Existing upload pipeline: does the app upload through our backend today or directly to Bunny? *Default*: direct TUS with presigned credentials.

---

## Appendix A — Implementation checklist
1. Phase 0 verification tasks (11.1) and record findings in this doc.
2. Backend: upload-session endpoint, webhook receiver with signature check, poster/BlurHash worker, playback descriptor builder with token signing, progress endpoint for Hubs.
3. iOS: `VideoCell` (poster-first), `PlayerPool`, visibility controller, network profile monitor, telemetry hooks, cache loader.
4. Web: cell component, `WebPlayerPool`, hls.js config, IntersectionObserver logic, service worker, telemetry hooks.
5. Dashboards and alerts (9.2).
6. Test plan (11.2) executed on the device/network matrix.

## Appendix B — Glossary
- **TTFF**: time to first frame. **ABR**: adaptive bitrate streaming. **HLS**: HTTP Live Streaming. **fMP4/CMAF**: fragmented MP4 segment format. **TUS**: resumable upload protocol. **Pre-roll**: preparing a player so playback starts immediately. **BlurHash**: compact blurred-image placeholder string. **QoE**: quality of experience. **LRU**: least-recently-used eviction. **PiP**: picture-in-picture.
