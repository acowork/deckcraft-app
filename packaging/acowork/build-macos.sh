#!/usr/bin/env bash
# Build this app's ACowork hosted package on macOS: toolchain → stage → pack → checksum.
#
#   bash packaging/acowork/build-macos.sh            # build and print the upload command
#   UPLOAD=1 bash packaging/acowork/build-macos.sh   # build and upload to v<version>-acowork
#
# Local first: whatever is already on this machine is used as it is, and the
# network is touched only for what is genuinely missing.
#   trunk      TRUNK=/path/to/trunk, or any trunk on PATH
#   fontTools  the system python3, if it can import it
#   fonts      CRAFT_FONTS_DIR, or a craft-fonts checkout next to this one
#   catalogs   CRAFT_I18N_DIR, or a craft-i18n checkout next to this one
#   packer     the ACowork checkout next to this one (ACOWORK_REPO to point away)
#   cargo      the registry cache, the git db, and the workspace's own target/
#              — the git dependencies are pre-seeded with a shallow fetch of the
#              one pinned commit instead of cargo's full-history clone.
# Only the version pins come from packaging/acowork/toolchain.env. Nothing large
# is vendored: the pins are commits, so the build stays reproducible.
#
# Versions live in packaging/acowork/toolchain.env; fetched things land in
# ~/.cache/acowork-build (ACOWORK_BUILD_CACHE to move it). Behind a proxy, curl
# and git pick up https_proxy on their own.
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

# A reset connection in the middle of a 20 MB download is normal on a long-haul
# link; one attempt is not a build step.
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

# fetch_cached <dir> <repo-url> <ref> <marker-file>
# Clones on first use and pins the checkout to <ref>. `fetch --depth 1 <sha>` asks
# for exactly that commit, so a big upstream repo costs one tree, not its history.
fetch_cached() {
  dir=$1; repo=$2; ref=$3; marker=$4
  if [ -f "$dir/$marker" ]; then return 0; fi
  if [ ! -d "$dir/.git" ]; then
    rm -rf "$dir"
    mkdir -p "$dir"
    git -C "$dir" init -q
    git -C "$dir" remote add origin "$repo"
  fi
  retry 4 git -C "$dir" fetch -q --depth 1 origin "$ref" || die "cannot fetch $ref from $repo"
  git -C "$dir" checkout -q FETCH_HEAD
  [ -f "$dir/$marker" ] || die "$repo at $ref has no $marker"
}

# cargo clones a git dependency's whole history and starts over when the link
# drops — craft-libs alone is 133k objects. The commit cargo needs is pinned in
# Cargo.lock, so when the local git db exists but lacks it, fetch that one commit
# shallowly instead of letting cargo re-clone everything.
seed_git_deps() {
  [ -f "$ROOT/Cargo.lock" ] || return 0
  db_root="${CARGO_HOME:-$HOME/.cargo}/git/db"
  while read -r url sha; do
    name="$(basename "$url")"
    name="${name%.git}"
    # No match is the normal "not cached yet" answer, not a failure: without the
    # `|| true` the pipefail + errexit pair would end the script right here, with
    # no message at all.
    db="$(ls -d "$db_root/$name"-* 2>/dev/null | head -1 || true)"
    if [ -z "$db" ]; then
      echo "   $name: not local yet — cargo clones it during this build (one time)"
      continue
    fi
    if git -C "$db" cat-file -e "$sha^{commit}" 2>/dev/null; then
      echo "   $name: $sha already local"
      continue
    fi
    echo "   $name: fetching just $sha"
    if retry 3 git -C "$db" fetch -q --no-tags --force --update-head-ok --depth 1 \
         "$url" "+$sha:refs/commit/$sha"; then
      echo "   $name: ok"
    elif retry 2 git -C "$db" fetch -q --no-tags --force --update-head-ok \
         "$url" "+$sha:refs/commit/$sha"; then
      echo "   $name: ok (fell back to a full fetch)"
    else
      die "cannot fetch $name at $sha from $url — check the proxy, then re-run"
    fi
  done < <(awk '/^source = "git\+/ {
                line = $0
                sub(/^source = "git\+/, "", line)
                sub(/"$/, "", line)
                n = split(line, p, "#")
                print p[1], p[n]
              }' "$ROOT/Cargo.lock" | sed 's/?[^ ]* / /' | sort -u)
}

[ "$(uname -s)" = "Darwin" ] || die "this script is for macOS; on Windows use packaging/acowork/package.ps1"
xcode-select -p >/dev/null 2>&1 || die "install the Xcode command line tools first: xcode-select --install"
command -v cargo >/dev/null || die "install Rust first: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
command -v rustup >/dev/null || die "rustup is missing; the wasm target needs it: curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
command -v python3 >/dev/null || die "python3 is missing"
command -v git >/dev/null || die "git is missing: xcode-select --install"
rustup target add wasm32-unknown-unknown >/dev/null

mkdir -p "$CACHE/bin"
case "$(uname -m)" in
  arm64|aarch64) PLATFORM=macos-aarch64; TRUNK_TRIPLE=aarch64-apple-darwin ;;
  x86_64)        PLATFORM=macos-x86_64;  TRUNK_TRIPLE=x86_64-apple-darwin ;;
  *) die "unsupported macOS architecture: $(uname -m)" ;;
