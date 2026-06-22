#!/usr/bin/env bash
#
# deploy-tokentelemetry-caddy.sh
#
# Stand up TokenTelemetry as a local-only service and expose it on a public
# HTTPS URL guarded by a bearer token, using Caddy as the TLS-terminating
# reverse proxy. This mirrors the setup running on hermes-token.corti.com and
# is intended to be copied to and run on another Ubuntu server (e.g. one
# running OpenClaw).
#
# What it does:
#   1. Installs prerequisites (python3 + pip + venv, git, Node.js LTS, Caddy).
#   2. Installs TokenTelemetry via the official one-line installer.
#   3. Builds the Next.js frontend for production (next start, NOT next dev —
#      Turbopack dev mode is unreliable on headless servers).
#   4. Registers systemd services for the backend (FastAPI) and frontend
#      (Next.js), both bound to localhost only.
#   5. Configures Caddy to expose the dashboard at a public domain (prompted)
#      with automatic Let's Encrypt TLS and token auth (Authorization header,
#      ?token= query param, or tt_token cookie).
#
# Usage:
#   sudo ./deploy-tokentelemetry-caddy.sh            # perform the install
#   sudo ./deploy-tokentelemetry-caddy.sh --hermes   # also install the TokenTelemetry Hermes plugin
#   sudo ./deploy-tokentelemetry-caddy.sh --update   # update prereqs + TokenTelemetry, rebuild, restart
#   sudo ./deploy-tokentelemetry-caddy.sh --dry-run  # show what would happen, change nothing
#   sudo ./deploy-tokentelemetry-caddy.sh --env-file ./my.env   # load settings from a file
#   ./deploy-tokentelemetry-caddy.sh --help
#
# Settings can come from a .env file instead of inline variables. A file named
# .env next to this script is loaded automatically; --env-file <path> selects a
# different one. Values already present in the environment take precedence over
# the file (so `TT_TOKEN=… sudo … --env-file x` still wins). See .env.example.
#
# On a server that also runs the Hermes agent, the TokenTelemetry Hermes plugin
# (VasiHemanth/tokentelemetry-hermes-plugin) can be installed too. Pass --hermes
# (or TT_HERMES=1) to do it non-interactively; otherwise the installer asks.
#
# --update reuses the existing domain/token/Caddy config (nothing in Caddy is
# touched); it upgrades the OS prerequisites, pulls the latest TokenTelemetry
# source, refreshes the backend (pip) and frontend (npm) dependencies, rebuilds
# the production frontend, and restarts the services. Combine with --dry-run to
# preview.
#
# Optional environment overrides:
#   TT_TOKEN=<token>        Use a specific access token (default: random 32-byte hex).
#   TT_DOMAIN=<host>        Public domain, skips the prompt (e.g. openclaw-token.example.com).
#   TT_FRONTEND_PORT=3000   Local frontend port (default 3000).
#   TT_BACKEND_PORT=8000    Local backend port (default 8000).
#   TT_USER=<user>          OS user to own/run the service (default: $SUDO_USER or the invoker).
#   TT_HERMES=1             Install the TokenTelemetry Hermes plugin (same as --hermes), no prompt.
#
# Any of the above may instead be set in the .env file (see .env.example).
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
DRY_RUN=0
MODE=install   # install | update
HERMES=0       # 1 = also install the TokenTelemetry Hermes plugin (--hermes / TT_HERMES)
ENV_FILE=""    # path to a .env file to load (--env-file); auto-detects ./.env if empty
# Print the leading comment block (everything between the shebang and the first
# line of real code) as help, stripping the "# " prefix.
usage() { awk 'NR>1 && /^[^#]/{exit} NR>1{sub(/^# ?/,""); print}' "$0"; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    -u|--update)  MODE=update ;;
    --hermes)     HERMES=1 ;;
    --env-file)   ENV_FILE="${2:-}"; [ -n "$ENV_FILE" ] || { printf 'Error: --env-file requires a path\n' >&2; usage 1; }; shift ;;
    --env-file=*) ENV_FILE="${1#*=}" ;;
    -n|--dry-run) DRY_RUN=1 ;;
    -h|--help)    usage 0 ;;
    *) printf 'Unknown argument: %s\n' "$1" >&2; usage 1 ;;
  esac
  shift
