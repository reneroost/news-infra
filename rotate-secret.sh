#!/usr/bin/env bash
# Rotates the edge secret: the edge accepts a new value beside the old one, both sites' Workers and
# news-frontend's .dev.vars switch to it, and the edge drops the old one. Shows neither value. Restarts
# Caddy twice, and asks for the host's password each time.
#
# After a failure, run it again: it goes on with the same new value, which a Worker may already send.
set -euo pipefail

HOST=hetzner-news
WORKERS=(mostreadnews-com mostreadnews-ee)
FRONTEND=../news-frontend

# These two run on the host, as root, in a folder with the new value.

put_back() {
  cat before.env > /etc/caddy/backend.env
  systemctl restart caddy || true
  echo "FAILED. The edge has its old values back, and Caddy is $(systemctl is-active caddy)." >&2
}

accept() {
  local env=/etc/caddy/backend.env new old site status
  new=$(<new-secret)
  old=$(sed -n 's/^BACKEND_SECRET=//p' "$env")
  [[ -n $new && -n $old ]]
  cp -p "$env" before.env
  trap put_back EXIT
  case $1 in
    both) printf 'BACKEND_SECRET=%s\nBACKEND_SECRET_NEXT=%s\n' "$old" "$new" > "$env" ;;
    new) printf 'BACKEND_SECRET=%s\nBACKEND_SECRET_NEXT=\n' "$new" > "$env" ;;
  esac
  systemctl restart caddy
  # An unknown range is the backend's own 400, which no cache keeps; a refused secret is a 403.
  for site in mostreadnews.com/api/v1/en mostreadnews.ee/api/v1/et; do
    for _ in {1..15}; do
      status=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://$site/tags/top?range=none") || true
      if [[ $status == 400 ]]; then continue 2; fi
      sleep 2
    done
    echo "${site%%/*} answers $status instead of 400." >&2
    exit 1
  done
  trap - EXIT
}

edge_accepts() {
  # shellcheck disable=SC2029 # the functions are meant to expand here
  ssh -t "$HOST" "cd $dir && sudo bash -c $(printf %q "set -euo pipefail; $(declare -f put_back accept); accept $1")"
}

cd "$(dirname "$0")"
minute=$((10#$(date +%M)))
if [[ -z ${ANY_TIME:-} ]] && ((minute < 20 || minute > 45)); then
  echo "This restarts Caddy, and the host's hourly jobs run outside XX:20 to XX:45. Wait, or set ANY_TIME=1." >&2
  exit 1
fi

umask 077
secret=$PWD/new-secret.key
[[ -s $secret ]] || openssl rand -hex 32 > "$secret"

dir=$(ssh "$HOST" mktemp -d)
# shellcheck disable=SC2064 # $dir is known now
trap "ssh $HOST rm -rf $dir" EXIT
scp -q "$secret" "$HOST:$dir/new-secret"

echo "1/3 The edge accepts the new value too."
edge_accepts both

echo "2/3 The Workers and .dev.vars get it."
for worker in "${WORKERS[@]}"; do
  printf %s "$(<"$secret")" | (cd "$FRONTEND" && pnpm exec wrangler secret put BACKEND_SECRET --name "$worker")
done
others=$(grep -v '^BACKEND_SECRET=' "$FRONTEND/.dev.vars" || true)
printf '%sBACKEND_SECRET=%s\n' "${others:+$others$'\n'}" "$(<"$secret")" > "$FRONTEND/.dev.vars"
chmod 600 "$FRONTEND/.dev.vars"
sleep "${SETTLE:-60}" # until Cloudflare has replaced the Workers everywhere

echo "3/3 The edge accepts the new value alone."
edge_accepts new
rm "$secret"
echo "Rotated."
./check-edge.sh