esac

# trunk builds the web UI (WITH_WEB_UI=1). Prebuilt binary, not `cargo install`,
# so a first run is minutes rather than a Rust compile.
if [ -n "${TRUNK:-}" ]; then
  [ -x "$TRUNK" ] || die "TRUNK=$TRUNK is not executable"
  export PATH="$(cd "$(dirname "$TRUNK")" && pwd):$PATH"
  echo "== using $TRUNK"
fi
# An interrupted download leaves a truncated binary behind, which would otherwise
# look like a working cache on the next run.
if [ -x "$CACHE/bin/trunk" ] && ! "$CACHE/bin/trunk" --version >/dev/null 2>&1; then
  echo "== dropping a broken $CACHE/bin/trunk"
  rm -f "$CACHE/bin/trunk"
fi
if ! command -v trunk >/dev/null 2>&1; then
  TRUNK_URL="https://github.com/trunk-rs/trunk/releases/download/${TRUNK_VERSION}/trunk-${TRUNK_TRIPLE}.tar.gz"
  echo "== fetching trunk $TRUNK_VERSION"
  tmp="$CACHE/bin/trunk-${TRUNK_TRIPLE}.tar.gz"
  # -C - resumes a partial file instead of restarting it; gzip -t refuses a
  # truncated archive, so nothing half-downloaded ever reaches the cache.
  ok=0
  for attempt in 1 2 3 4 5; do
    if curl -fL -C - --connect-timeout 20 --retry 3 --retry-delay 2 --retry-all-errors \
        -o "$tmp" "$TRUNK_URL" && gzip -t "$tmp" 2>/dev/null; then
      ok=1
      break
    fi
    echo "   download attempt $attempt failed, retrying" >&2
    sleep 3
  done
  [ "$ok" = 1 ] || die "cannot download $TRUNK_URL (network). Install it yourself with
       cargo install trunk --locked --version ${TRUNK_VERSION#v}
   and re-run with TRUNK=\"\$HOME/.cargo/bin/trunk\""
  tar xz -C "$CACHE/bin" -f "$tmp" trunk
  rm -f "$tmp"
  "$CACHE/bin/trunk" --version
  export PATH="$CACHE/bin:$PATH"
fi

# subset-ui-font.py needs fontTools. Use the python3 already on the machine when
# it can import it; only fall back to a venv (the system python3 is externally
# managed on macOS, PEP 668, so pip install --user is not an option).
if ! python3 -c "import fontTools" >/dev/null 2>&1; then
  if [ ! -x "$CACHE/venv/bin/python" ]; then
    echo "== creating the font-subsetter venv"
    python3 -m venv "$CACHE/venv"
    retry 3 "$CACHE/venv/bin/pip" install --quiet --upgrade pip fonttools \
      || die "pip could not install fonttools (network); retry, or set https_proxy"
  fi
  export PATH="$CACHE/venv/bin:$PATH"
  python3 -c "import fontTools" >/dev/null || die "fontTools is missing from $CACHE/venv"
fi

# Fonts: a checkout you already have beats a download. CRAFT_FONTS_DIR wins, then
# the cache, then a craft-fonts directory beside this checkout.
if [ -z "${CRAFT_FONTS_DIR:-}" ]; then
  for cand in "$CACHE/craft-fonts" "$ROOT/../craft-fonts" "$HOME/craft-fonts" \
              "$HOME/projects/tranxon/craft-fonts" "$HOME/dev/craft-fonts" \
              "$HOME/src/craft-fonts"; do
    if [ -f "$cand/fonts/manifest.txt" ]; then CRAFT_FONTS_DIR="$cand"; break; fi
  done
fi
if [ -z "${CRAFT_FONTS_DIR:-}" ]; then
  echo "== craft-fonts is not here; fetching $FONTS_REF"
  fetch_cached "$CACHE/craft-fonts" "$FONTS_REPO" "$FONTS_REF" fonts/manifest.txt
  CRAFT_FONTS_DIR="$CACHE/craft-fonts"
fi
echo "== fonts from $CRAFT_FONTS_DIR"
[ -f "$CRAFT_FONTS_DIR/fonts/manifest.txt" ] || die "no fonts/manifest.txt in CRAFT_FONTS_DIR=$CRAFT_FONTS_DIR"
export CRAFT_FONTS_DIR

# pdfcraft and wordcraft embed their interface catalogs from craft-i18n, pinned by
# craft-i18n.rev in this repo (the apps without that file ignore all of this).
# A checkout already on the machine is preferred; if it sits on another commit but
# has the pinned one, a detached worktree gives us that commit without touching it.
if [ -f "$ROOT/craft-i18n.rev" ]; then
  I18N_REV="$(tr -d '[:space:]' < "$ROOT/craft-i18n.rev")"
  if [ -z "${CRAFT_I18N_DIR:-}" ]; then
    for cand in "$ROOT/../craft-i18n" "$HOME/craft-i18n" \
                "$HOME/projects/tranxon/craft-i18n" "$HOME/dev/craft-i18n" \
                "$HOME/src/craft-i18n" "$CACHE/craft-i18n"; do
      if [ -d "$cand" ]; then CRAFT_I18N_DIR="$cand"; break; fi
    done
  fi
  if [ -z "${CRAFT_I18N_DIR:-}" ]; then
    echo "== craft-i18n is not here; fetching ${I18N_REV:0:8}"
    fetch_cached "$CACHE/craft-i18n" "$I18N_REPO" "$I18N_REV" ATTRIBUTION.md
    CRAFT_I18N_DIR="$CACHE/craft-i18n"
  fi
  i18n_head="$(git -C "$CRAFT_I18N_DIR" rev-parse HEAD 2>/dev/null || true)"
  if [ "$i18n_head" != "$I18N_REV" ]; then
    if [ -n "$i18n_head" ] \
       && ! git -C "$CRAFT_I18N_DIR" cat-file -e "$I18N_REV^{commit}" 2>/dev/null; then
      echo "== $CRAFT_I18N_DIR has no $I18N_REV; fetching just that commit"
      retry 3 git -C "$CRAFT_I18N_DIR" fetch -q --no-tags --depth 1 origin "$I18N_REV" || true
    fi
    if git -C "$CRAFT_I18N_DIR" cat-file -e "$I18N_REV^{commit}" 2>/dev/null; then
      I18N_WT="$CACHE/craft-i18n-$I18N_REV"
      if [ ! -f "$I18N_WT/ATTRIBUTION.md" ]; then
        git -C "$CRAFT_I18N_DIR" worktree prune
        rm -rf "$I18N_WT"
        git -C "$CRAFT_I18N_DIR" worktree add -q --detach "$I18N_WT" "$I18N_REV"
      fi
      echo "== i18n at the pinned ${I18N_REV:0:8} (worktree of $CRAFT_I18N_DIR)"
      CRAFT_I18N_DIR="$I18N_WT"
    else
      echo "warning: craft-i18n is at ${i18n_head:0:8}, this app pins ${I18N_REV:0:8}" >&2
    fi
  fi
  echo "== i18n from $CRAFT_I18N_DIR"
  export CRAFT_I18N_DIR
fi

# The .app container is written by acowork-pack-app, which ships in the ACowork
# repo — the checkout you already have, built at whatever commit it is on. There
# is no version to keep in sync here: the commit actually used is printed and
# written next to the artifact, so the release stays traceable without pinning the
# script to someone else's history. PACKER_STRICT=1 builds the commit in
# toolchain.env instead (that is CI's job, not a local build's),
# ACOWORK_PACK_APP=/path/to/binary skips the build entirely.
PACKER_BIN="${ACOWORK_PACK_APP:-}"
if [ -z "$PACKER_BIN" ] || [ ! -x "$PACKER_BIN" ]; then
  PACKER_ROOT="${ACOWORK_REPO:-}"
  if [ -z "$PACKER_ROOT" ]; then
    # Sibling checkout first: ACowork/ sits next to <app>-app/ in the same
    # parent directory, so a normal layout needs no configuration at all.
    for cand in "$ROOT/../ACowork" "$ROOT/../acowork" \
                "$HOME/projects/tranxon/ACowork" "$HOME/ACowork" \
                "$HOME/dev/ACowork" "$HOME/src/ACowork"; do
      if [ -f "$cand/core/Cargo.toml" ]; then PACKER_ROOT="$cand"; break; fi
    done
  fi
  if [ -z "$PACKER_ROOT" ] || [ ! -f "$PACKER_ROOT/core/Cargo.toml" ]; then
    die "no ACowork checkout next to this one ($ROOT/../ACowork).
   Point ACOWORK_REPO at yours:
       ACOWORK_REPO=/path/to/ACowork bash packaging/acowork/build-macos.sh
   no checkout yet? git clone $PACKER_REPO ~/ACowork"
  fi
  PACKER_ROOT="$(cd "$PACKER_ROOT" && pwd)"

  if [ "${PACKER_STRICT:-0}" = "1" ]; then
    git -C "$PACKER_ROOT" cat-file -e "$PACKER_REF^{commit}" 2>/dev/null \
      || die "$PACKER_ROOT has no commit $PACKER_REF; fetch it, or drop PACKER_STRICT"
    # A detached worktree at the pinned commit: the release build's packer, without
    # touching the branch being worked on.
    PACKER_SRC="$CACHE/packer-$PACKER_REF"
    if [ ! -f "$PACKER_SRC/core/Cargo.toml" ]; then
      git -C "$PACKER_ROOT" worktree prune
      rm -rf "$PACKER_SRC"
      git -C "$PACKER_ROOT" worktree add -q --detach "$PACKER_SRC" "$PACKER_REF"
    fi
    export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$CACHE/packer-target}"
  else
    PACKER_SRC="$PACKER_ROOT"
  fi

  PACKER_COMMIT="$(git -C "$PACKER_SRC" rev-parse --short HEAD 2>/dev/null || echo '?')"
  echo "== packer from $PACKER_SRC @ $PACKER_COMMIT"
  echo "== building acowork-pack-app"
  cargo build --release --manifest-path "$PACKER_SRC/core/Cargo.toml" \
    -p acowork-sign --bin acowork-pack-app
  # Ask cargo where the binary landed: the checkout may set its own target dir.
  PACKER_TARGET="$(cargo metadata --format-version 1 --no-deps \
    --manifest-path "$PACKER_SRC/core/Cargo.toml" \
    | python3 -c "import json,sys; print(json.load(sys.stdin)['target_directory'])")"
  PACKER_BIN="$PACKER_TARGET/release/acowork-pack-app"
  [ -x "$PACKER_BIN" ] || die "acowork-pack-app was not produced at $PACKER_BIN"
