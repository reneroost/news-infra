# The edge

## Requests from other websites

A browser attaches a cached basic-auth password to any site's form, script or image request, and the
scraper and the diagnostics start jobs and delete files on such requests. So both answer `403` to
`Sec-Fetch-Site: cross-site`, which a page cannot change.

- **Still works:** curl, typed addresses, bookmarks, the services' own pages, links from
  `mostreadnews.com`.
- **Stops working:** a link from any other website, `mostreadnews.ee` included. Type the address.
- **Not covered:** Safari before 16.4, which sends no such header, and a script on `mostreadnews.com`.

`my-bookmarks` does not have the rule. It serves a bookmark-sync extension over WebDAV, and what its
clients send is not tested. It needs it less: the methods that change files there require a CORS
preflight, which carries no password.

## The cache

Souin, through [`cache-handler`](https://github.com/caddyserver/cache-handler), with the
[Otter](https://github.com/darkweak/storages/tree/main/otter) store. Only a response with its own
`Cache-Control` is stored.

- **The store is bounded.** The key contains the raw query string, and the Workers forward any, so
  anyone can mint keys. Souin's own store never evicts. Otter holds 10,000 entries, about 5,000
  responses or 100–250 MB.
- **Surrogate keys are off.** Souin would index every response by tag, in one string that is never
  trimmed and is rewritten under a global lock: 1.3 GB within seconds in a load test, against 200 MB
  without. Nothing here purges by tag.
- **Everything expires at once,** at the backend's refresh minute, :15. Request coalescing is what
  spares Postgres: readers who miss the same key share one request. Never set `disable_coalescing`.
- **Stale on error.** While the backend fails or restarts, an expired body is served for as long as the
  backend's `stale-if-error` (`app.cache.stale-if-error`) and `stale` here both allow. This works only
  in the patched build.
- **Souin gives up on the backend after 10 s** and answers `504`, whatever the backend was doing. Raise
  `timeout.backend` before an endpoint gets that slow.

Not used:

- `stale-while-revalidate`: Souin honours it only for a request with `max-stale`, and Cloudflare and
  browsers would serve last hour's data past :15.
- `key { sort_query }`: it also sorts the values of a repeated parameter, which is right only while
  every such parameter is a set.

## The patches

Each file's header describes the bug. They are applied in the order of their numbers.

| Patch | Without it |
|---|---|
| `souin-…-1-wait-for-upstream-on-cancel` | A reader who cancels a request can crash Caddy |
| `souin-…-2-send-the-revalidated-response-once` | The first answer after an expired key is two bodies in one |
| `souin-…-3-share-a-coalesced-5xx-response` | A burst of readers on a failing backend gets empty `200`s |
| `storages-otter-…-keep-the-body-through-stale` | The body is gone at `max-age`, so nothing stale is ever served |

**Never ship the Otter patch without Souin patch 2:** it is the stale body that makes that bug reachable.
