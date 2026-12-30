#!/bin/bash
# The nightly database backup: a dump to this host and to Backblaze B2. Runs from /etc/cron.d/news-db-backup
# as dbbackup, a user of its own: everything else here runs as rene, and must not reach the B2 key. The
# database lets this user in through the local socket, to read only, without a password.
#
# How to restore: news-scraper's db/RESTORE.md.
set -eo pipefail
umask 077

BIN=/usr/pgsql-19/bin
DUMPS=$HOME/backups
KEEP_DAYS=7
REMOTE=db_remote_backup:mostreadnews-database-backups
# B2 sometimes answers 503 for a minute or two.
RETRIES=(--retries 5 --retries-sleep 30s)

say() { echo "[$(date)] $*"; }

# A failed notification must never stop the backup.
# shellcheck source=/dev/null
. /usr/local/lib/discord-notify.sh 2> /dev/null || send_discord() { say "WARNING: discord-notify.sh is missing."; }

# healthchecks.io sends an e-mail when the nightly ping does not come: cron did not fire, or the host is down.
# ping ""|/start|/fail [message]
ping() {
  local url
  url=$(cat "$HOME/.config/backup/healthchecks-url" 2> /dev/null || true)
  [[ -n $url ]] || { say "WARNING: no healthchecks URL."; return 0; }
  curl -sS --fail -o /dev/null --max-time 10 --retry 5 --data-raw "${2:-}" "$url$1" || say "WARNING: healthchecks ping failed."
}

# Roles live outside the database, so pg_dump leaves them out, and policies and grants name them. Without
# passwords: a restore sets new ones.
ROLES=$(cat <<'SQL'
WITH app AS (
  SELECT * FROM pg_roles WHERE rolname LIKE 'news\_%' AND rolname <> 'news_backup'
)
SELECT format($f$DO $r$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = %L) THEN CREATE ROLE %I WITH LOGIN %s CONNECTION LIMIT %s; END IF; END $r$;$f$,
              rolname, rolname, CASE WHEN rolbypassrls THEN 'BYPASSRLS' ELSE 'NOBYPASSRLS' END, rolconnlimit)
FROM app
UNION ALL
SELECT format('ALTER ROLE %I SET %I = %L;', rolname, split_part(setting, '=', 1), substr(setting, strpos(setting, '=') + 1))
FROM app, unnest(rolconfig) setting
UNION ALL
SELECT format('GRANT %I TO %I;', m.rolname, a.rolname)
FROM app a JOIN pg_auth_members am ON am.member = a.oid JOIN pg_roles m ON m.oid = am.roleid;
SQL
)

stamp=$(date +%Y-%m-%d_%H%M%S)
file=$DUMPS/news_$stamp.sql.zst
mkdir -p "$DUMPS"
say "Starting."
ping /start

if ! { echo "-- The roles, without passwords, then pg_dump of the public schema." \
    && "$BIN/psql" -U news_backup -d news -XAt -v ON_ERROR_STOP=1 -c "$ROLES" \
    && "$BIN/pg_dump" -U news_backup --no-owner --schema=public news; } | zstd -q -12 > "$file"; then
  say "ERROR: the dump failed." >&2
  rm -f "$file"
  send_discord 15158332 "❌ Database backup FAILED" "The dump failed on $(hostname). See /var/log/news-db-backup/backup.log."
  ping /fail "the dump failed on $(hostname)"
  exit 1
fi
size=$(du -h "$file" | cut -f1)
say "Dumped: $size."

# Nothing here deletes from B2, and this host's key cannot: the bucket's lifecycle rules remove daily_backups/
# after a week and weekly_archives/ after 90 days.
if ! rclone copy "${RETRIES[@]}" "$file" "$REMOTE/daily_backups"; then
  say "ERROR: the upload failed." >&2
  send_discord 16753920 "⚠️ Database backup is on the host only" "The upload to B2 failed on $(hostname)."
  ping /fail "dumped ($size), but the upload to B2 failed"
  exit 1
fi
if [[ $(date +%u) == 7 ]] && ! rclone copy "${RETRIES[@]}" "$file" "$REMOTE/weekly_archives"; then
  say "ERROR: the weekly archive failed." >&2
  send_discord 16753920 "⚠️ Weekly archive FAILED" "The daily backup is in B2. The weekly copy is not."
fi

# -mtime +6 is "at least 7 whole days old".
find "$DUMPS" -type f -name 'news_*.sql.*' -mtime +$((KEEP_DAYS - 1)) -delete
send_discord 3066993 "✅ Database backup" "$stamp, $size"
ping "" "$stamp, $size"
say "Done."