done

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { printf '\033[1;34m→ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m! %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
dry()  { [ "$DRY_RUN" -eq 1 ]; }
would() { printf '\033[0;36m[dry-run] would: %s\033[0m\n' "$*"; }

# Execute a command, or just print it under --dry-run.
run() { if dry; then would "$*"; else "$@"; fi; }

# Run a command as the target user (login shell so PATH finds node/npm), or
# print it under --dry-run.
as_user() {
  if dry; then would "sudo -u $TT_USER bash -lc \"$*\""; else sudo -u "$TT_USER" -H bash -lc "$*"; fi
}

# Write stdin to a file, or report it under --dry-run (still consuming stdin so
# the surrounding heredoc is read cleanly).
emit() {
  if dry; then would "write $1"; cat >/dev/null; else cat > "$1"; fi
}

# Load KEY=VALUE pairs from a .env file into the environment. This only assigns
# simple variables (it never executes the file), and a value already present in
# the environment is left untouched — so inline/CLI vars win over the file.
# Supports `# comments`, blank lines, an optional `export ` prefix, and single-
# or double-quoted values. Malformed lines and non-identifier keys are skipped.
load_env_file() {
  local file="$1" line key val cur loaded=0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"        # strip leading whitespace
    case "$line" in ''|'#'*) continue ;; esac
    line="${line#export }"
    case "$line" in *=*) ;; *) continue ;; esac
    key="${line%%=*}"; val="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"           # trim trailing space on key
    case "$key" in [!A-Za-z_]*|*[!A-Za-z0-9_]*) continue ;; esac
    case "$val" in                                  # strip matching surrounding quotes
      \"*\") val="${val#\"}"; val="${val%\"}" ;;
      \'*\') val="${val#\'}"; val="${val%\'}" ;;
    esac
    eval "cur=\${$key+x}"                            # already set in env? (key is validated)
    [ -n "$cur" ] && continue
    export "$key=$val"; loaded=$((loaded + 1))
  done < "$file"
  log "Loaded $loaded setting(s) from $ENV_FILE (environment overrides the file)."
}

dry && log "DRY-RUN mode: no changes will be made."

# ---------------------------------------------------------------------------
# Load a .env file before resolving any TT_* defaults. --env-file <path> picks
# one explicitly; otherwise a .env next to this script is used if present. This
# only populates variables (no system change), so it runs in --dry-run too.
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" >/dev/null 2>&1 && pwd)"
if [ -z "$ENV_FILE" ] && [ -f "$SCRIPT_DIR/.env" ]; then
  ENV_FILE="$SCRIPT_DIR/.env"
fi
if [ -n "$ENV_FILE" ]; then
  [ -f "$ENV_FILE" ] || die "Env file not found: $ENV_FILE"
  load_env_file "$ENV_FILE"
fi

[ "$(id -u)" -eq 0 ] || dry || die "This script must be run as root (use sudo)."

# ---------------------------------------------------------------------------
# Resolve the target (non-root) user that will own the install and run the
# services. Running the Node/Python services as root is undesirable.
# ---------------------------------------------------------------------------
TT_USER="${TT_USER:-${SUDO_USER:-$(id -un)}}"
[ -n "$TT_USER" ] && [ "$TT_USER" != "root" ] || die "Could not determine a non-root user. Set TT_USER=<user> and re-run."
id "$TT_USER" >/dev/null 2>&1 || die "User '$TT_USER' does not exist."
USER_HOME="$(getent passwd "$TT_USER" | cut -d: -f6)"
[ -d "$USER_HOME" ] || die "Home directory for '$TT_USER' not found."

INSTALL_DIR="$USER_HOME/tokentelemetry"
FRONTEND_PORT="${TT_FRONTEND_PORT:-3000}"
BACKEND_PORT="${TT_BACKEND_PORT:-8000}"

export DEBIAN_FRONTEND=noninteractive

