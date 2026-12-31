# Postgres

Version 19 from PGDG, on the same host as the services. Production is the database `news`. `news_test` is the
small one that news-scraper's local runs and tests use, and that a migration reaches first. The schema is
`news-scraper`'s, and so are the grants (`db/MIGRATIONS.md` there).

## Who connects

| Role | Who | How |
|---|---|---|
| `postgres` | The superuser: installs and upgrades only | `sudo -u postgres psql`, no password |
| `news_owner` | Owns the tables; applies migrations | Password, through an SSH tunnel |
| `news_backend_app`, `news_scraper_app` | The two services | Password, in each service's own secrets file |
| `news_auditor` | Reads everything, for a person's questions | Password, through an SSH tunnel |
| `news_test_owner` | Owns `news_test`, and can reach nothing else | Password, through an SSH tunnel |
| `news_backup` | Reads everything in `news`, for the nightly dump | The local socket, as the system user `dbbackup`, no password |

- **Roles belong to the server, not to a database.** One made for `news_test` exists for `news` too; `pg_hba.conf`
  says who may enter which.
- **The owner is not a superuser.** A superuser can run programs on the host and read its files.
- **No password that can write the schema is on this host.** The backup needs none.

## The settings

- **Only `localhost`, and the firewall has no rule for 5432.** From a laptop:
  `ssh -N -L 5433:127.0.0.1:5432 news-prod`, then `localhost:5433`.
- **TLS even so.** Both services check for `sslmode=verify-full` when they start. The certificate signs
  itself, names `localhost`, `127.0.0.1` and `::1`, and is its own root: `/etc/news-postgres/server.crt` is what
  `DATABASE_SSL_ROOT_CERT` names, and a laptop needs a copy. Every connection fails once it expires:
  `openssl x509 -enddate -noout -in /etc/news-postgres/server.crt`.
- **`shared_buffers = 1GB`** holds the whole database, which was 0.6 GB in December 2026.
- **`pg_prewarm`** fills it again after a restart. Postgres saves the list of what it holds in memory every five
  minutes and when it stops, and reads all of it back at the next start. That needs only the preloaded library, not
  `CREATE EXTENSION`. The log says `autoprewarm successfully prewarmed`.
- **ICU collation `en-US`**, chosen when the cluster was created. It decides how names sort, "Õhtuleht"
  among them, and cannot be changed later.
- **Data checksums are on:** a damaged block is an error, not a wrong answer.

## The backup

`news-db-backup.sh` dumps the database every night at 03:10 UTC, to this host (7 days) and to Backblaze B2:
`daily_backups/` a week, and Sunday's in `weekly_archives/` for 90 days, by the bucket's lifecycle rules. It
reports to Discord, and healthchecks.io sends an e-mail when it does not run at all. The host's B2 key cannot
delete. Its log: `journalctl -t news-db-backup`.

`sudo /usr/local/bin/check-backup.sh` restores the newest file into a database of its own and compares every
row count. Run it after a change to the roles; `./install.sh backup` makes a backup and runs it. A file that
nobody has restored may not be restorable: from October to December 2026 every file held one line that stopped
a restore.

Losing the host can cost a day of rankings, which nobody can scrape again. That was accepted, to stay
inside B2's free plan.

## Updates

`sudo dnf upgrade 'postgresql19*'` restarts the server, so between XX:20 and XX:50. Its data stays as it is. A new
major version is a dump and a restore, or `pg_upgrade`.
