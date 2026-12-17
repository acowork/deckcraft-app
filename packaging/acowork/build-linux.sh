#!/usr/bin/env bash
# Build this app's ACowork hosted package on Linux: ELF binary → stage → .app → checksum.
#
#   bash packaging/acowork/build-linux.sh                       # linux-x86_64
#   UI_ARCHIVE=/path/pdfcraft-0.23.1-windows-x86_64.app.zip bash packaging/acowork/build-linux.sh
#   UPLOAD=1 bash packaging/acowork/build-linux.sh              # also push the asset to the release
#
# Only the half that differs by operating system is compiled here: `bin/`. The
# `ui/` half is wasm — identical bytes on every platform — so this script never
# builds it. Where `ui/` comes from, in order:
#   UI_ARCHIVE=/path/to/any-platform.app(.zip)   — unzipped, its ui/ is used as is
#   ~/.cache/acowork-build/<app>-ui-<version>-windows-x86_64.app.zip (macos-aarch64 too)
#                                                — a copy you dropped there
#   the GitHub release for v<version>-acowork    — downloaded into that cache
# No trunk, no craft-fonts, no craft-i18n
# on the box, and the download is the slowest step.
#
# ponytail: reusing another platform's ui/ means a brand-new version cannot be
# cut on Linux until a Windows or macOS package exists for it. Upgrade path when
# that bites: run the trunk flow from package.sh (WITH_WEB_UI=1) here too.
set -euo pipefail
# A bare `set -e` exit prints nothing, which looks like a build that produced no
# package for no reason. Name the command that failed instead.
trap 'code=$?; echo "error: \"$BASH_COMMAND\" failed (exit $code) at line $LINENO" >&2' ERR

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CACHE="${ACOWORK_BUILD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/acowork-build}"

TOOLCHAIN="$ROOT/packaging/acowork/toolchain.env"
[ -f "$TOOLCHAIN" ] || { echo "error: missing $TOOLCHAIN" >&2; exit 1; }
set -a
. "$TOOLCHAIN"
set +a

die() { echo "error: $*" >&2; exit 1; }
retry() {
  attempts=$1
  shift
  i=1
  while [ "$i" -le "$attempts" ]; do
    if "$@"; then return 0; fi
    echo "   attempt $i/$attempts failed: $*" >&2
    i=$((i + 1))
    sleep 3
  done
  return 1
}

[ "$(uname -s)" = "Linux" ] || die "this script is for Linux; on macOS use packaging/acowork/build-macos.sh, on Windows packaging/acowork/package.ps1"
command -v cargo >/dev/null || die "install Rust first: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
command -v python3 >/dev/null || die "python3 is missing"
command -v git >/dev/null || die "git is missing"
command -v unzip >/dev/null || die "unzip is missing"
command -v curl >/dev/null || die "curl is missing"

case "$(uname -m)" in
  x86_64|amd64)  PLATFORM=linux-x86_64 ;;
  aarch64|arm64) PLATFORM=linux-aarch64 ;;
  *) die "unsupported Linux architecture: $(uname -m)" ;;
esac

APP="$(awk -F'"' '/^id *=/{print $2; exit}' "$ROOT/packaging/acowork/app.toml")"
[ -n "$APP" ] || die "no id in packaging/acowork/app.toml"
VERSION="$(awk '/^\[workspace.package\]/{f=1} f&&/^version/{gsub(/[",]/,"");print $3;exit}' "$ROOT/Cargo.toml")"
[ -n "$VERSION" ] || die "no [workspace.package].version in $ROOT/Cargo.toml"

# The ui/ half: taken, not built.
if [ -z "${UI_ARCHIVE:-}" ]; then
  mkdir -p "$CACHE"
  for p in windows-x86_64 macos-aarch64; do
    cached="$CACHE/$APP-ui-$VERSION-$p.app.zip"
    # A copy dropped here by hand beats the download (no GitHub reachable?).
    if [ -f "$cached" ] && unzip -tq "$cached" >/dev/null 2>&1; then
      echo "== reusing $cached for its ui/"
      UI_ARCHIVE="$cached"
      break
    fi
    url="https://github.com/acowork/$APP-app/releases/download/v$VERSION-acowork/$APP-$VERSION-$p.app.zip"
    echo "== fetching the $p package for its ui/"
    if curl -fL -s --connect-timeout 20 --retry 3 --retry-delay 2 -o "$cached" "$url" \
       && unzip -tq "$cached" >/dev/null 2>&1; then
      UI_ARCHIVE="$cached"
      break
    fi
    rm -f "$cached"
  done
fi
[ -n "${UI_ARCHIVE:-}" ] || die "no published package for v$VERSION-acowork to take ui/ from.
   Publish a Windows or macOS package first, or point UI_ARCHIVE at any $APP-$VERSION-*.app(.zip)."
[ -f "$UI_ARCHIVE" ] || die "UI_ARCHIVE=$UI_ARCHIVE is not a file"
echo "== ui/ from $UI_ARCHIVE"

