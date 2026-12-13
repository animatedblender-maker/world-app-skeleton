#!/usr/bin/env bash
# Build Matterya web and push to origin/gh-pages ONLY (matterya.com).
# Does NOT push main / backend.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WEB="$ROOT/apps/web"
export TMPDIR="${TMPDIR:-/var/tmp}"
mkdir -p "$TMPDIR"

echo "=== Disk ==="
df -h /System/Volumes/Data 2>/dev/null || df -h /

echo "=== Free safe caches ==="
rm -rf "${HOME}/Library/Developer/Xcode/DerivedData/"* 2>/dev/null || true
rm -rf "$ROOT/apps/mobile/ios.backup.20260319-030943" 2>/dev/null || true

echo "=== Restore globe assets if missing ==="
cd "$ROOT"
if [[ ! -f apps/web/public/countries50m.geojson ]]; then
  git checkout HEAD -- apps/web/public/countries50m.geojson 2>/dev/null || true
fi
if [[ ! -f apps/web/public/countries50m.geojson ]]; then
  echo "Downloading countries50m.geojson from GitHub..."
  curl -fsSL -o apps/web/public/countries50m.geojson \
    "https://raw.githubusercontent.com/animatedblender-maker/world-app-skeleton/main/apps/web/public/countries50m.geojson"
fi
if [[ ! -f apps/web/public/earth-day.jpg ]]; then
  git checkout HEAD -- apps/web/public/earth-day.jpg 2>/dev/null || true
fi
if [[ ! -f apps/web/src/assets/countries50m.geojson ]] && [[ -f apps/web/public/countries50m.geojson ]]; then
  mkdir -p apps/web/src/assets
  cp apps/web/public/countries50m.geojson apps/web/src/assets/countries50m.geojson
fi

test -f apps/web/public/countries50m.geojson
test -f apps/web/public/CNAME

echo "=== npm build (production) ==="
cd "$WEB"
if [[ ! -d node_modules ]]; then
  npm install
fi
npm run build -- --configuration production

DIST=""
for candidate in \
  "$WEB/dist/web/browser" \
  "$WEB/dist/web" \
  "$WEB/dist/browser" \
  "$WEB/dist"
do
  if [[ -f "$candidate/index.html" ]]; then
    DIST="$candidate"
    break
  fi
done

if [[ -z "$DIST" ]]; then
  echo "ERROR: could not find built index.html under $WEB/dist"
  find "$WEB/dist" -maxdepth 4 -type f -name 'index.html' 2>/dev/null || true
  exit 1
fi
echo "Using dist: $DIST"

BUILD_STAMP="$(date -u +%Y%m%d%H%M%S)"
# Unique HTML comment every deploy so GitHub/Fastly cannot keep a stale index etag.
if [[ -f "$DIST/index.html" ]]; then
  printf '\n<!-- matterya-build %s -->\n' "$BUILD_STAMP" >> "$DIST/index.html"
fi
cp "$DIST/index.html" "$DIST/404.html"
cp "$WEB/public/CNAME" "$DIST/CNAME"
printf '{"version":"%s"}\n' "$BUILD_STAMP" > "$DIST/version.json"
# Skip Jekyll — Angular dist + }} in CSS/JS breaks legacy Pages builds (duration:0 "Page build failed").
touch "$DIST/.nojekyll"
# Demo datasets must never ship on the static site (bloated Pages tree / failed builds).
rm -rf "$DIST/demo_social_dataset_30k" "$DIST/fake_users_60k_real_names" "$DIST/hub_video_seed"

echo "=== Deploy to gh-pages only ==="
WORKDIR="$(mktemp -d "${TMPDIR}/matterya-gh-pages.XXXXXX")"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT

REPO_URL="$(cd "$ROOT" && git remote get-url origin)"
echo "Remote: $REPO_URL"

if git ls-remote --heads "$REPO_URL" gh-pages | grep -q gh-pages; then
  git clone --depth 1 --branch gh-pages "$REPO_URL" "$WORKDIR/repo"
else
  git clone --depth 1 "$REPO_URL" "$WORKDIR/repo"
  cd "$WORKDIR/repo"
  git checkout --orphan gh-pages
  git rm -rf . >/dev/null 2>&1 || true
fi

cd "$WORKDIR/repo"
# Remove previous site files, keep .git
find . -mindepth 1 -maxdepth 1 ! -name '.git' -exec rm -rf {} +
cp -R "$DIST"/. .

git add -A
if git diff --cached --quiet; then
  echo "No site file changes; nothing to push."
  git rev-parse HEAD
  exit 0
fi

git -c user.name="Matterya Deploy" -c user.email="deploy@matterya.com" \
  commit -m "Deploy web iOS-parity UI $(date -u +%Y-%m-%dT%H:%MZ)"

git push origin HEAD:gh-pages
PAGES_SHA="$(git rev-parse HEAD)"

echo ""
echo "=== Trigger GitHub Actions Pages publish ==="
# Legacy branch builds are stuck/cancelled; matterya.com publishes via workflow deploy.yml.
if command -v gh >/dev/null 2>&1; then
  gh workflow run deploy.yml --ref main \
    && echo "Dispatched deploy.yml (workflow build_type)." \
    || echo "WARN: could not dispatch deploy.yml — run: gh workflow run deploy.yml --ref main"
else
  echo "WARN: gh CLI missing — run: gh workflow run deploy.yml --ref main"
fi

echo ""
echo "=== SUCCESS ==="
echo "Branch: gh-pages"
echo "Commit: $PAGES_SHA"
echo "Site:   https://matterya.com"
echo "Did NOT push main."
echo "Poll until live matches: curl -s https://matterya.com/version.json"
