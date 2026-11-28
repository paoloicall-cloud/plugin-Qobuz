# Qobuz plugin search: paging approaches compared

Bench for https://github.com/LMS-Community/plugin-Qobuz/pull/145.

Four versions of the plugin were loaded into Lyrion 9.1.1 (source tree, outside a running server) and given the same
requests the Morph app makes, 30 times each:

- **3.7.4**: the current release.
- **our PRs**: #145, #146 and #147 together (`variant-our-prs.patch`): the list always starts at offset 0 and a
  larger page is requested when needed.
- **exact limit + offset + refill**: `variant-offset-paging.patch`. Asks for exactly `quantity` results at
  `offset = index`, caps the limit at 200 and, when items are filtered out, fetches the next page of the same size.
  Cache 300 s, short comments.
- **exact limit + offset, no refill**: the same, but a short page is returned as it is.

Qobuz is faked at the network level (`Slim::Networking::SimpleAsyncHTTP`): instant answers shaped like
`catalog/search` and `artist/get`, with realistic sizes, honouring `limit` and `offset`, 300 results available.
Everything else is the real plugin code: `API::search`, `_get`, album/track pre-caching, artist pictures, cache, menu
items. XMLBrowser's slicing is imitated (`index - j`, `quantity + j`, then `offset`/`total`). JSON::XS is replaced by a
`Storable::dclone` of the decoded structure; the cache serialises with Storable like DbCache, without the SQLite write.

In the fake data, 1 playlist in 7 is empty and 2 tracks in 5 are by another performer, so the filters have work to do.
Times are CPU time on a PC; a phone is roughly 10–15× slower. A real Qobuz request takes about 0.5–0.6 s on a phone,
which these numbers don't include.

## Columns

- `Qobuz requests N (limit@offset ...)`: `catalog/search` calls, in the order they are made (each one waits for the
  previous one).
- `artist/get`: picture lookups queued by the search.
- `cold median`: one read with an empty cache. `from cache median`: the same read right after.
- `SCROLL`: the whole list read page by page like XMLBrowser does, compared with the full list (no `index`/`quantity`):
  duplicated items, items never shown, items at a different position.

## Run

```
perl bench.pl <slimserver dir> <dir containing Plugins/Qobuz> <name> [runs]
```

`Finti.pm` provides minimal stand-ins for the `Slim::*` modules so the plugin loads outside a server. Comments in the
script are in Italian, sorry.
