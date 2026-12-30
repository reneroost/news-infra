#!/bin/bash
# Proves that the newest backup can be restored: loads it into a database of its own, compares every table's
# row count with `news`, and drops it again. Run as root. A table written since the backup differs.
set -euo pipefail

BIN=/usr/pgsql-19/bin
DB=news_restore_check
file=$(find /var/lib/dbbackup/backups -name 'news_*.sql.zst' | sort | tail -1)
[[ -n $file ]] || { echo "There is no backup." >&2; exit 1; }

as_postgres() { (cd / && runuser -u postgres -- "$BIN/psql" -XAtq -v ON_ERROR_STOP=1 "$@"); }
counts() {
  as_postgres -d "$1" <<'SQL'
SELECT string_agg(format('SELECT %L, count(*) FROM public.%I', relname, relname), ' UNION ALL ') || ' ORDER BY 1'
  FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind = 'r' \gexec
SQL
}

echo "$file, $(du -h "$file" | cut -f1)"
as_postgres -c "DROP DATABASE IF EXISTS $DB" -c "CREATE DATABASE $DB" 2> /dev/null
trap 'as_postgres -c "DROP DATABASE IF EXISTS $DB"' EXIT
zstdcat "$file" | sed 's/^CREATE SCHEMA public;$/CREATE SCHEMA IF NOT EXISTS public;/' | as_postgres -d "$DB" > /dev/null
if diff <(counts news) <(counts "$DB"); then
  echo "Restored: $(counts "$DB" | wc -l) tables, every row count the same."
else
  echo "Restored, but the counts above differ (< news, > backup)." >&2
  exit 1
fi
