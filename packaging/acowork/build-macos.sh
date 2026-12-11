#!/usr/bin/env bash
# Build this app's ACowork hosted package on macOS: toolchain → stage → pack → checksum.
#
#   bash packaging/acowork/build-macos.sh            # build and print the upload command
#   UPLOAD=1 bash packaging/acowork/build-macos.sh   # build and upload to v<version>-acowork
#
# Every dependency is pinned in packaging/acowork/toolchain.env (committed) and
# fetched into one cache directory, default ~/.cache/acowork-build — override
# with ACOWORK_BUILD_CACHE. Nothing is installed system-wide, so a first run and
# a hundredth run behave the same.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CACHE="${ACOWORK_BUILD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/acowork-build}"

TOOLCHAIN="$ROOT/packaging/acowork/toolchain.env"
[ -f "$TOOLCHAIN" ] || { echo "error: missing $TOOLCHAIN" >&2; exit 1; }
set -a
. "$TOOLCHAIN"
set +a

die() { echo "error: $*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || die "this script is for macOS; on Windows use packaging/acowork/package.ps1"
xcode-select -p >/dev/null 2>&1 || die "install the Xcode command line tools first: xcode-select --install"
command -v cargo >/dev/null || die "install Rust first: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
command -v rustup >/dev/null || die "rustup is missing; the wasm target needs it: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
command -v python3 >/dev/null || die "python3 is missing"
rustup target add wasm32-unknown-unknown >/dev/null

mkdir -p "$CACHE/bin"
case "$(uname -m)" in
  arm64|aarch64) PLATFORM=macos-aarch64; TRUNK_TRIPLE=aarch64-apple-darwin ;;
  x86_64)        PLATFORM=macos-x86_64;  TRUNK_TRIPLE=x86_64-apple-darwin ;;
  *) die "unsupported macOS architecture: $(uname -m)" ;;
esac

# trunk builds the web UI (WITH_WEB_UI=1). Prebuilt binary, not `cargo install`,
# so a first run is minutes rather than a Rust compile.
if [ ! -x "$CACHE/bin/trunk" ]; then
  echo "== fetching trunk $TRUNK_VERSION"
  curl -sSfL "https://github.com/trunk-rs/trunk/releases/download/${TRUNK_VERSION}/trunk-${TRUNK_TRIPLE}.tar.gz" \
    | tar xz -C "$CACHE/bin" trunk
fi
export PATH="$CACHE/bin:$PATH"

# subset-ui-font.py needs fontTools, and the system python3 is externally managed
# (PEP 668) — hence a venv rather than pip install --user.
if [ ! -x "$CACHE/venv/bin/python" ]; then
  echo "== creating the font-subsetter venv"
  python3 -m venv "$CACHE/venv"
  "$CACHE/venv/bin/pip" install --quiet --upgrade pip fonttools
fi
export PATH="$CACHE/venv/bin:$PATH"
python3 -c "import fontTools" >/dev/null || die "fontTools is missing from $CACHE/venv"

if [ -z "${CRAFT_FONTS_DIR:-}" ]; then
  if [ ! -f "$CACHE/craft-fonts/fonts/manifest.txt" ]; then
    echo "== fetching craft-fonts $FONTS_REF"
    [ -d "$CACHE/craft-fonts/.git" ] || git clone -q "$FONTS_REPO" "$CACHE/craft-fonts"
    git -C "$CACHE/craft-fonts" fetch -q origin "$FONTS_REF"
    git -C "$CACHE/craft-fonts" checkout -q FETCH_HEAD
  fi
  CRAFT_FONTS_DIR="$CACHE/craft-fonts"
fi
[ -f "$CRAFT_FONTS_DIR/fonts/manifest.txt" ] || die "no fonts/manifest.txt in CRAFT_FONTS_DIR=$CRAFT_FONTS_DIR"
export CRAFT_FONTS_DIR

