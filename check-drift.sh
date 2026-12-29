#!/usr/bin/env bash
# Compares the files on the host with what is committed here. Changes nothing, needs no password.
set -euo pipefail
cd "$(dirname "$0")"

HOST=hetzner-news
declare -A LIVE=(
  [Caddyfile]=/etc/caddy/Caddyfile
  [systemd/caddy.service.d/override.conf]=/etc/systemd/system/caddy.service.d/override.conf
  [systemd/news-backend.service]=/etc/systemd/system/news-backend.service
  [systemd/news-scraper.service]=/etc/systemd/system/news-scraper.service
  [imagemagick/policy.xml]=/etc/ImageMagick-7/policy.xml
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
