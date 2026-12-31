# Incidents

- **24 September 2026, the kernel killed the scraper.** The host ran out of memory. Both JVMs have had a
  heap limit since December.
- **30 September 2026, every site down for almost three hours.** A reader cancelled a request at the
  moment the backend answered, and Souin and Caddy wrote to the same map: a fatal error in Go, which
  nothing can catch. The unit had `Restart=no`. Souin patch 1 fixes the bug, and the unit restarts now.
- **7 November 2026, the edge secret was in the journal.** Every error line carried the request's
  headers. The log filter removes it, and the secret was rotated.
- **21 December 2026, empty `200`s from the cache.** Readers who arrived together while the backend
  failed got an empty page instead of an error. Found while adding `stale-if-error`, which did nothing
  in the stock build. The other three patches came from this.
- **26 December 2026, 157 missed security fixes.** The host had stayed on one ImageMagick version since
  July. The scraper's sandbox and the policy came from this. Updates are still by hand.
- **29 December 2026, the edge secret was in the journal again.** The package's unit starts Caddy with
  `--environ`, which prints its environment at every start. The drop-in leaves that out, and
  `rotate-secret.sh` replaces the steps by hand.
- **31 December 2026, the first night on this host had no backup.** The setup had made the log file as root,
  so `dbbackup`'s shell could not open it and never started the script. healthchecks.io's e-mail told us. The log
  is in the journal now, and `install.sh` runs cron's own command instead of the script alone.
- **31 December 2026, the journal was in memory only.** This image has no `/var/log/journal`, so a reboot would
  have deleted every log of the backend and Caddy. `install.sh backup` creates it.
