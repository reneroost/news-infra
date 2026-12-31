# Runbook

`news-prod` is the host. Commands without `ssh` run on your own machine, in this checkout.

## Install a change

Edit, commit and push here, never on the host. Then:

```bash
./install.sh caddy          # or news-backend, news-scraper, imagemagick, postgres, backup
```

It asks for the password on the host, checks the file, and puts the old one
back if the service does not come up. It restarts a service only from XX:20 to XX:50, between the
hourly jobs; `caddy` without a new binary, `imagemagick` and `postgres` restart nothing. Not during a deploy of
news-backend, which calls `diagnostics.mostreadnews.com`. To go back later, check out the old file and install that.

`./check-edge.sh` asks the live sites what the Caddyfile promises, and `./check-drift.sh` compares the
host's files with what is committed. `install.sh` runs the second, and for `caddy` the first too.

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
ssh -t news-prod 'sudo dnf upgrade ImageMagick\* libheif\* libwebp\* libpng\* libjpeg-turbo\* libaom\* libdav1d\*'
```

## Rotate the edge secret

```bash
./rotate-secret.sh
```

From XX:20 to XX:45, with news-frontend's checkout beside this one and `wrangler` logged in. The edge
accepts both values until both Workers send the new one, so the sites keep working and need no deploy.
After a failure, run it again. Never print or type a value yourself: it ends up in a transcript.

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
ssh -t news-prod "sudo sh -c 'p=\$(systemctl show -p MainPID --value news-scraper); b=\$(systemctl show -p MainPID --value news-backend)
for f in /home/rene/.ssh/authorized_keys /proc/\$b/root/etc/passwd; do nsenter -t \$p -a -S \$(id -u rene) -G \$(id -g rene) head -c 0 \$f; done'"
```

`jcmd` on the scraper needs `sudo`, for the same reason.

## Ask Caddy for its running configuration

```bash
sudo -u caddy curl -s --unix-socket /var/lib/caddy/admin.sock http://localhost/config/
```

## Set up a new host

For AlmaLinux 10 with 8 GB of memory, when the old host is gone or to move. If the old one still runs,
stop its scraper first, then make the backup of step 5 there with `./install.sh backup`.

1. **You on the host.** At the provider, or as root: `hostnamectl set-hostname news-prod`, a user `rene`
   in the group `wheel` with a password, and your SSH key. Then point `news-prod` in your own
   `~/.ssh/config` to it.
2. **The programs.** `caddy` as above, or the last one built. Both JARs, because each deploy needs a
   running service to replace: `./mvnw -q package -DskipTests` in news-backend and in news-scraper.
3. **Everything but the secrets and the data.** It starts only Postgres:

   ```bash
   git archive HEAD | ssh news-prod 'mkdir -p news-infra && tar -x -C news-infra'
   scp caddy news-backend.jar news-scraper.jar news-prod:news-infra/
   ssh -t news-prod 'sudo news-infra/setup-host.sh'
   ```

4. **The secrets,** from the password manager, into the files it lists at the end. `backend.env.example`
   has that file's shape, news-scraper's `.env.example` the names of its keys. The database's passwords
   are new: your own are in `/root/news-db-passwords`; delete that file once you have them.
5. **The data:** news-scraper's `db/RESTORE.md`, Case 2.
6. **The switch.** Point the four names, `backend`, `diagnostics`, `scraper` and `my-bookmarks`, to the
   new address, still proxied. Only then start Caddy: it asks for its certificates at once, and too many
   failures block a name for a while.

   ```bash
   ssh -t news-prod 'sudo systemctl enable --now caddy light-python-fetcher news-backend news-scraper'
   ./install.sh backup
   ./check-edge.sh
   ```

7. **What knows the address:** both deploy workflows (address and SSH host keys) and the scraper's proxy,
   which lets in known addresses only.
8. **The rest,** `rene`'s crons, scripts and the bookmarks, is in the private copy of the configuration
   on GitHub.
