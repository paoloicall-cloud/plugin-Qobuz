# Changelog

## Unreleased

Search paging reworked as asked in the review of LMS-Community/plugin-Qobuz#145.

- Qobuz is only asked for pages of the same size (50, with `offset`), never for a larger page from the start. The
  limit of `API::search` is capped to what Qobuz allows (500).
- Every page is cached on its own (query, type, limit, offset): scrolling never asks for a page twice.
- The client's slice is taken from the filtered results, reading the cached pages from the first one and asking for
  the next page only while there aren't enough items. Items left out (empty playlists, other artists' songs and
  releases, AI releases when hidden) no longer shift the indexes: no duplicates and no gaps while scrolling.
- Menu items (and artist picture lookups) are built only for the slice shown.
- A failed search request is no longer cached as an empty page for an hour.
- A search without a type shows the four folders (releases, artists, songs, playlists).
- Looking up a library artist by name on Qobuz reads only the first page of results.
- Tests: `t/search.t` (98 checks), with a fake Qobuz which honours `limit` and `offset`. Live on a test Lyrion
  (127.0.0.2): "love" releases, artists, songs, playlists and Radiohead's songs, 4 requests of 50 each, the
  scrolled list equal to the whole list.

## 99.1.3-morph — 2026-12-03

Seeking inside a Qobuz FLAC track no longer stops it. In 99.1.2-morph (and the copy in Morph PC 2.1.8) every seek
stopped the track, 16/44.1 and 24/48 alike.

- Lyrion reads the status line and the headers of the stream one byte at a time with `sysreadline`. For an https
  stream that read goes through the plugin's own `sysread` (IO::Socket::SSL ties the handle to it), and 99.1.2 was
  already looking for the FLAC frame there: it dropped "HTTP/1.1 206 Partial Content" with the bytes before the
  frame, Lyrion got "fLaC..." as the response code, logged "stream failed to open" and stopped. Seen on Morph PC
  with "Chacruna" (24/48, 224 s and 60 s) and "Strobe" (16/44.1, 150 s), 03/12/2026. The tests of 99.1.2 read the
  body only, so they did not see it.
- Now `sysread` looks for frames only in the body, once `parseHeaders` has run.
- While looking for the frame, `sysread` reads everything the server has already sent in one call (at most 8 MB or
  0.2 s). Lyrion asks again only 0.4 s after an EINTR, for 32 kB at most: one read per call went through about
  40 kB/s, and a seek between two seek points stayed silent for many seconds. On Morph PC the track now plays again
  1.7 to 3.5 s after the seek (9 seeks in "Chacruna" and "Strobe").
- A server that ignores the range asked for (200 and the whole file, or a range from earlier) no longer makes the
  search start before the seek point: the bytes before it are dropped first.
- The signed CDN link works for one hour (`etsp`, then "410 Gone"), and Lyrion opens it again only to seek: a seek
  more than an hour after the track started (a long pause, a long work) stopped the track. While the track is the
  one playing or streaming, a new link in the same Qobuz format is now asked for 5 minutes before the old one ends.
- Tests: `t/seek.t` (190 checks): the stream is opened as Lyrion does it (status line and headers byte by byte,
  then the body); a FLAC made by the test in 16/44.1 and in 24/48; the real header of "Chacruna" (24/48);
  range ignored; a socket that gets data in bursts (audio after 2-3 calls of Lyrion, not 20-30); renewal of the
  link. The 99.1.2 code fails 69 of them before stopping on the functions it does not have.

## 99.1.2-morph — 2026-12-03

Seeking inside a FLAC track lands where it was asked, and the time shown is where the audio really is.

- Lyrion seeks in a remote FLAC at "average bitrate x time" bytes. FLAC has no constant bitrate: in "Strobe"
  (Deadmau5, quiet intro) asking for 150 s gave audio from 193.4 s, asking for 400 s gave 424.6 s, while Lyrion
  showed 150 and 400 (frame numbers read in the proxied stream, 03/12/2026).
- The FLAC header read in `getNextTrack` now keeps STREAMINFO and SEEKTABLE (`_flacSeekInfo`). `getSeekData` starts
  at the last seek point at or before the asked time (Qobuz files have one every 10 s), then `sysread` drops whole
  frames up to the one holding the asked sample and sets the shown time (`startOffset`) to that frame, exact to the
  sample. Frames are never changed. Without a seek table Lyrion's average bitrate is still used, but the shown time
  becomes the real one.
