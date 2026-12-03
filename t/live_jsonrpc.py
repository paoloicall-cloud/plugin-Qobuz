#!/usr/bin/env python3
"""Live test of the playlist and favorites commands against a real Lyrion with the plugin and a Qobuz account.

    py -I t/live_jsonrpc.py --player <mac> --tracks <id,id,id,id,id> --foreign <playlist id> [--server URL]

It only changes things it creates itself, and puts everything back:
- playlists: only ones it creates, named "<prefix> ..." (default prefix "Morph prova"); all deleted at the end;
- favorites: only tracks/albums/artists that are not favorites before the test; removed right after;
- the foreign playlist (owned by someone else, not followed before the test) is followed and unfollowed again.
It stops if the account already has a playlist with the prefix, or if a favorite/follow it would add exists already.
At the end it compares favorites and playlists with what they were at the start.

Every step is printed with its result and the time it took (ms). Standard library only.
"""
import argparse
import json
import sys
import time
import urllib.request

results = []

# no system proxy for a local server (looking it up costs seconds per request on Windows)
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def rpc(server, player, cmd):
    body = json.dumps({"id": 1, "method": "slim.request", "params": [player, cmd]}).encode()
    t0 = time.perf_counter()
    with opener.open(urllib.request.Request(server + "/jsonrpc.js", body), timeout=60) as r:
        data = json.load(r)
    return data.get("result") or {}, (time.perf_counter() - t0) * 1000


