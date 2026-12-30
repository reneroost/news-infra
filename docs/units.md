# The units

The host has 7.9 GB of memory and no swap. In December 2026 about 5 GB of it was available.

## Memory

A JVM's default limit is a quarter of that, 2 GB of heap. What a process needs outside its heap comes
on top: about 360 MB for the scraper, 250 MB for the backend.

| | Limit | Live data | Largest heap seen |
|---|---|---|---|
| news-scraper | `-Xmx512m` | 57 MB | 254 MB, after 13 hours |
| news-backend | `-Xmx384m` | 30 MB | 125 MB, in a load test with 200 connections |

- **`-XX:+ExitOnOutOfMemoryError`:** a full heap would otherwise kill one thread and leave the service
  half working. The process exits and systemd starts it again.
- **`-XX:+UseCompactObjectHeaders`:** about 9% less live heap, at no cost.
- **No AOT cache:** it saves about 5 s of a 20 s start, but every deploy would have to record a new one
  against production.

## The sandboxes

The scraper opens images from about 50 publishers, `light-python-fetcher` unpacks their pages, and the
backend parses public requests. All run as `rene`, who has SSH keys and owns the services' files.

| Setting | What it stops |
|---|---|
| `ProtectHome=yes` | Reading `/home`, SSH keys included |
| `PrivateUsers=yes` | Reading the same, and other services' secrets, through `/proc/<pid>` of another `rene` process |
| `ProtectSystem=strict` | Writing anywhere but the unit's own directories |
| `NoNewPrivileges=yes` | `sudo` |
| `PrivateTmp=yes` | Reading or planting files in the shared `/tmp` |

- **The backend must not have `PrivateUsers=yes`.** Its deploy reads the database settings from
  `/proc/<pid>/environ` as `rene`, which that refuses. So another `rene` process still leads it to
  `/home`, and what must never be read is not `rene`'s at all: the database owner's password belongs to
  `dbbackup`.
- **Not `PrivatePIDs=yes`:** systemd 257 then kills the JVM at once instead of letting it stop.
- **Not covered:** a service's own credentials, the ports on loopback, and signals to other `rene`
  processes. The two browser sidecars, which are off, have no sandbox.

`imagemagick/policy.xml` is the layer before the scraper's sandbox: ImageMagick opens only the formats
that `ImageSignature` in news-scraper accepts, and writes only AVIF. A new format goes in both files.

## Restarts

- **Caddy restarts without a limit.** systemd's default gives up after five starts, so a crash that a
  reader can trigger would take the sites down for good.
- **`GOTRACEBACK=all`** prints the goroutine that caused a fatal error, not only the one that noticed it.
- **`TimeoutStopSec=180`** is longer than the backend's own waits when it stops.
- **`SuccessExitStatus=143`** is how a JVM ends after a normal stop.