# ===========================================================================
# UPDATE MODE — upgrade prerequisites + TokenTelemetry, rebuild, restart.
# Reuses the existing domain/token/Caddy config; nothing in Caddy is touched.
# ===========================================================================
if [ "$MODE" = update ]; then
  [ -d "$INSTALL_DIR/frontend" ] && [ -d "$INSTALL_DIR/backend" ] \
    || dry || die "No existing install at $INSTALL_DIR — run without --update first."

  # Derive the baked-in API base from the existing frontend unit so the rebuild
  # produces an identical-config bundle. TT_DOMAIN overrides if supplied.
  FE_UNIT="/etc/systemd/system/tokentelemetry-frontend.service"
  if [ -n "${TT_DOMAIN:-}" ]; then
    DOMAIN="${TT_DOMAIN#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"
    API_BASE="https://$DOMAIN/tokentelemetry-api"
  elif [ -f "$FE_UNIT" ]; then
    API_BASE="$(sed -n 's/^Environment=NEXT_PUBLIC_API_BASE=//p' "$FE_UNIT" | head -n1)"
  fi
  [ -n "${API_BASE:-}" ] || die "Could not determine NEXT_PUBLIC_API_BASE from $FE_UNIT; set TT_DOMAIN=<host> and retry."
  log "Updating TokenTelemetry (API base: $API_BASE)…"

  # 1. Refresh OS prerequisites (upgrade only what's installed).
  log "Upgrading base packages, Node.js and Caddy…"
  run apt-get update -y
  run apt-get install -y --only-upgrade \
    ca-certificates curl gnupg git python3 python3-pip python3-venv nodejs caddy

  # 2. Pull the latest TokenTelemetry source.
  log "Pulling latest TokenTelemetry source…"
  as_user "cd '$INSTALL_DIR' && git pull --ff-only" \
    || warn "git pull failed (local changes or detached HEAD?) — continuing with current source."

  # 3. Update backend Python dependencies.
  log "Updating backend Python dependencies…"
  as_user "cd '$INSTALL_DIR/backend' && venv/bin/python3 -m pip install --upgrade pip && venv/bin/python3 -m pip install --upgrade -r requirements.txt"

  # 4. Update frontend Node dependencies.
  log "Updating frontend Node dependencies…"
  as_user "cd '$INSTALL_DIR/frontend' && npm install"

  # 5. Rebuild the production frontend with the same baked-in API base.
  log "Rebuilding frontend for production…"
  as_user "cd '$INSTALL_DIR/frontend' && NEXT_PUBLIC_API_BASE='$API_BASE' node node_modules/.bin/next build"

  # 6. Restart the services (units and Caddy config are left untouched).
  log "Restarting services…"
  run systemctl restart tokentelemetry-backend.service
  run systemctl restart tokentelemetry-frontend.service

  cat <<EOF

============================================================
  TokenTelemetry update $(dry && echo '(DRY-RUN — nothing changed)' || echo 'complete').
------------------------------------------------------------
  API base   : $API_BASE
  Updated    : OS prereqs, TokenTelemetry source, backend (pip) +
               frontend (npm) deps, production rebuild, services restarted.
  Caddy/token: unchanged.

  Verify:
      systemctl status tokentelemetry-frontend tokentelemetry-backend
      journalctl -u tokentelemetry-frontend -n 50
============================================================
EOF
  exit 0
fi

# ===========================================================================
# INSTALL MODE (default)
# ===========================================================================

# ---------------------------------------------------------------------------
# Prompt for the public domain to expose on (the only required interactive
# input, per spec). Strip any scheme/trailing slash the user might paste.
# ---------------------------------------------------------------------------
DOMAIN="${TT_DOMAIN:-}"
if [ -z "$DOMAIN" ]; then
  read -rp "Public domain to expose TokenTelemetry on (e.g. openclaw-token.example.com): " DOMAIN </dev/tty
fi
DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"
[ -n "$DOMAIN" ] || die "A public domain is required."
log "Will expose TokenTelemetry at: https://$DOMAIN"

# ---------------------------------------------------------------------------
# Access token. Generate a strong random one unless the operator supplied it.
# ---------------------------------------------------------------------------
TOKEN="${TT_TOKEN:-$(openssl rand -hex 32 2>/dev/null || head -c32 /dev/urandom | od -An -tx1 | tr -d ' \n')}"

