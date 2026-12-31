#!/usr/bin/env bash
# Installs this checkout's files on the host, and puts the old ones back if the service does not come
# up. Asks for the password there.
#
#   ./install.sh caddy [binary]   the Caddyfile and the unit's drop-in: a reload, or with a new binary a restart
#   ./install.sh news-backend     its unit, and a restart
#   ./install.sh news-scraper     its unit, and a restart
#   ./install.sh imagemagick      ImageMagick's policy
#   ./install.sh postgres         Postgres's settings and access rules: a reload
#   ./install.sh backup           the database backup's scripts and cron entry; makes one backup and restores it
#
# Installs what is committed. Restarts and the backup's check only from XX:20 to XX:50, between the host's
# hourly jobs; ANY_TIME=1 lifts that.
set -euo pipefail

HOST=news-prod

# The functions from here to main run on the host, as root, in a folder with the new files.

replace() {
  tar -cPf before.tar "$@"
  trap put_back EXIT
  local live
  for live in "$@"; do install -m "$(stat -c %a "$live")" "${live##*/}" "$live"; done
  systemctl daemon-reload
}

put_back() {
  tar -xPf before.tar
  systemctl daemon-reload
  [[ -z $unit ]] || systemctl "$action" "$unit" || true
  echo "FAILED. The old files are back${unit:+, and $unit is $(systemctl is-active "$unit")}." >&2
}

install_unit() {
  unit=$1 action=restart
  systemd-analyze verify --man=no --recursive-errors=no "./$unit.service"
  replace "/etc/systemd/system/$unit.service"
  systemctl restart "$unit"
  if ! curl -fs -o /dev/null --max-time 5 --retry 30 --retry-delay 2 --retry-all-errors "$2"; then
    journalctl -u "$unit" -n 20 --no-pager >&2
    exit 1
  fi
  trap - EXIT
}

install_caddy() {
  local caddy=/usr/bin/caddy files=(/etc/caddy/Caddyfile /etc/systemd/system/caddy.service.d/override.conf)
  unit=caddy action=reload
  if [[ -e caddy ]]; then
    chmod +x caddy
    caddy=./caddy action=restart files+=(/usr/bin/caddy)
  fi
  "$caddy" validate --config Caddyfile
  replace "${files[@]}"
  systemctl "$action" caddy
  trap - EXIT
}

install_imagemagick() {
  unit=""
  replace /etc/ImageMagick-7/policy.xml
  magick -size 9x9 xc:red avif:/dev/null
  if magick -size 9x9 xc:red png:/dev/null 2>/dev/null; then
    echo "The policy lets ImageMagick write PNG." >&2
    exit 1
  fi
  trap - EXIT
}

install_postgres() {
  local errors restart
  unit=postgresql-19 action=reload
  replace /etc/news-postgres/{postgresql.conf,pg_hba.conf,pg_ident.conf}
  # Reads the settings as a start would, and stops at a wrong one.
  (cd / && runuser -u postgres -- /usr/pgsql-19/bin/postgres -D /var/lib/pgsql/19/data -C port > /dev/null)
  errors=$(cd / && runuser -u postgres -- psql -XAt -v ON_ERROR_STOP=1 -c "
    SELECT file_name || ':' || line_number || ' ' || error FROM pg_hba_file_rules WHERE error IS NOT NULL
    UNION ALL SELECT file_name || ':' || line_number || ' ' || error FROM pg_ident_file_mappings WHERE error IS NOT NULL")
  if [[ -n $errors ]]; then
    echo "$errors" >&2
    exit 1
  fi
  systemctl reload postgresql-19
  sleep 1
  restart=$(cd / && runuser -u postgres -- psql -XAtc "SELECT string_agg(name, ', ') FROM pg_settings WHERE pending_restart")
  if [[ -n $restart ]]; then echo "Waiting for a restart of postgresql-19: $restart"; fi
  trap - EXIT
}

install_backup() {
  local command since failed=""
  unit=""
  command -v zstd > /dev/null || dnf -q -y install zstd
  # The backup's log is the journal, which outlives a reboot only with this folder.
  if [[ ! -d /var/log/journal ]]; then
    mkdir /var/log/journal
    systemd-tmpfiles --create --prefix /var/log/journal
    systemctl restart systemd-journald
    journalctl --flush
  fi
  mv news-db-backup.cron news-db-backup
  replace /usr/local/bin/{news-db-backup,check-backup}.sh /usr/local/lib/discord-notify.sh /etc/cron.d/news-db-backup
  # Cron's own command, as cron runs it: the script alone can work while its cron entry does not.
  command=$(sed -n 's/^[0-9].* dbbackup //p' /etc/cron.d/news-db-backup)
  [[ -n $command ]]
  since=$(date +%s)
  (cd /var/lib/dbbackup && runuser -u dbbackup -- env -i HOME=/var/lib/dbbackup PATH=/usr/bin:/bin sh -c "$command") || failed=1
  journalctl --sync
  journalctl -q -t news-db-backup --since "@$since" -o cat
  [[ -z $failed ]]
  (cd / && /usr/local/bin/check-backup.sh)
  trap - EXIT
}

main() {
  local what=${1:-} binary=${2:+$(realpath "$2")} files run minute dir
  cd "$(dirname "$0")"
  case $what in
    caddy) files=(Caddyfile systemd/caddy.service.d/override.conf) run=install_caddy ;;
    news-backend) files=(systemd/news-backend.service) run="install_unit news-backend http://127.0.0.1:8080/diagnostics/health" ;;
    news-scraper) files=(systemd/news-scraper.service) run="install_unit news-scraper http://127.0.0.1:8081/actuator/health" ;;
    imagemagick) files=(imagemagick/policy.xml) run=install_imagemagick ;;
    postgres) files=(postgres/{postgresql.conf,pg_hba.conf,pg_ident.conf}) run=install_postgres ;;
    backup) files=(backup/{news-db-backup,check-backup,discord-notify}.sh backup/news-db-backup.cron) run=install_backup ;;
    *) echo "Usage: $0 caddy [binary] | news-backend | news-scraper | imagemagick | postgres | backup" >&2; exit 2 ;;
  esac
  if ! git diff --quiet HEAD -- "${files[@]}"; then
    echo "Commit first: the host runs only what is in git." >&2
    exit 1
  fi
  minute=$((10#$(date +%M)))
  if [[ -z ${ANY_TIME:-} && ($what == news-* || $what == backup || -n $binary) ]] && ((minute < 20 || minute > 50)); then
    echo "The host's hourly jobs run outside XX:20 to XX:50, and this would disturb them or be disturbed. Wait, or set ANY_TIME=1." >&2
    exit 1
  fi

  dir=$(ssh "$HOST" mktemp -d)
  # shellcheck disable=SC2064 # $dir is gone by the time the trap runs
  trap "ssh $HOST rm -rf $dir" EXIT
  scp -q "${files[@]}" "$HOST:$dir/"
  if [[ -n $binary ]]; then scp "$binary" "$HOST:$dir/caddy"; fi
  # shellcheck disable=SC2029 # the functions are meant to expand here
  ssh -t "$HOST" "cd $dir && sudo bash -c $(printf %q "set -euo pipefail; $(declare -f); $run")"
  echo "Installed: $what."
  ./check-drift.sh || echo "The host differs from this checkout, as shown above." >&2
  if [[ $what == caddy ]]; then ./check-edge.sh; fi
}

main "$@"
