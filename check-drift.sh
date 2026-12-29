#!/usr/bin/env bash
# Compares the files on the host with what is committed here. Changes nothing, needs no password.
set -euo pipefail
cd "$(dirname "$0")"

HOST=news-prod
declare -A LIVE=(
  [Caddyfile]=/etc/caddy/Caddyfile
  [systemd/caddy.service.d/override.conf]=/etc/systemd/system/caddy.service.d/override.conf
  [systemd/news-backend.service]=/etc/systemd/system/news-backend.service
  [systemd/news-scraper.service]=/etc/systemd/system/news-scraper.service
  [imagemagick/policy.xml]=/etc/ImageMagick-7/policy.xml
  [postgres/postgresql.conf]=/etc/news-postgres/postgresql.conf
  [postgres/pg_hba.conf]=/etc/news-postgres/pg_hba.conf
  [postgres/pg_ident.conf]=/etc/news-postgres/pg_ident.conf
  [backup/news-db-backup.sh]=/usr/local/bin/news-db-backup.sh
  [backup/check-backup.sh]=/usr/local/bin/check-backup.sh
  [backup/discord-notify.sh]=/usr/local/lib/discord-notify.sh
  [backup/news-db-backup.cron]=/etc/cron.d/news-db-backup
)

copy=$(mktemp -d)
trap 'rm -rf "$copy"' EXIT
# shellcheck disable=SC2029 # the paths are meant to expand here
ssh -n "$HOST" tar -cP "${LIVE[@]}" | tar -x -C "$copy" 2> /dev/null

drift=0
for here in "${!LIVE[@]}"; do
  if diff -u --label "host: ${LIVE[$here]}" --label "committed: $here" "$copy${LIVE[$here]}" <(git show "HEAD:$here"); then
    echo "same   $here"
  else
    drift=1
  fi
done
exit "$drift"