# ---------------------------------------------------------------------------
# Decide whether to install the TokenTelemetry Hermes plugin. --hermes already
# set HERMES=1; otherwise honour TT_HERMES, else ask (for Hermes-agent servers).
# Resolved up front so all interactive prompts happen before the long install.
# ---------------------------------------------------------------------------
if [ "$HERMES" -eq 0 ]; then
  if [ -n "${TT_HERMES:-}" ]; then
    case "$TT_HERMES" in 1|[Yy]*|[Tt]rue) HERMES=1 ;; esac
  else
    read -rp "Is this system running the Hermes agent (install the TokenTelemetry Hermes plugin)? [y/N]: " ANS </dev/tty || ANS=""
    case "$ANS" in [Yy]*) HERMES=1 ;; esac
  fi
fi
[ "$HERMES" -eq 1 ] && log "Will install the TokenTelemetry Hermes plugin after TokenTelemetry is up."

# ---------------------------------------------------------------------------
# 1. Base prerequisites: python3 + pip + venv, git, curl, gnupg.
# ---------------------------------------------------------------------------
log "Installing base packages (python3, pip, venv, git, curl, gnupg)…"
run apt-get update -y
run apt-get install -y \
  ca-certificates curl gnupg git \
  python3 python3-pip python3-venv openssl debian-keyring debian-archive-keyring apt-transport-https

# ---------------------------------------------------------------------------
# 2. Node.js (>= 18 required by TokenTelemetry). Install LTS from NodeSource if
#    a suitable node isn't already present.
# ---------------------------------------------------------------------------
node_ok() { command -v node >/dev/null 2>&1 && [ "$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)" -ge 18 ]; }
if node_ok; then
  log "Node.js $(node -v) already present — skipping."
else
  log "Installing Node.js LTS (20.x) from NodeSource…"
  run bash -c 'curl -fsSL https://deb.nodesource.com/setup_20.x | bash -'
  run apt-get install -y nodejs
fi
NODE_BIN="$(command -v node || echo /usr/bin/node)"
log "Using node at $NODE_BIN ($(node -v 2>/dev/null || echo 'not yet installed'))"

# ---------------------------------------------------------------------------
# 3. Caddy — install from the official apt repository if not already present.
# ---------------------------------------------------------------------------
if command -v caddy >/dev/null 2>&1; then
  log "Caddy already installed ($(caddy version | head -n1)) — skipping."
else
  log "Installing Caddy from the official repository…"
  run bash -c "curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg"
  run bash -c "curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list"
  run apt-get update -y
  run apt-get install -y caddy
fi

# ---------------------------------------------------------------------------
# 4. Install TokenTelemetry via the official installer (clones the repo and
#    bootstraps the venv + backend deps + frontend node_modules through
#    bin/cli.js). cli.js installs deps and *then* starts the dev servers, so we
#    run it in its own session, wait for the dependency-install completion
#    markers it writes, then stop it — we don't want its dev servers, we run our
#    own production services below.
# ---------------------------------------------------------------------------
BACKEND_STAMP="$INSTALL_DIR/backend/venv/.requirements.sha"
FRONTEND_STAMP="$INSTALL_DIR/frontend/node_modules/.package-json.sha"

if [ -f "$BACKEND_STAMP" ] && [ -f "$FRONTEND_STAMP" ]; then
  log "TokenTelemetry already installed at $INSTALL_DIR — skipping installer."
elif dry; then
  would "run official installer: curl -fsSL https://tokentelemetry.com/install.sh | bash  (as $TT_USER, into $INSTALL_DIR)"
  would "wait for dependency install, then stop the installer's bootstrap dev servers"
else
  log "Installing TokenTelemetry via the official setup script…"
  # AGENT_HARNESS_NO_OPEN stops cli.js from trying to open a browser.
  # setsid puts it in its own process group so we can signal the whole tree.
  as_user "cd '$USER_HOME' && AGENT_HARNESS_NO_OPEN=1 TOKENTELEMETRY_DIR='$INSTALL_DIR' \
    setsid bash -c 'curl -fsSL https://tokentelemetry.com/install.sh | bash' \
    > '$USER_HOME/.tt-install.log' 2>&1 &" || true

  log "Waiting for dependency installation to complete (this can take a few minutes)…"
  deadline=$(( $(date +%s) + 900 ))   # 15 min budget for cold npm/pip installs
  until [ -f "$BACKEND_STAMP" ] && [ -f "$FRONTEND_STAMP" ]; do
    sleep 5
    if [ "$(date +%s)" -ge "$deadline" ]; then
      warn "Timed out waiting for the installer. Last log lines:"
      tail -n 30 "$USER_HOME/.tt-install.log" >&2 || true
      die "TokenTelemetry installation did not finish. Inspect $USER_HOME/.tt-install.log"
    fi
  done
  log "Dependencies installed. Stopping the installer's bootstrap dev servers…"
  # Kill any node/python processes the installer spawned under the install dir.
  pkill -INT -u "$TT_USER" -f "$INSTALL_DIR" 2>/dev/null || true
  sleep 3
  pkill -KILL -u "$TT_USER" -f "$INSTALL_DIR" 2>/dev/null || true
