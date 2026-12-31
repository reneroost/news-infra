# news-infra

What runs in front of and around [MostReadNews](https://mostreadnews.com) on its one host: the Caddy
configuration, the two Java services' systemd units, Postgres's settings and ImageMagick's policy. The
services themselves are in `news-scraper`, `news-backend` and `news-frontend`; each sidecar's unit is in its
own repository.

```
Browser ── mostreadnews.com /api/v1/en/* ──► Cloudflare Worker mostreadnews-com
Browser ── mostreadnews.ee  /api/v1/et/* ──► Cloudflare Worker mostreadnews-ee
                                        │  adds X-Backend-Secret
                                        ▼
                              backend.mostreadnews.com
                                        │  GET, /api/v1/* and the secret, else 403; then the cache
                                        ▼
                              news-backend on 127.0.0.1:8080

Operator ── basic auth ──► diagnostics / scraper / my-bookmarks ──► services on 127.0.0.1
```

Every hostname resolves to Cloudflare. The trust chain and its invariants are in `news-backend`'s
`docs/operations/security.md`; this repository enforces them.

| Here | On the host |
|---|---|
| `Caddyfile` | `/etc/caddy/Caddyfile` |
| `systemd/caddy.service.d/override.conf` | `/etc/systemd/system/caddy.service.d/` |
| `systemd/news-backend.service`, `systemd/news-scraper.service` | `/etc/systemd/system/` |
| `imagemagick/policy.xml` | `/etc/ImageMagick-7/` |
| `postgres/` | `/etc/news-postgres/` |
| `backup/` | `/usr/local/bin/`, `/usr/local/lib/discord-notify.sh` and `/etc/cron.d/` |
| `backend.env.example` | the shape of `/etc/caddy/backend.env` |
| `patches/`, `cache-check/` | the custom Caddy build, and the test it must pass |

**To change something, or to set up a new host, follow [RUNBOOK.md](RUNBOOK.md).** The reasons are in:

- [docs/edge.md](docs/edge.md): requests from other websites, the cache, the patches.
- [docs/units.md](docs/units.md): memory limits, the sandboxes, restarts.
- [docs/postgres.md](docs/postgres.md): the roles, the settings, updates.
- [docs/incidents.md](docs/incidents.md): what went wrong, and what came of it.

Secrets are on the host only: `/etc/caddy/backend.env`, the two password files beside it and
`/etc/spring-env-var/`.
