#!/usr/bin/env bash
#
# uninstall-tokentelemetry-caddy.sh
#
# Reverse what deploy-tokentelemetry-caddy.sh set up: stop and remove the
# systemd services, remove the Caddy site block for the given domain, and
# (optionally) delete the TokenTelemetry install directory.
#
# This does NOT uninstall the shared prerequisites (Node.js, Caddy itself,
# python3) — those may be used by other things on the box. Remove them by hand
# if you really want to.
#
# Usage:
#   sudo ./uninstall-tokentelemetry-caddy.sh                 # keep the install dir
#   sudo ./uninstall-tokentelemetry-caddy.sh --purge         # also delete the install dir
#   sudo ./uninstall-tokentelemetry-caddy.sh --dry-run       # show what would happen
#   ./uninstall-tokentelemetry-caddy.sh --help
#
# Optional environment overrides (same meaning as the deploy script):
#   TT_DOMAIN=<host>   Public domain whose Caddy block to remove (else prompted).
#   TT_USER=<user>     Owner whose ~/tokentelemetry to purge (default: $SUDO_USER).
#
set -euo pipefail

DRY_RUN=0
PURGE=0
usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    -n|--dry-run) DRY_RUN=1 ;;
    --purge)      PURGE=1 ;;
    -h|--help)    usage 0 ;;
    *) printf 'Unknown argument: %s\n' "$1" >&2; usage 1 ;;
  esac
  shift
done

log()  { printf '\033[1;34m→ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m! %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
dry()  { [ "$DRY_RUN" -eq 1 ]; }
would() { printf '\033[0;36m[dry-run] would: %s\033[0m\n' "$*"; }
run()  { if dry; then would "$*"; else "$@"; fi; }

dry && log "DRY-RUN mode: no changes will be made."
[ "$(id -u)" -eq 0 ] || dry || die "This script must be run as root (use sudo)."

TT_USER="${TT_USER:-${SUDO_USER:-$(id -un)}}"
USER_HOME="$(getent passwd "$TT_USER" | cut -d: -f6 2>/dev/null || echo "")"
INSTALL_DIR="${USER_HOME:+$USER_HOME/tokentelemetry}"

DOMAIN="${TT_DOMAIN:-}"
if [ -z "$DOMAIN" ]; then
  read -rp "Public domain whose Caddy block to remove (blank to skip Caddy edit): " DOMAIN </dev/tty || true
fi
DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"

# ---------------------------------------------------------------------------
# 1. Stop and remove the systemd services.
# ---------------------------------------------------------------------------
for svc in tokentelemetry-frontend tokentelemetry-backend; do
  unit="/etc/systemd/system/$svc.service"
  if [ -f "$unit" ]; then
    log "Removing $svc.service…"
    run systemctl disable --now "$svc.service"
    run rm -f "$unit"
  else
    log "$svc.service not present — skipping."
  fi
done
run systemctl daemon-reload

# ---------------------------------------------------------------------------
# 2. Remove the Caddy site block for the domain.
# ---------------------------------------------------------------------------
CADDYFILE="/etc/caddy/Caddyfile"
if [ -n "$DOMAIN" ] && [ -f "$CADDYFILE" ]; then
  if grep -qE "^[[:space:]]*$DOMAIN[[:space:]]*\{" "$CADDYFILE"; then
    log "Removing Caddy block for $DOMAIN…"
    if dry; then
      would "back up $CADDYFILE and delete the '$DOMAIN { … }' block, then reload caddy"
    else
      cp -a "$CADDYFILE" "$CADDYFILE.bak.$(date +%s)"
      # Delete the block from the domain line through its matching closing brace.
      # The deploy script writes a top-level block whose closing '}' is in
      # column 0, so we delete from "<domain> {" up to the next line that is
      # exactly "}".
      awk -v d="$DOMAIN" '
        $0 ~ "^[[:space:]]*"d"[[:space:]]*\\{" {skip=1; next}
        skip && /^\}[[:space:]]*$/ {skip=0; next}
        !skip {print}
      ' "$CADDYFILE" > "$CADDYFILE.tmp"
      mv "$CADDYFILE.tmp" "$CADDYFILE"
      caddy validate --config "$CADDYFILE" >/dev/null \
        || warn "Caddyfile failed validation after edit — review $CADDYFILE (a .bak was saved)."
      systemctl reload caddy 2>/dev/null || systemctl restart caddy || true
    fi
  else
    log "No Caddy block for $DOMAIN found — skipping."
  fi
else
  log "Skipping Caddy edit (no domain given or no Caddyfile)."
fi

# ---------------------------------------------------------------------------
# 3. Optionally delete the install directory.
# ---------------------------------------------------------------------------
if [ "$PURGE" -eq 1 ]; then
  if [ -n "$INSTALL_DIR" ] && [ -d "$INSTALL_DIR" ]; then
    log "Purging install directory $INSTALL_DIR…"
    run rm -rf "$INSTALL_DIR"
  else
    log "No install directory at ${INSTALL_DIR:-<unknown>} — nothing to purge."
  fi
else
  [ -n "$INSTALL_DIR" ] && [ -d "$INSTALL_DIR" ] \
    && log "Left install directory in place: $INSTALL_DIR (re-run with --purge to delete)."
fi

log "Uninstall $(dry && echo '(dry-run) ' || true)done."