fi

if ! dry; then
  [ -d "$INSTALL_DIR/backend" ] && [ -d "$INSTALL_DIR/frontend" ] \
    || die "Expected install layout not found under $INSTALL_DIR."
fi

# ---------------------------------------------------------------------------
# 5. Belt-and-suspenders: ensure backend deps are present in the venv.
# ---------------------------------------------------------------------------
log "Verifying backend Python dependencies…"
as_user "cd '$INSTALL_DIR/backend' && venv/bin/python3 -m pip install --quiet -r requirements.txt"

# ---------------------------------------------------------------------------
# 6. Production build of the frontend. NEXT_PUBLIC_API_BASE is baked in at build
#    time and points at the token-gated API path on the public domain. We use
#    `next start` against this build rather than `next dev` (Turbopack dev mode
#    is unreliable headless).
# ---------------------------------------------------------------------------
API_BASE="https://$DOMAIN/tokentelemetry-api"
log "Building frontend for production (NEXT_PUBLIC_API_BASE=$API_BASE)…"
as_user "cd '$INSTALL_DIR/frontend' && NEXT_PUBLIC_API_BASE='$API_BASE' node node_modules/.bin/next build"

# ---------------------------------------------------------------------------
# 7. systemd services (system-level, run as the target user, localhost-bound).
# ---------------------------------------------------------------------------
log "Writing systemd service units…"

emit /etc/systemd/system/tokentelemetry-backend.service <<EOF
[Unit]
Description=TokenTelemetry Backend
After=network.target

[Service]
User=$TT_USER
WorkingDirectory=$INSTALL_DIR/backend
ExecStart=$INSTALL_DIR/backend/venv/bin/python3 main.py --port $BACKEND_PORT --host 127.0.0.1
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

emit /etc/systemd/system/tokentelemetry-frontend.service <<EOF
[Unit]
Description=TokenTelemetry Frontend
After=network.target tokentelemetry-backend.service

[Service]
User=$TT_USER
WorkingDirectory=$INSTALL_DIR/frontend
Environment=NEXT_PUBLIC_API_BASE=$API_BASE
ExecStart=$NODE_BIN node_modules/.bin/next start --port $FRONTEND_PORT
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

log "Enabling and starting services…"
run systemctl daemon-reload
run systemctl enable --now tokentelemetry-backend.service
run systemctl enable --now tokentelemetry-frontend.service

# ---------------------------------------------------------------------------
# 8. Caddy site block: TLS + token auth (header / ?token= / tt_token cookie),
#    backend mounted under /tokentelemetry-api/, Next.js assets unauthenticated,
#    everything else proxied to the frontend behind the token gate.
# ---------------------------------------------------------------------------
CADDYFILE="/etc/caddy/Caddyfile"
log "Configuring Caddy site for $DOMAIN…"

if [ -f "$CADDYFILE" ] && grep -qE "^[[:space:]]*$DOMAIN[[:space:]]*\{" "$CADDYFILE"; then
  warn "A block for $DOMAIN already exists in $CADDYFILE — leaving it untouched."
elif dry; then
  would "append a token-gated Caddy site block for $DOMAIN to $CADDYFILE (backup the existing file first)"
else
  [ -f "$CADDYFILE" ] && cp -a "$CADDYFILE" "$CADDYFILE.bak.$(date +%s)"
  mkdir -p "$(dirname "$CADDYFILE")"
  # Write the block with placeholders, then substitute. A literal heredoc keeps
  # Caddy's own braces/backticks intact; sed fills in the domain, token, ports.
  TMP_BLOCK="$(mktemp)"
  cat > "$TMP_BLOCK" <<'CADDY_EOF'

