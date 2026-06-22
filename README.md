# tokentelemetry-caddy

Deploy [TokenTelemetry](https://tokentelemetry.com) as a local-only service and
expose it on a public HTTPS URL guarded by a bearer token, using
[Caddy](https://caddyserver.com) as the TLS-terminating reverse proxy.

The dashboard and API only ever listen on `127.0.0.1`. Caddy handles automatic
Let's Encrypt certificates and gates every request behind a single access token,
so the only thing reachable from the internet is an authenticated HTTPS
endpoint.

## What you get

```
                 ┌────────────────────── your server ──────────────────────┐
 Internet        │                                                          │
   │  https +     │   Caddy (:443)                                           │
   │  token  ────────►  TLS + token auth ──┬─► localhost:3000  Next.js UI    │
   ▼              │                         └─► localhost:8000  FastAPI API   │
                 │                              (tokentelemetry-api/*)        │
                 └──────────────────────────────────────────────────────────┘
```

- **`tokentelemetry-backend.service`** — FastAPI, bound to `127.0.0.1:8000`.
- **`tokentelemetry-frontend.service`** — Next.js (production `next start`), bound to `127.0.0.1:3000`.
- **Caddy** — serves your domain over HTTPS, proxies to the two local services, and rejects any request without a valid token.

Token auth is accepted three ways:

| Method | Example |
| --- | --- |
| `Authorization` header | `Authorization: Bearer <token>` |
| Query parameter | `https://your.domain/?token=<token>` |
| Cookie | `tt_token=<token>` (set automatically on the first `?token=` visit) |

Visiting `https://your.domain/?token=<token>` once sets a long-lived
`tt_token` cookie, so subsequent navigation needs no token in the URL.

## Requirements

- Ubuntu (or another Debian-based distro) with `systemd`.
- `sudo`/root access.
- A domain name with a DNS **A/AAAA record pointing at the server** — required
  before Caddy can obtain a certificate.
- Outbound internet access (to fetch packages, Node.js, Caddy, and TokenTelemetry).

The deploy script installs everything else it needs: `python3` + `pip` +
`venv`, `git`, Node.js LTS (from NodeSource, if a suitable one isn't present),
and Caddy (from its official apt repository).

## Usage

```bash
# Copy the scripts to the server, then:
chmod +x deploy-tokentelemetry-caddy.sh uninstall-tokentelemetry-caddy.sh

# Preview everything without changing the system:
sudo ./deploy-tokentelemetry-caddy.sh --dry-run

# Install (prompts for the public domain):
sudo ./deploy-tokentelemetry-caddy.sh
```

On success the script prints the access token and a one-click first-visit URL:

```
Public URL : https://your.domain
First visit: https://your.domain/?token=<generated-token>
```

### Updating

Upgrade the OS prerequisites, pull the latest TokenTelemetry source, refresh the
backend (pip) and frontend (npm) dependencies, rebuild the production frontend,
and restart the services. The domain, token, and Caddy config are reused
unchanged.

```bash
sudo ./deploy-tokentelemetry-caddy.sh --update --dry-run   # preview
sudo ./deploy-tokentelemetry-caddy.sh --update             # apply
```

### Uninstalling

Stop and remove the systemd services and the Caddy site block (the prerequisites
— Node.js, Caddy, python3 — are left in place, since other things may use them).

```bash
sudo ./uninstall-tokentelemetry-caddy.sh            # keep the install directory
sudo ./uninstall-tokentelemetry-caddy.sh --purge    # also delete ~/tokentelemetry
sudo ./uninstall-tokentelemetry-caddy.sh --dry-run  # preview
```

## Options & environment variables

Both scripts accept `--dry-run` (`-n`) and `--help` (`-h`). The deploy script
also accepts `--update` (`-u`); the uninstall script accepts `--purge`.

Behaviour can be tuned with environment variables (all optional):

| Variable | Default | Meaning |
| --- | --- | --- |
| `TT_DOMAIN` | *prompted* | Public domain to expose on. Skips the prompt. |
| `TT_TOKEN` | random 32-byte hex | Access token. Supply your own to use a fixed value. |
| `TT_FRONTEND_PORT` | `3000` | Local port for the Next.js frontend. |
| `TT_BACKEND_PORT` | `8000` | Local port for the FastAPI backend. |
| `TT_USER` | `$SUDO_USER` | OS user that owns the install and runs the services. |

Example, fully non-interactive:

```bash
sudo TT_DOMAIN=token.example.com TT_TOKEN="$(openssl rand -hex 32)" \
  ./deploy-tokentelemetry-caddy.sh
```

## How it works

1. **Prerequisites** — installs `python3`/`pip`/`venv`, `git`, Node.js LTS, and Caddy (each step is skipped if already satisfied).
2. **TokenTelemetry** — installs via the official one-line installer (`curl -fsSL https://tokentelemetry.com/install.sh | bash`), which clones the repo and bootstraps the Python venv and Node modules. The script waits for that bootstrap to finish, then stops the installer's dev servers — it runs its own production services instead.
3. **Production build** — builds the Next.js frontend with `NEXT_PUBLIC_API_BASE` baked in (pointing at the token-gated `/tokentelemetry-api` path) and serves it with `next start`, rather than the dev server (Turbopack dev mode is unreliable on headless servers).
4. **systemd** — registers and starts the backend and frontend as system services, both bound to localhost.
5. **Caddy** — appends a site block for your domain with automatic TLS and the three-way token gate, backing up any existing `Caddyfile` first.

## Managing the services

```bash
systemctl status tokentelemetry-frontend tokentelemetry-backend
journalctl -u tokentelemetry-frontend -f
systemctl restart tokentelemetry-frontend
systemctl reload caddy
```

## Security notes

- The frontend and backend bind to `127.0.0.1` only — they are never exposed
  directly. All public access goes through Caddy's token gate over HTTPS.
- The token is the only thing protecting the dashboard. Treat the
  `https://your.domain/?token=…` URL as a secret: it ends up in browser history
  and server logs. Rotate the token by editing the values in
  `/etc/caddy/Caddyfile` and running `systemctl reload caddy`.
- Static Next.js assets under `/_next/*` are served without auth (they are just
  JS/CSS bundles and contain no data).

## Troubleshooting

- **Caddy can't get a certificate** — verify the domain's DNS A/AAAA record
  points at the server and that ports 80 and 443 are open.
- **Installer times out** — check `~/.tt-install.log` in the target user's home
  directory.
- **Frontend shows a blank page / 500** — confirm it's running the production
  build (`next start`), not `next dev`. Re-run with `--update` to rebuild.
- **Preview anything first** — every script supports `--dry-run`.

## Files

| File | Purpose |
| --- | --- |
| `deploy-tokentelemetry-caddy.sh` | Install / update the full stack. |
| `uninstall-tokentelemetry-caddy.sh` | Tear it down. |

## License

MIT