def check(name, cond, detail="", ms=None):
    results.append((name, bool(cond)))
    t = f" [{ms:.0f} ms]" if ms is not None else ""
    print(f"{'PASS' if cond else 'FAIL'} {name}{t} {detail}".rstrip(), flush=True)
    return cond


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default="http://127.0.0.1:9000")
    ap.add_argument("--player", required=True)
    ap.add_argument("--tracks", required=True, help="5 Qobuz track ids, comma separated (not favorites)")
    ap.add_argument("--foreign", required=True, help="id of a public playlist of someone else, not followed")
    ap.add_argument("--prefix", default="Morph prova")
    a = ap.parse_args()
    S, P, PRE = a.server, a.player, a.prefix
    t = a.tracks.split(",")
    assert len(t) >= 5, "need 5 track ids"

    def q(*cmd, player=""):
        return rpc(S, player, ["qobuz", *cmd])

    def playlists():
        r, _ = q("playlists")
        return {str(p["playlist_id"]): p for p in r.get("playlists_loop", [])}

    def order(pid):
        r, _ = q("userplaylist", "tracks", f"playlist_id:{pid}")
        return [str(x["track_id"]) for x in r.get("tracks_loop", [])], r

    # --- start: what is there before ---------------------------------------------------------------------------
    v, ms = rpc(S, "", ["version", "?"])
    check("Lyrion answers", v.get("_version"), v.get("_version", ""), ms)
    favs0, ms = q("favorite", "ids")
    check("favorite ids before", favs0.get("status") == "ok", "", ms)
    pl0 = playlists()
    check("playlists before", pl0 is not None, f"{len(pl0)} playlists")
    if any(p["name"].startswith(PRE) for p in pl0.values()):
        sys.exit(f"the account already has a playlist starting with {PRE!r}: stop")
    for kind, ids in (("track", t[4:5]),):
        if set(ids) & set(favs0.get("track_ids", "").split(",")):
            sys.exit("the test track for favorites is already a favorite: choose another")
    if a.foreign in favs0.get("playlist_ids", "").split(","):
        sys.exit("the foreign playlist is already followed: choose another")

    # --- create ------------------------------------------------------------------------------------------------
    r, ms = q("userplaylist", "create", f"name:{PRE} 1", f"track_ids:{t[0]},{t[1]}")
    p1 = str(r.get("playlist_id", ""))
    check("create with 2 tracks", r.get("status") == "ok" and p1 and r.get("tracks_count") == 2 and r.get("owned") == 1,
          f"id {p1}, tracks {r.get('tracks_count')}, public {r.get('is_public')}", ms)
    check("create: private by default", r.get("is_public") == 0)
    o, _ = order(p1)
    check("create: tracks in order", o == [t[0], t[1]], str(o))
    check("create: listed in playlists", p1 in playlists())

    # --- update ------------------------------------------------------------------------------------------------
    r, ms = q("userplaylist", "update", f"playlist_id:{p1}", f"name:{PRE} 1 rinominata", "description:prova della descrizione", "public:1")
    check("update name, description, public", r.get("status") == "ok", json.dumps({k: r.get(k) for k in ("name", "description", "is_public", "error")}, ensure_ascii=False), ms)
    p = playlists().get(p1, {})
    check("update: name read back", p.get("name") == f"{PRE} 1 rinominata", p.get("name", ""))
    check("update: description read back", p.get("description") == "prova della descrizione", p.get("description", ""))
    check("update: public read back", p.get("is_public") == 1, str(p.get("is_public")))
    r, ms = q("userplaylist", "update", f"playlist_id:{p1}", "public:0")
    check("update back to private", r.get("status") == "ok" and playlists().get(p1, {}).get("is_public") == 0, "", ms)
    r, ms = q("userplaylist", "update", f"playlist_id:{p1}", "collaborative:1")
    check("update collaborative:1", r.get("status") == "ok", f"is_collaborative {r.get('is_collaborative')} {r.get('error', '')}", ms)
    r, ms = q("userplaylist", "update", f"playlist_id:{p1}", "collaborative:0")
    check("update collaborative:0", r.get("status") == "ok", f"is_collaborative {r.get('is_collaborative')} {r.get('error', '')}", ms)

    # --- add ---------------------------------------------------------------------------------------------------
    r, ms = q("userplaylist", "add", f"playlist_id:{p1}", f"track_ids:{t[2]},{t[3]}")
    check("add 2 tracks", r.get("status") == "ok" and r.get("added") == 2 and r.get("tracks_count") == 4, f"added {r.get('added')}, count {r.get('tracks_count')}", ms)
    r, ms = q("userplaylist", "add", f"playlist_id:{p1}", f"track_ids:{t[0]}")
    check("add a duplicate: skipped", r.get("status") == "ok" and r.get("added") == 0, f"added {r.get('added')}", ms)
    # one track already there and a new one: Qobuz alone would refuse both (409), the plugin adds the new one
    r, ms = q("userplaylist", "add", f"playlist_id:{p1}", f"track_ids:{t[1]},{t[4]}")
    check("add an old and a new track: the new one added", r.get("status") == "ok" and r.get("added") == 1,
          f"added {r.get('added')} {r.get('error', '')}", ms)
    r, ms = q("userplaylist", "remove", f"playlist_id:{p1}", f"track_ids:{t[4]}")
    check("remove it again", r.get("status") == "ok" and order(p1)[0] == [t[0], t[1], t[2], t[3]], "", ms)
    r, ms = q("userplaylist", "add", f"playlist_id:{p1}", f"track_ids:{t[0]}", "duplicates:1")
    check("add a duplicate with duplicates:1", r.get("status") == "ok" and r.get("added") == 1, f"added {r.get('added')}", ms)
    o, full = order(p1)
    check("add: order", o == [t[0], t[1], t[2], t[3], t[0]], str(o))
    album = full["tracks_loop"][0].get("album_id")
    before = len(o)
    r, ms = q("userplaylist", "add", f"playlist_id:{p1}", f"album_id:{album}", "duplicates:1")
    check("add a whole album", r.get("status") == "ok" and r.get("added", 0) > 0, f"album {album}: added {r.get('added')}", ms)
    album_count = r.get("added", 0)
    st, _ = rpc(S, P, ["status", "0", "100", "tags:u"])
    qobuz_in_queue = [x for x in st.get("playlist_loop", []) if str(x.get("url", "")).startswith("qobuz:")]
    r, ms = q("userplaylist", "add", f"playlist_id:{p1}", "queue:1", "duplicates:1", player=P)
    check("add the current queue", r.get("status") == "ok" and r.get("added") == len(qobuz_in_queue),
          f"queue: {len(st.get('playlist_loop', []))} entries, {len(qobuz_in_queue)} Qobuz; added {r.get('added')}, skipped {r.get('skipped')} {r.get('error', '')}", ms)

    # --- remove, move ------------------------------------------------------------------------------------------
    o, _ = order(p1)
    n = len(o)
    r, ms = q("userplaylist", "remove", f"playlist_id:{p1}", f"index:{n - 1}")
    o2, _ = order(p1)
    check("remove the last entry (index)", r.get("status") == "ok" and o2 == o[:-1], f"{n} -> {len(o2)}", ms)
    r, ms = q("userplaylist", "remove", f"playlist_id:{p1}", f"index:{','.join(str(i) for i in range(5, 5 + album_count))}")
    o3, _ = order(p1)
    check("remove the album's entries (index list)", r.get("status") == "ok" and o3 == o2[:5] + o2[5 + album_count:], f"{len(o2)} -> {len(o3)}", ms)
    r, ms = q("userplaylist", "remove", f"playlist_id:{p1}", "index:4")
    o4, _ = order(p1)
    check("remove the duplicate (index)", o4 == [t[0], t[1], t[2], t[3]] + o3[5:], str(o4), ms)
    o4 = o4[:4]
    # keep only t0..t3 for the moves
    if len(order(p1)[0]) > 4:
        q("userplaylist", "remove", f"playlist_id:{p1}", f"index:{','.join(str(i) for i in range(4, len(order(p1)[0])))}")
    o, _ = order(p1)
    check("4 tracks left for the moves", o == [t[0], t[1], t[2], t[3]], str(o))
    for frm, to, want in ((3, 0, [t[3], t[0], t[1], t[2]]),
                          (0, 3, [t[0], t[1], t[2], t[3]]),
                          (1, 2, [t[0], t[2], t[1], t[3]]),
                          (2, 1, [t[0], t[1], t[2], t[3]]),
                          (0, 2, [t[1], t[2], t[0], t[3]]),
                          (2, 0, [t[0], t[1], t[2], t[3]])):
        r, ms = q("userplaylist", "move", f"playlist_id:{p1}", f"index:{frm}", f"toindex:{to}")
        o, _ = order(p1)
        check(f"move {frm} -> {to}", r.get("status") == "ok" and o == want, f"got {o}", ms)
    r, ms = q("userplaylist", "remove", f"playlist_id:{p1}", f"track_ids:{t[1]}")
    o, _ = order(p1)
    check("remove by track_ids", r.get("status") == "ok" and t[1] not in o, str(o), ms)

    # --- someone else's playlist -------------------------------------------------------------------------------
    r, ms = q("userplaylist", "update", f"playlist_id:{a.foreign}", f"name:{PRE} non deve succedere")
    check("rename someone else's playlist: refused", r.get("status") == "error", r.get("error", ""), ms)
    r, ms = q("userplaylist", "add", f"playlist_id:{a.foreign}", f"track_ids:{t[0]}")
    check("add to someone else's playlist: refused", r.get("status") == "error", r.get("error", ""), ms)
    r, ms = q("userplaylist", "subscribe", f"playlist_id:{a.foreign}")
    check("follow someone else's playlist", r.get("status") == "ok", r.get("error", ""), ms)
    s, ms2 = q("favorite", "status", "type:playlist", f"id:{a.foreign}")
    check("followed: favorite status 1", s.get("favorite") == 1, "", ms2)
    r, ms = q("userplaylist", "unsubscribe", f"playlist_id:{a.foreign}")
    s, _ = q("favorite", "status", "type:playlist", f"id:{a.foreign}")
    check("unfollow", r.get("status") == "ok" and s.get("favorite") == 0, r.get("error", ""), ms)
    r, ms = q("favorite", "add", f"playlist_ids:{a.foreign}")
    s, _ = q("favorite", "status", "type:playlist", f"id:{a.foreign}")
    check("favorite add playlist_ids (= follow)", r.get("status") == "ok" and s.get("favorite") == 1, "", ms)
    r, ms = q("favorite", "remove", f"playlist_ids:{a.foreign}")
    s, _ = q("favorite", "status", "type:playlist", f"id:{a.foreign}")
    check("favorite remove playlist_ids (= unfollow)", r.get("status") == "ok" and s.get("favorite") == 0, "", ms)

    # --- favorites: track, album, artist ------------------------------------------------------------------------
    _, full = order(p1)
    tr = t[4]
    r, ms = q("favorite", "add", f"track_ids:{tr}")
    s, _ = q("favorite", "status", "type:track", f"id:{tr}")
    check("favorite add track", r.get("status") == "ok" and s.get("favorite") == 1, "", ms)
    r, ms = q("favorite", "remove", f"track_ids:{tr}")
    s, _ = q("favorite", "status", "type:track", f"id:{tr}")
    check("favorite remove track", r.get("status") == "ok" and s.get("favorite") == 0, "", ms)
    albums0 = favs0.get("album_ids", "").split(",")
    alb = next((x.get("album_id") for x in full.get("tracks_loop", []) if str(x.get("album_id")) not in albums0), None)
    if alb:
        r, ms = q("favorite", "add", f"album_ids:{alb}")
        s, _ = q("favorite", "status", "type:album", f"id:{alb}")
        check("favorite add album", r.get("status") == "ok" and s.get("favorite") == 1, str(alb), ms)
        r, ms = q("favorite", "remove", f"album_ids:{alb}")
        s, _ = q("favorite", "status", "type:album", f"id:{alb}")
        check("favorite remove album", r.get("status") == "ok" and s.get("favorite") == 0, "", ms)

    # --- create from the queue, delete ------------------------------------------------------------------------
    r, ms = q("userplaylist", "create", f"name:{PRE} 2 dalla coda", "queue:1", player=P)
    p2 = str(r.get("playlist_id", ""))
    check("create from the queue", r.get("status") == "ok" and r.get("tracks_count") == len(qobuz_in_queue), f"id {p2}, tracks {r.get('tracks_count')}", ms)
    for pid in (p1, p2):
        if pid:
            r, ms = q("userplaylist", "delete", f"playlist_id:{pid}")
            check(f"delete {pid}", r.get("status") == "ok", r.get("error", ""), ms)
    r, ms = q("userplaylist", "tracks", f"playlist_id:{p1}")
    check("deleted playlist can't be read", r.get("status") == "error", r.get("error", ""), ms)

    # --- everything as before ---------------------------------------------------------------------------------
    favs1, _ = q("favorite", "ids")
    same = all(sorted(favs0.get(k, "").split(",")) == sorted(favs1.get(k, "").split(",")) for k in ("album_ids", "track_ids", "artist_ids", "playlist_ids"))
    check("favorites as before", same)
    pl1 = playlists()
    check("playlists as before", set(pl1) == set(pl0) and all(pl1[k]["name"] == pl0[k]["name"] for k in pl0), f"{len(pl0)} -> {len(pl1)}")

    failed = [n for n, ok in results if not ok]
    print(f"\n{len(results) - len(failed)}/{len(results)} PASS" + (f"; FAIL: {failed}" if failed else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