__DOMAIN__ {
	# Next.js static assets — no auth needed (just JS/CSS bundles)
	@assets path /_next/* /icon.svg*
	handle @assets {
		reverse_proxy localhost:__FRONTEND_PORT__
	}

	# Backend API — requires token auth (header, query param, or cookie)
	handle_path /tokentelemetry-api/* {
		@unauthorized not expression `{http.request.header.Authorization} == "Bearer __TOKEN__" || {http.request.uri.query.token} == "__TOKEN__" || {http.request.cookie.tt_token} == "__TOKEN__"`
		respond @unauthorized "Unauthorized" 401

		reverse_proxy localhost:__BACKEND_PORT__
	}

	# Frontend app (root) — requires token auth (header, query param, or cookie)
	handle {
		# When a valid token arrives via query param, set a long-lived cookie so
		# subsequent navigations (clicking links) authenticate automatically.
		@hasquerytoken expression `{http.request.uri.query.token} == "__TOKEN__"`
		header @hasquerytoken +Set-Cookie "tt_token=__TOKEN__; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=31536000"

		@unauthorized not expression `{http.request.header.Authorization} == "Bearer __TOKEN__" || {http.request.uri.query.token} == "__TOKEN__" || {http.request.cookie.tt_token} == "__TOKEN__"`
		respond @unauthorized "Unauthorized" 401

		reverse_proxy localhost:__FRONTEND_PORT__
	}
}
CADDY_EOF
  sed -i \
    -e "s/__DOMAIN__/$DOMAIN/g" \
    -e "s/__TOKEN__/$TOKEN/g" \
    -e "s/__FRONTEND_PORT__/$FRONTEND_PORT/g" \
    -e "s/__BACKEND_PORT__/$BACKEND_PORT/g" \
    "$TMP_BLOCK"
  cat "$TMP_BLOCK" >> "$CADDYFILE"
  rm -f "$TMP_BLOCK"
fi

log "Validating and reloading Caddy…"
if dry; then
  would "caddy validate --config $CADDYFILE && systemctl reload caddy"
else
  caddy validate --config "$CADDYFILE" >/dev/null || die "Caddy config failed validation. Check $CADDYFILE"
  systemctl reload caddy 2>/dev/null || systemctl restart caddy
fi

# ---------------------------------------------------------------------------
# 9. Optionally install the TokenTelemetry Hermes plugin (Hermes-agent servers).
#    Run as the target user via a login shell so the `hermes` binary (typically
#    in ~/.hermes/bin) is on PATH.
# ---------------------------------------------------------------------------
HERMES_PLUGIN="VasiHemanth/tokentelemetry-hermes-plugin"
if [ "$HERMES" -eq 1 ]; then
  if dry || as_user "command -v hermes >/dev/null 2>&1"; then
    log "Installing the TokenTelemetry Hermes plugin ($HERMES_PLUGIN)…"
    as_user "hermes plugins install $HERMES_PLUGIN" \
      || warn "Hermes plugin install failed — run 'hermes plugins install $HERMES_PLUGIN' manually."
  else
    warn "hermes not found on $TT_USER's PATH — skipping plugin install."
    warn "Install it later with: hermes plugins install $HERMES_PLUGIN"
  fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
cat <<EOF

============================================================
  TokenTelemetry deployment $(dry && echo '(DRY-RUN — nothing changed)' || echo 'complete').
------------------------------------------------------------
  Public URL : https://$DOMAIN
  First visit: https://$DOMAIN/?token=$TOKEN
               (sets the tt_token cookie; later visits need no token)

  Access token (also valid as Authorization: Bearer …):
      $TOKEN

  Local services (localhost only):
      frontend : 127.0.0.1:$FRONTEND_PORT  (tokentelemetry-frontend.service)
      backend  : 127.0.0.1:$BACKEND_PORT   (tokentelemetry-api → tokentelemetry-backend.service)

  Manage:
      systemctl status tokentelemetry-frontend tokentelemetry-backend
      journalctl -u tokentelemetry-frontend -f
      systemctl reload caddy

  NOTE: DNS for $DOMAIN must point an A/AAAA record at this server
        before Caddy can obtain a Let's Encrypt certificate.
============================================================
EOF

if [ "$HERMES" -eq 1 ]; then
  log "Hermes plugin: $HERMES_PLUGIN $(dry && echo '(dry-run — not installed)' || echo 'install attempted — see output above')."
fi

exit 0
