# news-infra

Production reverse-proxy configuration for [MostReadNews](https://mostreadnews.com) —
a news aggregator tracking article popularity over time via scraped homepage
positions. This repo is the Caddy layer, which fronts three independent
services (`news-scraper`, `news-backend`, `news-frontend`) that live in their
own repositories, plus the two Java services' systemd units and the ImageMagick
policy.

## What's in here

- **`Caddyfile`** — the production reverse-proxy config, live on the VPS at
  `/etc/caddy/Caddyfile`.
- **`backend.env.example`** — the shape of the real `backend.env` (git-ignored,
  lives only on the host). Copy it to `backend.env` and fill in a real value.
- **`systemd/caddy.service.d/override.conf`** — the unit drop-in, live at
  `/etc/systemd/system/caddy.service.d/`. See [Crash resilience](#crash-resilience).
- **`systemd/news-scraper.service`** — the scraper's unit, live at
  `/etc/systemd/system/`. See [The scraper's unit](#the-scrapers-unit) and
  [The scraper's sandbox](#the-scrapers-sandbox).
- **`systemd/news-backend.service`** — the backend's unit, live beside it. Install
  it as the scraper's, but not at XX:13–XX:18, when its own jobs run; its health is
  at `127.0.0.1:8080/diagnostics/health`. See [The scraper's unit](#the-scrapers-unit)
  for its memory and [The backend's sandbox](#the-backends-sandbox).
- **`imagemagick/policy.xml`** — the formats ImageMagick may open, live at
  `/etc/ImageMagick-7/`. See [The scraper's sandbox](#the-scrapers-sandbox).
- **`patches/`** — source patches the custom build applies. See
  [The patches](#the-patches).
- **`cache-check/`** — checks a build's cache behaviour before it ships; see
  [The patches](#the-patches).

## What this repo does *not* contain

- **No secrets.** `BACKEND_SECRET` and both `basic_auth` password files are
  git-ignored and exist only on the production host. See `.gitignore`.
- **No application code.** This is routing, auth-at-the-edge, and caching
  config — not the services themselves.
- **Not the sidecars' units.** Each is in its sidecar's repository, under
  `systemd/`.

## Architecture this file implements

```
Browser ── mostreadnews.com /api/v1/en/* ──► Cloudflare Worker (Pages project news-frontend)
Browser ── mostreadnews.ee  /api/v1/et/* ──► Cloudflare Worker (Pages project mostreadnews-ee)
                                        │  one frontend repo, built once per site; each
                                        │  forwards its own site's prefix and attaches
                                        │  X-Backend-Secret, its own copy of the one value
                                        ▼
                              backend.mostreadnews.com
                                        │  GET + /api/v1/* + secret, else 403 (fail-closed,
                                        │    including when the secret is unset)
                                        │  in-request cache: Souin (RFC 7234), bounded Otter
                                        │    store, opt-in per-handler via Cache-Control
                                        ▼
                              news-backend on 127.0.0.1:8080 (loopback-bound)

Operator ── basic_auth ──► diagnostics / scraper / my-bookmarks
                                        │  the first two refuse requests sent by another website
                                        ▼
                              respective services on 127.0.0.1, credential stripped
```

Every hostname resolves to Cloudflare, so Caddy only ever sees Cloudflare as the
client. `robots.txt` is answered on every site without auth.

Full trust-chain detail, invariants, and the reasoning behind the perimeter-only
auth model live in `news-backend`'s `docs/operations/security.md` — this repo is
the enforcement layer that document describes; that document is the design record.

## The cache layer

`backend.mostreadnews.com` runs a custom Caddy build
([`caddyserver/cache-handler`](https://github.com/caddyserver/cache-handler)
+ the [Otter](https://github.com/darkweak/storages/tree/main/otter) storage module)
rather than the stock package binary. Caching is fail-closed: nothing is cached
unless the upstream Spring Boot handler explicitly sets `Cache-Control`. See
`news-backend`'s docs for which endpoints opt in.

**The storage must be bounded, which is what the Otter module is for.** The cache
key is the method, host, path and *raw query string*
(`GET-https-backend.mostreadnews.com-/api/v1/en/tags/top?range=this-week`), and the
frontend Worker forwards any query string it receives. Without a storage module,
cache-handler falls back to Souin's plain in-process map, which never evicts: an
expired entry stops being served but stays in memory until Caddy restarts. So
every distinct URL ever cached (each hourly time-window URL, and any `?x=1` a
caller appends) was held for the life of the process, on a host with no swap.
Otter caps the store at `size` entries (two per cached response) and evicts
expired and least-used entries first.

**That cap bounds the cache and nothing beside it, so surrogate keys are off.**
Souin also indexes every stored response by surrogate-key tag, for its purge API.
The backend sends no `Surrogate-Key` header, so every response lands in one
global tag plus one per path, and with a storage that has no native sets (Otter
has none) each tag is a single comma-joined string: every store reads it, scans
it, appends one key and writes it back, under one global mutex. Evicting the
entry does not remove its key, and every append renews the tag's TTL, so the
string grows with every distinct URL ever cached. Measured locally on
2026-09-30 with the production binary caching unique URLs: 18,834 goroutines
queued on that mutex and 1.3 GB within seconds, still growing after the load
stopped, against ~200 MB and ~85 goroutines with `disable_surrogate_key`.
Nothing here purges by tag, so the index had no consumer. Re-enable it only
together with a storage that implements `core.SetStorer`.

**Souin has its own upstream timeout, 10 s by default** (`timeout.backend`, not
set here). A request past it gets Souin's `504` with the body
`Internal server error`, whatever the backend would have answered. A cold
category feed took 7.4 s on 2026-09-30, so that ceiling is closer than it looks;
raise it in the `cache` block before a slow endpoint meets it, not after.

Cache TTLs are **boundary-aligned**: the backend sets each cacheable response's
`max-age` to expire at the hourly data-refresh boundary (~:15, once the scraper
and scoring jobs have settled), not a rolling hour from when it was cached. A
side effect is that every key expires at the *same instant*. What keeps that
from becoming a herd on Postgres is Souin's request coalescing (on by default,
never `disable_coalescing` here): concurrent misses on one key share a single
backend request, so each key costs one origin request per hour, spread over the
minutes after :15 as readers arrive. On 2026-12-21 two refills cost the backend
no pool timeout, no queued connection request and a longest pool wait of 57 ms.

**Stale on error.** The backend sends `stale-if-error=3600` on every cacheable
response (`app.cache.stale-if-error`). Once a key has expired, Souin then serves
the stored body while the backend answers 500/502/503/504 or cannot be reached
(a restart), and keeps trying the backend on every request: the first success
replaces the copy. A 404 is not an error and replaces it at once. The global
`stale 1h` is what keeps an expired body to serve, so it bounds the directive:
`app.cache.stale-if-error` is at most an hour.

This works only in the patched build. Stock Souin v1.7.9 with stock Otter never
serves stale: Otter evicts the body at `max-age` (patch 4). With that fixed and
Souin not, the first revalidation of every expired key after :15 is corrupt:
both bodies concatenated (patch 2). **Never ship the Otter patch without Souin
patch 2.** The stock build with the backend's directive is safe, only inert.

Not used: `stale-while-revalidate`. Souin honours it only for a request carrying
`max-stale`, which the Worker does not send, and Cloudflare and browsers would
then serve last hour's data past the :15 boundary every copy is meant to expire
at.

Considered and not enabled: Souin's `key { sort_query }` (v1.7.9+). It would fold
parameter-order variants into one key, but it sorts the *values* of a repeated
parameter too, which is only correct while every multi-valued API parameter is a
set. That holds today (`sourceId`, `id`); a bounded store makes the
remaining benefit too small to take on that constraint.

**Operational note: a `dnf update` takes every domain down.** The custom binary
overwrites the one the `caddy` RPM owns, so a routine `dnf update` reinstalls the
stock binary, and a stock Caddy **rejects this Caddyfile outright**
(`unrecognized global option: cache`, verified 2026-09-25). On the next restart
Caddy does not come up, and all four domains go down with it. This is not a
fail-safe loss of caching. Keep the package out of updates:

```bash
echo 'exclude=caddy' | sudo tee -a /etc/dnf/dnf.conf
```

and bump Caddy only by rebuilding, as below.

## Crash resilience

On 2026-09-30 at 01:41 UTC Caddy exited with a Go runtime
`fatal error: concurrent map iteration and map write` and stayed down for almost
three hours: the unit had `Restart=no`, and a fatal error, unlike a panic, cannot
be recovered inside the process. The cause was a Souin bug, now patched in the
build (see [The patches](#the-patches)). The unit no longer depends on
that being the last one.

`systemd/caddy.service.d/override.conf` is the drop-in, live at
`/etc/systemd/system/caddy.service.d/override.conf`:

- **`Restart=on-failure` with no start limit.** The default limit (5 starts per
  interval) turns a crash that can be triggered from outside into a unit that
  stays stopped once it is triggered five times. A binary or Caddyfile that
  cannot start (the `dnf update` case above) now retries every 15 seconds
  instead, which costs nothing. The delay backs off 2 s → 4 s → 8 s → 15 s and
  stays at 15 s until the next manual start resets the count.
- **`GOTRACEBACK=all`.** A concurrent-map fatal error prints only the goroutine
  that detected it. `all` prints every goroutine, including the one that caused
  it, which is what an upstream report needs.

Install or update it:

```bash
scp systemd/caddy.service.d/override.conf hetzner-news:caddy-override.conf
ssh -t hetzner-news 'sudo install -m 0644 ~/caddy-override.conf /etc/systemd/system/caddy.service.d/override.conf && sudo systemctl daemon-reload && rm ~/caddy-override.conf'
```

`daemon-reload` applies the restart policy to the running process; the
environment variable only reaches the next start.

**An automatic restart hides the outage, not the crash.** Each one leaves the
full trace in the journal, and systemd counts them:

```bash
systemctl show caddy -p NRestarts               # since the last manual start
journalctl -u caddy | grep -E 'fatal error|panic:|Scheduled restart job'
```

The journal is persistent since 2026-09-30 (`/var/log/journal`). Before that it
lived in `/run`, capped at about 70 MB: roughly five days of history, lost on
every reboot, which is why nothing earlier than 2026-09-25 survives.

## The scraper's unit

`systemd/news-scraper.service` is tracked for its JVM memory settings: the host
has 3.5 GB of RAM and no swap, and on 2026-09-24 the kernel's OOM killer took
the scraper down. `news-backend.service` has the same flags, with `-Xmx384m`: it
holds about 30 MB of live data, and its heap stayed under 130 MB in a local load
test on 2026-12-29 (200 connections, with the jobs running).

- **`-Xmx512m`.** The default is a quarter of RAM, 890 MB. On 2026-12-23, after
  13 hours of hourly runs, the heap held 57 MB of live data and had grown to
  254 MB. The rest of the process takes about 360 MB on top of the heap, so the
  cap puts it near 870 MB at worst instead of 1.25 GB. ImageMagick runs as a
  child process, outside the cap.
- **`-XX:+ExitOnOutOfMemoryError`.** Without it a full heap kills one thread and
  leaves the service half working. The process exits, and `Restart=always`
  starts it again. The journal then reads `Terminating due to
  java.lang.OutOfMemoryError`.
- **`-XX:+UseCompactObjectHeaders`.** About 9% less live heap after a local
  boot (54 to 49 MB), at no startup cost.

**No AOT cache.** Measured locally on 2026-12-23, it cut startup from about 12 s
to 7.4 s. It works only with the exact jar and JVM it was recorded with, so every
deploy would need an unpacked jar, a 185 MB cache file and an extra boot against
production to record it. The server boots in about 20 s, well inside the
deploy's 60 s health gate.

Install or update it, and restart at XX:15–XX:56 (the hourly run starts at :01).
Do not leave the restart to the scraper's next deploy: a unit that cannot start
fails the health gate, which puts back the previous jar, not the previous unit.

```bash
scp systemd/news-scraper.service hetzner-news:news-scraper.service
ssh -t hetzner-news 'sudo install -m 0644 ~/news-scraper.service /etc/systemd/system/news-scraper.service && sudo systemctl daemon-reload && sudo systemctl restart news-scraper && rm ~/news-scraper.service'
ssh hetzner-news 'sleep 30; curl -s -o /dev/null -w "%{http_code}\n" http://127.0.0.1:8081/actuator/health'   # 200
```

To go back, install the previous version (`git log -- systemd/news-scraper.service`).

## The scraper's sandbox

The scraper decodes images from about 50 publishers with ImageMagick, as `renx`.
`renx` also runs the backend and the sidecars and has SSH keys that can push to
GitHub. A bug in a decoder must not reach any of that, so there are two layers.

**The unit** limits what the process can reach:

| Setting | What it stops |
|---|---|
| `ProtectHome=yes` | Reading SSH keys, the rest of `/home` and `/run/user` |
| `PrivateUsers=yes` | Reading the same files, and the backend's secrets, through `/proc/<pid>` of another `renx` process. Without it `ProtectHome` is easy to get around |
| `ProtectSystem=strict` | Writing anywhere else, such as replacing `news-backend.jar`, which `renx` owns |
| `NoNewPrivileges=yes` | `sudo` |
| `PrivateTmp=yes` | Reading or planting files in the shared `/tmp` |

Writable are only `StateDirectory`, `LogsDirectory` (systemd creates both, so
neither can be missing) and the private `/tmp`, which is emptied when the service
stops. `-XX:ErrorFile` therefore puts the JVM's crash report in the log
directory; each crash replaces the last one.

- **Not `PrivatePIDs=yes`.** It closes the same hole, but systemd 257 then does
  not wait for the JVM after `SIGTERM` and kills it at once, on every deploy.
- **`jcmd` needs `sudo`.** `renx` can no longer attach to the scraper.
- **Not covered:** the scraper's own credentials (its limited database role, the
  image bucket, the proxy, the LLM), which a decoder bug could still read from the
  parent process; the services on loopback; and signals to other `renx` processes.

**`light-python-fetcher.service` has the same five lines**, because it unpacks
those publishers' pages, also as `renx`. It writes nothing, so only its private
`/tmp` is writable. Checked on 2026-12-27 in the same kind of container: with
the old unit the owner's password and the backend's secrets could be read and its
jar replaced, with these lines not, and pages still came through. The check of
the live service below works for it too, with its name in place of
`news-scraper`. The two browser sidecars, which are off, do not have the lines.

**`imagemagick/policy.xml`** limits what ImageMagick will open: the formats
`ImageSignature` in news-scraper accepts, and AVIF as the only output. No SVG, PDF,
scripts, URLs or external programs. A new format goes in both files. It applies to
every `magick` command on the host, by hand too. The RPM marks the file as
configuration, so an update leaves it alone.

```bash
scp imagemagick/policy.xml hetzner-news:policy.xml
ssh -t hetzner-news 'sudo install -m 0644 ~/policy.xml /etc/ImageMagick-7/policy.xml && rm ~/policy.xml'
ssh hetzner-news 'magick -size 9x9 xc:red avif:- | wc -c; magick -size 9x9 xc:red png:- | wc -c'   # some bytes, then an error and 0
```

Checked on 2026-12-26 in an AlmaLinux 10 container (systemd 257, ImageMagick
7.1.2-39) with the real jar: each line of the table was open before and closed
after, and the scraper still booted, stored an image and stopped cleanly. To check
the live service, both lines must answer with an error:

```bash
ssh -t hetzner-news "sudo sh -c 'p=\$(systemctl show -p MainPID --value news-scraper); b=\$(systemctl show -p MainPID --value news-backend)
for f in /home/renx/.ssh/config /proc/\$b/root/etc/passwd; do nsenter -t \$p -a -S \$(id -u renx) -G \$(id -g renx) head -c 0 \$f; done'"
```

**Neither layer replaces updates.** From July to December 2026 the host stayed on
ImageMagick 7.1.2-28 while 157 advisories were fixed upstream. Nothing updates
packages by itself here:

```bash
ssh -t hetzner-news 'sudo dnf upgrade ImageMagick\* libheif\* libwebp\* libpng\* libjpeg-turbo\* libaom\* libdav1d\*'
```

## The backend's sandbox

The backend parses public requests, also as `renx`. Its unit has the scraper's
lines except one, and may write only to `/srv/mostreadnews/backend/logs`, for the
JVM's crash report, and to a private `/tmp`. Its log is in the journal alone:
`journalctl -u news-backend`.

**Not `PrivateUsers=yes`.** Every deploy reads the database settings from the
running backend's `/proc/<pid>/environ` as `renx` (news-backend's
`load_live_database_env`), and a private user namespace refuses that: the schema
check and the smoke test would fail. So this is a second layer only. A process
in the sandbox can still reach `/home` through `/proc/<pid>/root` of a `renx`
process that has no sandbox.

What must never be readable is therefore not `renx`'s at all: the database
owner's password belongs to `dbbackup`, the user that runs the nightly backup
and nothing else (news-backend's `docs/operations/database-privileges.md`).

## Requests from other websites

Basic auth does not stop another website from using the operator's browser. Once
the password is cached, the browser attaches it to a form, script or image
request from any page, for `POST` as well as `GET`, and the scraper and the
backend's diagnostics start jobs and delete files on such requests. So both sites
import `refuse_cross_site`, which answers `403` to `Sec-Fetch-Site: cross-site`
on every path and method. Checked on 2026-12-26 with this Caddyfile on the
production binary, in Chrome 159 and Firefox 159.

- **Still works:** curl (no such header), typed addresses and bookmarks (`none`),
  the services' own pages (`same-origin`) and links from `mostreadnews.com`
  (`same-site`).
- **Stops working:** a link to either site from any other website, such as a web
  chat or `mostreadnews.ee`. Type the address instead.
- **Not covered:** a browser too old to send the header (Safari before 16.4), and
  a script running on `mostreadnews.com` itself.

**`my-bookmarks` does not import it.** It is a WebDAV server for a bookmark-sync
extension. What its desktop and phone clients send in this header is not tested,
so the rule could stop the sync. It also needs it less: the methods that change
files there (`PUT`, `DELETE`, `MOVE`) require a CORS preflight, which carries no
password and gets a `401`.

```bash
for site in scraper diagnostics; do   # 403, then 401
  curl -s -o /dev/null -w '%{http_code}\n' -H 'Sec-Fetch-Site: cross-site' https://$site.mostreadnews.com/
  curl -s -o /dev/null -w '%{http_code}\n' https://$site.mostreadnews.com/
done
```

## The admin API

The admin API listens on the Unix socket `/var/lib/caddy/admin.sock`, not on TCP
`127.0.0.1:2019`. On TCP, any process on the host could `POST /load` a new
configuration without auth, dropping the secret check and every `basic_auth`
with it. The socket sits in the `caddy` user's own home (`0750`), so only that
user and root can reach it. `sudo systemctl reload caddy` is unaffected, because
`caddy reload` takes the admin address from the Caddyfile it loads. Caddy logs
`admin endpoint on open interface; host checking disabled` at startup; that is
expected for a socket, where host checking does not apply. For a manual query:

```bash
sudo -u caddy curl -s --unix-socket /var/lib/caddy/admin.sock http://localhost/config/
```

## Rebuilding the Caddy binary

Pinned so the build is reproducible. Latest of each as of 2026-09-25:

| Component | Version | Notes |
|---|---|---|
| Caddy | v2.11.4 | latest release |
| `caddyserver/cache-handler` | v0.17.0 | brings Souin v1.7.9 and `storages/core` v0.0.20 |
| `darkweak/souin` | v1.7.9 **+ `patches/souin-*`** | replaced with a patched checkout, see below |
| `darkweak/storages/otter/caddy` | v0.0.20 | resolves `storages/otter` v0.0.19, identical code to v0.0.20 |
| `darkweak/storages/otter` | v0.0.19 **+ `patches/storages-otter-*`** | replaced with a patched checkout, see below |
| Go | 1.27.1 | |
| xcaddy | v0.4.7 | |

The storage module must match cache-handler's `storages/core` line: pick the
`otter/caddy` release published alongside the cache-handler you build.

**Build off the VPS.** A Caddy build needs 1–2 GB of RAM, and the host has a few
hundred MB free next to three JVMs, with no swap. Build on a workstation with a
checksum-verified Go toolchain unpacked into the build folder (no system install).
This produces a static `linux/amd64` binary with xcaddy's default tags
`nobadger,nomysql,nopgx`, the same shape as the one in production. Docker Desktop's
VM crashed twice mid-build on 2026-09-25, which is why this is not a
`docker run golang` recipe.

```bash
mkdir -p ~/caddy-build && cd ~/caddy-build
curl -sSLO https://go.dev/dl/go1.27.1.linux-amd64.tar.gz
sha256sum go1.27.1.linux-amd64.tar.gz   # compare with https://go.dev/dl/
tar -xzf go1.27.1.linux-amd64.tar.gz && rm go1.27.1.linux-amd64.tar.gz
export GOROOT=$PWD/go GOPATH=$PWD/gopath GOCACHE=$PWD/gocache CGO_ENABLED=0 GOFLAGS=-p=4
export PATH=$GOROOT/bin:$GOPATH/bin:$PATH
go install github.com/caddyserver/xcaddy/cmd/xcaddy@v0.4.7

# Souin v1.7.9 and Otter storage v0.0.19 with the patches applied, in order
# (<news-infra> is this repo's checkout). The race detector needs cgo.
git clone -q --branch v1.7.9 https://github.com/darkweak/souin souin
git -C souin am <news-infra>/patches/souin-v1.7.9-*.patch
(cd souin && CGO_ENABLED=1 go test -race -count=1 ./pkg/middleware/)
git clone -q --branch otter/v0.0.19 https://github.com/darkweak/storages storages
git -C storages am <news-infra>/patches/storages-otter-v0.0.19-*.patch

# The otter replace names its version: without @v0.0.19, go upgrades the whole
# module graph (Caddy itself to a later release).
xcaddy build v2.11.4 \
  --with github.com/caddyserver/cache-handler@v0.17.0 \
  --with github.com/darkweak/storages/otter/caddy@v0.0.20 \
  --replace github.com/darkweak/souin=$PWD/souin \
  --replace github.com/darkweak/storages/otter@v0.0.19=$PWD/storages/otter \
  --output ./caddy
./caddy version                                           # expect v2.11.4
./caddy list-modules --versions | grep -E 'cache|otter'   # expect cache v0.17.0, storages.cache.otter v0.0.20
./caddy build-info | grep -A1 -E 'darkweak/(souin|storages/otter)\s'   # expect both `=> ... (devel)` replace lines
<news-infra>/cache-check/check.sh ./caddy                 # expect "all checks passed"
```

Compare `build-info` with the running binary's before swapping: the only
differences should be the Souin and Otter lines and their `=>` replaces.

### The patches

Applied in the order of their numbers, each a fix to a bug seen here:

1. `souin-v1.7.9-1-wait-for-upstream-on-cancel.patch`: the cancel crash, below.
2. `souin-v1.7.9-2-send-the-revalidated-response-once.patch`: with
   `stale-if-error` on a stored response, an expired key is revalidated in the
   stale branch, and on success the branch did not return. The request fell
   through to a second backend request written into the same buffer, so the
   reader got both bodies concatenated (invalid JSON) and `Cache-Control` twice.
3. `souin-v1.7.9-3-share-a-coalesced-5xx-response.patch`: when the backend
   answered 500/502/503/504, only the request that ran the coalesced fetch got
   that response; every request coalesced onto it got an empty `200` with no
   `Cache-Control`. A burst of 30 readers on one key against a 503 gave 18–29
   empty 200s on the stock build, 30 503s on the patched one. Independent of
   `stale-if-error`, and live in production until this build.
4. `storages-otter-v0.0.19-keep-the-body-through-stale.patch`: Otter stored the
   body for `max-age` while recording it as stale-servable for `max-age` plus
   `stale`, so the body was gone when the stale window began and Souin never
   served stale. Unfixed upstream as of storages v0.0.23.

`cache-check/check.sh ./caddy` checks a build against all of it, before the
binary goes anywhere near the host. It runs the binary with this Caddyfile's own
`cache` block in front of a stub backend that counts requests, and asserts:

- **A key past its `max-age` with `stale-if-error`:** a healthy backend gets one
  request and every reader an intact body; a 503 or a stopped backend gets the
  stale body served as a 200; a 404 passes through.
- **Without `stale-if-error`:** a 503 passes through.
- **Either way:** a burst on a key never stored passes the 503 to every request.

The stock build fails the stale and burst checks. Run it on every rebuild, and
before dropping or rebasing any patch.

**The cancel crash.** Patch 1 fixes the crash in
[Crash resilience](#crash-resilience). Souin runs each cache miss's upstream
request in a goroutine and returns as soon as the request context ends, whether
the client disconnected or Souin's own backend timeout fired. It returns while
that goroutine may still hold the live response header map, which
`CustomWriter.Header()` handed out before the context ended. Caddy then writes
the error status, which iterates the same map, and `reverse_proxy` copying the
upstream's headers into it is a concurrent map write. That is a fatal error for
the whole process. With the patch, `ServeHTTP` waits for the goroutine first; it
observes the same context, so the wait is short.

This is not a timing rarity. Through the frontend Worker any reader can cancel
requests, and the unpatched binary fell over within about a second under a local
HTTP/2 stress run that aborted requests around the moment the upstream answered.
The patched build ran 750,000 such requests, including 94,000 cancellations,
flat at ~200 MB. The patch carries two regression tests, and without the fix the
first reproduces the production fatal error itself.

**Drop a patch** once a Souin or storages release contains an equivalent fix:
bump the version, delete the file, and build without that `--replace` once none
is left for the module.

## Swapping the binary in

A new binary needs a `restart`, not a `reload`. That empties the in-memory cache
and briefly drops all four domains, so do it inside the backend's deploy window
(XX:15–XX:50) and not while a backend deploy is running: its drain step calls
`diagnostics.mostreadnews.com`.

**The first rollout of this Caddyfile must be a restart as well**, and the binary
and the Caddyfile go in together. The running Caddy listens for admin requests on
TCP 2019, while `reload` would look for the new socket, and the new `otter` block
needs the new binary. Validate the pair before touching either:

```bash
scp ~/caddy-build/caddy hetzner-news:caddy.new
scp Caddyfile hetzner-news:Caddyfile.new
ssh hetzner-news
sudo ~/caddy.new validate --config ~/Caddyfile.new   # sudo: the basic_auth imports
sudo cp /usr/bin/caddy ~/caddy.prev.bak && sudo cp /etc/caddy/Caddyfile ~/Caddyfile.prev.bak
sudo install -m 0755 ~/caddy.new /usr/bin/caddy
sudo install -m 0644 ~/Caddyfile.new /etc/caddy/Caddyfile
sudo systemctl restart caddy && systemctl is-active caddy
sudo journalctl -u caddy --since '2 min ago' | grep -E 'otter.storage.size|admin endpoint started'
```

Then confirm, from anywhere:

```bash
curl -sI https://mostreadnews.com/api/v1/en/time-range-options | grep -i cache-status   # 200, Souin
curl -s -o /dev/null -w '%{http_code}\n' https://diagnostics.mostreadnews.com/robots.txt  # 200, was 401
curl -s -o /dev/null -w '%{http_code}\n' https://diagnostics.mostreadnews.com/            # 401
```

Rollback: reinstall `~/caddy.prev.bak` and `~/Caddyfile.prev.bak` the same way
and `sudo systemctl restart caddy`.

Once it is confirmed live, push this repo, then bring the `/etc/caddy` checkout
level with it. Until this rollout that checkout carried an uncommitted
`caddy fmt` whitespace diff. The new Caddyfile is already `fmt`-clean and
byte-identical to `origin/main`, so the reset changes nothing Caddy reads:

```bash
sudo git -C /etc/caddy fetch origin
sudo git -C /etc/caddy diff --stat origin/main -- Caddyfile   # expect no output
sudo git -C /etc/caddy reset --hard origin/main
```

## Deploying a Caddyfile change

There's no CI/CD here — this is a single Caddyfile on a single host. The flow is:

1. Edit `/etc/caddy/Caddyfile` on the VPS directly (this repo is version
   control for change history and rollback, not a deploy pipeline).
2. Format and validate before reloading (`sudo`, because only root and Caddy can
   read the password files that the `basic_auth` blocks import):
   ```bash
   sudo caddy fmt --overwrite /etc/caddy/Caddyfile
   sudo caddy validate --config /etc/caddy/Caddyfile
   ```
3. Reload:
   ```bash
   sudo systemctl reload caddy
   ```
4. Commit and push from the same directory once the change is confirmed live.

## Secrets rotation

Rotate `BACKEND_SECRET` periodically, and any time a compromise is suspected
(see `news-backend`'s `docs/operations/security.md`, "Residual risks"). The
Caddyfile accepts a second value from `BACKEND_SECRET_NEXT`, so the edge and the
frontend never have to switch at the same instant:

1. Generate a value on your own machine: `openssl rand -hex 32`. Keep it
   alphanumeric, because the header matcher reads a leading or trailing `*` as
   a wildcard.
2. Set `BACKEND_SECRET_NEXT=<new>` in `/etc/caddy/backend.env` and **restart**
   Caddy. A reload is not enough: `{env.*}` placeholders read the running
   process's environment, which only a restart re-reads. A restart also empties
   the Souin cache, so do it at XX:20–XX:50 UTC.
3. Put the new value in every frontend copy and deploy both sites: the
   production secret `BACKEND_SECRET` of each Pages project, `news-frontend`
   (mostreadnews.com) and `mostreadnews-ee` (mostreadnews.ee), and the local
   `.dev.vars` in news-frontend. A Pages secret reaches its Worker only with
   that site's next deployment (`pnpm ship`, `pnpm ship et`), so a site left
   undeployed gets `403` at step 4. Nothing else holds the value: the cache
   warmer reads through the public sites. To list the copies:
   `wrangler pages secret list --project-name=<project>`.
4. Set `BACKEND_SECRET=<new>`, empty `BACKEND_SECRET_NEXT`, restart Caddy
   again. A straggler still sending the old value now gets `403`.

For a `basic_auth` credential, update the password file on the host. Neither
value is tracked in this repo. The files hold bcrypt hashes and are
`0640 root:caddy`, because only Caddy needs to read them. A file created anew
needs both set again:

```bash
sudo chown root:caddy /etc/caddy/.monitor-password /etc/caddy/.my-bookmarks-password
sudo chmod 0640 /etc/caddy/.monitor-password /etc/caddy/.my-bookmarks-password
```