fi

VERSION="$(awk '/^\[workspace.package\]/{f=1} f&&/^version/{gsub(/[",]/,"");print $3;exit}' "$ROOT/Cargo.toml")"
[ -n "$VERSION" ] || die "no [workspace.package].version in $ROOT/Cargo.toml"
# The app id comes from this app's own manifest, not from the checkout directory
# name, so a renamed clone cannot silently mislabel the package.
APP="$(awk -F'"' '/^id *=/{print $2; exit}' "$ROOT/packaging/acowork/app.toml")"
[ -n "$APP" ] || die "no id in packaging/acowork/app.toml"

# The macOS package must carry the same app source as the published release, or
# the two platforms are different programs under one version number. Only source
# counts: the build plumbing, the CI workflow and the line-ending policy all land
# after the tag by design and none of them is inside the package, so repairing a
# build script never reads as source drift.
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

# A CRLF script fails at its second line with "invalid option name", which reads
# like a bash problem rather than a line-ending one.
for script in "$ROOT/packaging/acowork/package.sh" "$ROOT/packaging/acowork/subset-ui-font.py"; do
  if [ -f "$script" ] && [ "$(tr -cd '\r' < "$script" | wc -c)" -gt 0 ]; then
    die "$script has CRLF line endings; bash and python3 need LF here.
   Fix: perl -pi -e 's/\r$//' \"$script\"   (or re-checkout: git rm --cached -q \"$script\" && git checkout -- \"$script\")"
  fi