# The .app container is written by acowork-pack-app, which ships in the ACowork
# repo. Point ACOWORK_REPO at an existing checkout to reuse it instead.
PACKER_ROOT="${ACOWORK_REPO:-$CACHE/acowork}"
PACKER_BIN="$PACKER_ROOT/core/target/release/acowork-pack-app"
if [ ! -x "$PACKER_BIN" ]; then
  if [ ! -d "$PACKER_ROOT/.git" ]; then
    echo "== fetching the packer at $PACKER_REF"
    git clone -q "$PACKER_REPO" "$PACKER_ROOT"
  fi
  git -C "$PACKER_ROOT" fetch -q origin "$PACKER_REF"
  git -C "$PACKER_ROOT" checkout -q FETCH_HEAD
  echo "== building acowork-pack-app"
  cargo build --release --manifest-path "$PACKER_ROOT/core/Cargo.toml" \
    -p acowork-sign --bin acowork-pack-app
fi

VERSION="$(awk '/^\[workspace.package\]/{f=1} f&&/^version/{gsub(/[",]/,"");print $3;exit}' "$ROOT/Cargo.toml")"
[ -n "$VERSION" ] || die "no [workspace.package].version in $ROOT/Cargo.toml"
# The app id comes from this app's own manifest, not from the checkout directory
# name, so a renamed clone cannot silently mislabel the package.
APP="$(awk -F'"' '/^id *=/{print $2; exit}' "$ROOT/packaging/acowork/app.toml")"
[ -n "$APP" ] || die "no id in packaging/acowork/app.toml"

# The macOS package must carry the same app source as the published release, or
# the two platforms are different programs under one version number. The build
# driver itself is excluded: it lands after the tag and is not part of the package.
if git -C "$ROOT" rev-parse -q --verify "refs/tags/v$VERSION-acowork" >/dev/null; then
  drift="$(git -C "$ROOT" diff --name-only "v$VERSION-acowork..HEAD" -- . \
    ':(exclude).github' ':(exclude)packaging/acowork/build-macos.sh' \
    ':(exclude)packaging/acowork/toolchain.env' || true)"
  if [ -n "$drift" ]; then
    echo "warning: HEAD is not v$VERSION-acowork; this build differs from the published one:" >&2
    echo "$drift" | sed 's/^/   /' >&2
    [ "${ALLOW_DRIFT:-0}" = "1" ] || die "build the tag instead, or set ALLOW_DRIFT=1 to go on anyway"
  fi
fi

echo "== $APP $VERSION $PLATFORM"
WITH_WEB_UI=1 bash "$ROOT/packaging/acowork/package.sh"

STAGE="$ROOT/dist/acowork/$APP-$PLATFORM"
[ -d "$STAGE" ] || die "package.sh did not produce $STAGE"
OUT="$ROOT/dist/acowork/$APP-$VERSION-$PLATFORM.app"
"$PACKER_BIN" --app-dir "$STAGE" --output "$OUT"
cp "$OUT" "$OUT.zip"

# The release asset is the .app renamed to .app.zip: the installer hashes the
# downloaded bytes, so a second compression layer would break every checksum.
echo "== checksums (both lines must match)"
shasum -a 256 "$OUT" "$OUT.zip"
ls -l "$OUT.zip"
echo "== sanity"
BINARY="$(awk -F'"' '/^binary *=/{print $2; exit}' "$STAGE/app.toml")"
[ -n "$BINARY" ] || die "no [process] binary in $STAGE/app.toml"
file "$STAGE/bin/$BINARY"
grep -E '^(platforms|entry)' "$STAGE/app.toml"

if [ "${UPLOAD:-0}" = "1" ]; then
  command -v gh >/dev/null || die "gh is not installed (brew install gh), cannot upload"
  gh release upload "v$VERSION-acowork" "$OUT.zip" --repo "acowork/$APP-app"
else
  echo
  echo "upload with:"
  echo "  gh release upload \"v$VERSION-acowork\" \"$OUT.zip\" --repo acowork/$APP-app"
fi