# The .app container is written by acowork-pack-app, which ships in the ACowork
# repo. ACOWORK_PACK_APP=/path/to/binary skips the build; ACOWORK_REPO points at
# a checkout; with neither, the pinned commit in toolchain.env is fetched.
PACKER_BIN="${ACOWORK_PACK_APP:-}"
PACKER_COMMIT=""
if [ -z "$PACKER_BIN" ] || [ ! -x "$PACKER_BIN" ]; then
  PACKER_ROOT="${ACOWORK_REPO:-}"
  if [ -z "$PACKER_ROOT" ]; then
    for cand in "$ROOT/../ACowork" "$ROOT/../acowork" \
                "$HOME/projects/tranxon/ACowork" "$HOME/ACowork" \
                "$HOME/dev/ACowork" "$HOME/src/ACowork" "$CACHE/acowork"; do
      if [ -f "$cand/core/Cargo.toml" ]; then PACKER_ROOT="$cand"; break; fi
    done
  fi
  if [ -z "$PACKER_ROOT" ] || [ ! -f "$PACKER_ROOT/core/Cargo.toml" ]; then
    PACKER_ROOT="$CACHE/acowork"
    echo "== fetching ACowork @ ${PACKER_REF:0:8} for acowork-pack-app"
    rm -rf "$PACKER_ROOT"
    mkdir -p "$PACKER_ROOT"
    git -C "$PACKER_ROOT" init -q
    git -C "$PACKER_ROOT" remote add origin "$PACKER_REPO"
    retry 4 git -C "$PACKER_ROOT" fetch -q --depth 1 origin "$PACKER_REF" \
      || die "cannot fetch $PACKER_REF from $PACKER_REPO — check the proxy, then re-run"
    git -C "$PACKER_ROOT" checkout -q FETCH_HEAD
  fi
  PACKER_COMMIT="$(git -C "$PACKER_ROOT" rev-parse HEAD 2>/dev/null || echo '?')"
  echo "== building acowork-pack-app from $PACKER_ROOT @ ${PACKER_COMMIT:0:8}"
  cargo build --release --manifest-path "$PACKER_ROOT/core/Cargo.toml" \
    -p acowork-sign --bin acowork-pack-app
  # Ask cargo where the binary landed: the checkout may set its own target dir.
  PACKER_TARGET="$(cargo metadata --format-version 1 --no-deps \
    --manifest-path "$PACKER_ROOT/core/Cargo.toml" \
    | python3 -c "import json,sys; print(json.load(sys.stdin)['target_directory'])")"
  PACKER_BIN="$PACKER_TARGET/release/acowork-pack-app"
  [ -x "$PACKER_BIN" ] || die "acowork-pack-app was not produced at $PACKER_BIN"
fi

# The Linux package must carry the same app source as the published release, or
# the two platforms are different programs under one version number. Only source
# counts: build plumbing lands after the tag by design and is not in the package.
if git -C "$ROOT" rev-parse -q --verify "refs/tags/v$VERSION-acowork" >/dev/null; then
  drift="$(git -C "$ROOT" diff --name-only "v$VERSION-acowork..HEAD" -- . \
    ':(exclude).github' ':(exclude).gitattributes' ':(exclude)packaging/acowork' || true)"
  if [ -n "$drift" ]; then
    echo "warning: HEAD is not v$VERSION-acowork; this build differs from the published one:" >&2
    echo "$drift" | sed 's/^/   /' >&2
    [ "${ALLOW_DRIFT:-0}" = "1" ] || die "build the tag instead, or set ALLOW_DRIFT=1 to go on anyway"
  fi
fi

echo "== $APP $VERSION $PLATFORM"
WEB_ARCHIVE="$UI_ARCHIVE" PLATFORM="$PLATFORM" bash "$ROOT/packaging/acowork/package.sh"

STAGE="$ROOT/dist/acowork/$APP-$PLATFORM"
[ -d "$STAGE" ] || die "package.sh did not produce $STAGE"
OUT="$ROOT/dist/acowork/$APP-$VERSION-$PLATFORM.app"
"$PACKER_BIN" --app-dir "$STAGE" --output "$OUT"
cp "$OUT" "$OUT.zip"

# The release asset is the .app renamed to .app.zip: the installer hashes the
# downloaded bytes, so a second compression layer would break every checksum.
echo "== checksums (both lines must match)"
sha256sum "$OUT" "$OUT.zip"
ls -l "$OUT.zip"
echo "== sanity"
BINARY="$(awk -F'"' '/^binary *=/{print $2; exit}' "$STAGE/app.toml")"
[ -n "$BINARY" ] || die "no [process] binary in $STAGE/app.toml"
if command -v file >/dev/null; then file "$STAGE/bin/$BINARY"; else ls -l "$STAGE/bin/$BINARY"; fi
grep -E '^(platforms|entry)' "$STAGE/app.toml"

# What this artifact was built from, recorded next to it.
PROV="$OUT.provenance.txt"
{
  echo "app          $APP $VERSION @ $(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo '?')"
  echo "platform     $PLATFORM"
  echo "ui           from $UI_ARCHIVE $(sha256sum "$UI_ARCHIVE" | awk '{print $1}')"
  echo "packer       ${PACKER_COMMIT:-prebuilt} ($PACKER_BIN)"
  echo "zip          $(sha256sum "$OUT.zip" | awk '{print $1}')"
} > "$PROV"
echo "== provenance ($PROV)"
sed 's/^/   /' "$PROV"

if [ "${UPLOAD:-0}" = "1" ]; then
  command -v gh >/dev/null || die "gh is not installed, cannot upload"
  gh release upload "v$VERSION-acowork" "$OUT.zip" --repo "acowork/$APP-app"
else
  echo
  echo "upload with:"
  echo "  gh release upload \"v$VERSION-acowork\" \"$OUT.zip\" --repo acowork/$APP-app"
fi
