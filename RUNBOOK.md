# Runbook

`hetzner-news` is the host. Commands without `ssh` run on your own machine, in this checkout.

## Install a change

Edit, commit and push here, never on the host. Then:

```bash
./install.sh caddy          # or news-backend, news-scraper, imagemagick
```

It asks for the password on the host, checks the file, and puts the old one
back if the service does not come up. It restarts a service only from XX:20 to XX:50, between the
hourly jobs; `caddy` without a new binary and `imagemagick` restart nothing. Not during a deploy of
news-backend, which calls `diagnostics.mostreadnews.com`. To go back later, check out the old file and install that.

`./check-edge.sh` asks the live sites what the Caddyfile promises. `install.sh caddy` runs it too.

Do not leave a unit's restart to the service's next deploy: if the unit cannot start, the deploy puts
back the previous JAR, not the previous unit.

## Build and install Caddy

Not on the host, which has too little memory. The `otter/caddy` release must be the one published with
cache-handler's `storages/core`. `<news-infra>` is this checkout.

```bash
mkdir -p ~/caddy-build && cd ~/caddy-build
curl -sSLO https://go.dev/dl/go1.27.1.linux-amd64.tar.gz
sha256sum go1.27.1.linux-amd64.tar.gz   # compare with https://go.dev/dl/
tar -xzf go1.27.1.linux-amd64.tar.gz && rm go1.27.1.linux-amd64.tar.gz
export GOROOT=$PWD/go GOPATH=$PWD/gopath GOCACHE=$PWD/gocache CGO_ENABLED=0 GOFLAGS=-p=4
export PATH=$GOROOT/bin:$GOPATH/bin:$PATH
go install github.com/caddyserver/xcaddy/cmd/xcaddy@v0.4.7

git clone -q --branch v1.7.9 https://github.com/darkweak/souin souin
git -C souin am <news-infra>/patches/souin-v1.7.9-*.patch
(cd souin && CGO_ENABLED=1 go test -race -count=1 ./pkg/middleware/)
git clone -q --branch otter/v0.0.19 https://github.com/darkweak/storages storages
git -C storages am <news-infra>/patches/storages-otter-v0.0.19-*.patch

# Without @v0.0.19 in the last replace, go upgrades the whole module graph, Caddy included.
xcaddy build v2.11.4 \
  --with github.com/caddyserver/cache-handler@v0.17.0 \
  --with github.com/darkweak/storages/otter/caddy@v0.0.20 \
  --replace github.com/darkweak/souin=$PWD/souin \
  --replace github.com/darkweak/storages/otter@v0.0.19=$PWD/storages/otter \
  --output ./caddy
./caddy version                                           # v2.11.4
./caddy build-info | grep -A1 -E 'darkweak/(souin|storages/otter)\s'   # both with a `=> ... (devel)` line
<news-infra>/cache-check/check.sh ./caddy                 # "all checks passed"
<news-infra>/install.sh caddy ./caddy
```

A new binary means a restart: the cache starts empty and every site is down for a moment.

Drop a patch once a release contains the fix: raise the version, delete the file, and leave out that
`--replace` when no patch is left for the module. Run `cache-check/check.sh` either way.

## Update packages

**Never let `dnf` update Caddy.** It puts the stock binary back, which rejects the Caddyfile, and every
site goes down at the next restart. `/etc/dnf/dnf.conf` must have `exclude=caddy`, on a new host too.

Nothing updates by itself. The image decoders read what publishers send, so keep them current:

```bash
ssh -t hetzner-news 'sudo dnf upgrade ImageMagick\* libheif\* libwebp\* libpng\* libjpeg-turbo\* libaom\* libdav1d\*'
```

## Rotate the edge secret

The edge accepts two values at once, so nothing has to switch at the same moment. A Caddy restart is
needed each time, because a reload does not read the environment again; do it from XX:20 to XX:50.

1. Generate a value: `openssl rand -hex 32`. Letters and digits only: a `*` at either end is a wildcard.
2. On the host, set `BACKEND_SECRET_NEXT=<new>` in `/etc/caddy/backend.env` and restart Caddy.
3. Set `BACKEND_SECRET` to the new value in both Pages projects, `news-frontend` and `mostreadnews-ee`,
   and in news-frontend's `.dev.vars`. Deploy both sites (`pnpm ship`, `pnpm ship et`): a secret reaches
   a Worker only with its next deployment. `wrangler pages secret list --project-name=<project>` lists
   what a project has.
4. On the host, set `BACKEND_SECRET=<new>`, empty `BACKEND_SECRET_NEXT` and restart Caddy.
5. `./check-edge.sh`: a site that still sends the old value gets `403`.

## Change a password

Put the new bcrypt hash (`caddy hash-password`) in `/etc/caddy/.monitor-password` or
`/etc/caddy/.my-bookmarks-password`, then `sudo systemctl reload caddy`. A new file must be
`root:caddy` and `0640`.

## After a crash

Caddy and both services start again by themselves, so look for it:

```bash
systemctl show caddy news-backend news-scraper -p Id,NRestarts     # since the last manual start
journalctl -u caddy --since -30d | grep -E 'fatal error|panic:|Scheduled restart job'
journalctl -u news-backend -u news-scraper --since -30d | grep -E 'OutOfMemoryError|Failed with result'
```

## Check the scraper's sandbox

Both lines must answer with an error. `light-python-fetcher` can take `news-scraper`'s place.

```bash
ssh -t hetzner-news "sudo sh -c 'p=\$(systemctl show -p MainPID --value news-scraper); b=\$(systemctl show -p MainPID --value news-backend)
for f in /home/renx/.ssh/config /proc/\$b/root/etc/passwd; do nsenter -t \$p -a -S \$(id -u renx) -G \$(id -g renx) head -c 0 \$f; done'"
```

`jcmd` on the scraper needs `sudo`, for the same reason.

## Ask Caddy for its running configuration

```bash
sudo -u caddy curl -s --unix-socket /var/lib/caddy/admin.sock http://localhost/config/
```