- For Morph PC (player model `morphpc`) a FLAC header with the number of samples left goes in front of the first
  frame, so its decoder knows the length of what is left; other players get the frames as before.
- `parseDirectHeaders`: after a seek, the length of the whole file (`Content-Range`) was divided by the time left,
  which made the bitrate (and the next seek) wrong; now whole length with whole duration, length left with time left.
- Tests: `t/seek.t` (69 checks, no network): the real header of "Strobe", and a FLAC made by the test with a quiet
  intro, read through `sysread` in chunks of random size, a fake frame header hidden in the audio, mp3 untouched.
  `t/lib/LMSMock.pm` loads Lyrion's real `Slim::Utils::Errno`.

## 99.1.1-morph — 2026-12-03

Broken streams from the Qobuz CDN no longer leave the player waiting forever (same code in the official plugin).

- The CDN sometimes answers with the full `Content-Length`, sends a few bytes and closes. The FLAC header check in
  `getNextTrack` waited for 32 kB that never came: `parseFlacHeader` asked for more data, Lyrion saw the end of the
  body but there was no `onBody`, so neither callback ran and the player stayed in "Getting stream info…".
- Now the header check has `onBody` (end of the stream or no more data), a connection/read timeout (10 s) and an
  overall deadline (15 s), and calls back exactly once.
- When the header can't be read, the track is asked again in the next lower format (27 → 7 → 6 → 5, below what
  Qobuz really gave), and the broken link is dropped from the cache. A `.flac` track that ends up in mp3 is opened
  as mp3 (`formatOverride`). If Qobuz refuses the lower format, `getNextTrack` fails and Lyrion skips the track.
- `API::getFileUrl` / `getFileInfo` take an optional format id. Signed links are masked in the log.
- Tests: `t/truncated.t`, Lyrion's real HTTP client against fake CDN servers (1 byte then close, silent, one byte
  at a time, nothing listening, good).

## 99.1.0-morph — 2026-12-02

Playlist and favorites management (new file `Manage.pm`, calls added to `API.pm`, a few hooks in `Plugin.pm`,
strings in EN, DE, FR, IT).

- Menus: create a playlist (empty, from the queue, with a track or a release), rename, change description,
  make public/private, add the queue, move and remove tracks, delete; follow/unfollow other people's playlists.
- CLI / JSON-RPC: `qobuz playlists`, `qobuz userplaylist tracks|create|update|delete|add|remove|move|subscribe|unsubscribe`,
  `qobuz favorite ids|status|add|remove` (see README).
- `API.pm`: `getPlaylist`, `createPlaylist`, `updatePlaylist`, `deletePlaylist`, `addPlaylistTracks`,
  `deletePlaylistTracks`, `movePlaylistTracks`, `subscribePlaylist`, `unsubscribePlaylist`; `_get` can pass on
  the error message of Qobuz (`_errorDetails`); `favorite/create` and `favorite/delete` use it; `getUserPlaylists`
  takes extra arguments (to forget the cached list).
- Adding tracks leaves out those already in the playlist (unless `duplicates:1`) before calling Qobuz: with
  `no_duplicate=true` Qobuz refuses the whole request ("409 Conflict") as soon as one track is there already.
- Moving tracks: Qobuz's `insert_before` counts from 1, in the playlist as it is before the move.
- "My Playlists" lists your own empty playlists too.
- New command `qobuz trackdetails urls:…`: duration, bits, sample rate and format of a list of tracks, from the
  cache only (`items` leaves these fields out). The track cache keeps `maxBitDepth` and `maxSampleRate`.
- Tests: `t/manage.t` (fake Qobuz), `t/live_jsonrpc.py` (real LMS and account).

## 99.0.1-morph — 2026-11-28

- Artist's songs: only fetch as many results as the browser asks for.
- Artist pictures: look up the picture only, without the artist's albums.

## 99.0.0-morph — 2026-11-28

Based on 3.7.4 (LMS-Community/plugin-Qobuz e080278).

- Search: only fetch as many results as the browser asks for (upstream PR 145).
- Search: only look up pictures of the artists on the requested page (upstream PR 146).
- Search: keep a single cached copy of the results (upstream PR 147).

Also included: upstream fix b6bb866 (keep album bit depth and sample rate in `_precacheAlbum`, upstream PR 149).

Version numbers start at 99 so that LMS never replaces this fork with an older official release.
