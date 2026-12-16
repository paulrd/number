#!/usr/bin/env bash
# Upgrade freenet + fdev on the VPS and restart the four node services.
#
# Usage: upgrade-freenet-vps.sh [VERSION] [STAGING_DIR]
#   VERSION      release to install, or "latest" (default) to query the newest
#                stable GitHub release
#   STAGING_DIR  optional directory containing the two linux-musl tarballs and
#                SHA256SUMS.txt; if omitted or files are missing, they are
#                downloaded directly from GitHub on this host.
#
# Skips download/install when the installed freenet already reports the target
# version, or when the installed freenet is newer than the requested release
# (set FORCE=1 to downgrade). Restarts only units still running an old binary.
#
# Restarts do not need interactive sudo: freenet.service is Restart=always
# (SIGTERM) and the three worker units are Restart=on-failure (SIGKILL), so
# systemd restarts each unit on the newly installed binary.
set -euo pipefail

REQUESTED="${1:-latest}"
STAGE="${2:-}"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"
UNITS="${UNITS:-freenet freenet-node2 freenet-node3 freenet-node4}"
PORTS="${PORTS:-7509 7511 7512 7513}"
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
mkdir -p "$BIN_DIR"

installed_ver="$("$BIN_DIR/freenet" --version 2>/dev/null | sed -n 's/.*version: \([^ ]*\).*/\1/p' || true)"
installed_ver="${installed_ver:-unknown}"

skip_bin=0
expect_version="$VERSION"
if [ "$FORCE" != "1" ] && [ "$installed_ver" != "unknown" ] \
   && version_gt "$installed_ver" "$VERSION"; then
  log "installed freenet $installed_ver is newer than $VERSION; skipping download/install (FORCE=1 to downgrade)"
  skip_bin=1
  expect_version="$installed_ver"
elif [ "$FORCE" != "1" ] && [ "$installed_ver" = "$VERSION" ] && [ -x "$BIN_DIR/fdev" ]; then
  log "freenet/fdev already at $VERSION; skipping download and install"
  skip_bin=1
fi

created_tmp=0
cleanup() {
  if [ "$created_tmp" -eq 1 ] && [ -n "${STAGE:-}" ]; then rm -rf "$STAGE"; fi
}
trap cleanup EXIT

if [ "$skip_bin" -eq 0 ]; then
  if [ -z "$STAGE" ]; then
    STAGE="$(mktemp -d "${TMPDIR:-/tmp}/freenet-upgrade.XXXXXX")"
    created_tmp=1
  fi
  cd "$STAGE"

  for f in freenet-x86_64-unknown-linux-musl.tar.gz \
           fdev-x86_64-unknown-linux-musl.tar.gz \
           SHA256SUMS.txt; do
    if [ ! -f "$f" ]; then
      log "downloading $f"
      curl -fsSLO "$BASE/$f"
    fi
  done

  log "verifying SHA-256 against release manifest"
  grep -E '[[:space:]](freenet|fdev)-x86_64-unknown-linux-musl\.tar\.gz$' SHA256SUMS.txt \
    | sha256sum -c -

  rm -rf extract
  mkdir extract
  tar xzf freenet-x86_64-unknown-linux-musl.tar.gz -C extract
  tar xzf fdev-x86_64-unknown-linux-musl.tar.gz -C extract
  chmod +x extract/freenet extract/fdev

  if ! ./extract/freenet --version 2>&1 | grep -q "version: $VERSION"; then
    die "downloaded freenet does not report version $VERSION"
  fi
  log "release check: $(./extract/freenet --version | head -n1) / $(./extract/fdev --version | head -n1)"

  old_ver="${installed_ver}"
  if [ -f "$BIN_DIR/freenet" ] && cmp -s "$BIN_DIR/freenet" extract/freenet \
     && [ -f "$BIN_DIR/fdev" ] && cmp -s "$BIN_DIR/fdev" extract/fdev; then
    log "freenet/fdev already installed at $VERSION; skipping binary install"
  else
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
        log "installed $tool"
      fi
    done
  fi
fi

log "installed: $("$BIN_DIR/freenet" --version 2>&1 | head -n1) / $("$BIN_DIR/fdev" --version 2>&1 | head -n1)"

# Decide which units are still running the old (unlinked) binary.
target_ino="$(stat -c %i "$BIN_DIR/freenet")"
to_restart=()
declare -A old_pids=()
for u in $UNITS; do
  pid="$(systemctl show -p MainPID --value "$u" 2>/dev/null || true)"
  if [ -z "$pid" ] || [ "$pid" = "0" ]; then
    to_restart+=("$u")
    old_pids["$u"]="0"
    continue
  fi
  exe_ino="$(stat -Lc %i "/proc/$pid/exe" 2>/dev/null || true)"
  if [ "$exe_ino" = "$target_ino" ]; then
    log "$u already running current binary (pid $pid)"
  else
    to_restart+=("$u")
    old_pids["$u"]="$pid"
    log "$u running old binary (pid $pid) -> will restart"
  fi
done

if [ "${#to_restart[@]}" -gt 0 ]; then
  for u in "${to_restart[@]}"; do
    pid="${old_pids[$u]}"
    [ "$pid" = "0" ] && continue
    # freenet.service is Restart=always -> SIGTERM; worker units are
    # Restart=on-failure -> SIGKILL (SIGTERM would be a clean exit).
    if [ "$u" = "freenet" ]; then
      kill -TERM "$pid"
    else
      kill -KILL "$pid"
    fi
  done

  deadline=$((SECONDS + 90))
  restarted=0
  while [ "$SECONDS" -lt "$deadline" ]; do
    all_ok=1
    for u in "${to_restart[@]}"; do
      pid="$(systemctl show -p MainPID --value "$u" 2>/dev/null || true)"
      active="$(systemctl is-active "$u" 2>/dev/null || true)"
      if [ -z "$pid" ] || [ "$pid" = "0" ] || [ "$pid" = "${old_pids[$u]}" ] \
         || [ "$active" != "active" ]; then
        all_ok=0
        break
      fi
      exe_ino="$(stat -Lc %i "/proc/$pid/exe" 2>/dev/null || true)"
      if [ "$exe_ino" != "$target_ino" ]; then
        all_ok=0
        break
      fi
    done
    if [ "$all_ok" -eq 1 ]; then
      restarted=1
      break
    fi
    sleep 1
  done
  [ "$restarted" -eq 1 ] || die "services did not come back on the new binary within 90s"
fi

log "service state:"
for u in $UNITS; do
  pid="$(systemctl show -p MainPID --value "$u" 2>/dev/null || true)"
  printf '  %-14s pid=%-8s active=%-8s exe=%s\n' \
    "$u" "$pid" "$(systemctl is-active "$u" 2>/dev/null || true)" \
    "$(readlink "/proc/$pid/exe" 2>/dev/null || echo missing)"
done

# Verify each node's API reports the expected version.
for port in $PORTS; do
  ok=0
  out=""
  for _ in $(seq 1 60); do
    out="$(curl -fsS --max-time 3 "http://127.0.0.1:$port/v1/version" 2>/dev/null || true)"
    if printf '%s' "$out" | grep -q "\"version\":\"$expect_version\""; then
      ok=1
      break
    fi
    sleep 1
  done
  if [ "$ok" -ne 1 ]; then
    die "node on port $port did not report version $expect_version (last response: ${out:-none})"
  fi
  log "port $port -> $out"
done

log "VPS upgrade to freenet $expect_version complete."
