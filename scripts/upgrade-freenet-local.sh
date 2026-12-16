#!/usr/bin/env bash
# Upgrade freenet + fdev locally and on the VPS (unstate.ca).
#
# Usage: upgrade-freenet-local.sh [VERSION] [HOST]
#   VERSION  release to install, or "latest" (default) to query the newest
#            stable GitHub release
#   HOST     SSH host for the VPS (default: unstate.ca)
#
# Downloads release tarballs only when the local install needs them, verifies
# them against SHA256SUMS.txt, and installs into ~/.local/bin (keeping
# <tool>.<oldversion>.bak). For the VPS it pipes only this repo's small VPS
# script over SSH; the VPS downloads the release tarballs directly from GitHub,
# so no release tarballs are uploaded from this machine.
# Skips installation when already at the target, or when the installed freenet
# is newer than the requested release (FORCE=1 to downgrade).
set -euo pipefail

REQUESTED="${1:-latest}"
HOST="${2:-unstate.ca}"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"
FORCE="${FORCE:-0}"

log() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

resolve_latest() {
  local url tag
  url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' \
    https://github.com/freenet/freenet-core/releases/latest 2>/dev/null || true)"
  tag="${url##*/}"
  tag="${tag#v}"
  [[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]] || return 1
  printf '%s\n' "$tag"
}

version_gt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]
}

if [ "$REQUESTED" = "latest" ]; then
  VERSION="$(resolve_latest)" || die "could not resolve the latest freenet release"
  log "latest freenet release: $VERSION"
else
  VERSION="$REQUESTED"
fi

BASE="https://github.com/freenet/freenet-core/releases/download/v$VERSION"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VPS_SCRIPT="$SCRIPT_DIR/upgrade-freenet-vps.sh"

[ -f "$VPS_SCRIPT" ] || die "missing $VPS_SCRIPT"

work=""
cleanup() {
  if [ -n "$work" ]; then rm -rf "$work"; fi
}
trap cleanup EXIT

mkdir -p "$BIN_DIR"
installed_ver="$("$BIN_DIR/freenet" --version 2>/dev/null | sed -n 's/.*version: \([^ ]*\).*/\1/p' || true)"
installed_ver="${installed_ver:-unknown}"

skip_local=0
if [ "$FORCE" != "1" ] && [ "$installed_ver" != "unknown" ] \
   && version_gt "$installed_ver" "$VERSION"; then
  log "local freenet $installed_ver is newer than $VERSION; skipping download/install (FORCE=1 to downgrade)"
  skip_local=1
elif [ "$FORCE" != "1" ] && [ "$installed_ver" = "$VERSION" ] && [ -x "$BIN_DIR/fdev" ]; then
  log "local freenet/fdev already at $VERSION; skipping download and install"
  skip_local=1
fi

if [ "$skip_local" -eq 0 ]; then
  work="$(mktemp -d "${TMPDIR:-/tmp}/freenet-upgrade.XXXXXX")"
  cd "$work"

  for f in freenet-x86_64-unknown-linux-musl.tar.gz \
           fdev-x86_64-unknown-linux-musl.tar.gz \
           SHA256SUMS.txt; do
    log "downloading $f"
    curl -fsSLO "$BASE/$f"
  done

  log "verifying SHA-256 against release manifest"
  grep -E '[[:space:]](freenet|fdev)-x86_64-unknown-linux-musl\.tar\.gz$' SHA256SUMS.txt \
    | sha256sum -c -

  mkdir extract
  tar xzf freenet-x86_64-unknown-linux-musl.tar.gz -C extract
  tar xzf fdev-x86_64-unknown-linux-musl.tar.gz -C extract
  chmod +x extract/freenet extract/fdev

  if ! ./extract/freenet --version 2>&1 | grep -q "version: $VERSION"; then
    die "downloaded freenet does not report version $VERSION"
  fi
  log "release check: $(./extract/freenet --version | head -n1) / $(./extract/fdev --version | head -n1)"

  old_ver="${installed_ver}"
  for tool in freenet fdev; do
    if [ -f "$BIN_DIR/$tool" ] && ! cmp -s "$BIN_DIR/$tool" "extract/$tool"; then
      backup="$BIN_DIR/$tool.$old_ver.bak"
      if [ -f "$backup" ]; then
        log "keeping existing backup $backup"
      else
        cp -p "$BIN_DIR/$tool" "$backup"
        log "backed up $tool -> $backup"
      fi
      install -m 755 "extract/$tool" "$BIN_DIR/$tool"
      log "installed local $tool"
    fi
  done
fi

log "local: $("$BIN_DIR/freenet" --version 2>&1 | head -n1) / $("$BIN_DIR/fdev" --version 2>&1 | head -n1)"

if pgrep -x freenet >/dev/null 2>&1; then
  log "note: a local freenet process is running; restart it manually to pick up the new binary"
fi

# --- VPS install: pipe only the script; the VPS downloads tarballs itself ---
log "running upgrade on $HOST via SSH (no tarball upload; VPS downloads from GitHub)"
ssh "$HOST" "FORCE='$FORCE' bash -s -- '$VERSION'" < "$VPS_SCRIPT"

# Best-effort check through any existing local SSH forwards.
for port in 7509 7511 7512 7513; do
  if out="$(curl -fsS --max-time 3 "http://127.0.0.1:$port/v1/version" 2>/dev/null)"; then
    if printf '%s' "$out" | grep -q "\"version\":\"$VERSION\""; then
      log "forwarded port $port -> $out"
    else
      log "warning: forwarded port $port reports $out (expected $VERSION)"
    fi
  fi
done

log "upgrade to freenet $VERSION complete on local and $HOST."