done

echo "== git dependencies"
seed_git_deps

# trunk downloads the wasm-bindgen CLI from GitHub releases, the one host this
# build cannot count on. Build the exact version Cargo.lock asks for from
# crates.io instead, into its own directory so two apps on different versions do
# not overwrite each other's binary.
WB_VERSION="$(awk '/^name = "wasm-bindgen"$/ { f=1; next } f && /^version = "/ { gsub(/[",]/,""); print $3; exit }' "$ROOT/Cargo.lock")"
if [ -n "$WB_VERSION" ]; then
  if command -v wasm-bindgen >/dev/null 2>&1 \
     && wasm-bindgen --version 2>/dev/null | grep -q " $WB_VERSION\$"; then
    echo "== wasm-bindgen $WB_VERSION already on PATH"
  else
    WB_ROOT="$CACHE/wasm-bindgen-$WB_VERSION"
    if [ ! -x "$WB_ROOT/bin/wasm-bindgen" ]; then
      echo "== building wasm-bindgen-cli $WB_VERSION from crates.io"
      cargo install wasm-bindgen-cli --version "$WB_VERSION" --root "$WB_ROOT" --locked \
        || cargo install wasm-bindgen-cli --version "$WB_VERSION" --root "$WB_ROOT" \
        || die "cannot install wasm-bindgen-cli $WB_VERSION"
    fi
    export PATH="$WB_ROOT/bin:$PATH"
  fi
  wasm-bindgen --version
fi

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

# What this artifact was built from, recorded next to it. Nothing here has to be
# kept in sync by hand: the commits are read from the checkouts that were used, so
# the release can always be traced back — that is the alternative to pinning every
# dependency's version inside this script.
PROV="$OUT.provenance.txt"
{
  echo "app          $APP $VERSION @ $(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo '?')"
  echo "platform     $PLATFORM"
  echo "packer       ${PACKER_COMMIT:-prebuilt} ($PACKER_BIN)"
  echo "fonts        $(git -C "$CRAFT_FONTS_DIR" rev-parse HEAD 2>/dev/null || echo 'not a git checkout') ($CRAFT_FONTS_DIR)"
  if [ -n "${CRAFT_I18N_DIR:-}" ]; then
    echo "i18n         $(git -C "$CRAFT_I18N_DIR" rev-parse HEAD 2>/dev/null || echo 'not a git checkout') ($CRAFT_I18N_DIR)"
  fi
  echo "trunk        $TRUNK_VERSION"
  echo "wasm-bindgen ${WB_VERSION:-unknown}"
  echo "zip          $(shasum -a 256 "$OUT.zip" | awk '{print $1}')"
} > "$PROV"
echo "== provenance ($PROV)"
sed 's/^/   /' "$PROV"

if [ "${UPLOAD:-0}" = "1" ]; then
  command -v gh >/dev/null || die "gh is not installed (brew install gh), cannot upload"
  gh release upload "v$VERSION-acowork" "$OUT.zip" --repo "acowork/$APP-app"
else
  echo
  echo "upload with:"
  echo "  gh release upload \"v$VERSION-acowork\" \"$OUT.zip\" --repo acowork/$APP-app"
fi