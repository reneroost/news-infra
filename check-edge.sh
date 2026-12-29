#!/usr/bin/env bash
# Asks the live sites for what the Caddyfile promises.
set -uo pipefail

failures=0

expect() {
  local want=$1 what=$2 got
  shift 2
  got=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$@")
  if [[ $got == "$want" ]]; then
    echo "ok     $what"
  else
    echo "WRONG  $what: $got instead of $want"
    failures=$((failures + 1))
  fi
}

# An unknown range is the backend's own 400, which no cache keeps; a refused secret would be a 403.
for read in mostreadnews.com/api/v1/en mostreadnews.ee/api/v1/et; do
  expect 400 "${read%%/*} reaches the backend" "https://$read/tags/top?range=none"
done
expect 403 "the backend without the secret" https://backend.mostreadnews.com/api/v1/en/categories
for site in diagnostics scraper my-bookmarks; do
  expect 401 "$site without a password" "https://$site.mostreadnews.com/"
  expect 200 "robots.txt on $site" "https://$site.mostreadnews.com/robots.txt"
done
for site in diagnostics scraper; do
  expect 403 "$site from another website" -H 'Sec-Fetch-Site: cross-site' "https://$site.mostreadnews.com/"
done
headers=$(curl -s -o /dev/null -D - --max-time 20 'https://mostreadnews.com/api/v1/en/tags/top?range=none')
if [[ ${headers,,} == *'cache-status: souin'* ]]; then
  echo "ok     the cache is in place"
else
  echo "WRONG  the cache is not in place"
  failures=$((failures + 1))
fi

((failures == 0))
