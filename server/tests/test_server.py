import json
import sqlite3
import subprocess
import wave
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from mutagen.id3 import ID3

from spot import app as server_app
from spot import auth, search
from spot.app import app


def write_wav(path, seconds=1):
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as f:
        f.setnchannels(1)
        f.setsampwidth(2)
        f.setframerate(8000)
        f.writeframes(b"\0\0" * 8000 * seconds)


def make_mp3(path, seconds=2):
    subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"sine=duration={seconds}", str(path)],
        check=True,
    )
    return path


@pytest.fixture
def music(tmp_path, monkeypatch):
    monkeypatch.setenv("SPOT_DATA_DIR", str(tmp_path / "data"))
    monkeypatch.setenv("SPOT_MUSIC_DIR", str(tmp_path / "music"))
    write_wav(tmp_path / "music" / "Some Artist - Some Song.wav", seconds=2)
    return tmp_path / "music"


@pytest.fixture
def client(music):
    with TestClient(app) as c:
        auth.set_user("me", "correct horse")
        yield c


@pytest.fixture
def authed(client):
    r = client.post("/api/login", json={"username": "me", "password": "correct horse"})
    client.headers["Authorization"] = f"Bearer {r.json()['token']}"
    return client


def test_bad_logins_rejected(client):
    for username, password in [("me", "wrong"), ("nobody", "correct horse")]:
        r = client.post("/api/login", json={"username": username, "password": password})
        assert r.status_code == 401


def test_everything_needs_login(client):
    assert client.get("/api/songs").status_code == 401
    assert client.get("/api/songs/1/stream").status_code == 401
    assert client.get("/api/songs/1/cover").status_code == 401
    assert client.put("/api/songs/1/cover", content=b"x").status_code == 401
    assert client.post("/api/scan").status_code == 401
    assert client.get("/api/songs", headers={"Authorization": "Bearer nope"}).status_code == 401


def test_song_list(authed):
    [song] = authed.get("/api/songs").json()
    assert (song["title"], song["artist"]) == ("Some Song", "Some Artist")
    assert song["duration"] == pytest.approx(2)


def test_stream_full_and_range(authed, music):
    data = next(music.iterdir()).read_bytes()
    url = f"/api/songs/{authed.get('/api/songs').json()[0]['id']}/stream"
    full = authed.get(url)
    assert full.status_code == 200 and full.content == data
    part = authed.get(url, headers={"Range": "bytes=100-199"})
    assert part.status_code == 206 and part.content == data[100:200]
    assert authed.get("/api/songs/999/stream").status_code == 404


def test_scan_adds_and_removes(authed, music):
    old = next(music.iterdir())
    write_wav(music / "album" / "New.wav")
    (music / "notes.txt").write_text("ignored")
    (music / "broken.mp3").write_bytes(b"not audio")
    old.unlink()
    assert authed.post("/api/scan").json() == {"total": 2, "updated": 2, "removed": 1}
    assert authed.post("/api/scan").json()["updated"] == 0
    assert [s["title"] for s in authed.get("/api/songs").json()] == ["broken", "New"]


def test_logout_and_password_change_end_sessions(authed):
    auth.set_user("me", "new password")
    assert authed.get("/api/songs").status_code == 401
    r = authed.post("/api/login", json={"username": "ME", "password": "new password"})
    authed.headers["Authorization"] = f"Bearer {r.json()['token']}"
    assert authed.post("/api/logout").status_code == 204
    assert authed.get("/api/songs").status_code == 401


def test_signup_only_works_once(music):
    with TestClient(app) as c:
        me = {"username": "me", "password": "correct horse"}
        assert c.post("/api/signup", json=me | {"password": "short"}).status_code == 400
        token = c.post("/api/signup", json=me).json()["token"]
        assert c.get("/api/songs", headers={"Authorization": f"Bearer {token}"}).status_code == 200
        assert c.post("/api/login", json=me).status_code == 200
        other = {"username": "stranger", "password": "long enough"}
        assert c.post("/api/signup", json=other).status_code == 403
        assert c.post("/api/login", json=other).status_code == 401


def test_upload(authed, music, tmp_path):
    mp3 = make_mp3(tmp_path / "x.mp3")
    params = {"title": "../Up/Down?", "artist": "Déjà", "album": "LP", "source_id": "abc_-123"}
    ids = set()
    for _ in range(2):  # adding the same song again must not duplicate it
        r = authed.post("/api/songs", params=params, content=mp3.read_bytes())
        assert r.status_code == 201
        ids.add(r.json()["id"])
    assert len(ids) == 1
    songs = [s for s in authed.get("/api/songs").json() if s["artist"] == "Déjà"]
    assert [(s["title"], s["album"]) for s in songs] == [("../Up/Down?", "LP")]
    assert songs[0]["duration"] == pytest.approx(2, abs=0.1)
    assert len(list((music / "downloads").iterdir())) == 1

    assert authed.post("/api/songs", params=params, content=b"nope").status_code == 400
    bad_id = params | {"source_id": "../x"}
    assert authed.post("/api/songs", params=bad_id, content=b"").status_code == 422
    assert len(list((music / "downloads").iterdir())) == 1
    del authed.headers["Authorization"]
    assert authed.post("/api/songs", params=params, content=b"").status_code == 401


def test_covers(authed, music, tmp_path):
    mp3 = make_mp3(tmp_path / "c.mp3")
    params = {"title": "Cov", "artist": "Art", "source_id": "cov_1"}
    song_id = authed.post("/api/songs", params=params, content=mp3.read_bytes()).json()["id"]
    assert authed.get(f"/api/songs/{song_id}/cover").status_code == 404

    jpeg = b"\xff\xd8\xff" + b"fake" * 100
    assert authed.put(f"/api/songs/{song_id}/cover", content=b"not an image").status_code == 400
    assert authed.put(f"/api/songs/{song_id}/cover", content=jpeg).status_code == 204
    r = authed.get(f"/api/songs/{song_id}/cover")
    assert r.status_code == 200 and r.content == jpeg
    assert r.headers["content-type"] == "image/jpeg"

    # The audio and the library entry survive the cover being added.
    assert authed.get(f"/api/songs/{song_id}/stream").status_code == 200
    [song] = [s for s in authed.get("/api/songs").json() if s["id"] == song_id]
    assert song["duration"] == pytest.approx(2, abs=0.1)

    # A second upload replaces the first instead of adding another picture.
    png = b"\x89PNG\r\n\x1a\n" + b"x" * 20
    assert authed.put(f"/api/songs/{song_id}/cover", content=png).status_code == 204
    r = authed.get(f"/api/songs/{song_id}/cover")
    assert r.headers["content-type"] == "image/png" and r.content == png

    too_big = b"\xff\xd8\xff" + b"0" * (2 * 1024 * 1024)
    assert authed.put(f"/api/songs/{song_id}/cover", content=too_big).status_code == 413
    assert authed.get("/api/songs/9999/cover").status_code == 404

    # Songs that were not uploaded by the app have no cover, and can't be given one.
    wav = next(s for s in authed.get("/api/songs").json() if s["title"] == "Some Song")
    assert authed.get(f"/api/songs/{wav['id']}/cover").status_code == 404
    assert authed.put(f"/api/songs/{wav['id']}/cover", content=jpeg).status_code == 400


def test_cover_survives_rescan(authed, music, tmp_path):
    mp3 = make_mp3(tmp_path / "r.mp3")
    params = {"title": "Re", "artist": "Scan", "source_id": "rescan_1"}
    song_id = authed.post("/api/songs", params=params, content=mp3.read_bytes()).json()["id"]
    jpeg = b"\xff\xd8\xff" + b"ok" * 10
    authed.put(f"/api/songs/{song_id}/cover", content=jpeg)
    authed.post("/api/scan")
    assert authed.get(f"/api/songs/{song_id}/cover").content == jpeg


THUMB = "https://lh3.googleusercontent.com/x=w226-h226-l90-rj"
SHARP_THUMB = "https://lh3.googleusercontent.com/x=w544-h544-l90-rj"


class FakeYTMusic:
    """Two results per search: a live version first, then the studio one."""

    def search(self, query, filter, limit):
        if filter == "videos":
            return [{"videoId": "studio", "title": "dup", "duration_seconds": 200}]
        thumbs = [
            {"url": "https://lh3.googleusercontent.com/x=w60-h60-l90-rj", "width": 60, "height": 60},
            {"url": THUMB, "width": 226, "height": 226},
        ]
        return [
            {
                "videoId": "live",
                "title": query,
                "artists": [{"name": "A"}],
                "duration_seconds": 300,
                "thumbnails": thumbs,
            },
            {
                "videoId": "studio" if "Two" not in query else "studio2",
                "title": query,
                "artists": [{"name": "A"}, {"name": "B"}],
                "album": {"name": "LP"},
                "duration_seconds": 200,
                "thumbnails": thumbs,
            },
            {"videoId": None, "title": "unavailable"},
        ]

    def get_song(self, video_id):
        details = {
            "title": "T",
            "author": "A - Topic",
            "lengthSeconds": "61",
            "thumbnail": {"thumbnails": [{"url": "https://i.ytimg.com/vi/x/hq.jpg"}]},
        }
        return {"videoDetails": details if video_id == "aqz-KE-bpKQ" else None}


def spotify_page(monkeypatch, entity):
    data = json.dumps({"props": {"pageProps": {"state": {"data": {"entity": entity}}}}})
    page = SimpleNamespace(
        content=f'<script id="__NEXT_DATA__" type="application/json">{data}</script>'.encode()
    )
    monkeypatch.setattr(search.requests.Session, "get", lambda *a, **k: page)


@pytest.fixture
def fake_yt(monkeypatch):
    monkeypatch.setattr(search, "_ytmusic", FakeYTMusic)


def test_search_by_name(authed, fake_yt):
    r = authed.get("/api/search", params={"q": "song"}).json()
    assert r["collection"] is False
    assert [s["id"] for s in r["songs"]] == ["live", "studio"]
    assert r["songs"][1] == {
        "id": "studio",
        "title": "song",
        "artist": "A, B",
        "album": "LP",
        "duration": 200,
        "cover": SHARP_THUMB,
    }


def test_search_by_youtube_link(authed, fake_yt):
    for link in [
        "https://youtu.be/aqz-KE-bpKQ?si=x",
        "https://m.youtube.com/watch?app=desktop&v=aqz-KE-bpKQ",
        "Look: https://youtube.com/shorts/aqz-KE-bpKQ",
    ]:
        [song] = authed.get("/api/search", params={"q": link}).json()["songs"]
        assert (song["id"], song["artist"], song["duration"]) == ("aqz-KE-bpKQ", "A", 61)
    r = authed.get("/api/search", params={"q": "https://youtu.be/xxxxxxxxxxx"})
    assert r.status_code == 502 and "not available" in r.json()["detail"]


def test_search_by_spotify_link(authed, fake_yt, monkeypatch):
    track = {"name": "One", "artists": [{"name": "A"}], "duration": 201000}
    spotify_page(monkeypatch, track)
    url = "https://open.spotify.com/intl-de/track/abc?si=1"
    songs = authed.get("/api/search", params={"q": url}).json()["songs"]
    assert [s["id"] for s in songs] == ["studio", "live"]  # the right length comes first
    assert authed.get("/api/search", params={"q": url}).json()["best_match"] is True

    tracks = [
        {"title": t, "subtitle": "A,\xa0B", "duration": 200000} for t in ("One", "Two", "One")
    ]
    spotify_page(monkeypatch, {"name": "The Album", "trackList": tracks})
    r = authed.get("/api/search", params={"q": "https://open.spotify.com/album/abc"}).json()
    assert r["collection"] is True
    assert [(s["id"], s["title"], s["artist"], s["album"]) for s in r["songs"]] == [
        ("studio", "One", "A, B", "The Album"),
        ("studio2", "Two", "A, B", "The Album"),
    ]
    r = authed.get("/api/search", params={"q": "https://open.spotify.com/artist/abc"})
    assert r.status_code == 502


def test_several_spotify_track_links(authed, monkeypatch):
    names = {"1" * 22: "One", "2" * 22: "Two", "3" * 22: "Three"}

    def get(self, url, timeout=None):
        name = names.get(url.split("/")[-1])
        entity = {"name": name, "artists": [{"name": "A"}], "duration": 200000}
        state = {"data": {"entity": entity}} if name else None
        data = json.dumps({"props": {"pageProps": {"state": state}}})
        return SimpleNamespace(content=f'<script id="__NEXT_DATA__">{data}</script>'.encode())

    def fake_search(q, kind):
        if "Three" in q:
            raise ValueError("YouTube rejected this one")
        return [{"id": q, "title": q, "artist": "", "album": "", "duration": 200, "cover": None}]

    monkeypatch.setattr(search.requests.Session, "get", get)
    monkeypatch.setattr(search, "_search", fake_search)
    # Joined without spaces, as a one-line text field does, and with a repeat.
    links = [f"https://open.spotify.com/track/{c * 22}" for c in "12341"]
    r = authed.get("/api/search", params={"q": "".join(links)}).json()
    assert r["collection"] is True
    assert [s["title"] for s in r["songs"]] == ["One", "Two"]
    assert r["missing"] == ["Three", "link 4"]

    # A GET request has no room for this many.
    many = "".join(links) + "".join(f"https://open.spotify.com/track/{n:022}" for n in range(1500))
    r = authed.post("/api/search", json={"q": many})
    assert r.status_code == 200 and len(r.json()["missing"]) == 1502


def test_whole_spotify_playlist(authed, monkeypatch):
    tracks = [(f"Song {n}", "A", 200.0) for n in range(450)]
    monkeypatch.setattr(search.spotify_page, "playlist_tracks", lambda _: tracks)
    monkeypatch.setattr(
        search,
        "_search",
        lambda q, kind: [
            {"id": q, "title": q, "artist": "", "album": "", "duration": 200, "cover": None}
        ],
    )
    query = {"q": "https://open.spotify.com/playlist/abc?si=1"}
    r = authed.post("/api/search", json=query).json()
    assert [s["title"] for s in r["songs"]] == [t[0] for t in tracks]
    assert not r.get("partial")


def test_playlist_falls_back_to_embed_page(authed, fake_yt, monkeypatch):
    tracks = [
        {"title": "One", "subtitle": "A", "duration": 200000},
        {"title": "", "subtitle": "", "duration": 0},
    ]

    def broken(_):
        raise RuntimeError("layout changed")

    monkeypatch.setattr(search.spotify_page, "playlist_tracks", broken)
    spotify_page(monkeypatch, {"name": "Mix", "trackList": tracks})
    query = {"q": "https://open.spotify.com/playlist/abc"}
    r = authed.get("/api/search", params=query).json()
    assert [s["title"] for s in r["songs"]] == ["One"]
    assert r["missing"] == []
    assert r["partial"] is True


def test_search_errors(client, authed, monkeypatch):
    def broken():
        raise KeyError("layout changed")

    monkeypatch.setattr(search, "_ytmusic", broken)
    r = authed.get("/api/search", params={"q": "song"})
    assert r.status_code == 502 and "Search failed" in r.json()["detail"]
    del authed.headers["Authorization"]
    assert authed.get("/api/search", params={"q": "song"}).status_code == 401


def test_playlists_crud_and_move(authed):
    song_id = authed.get("/api/songs").json()[0]["id"]
    p1 = authed.post("/api/playlists", json={"name": "Gym"}).json()
    p2 = authed.post("/api/playlists", json={"name": "Chill"}).json()
    assert [p["name"] for p in authed.get("/api/playlists").json()] == ["Chill", "Gym"]

    assert authed.post(f"/api/playlists/{p1['id']}/songs", json={"song_id": song_id}).status_code == 204
    # Adding twice is idempotent.
    assert authed.post(f"/api/playlists/{p1['id']}/songs", json={"song_id": song_id}).status_code == 204
    assert [s["id"] for s in authed.get(f"/api/playlists/{p1['id']}/songs").json()] == [song_id]

    # Move from p1 to p2.
    r = authed.post(
        f"/api/playlists/{p1['id']}/songs/{song_id}/move",
        json={"to_playlist_id": p2["id"]},
    )
    assert r.status_code == 204
    assert authed.get(f"/api/playlists/{p1['id']}/songs").json() == []
    assert [s["id"] for s in authed.get(f"/api/playlists/{p2['id']}/songs").json()] == [song_id]

    # Rename and delete.
    renamed = authed.patch(f"/api/playlists/{p2['id']}", json={"name": "Late Night"}).json()
    assert (renamed["name"], renamed["song_count"]) == ("Late Night", 1)
    assert authed.delete(f"/api/playlists/{p2['id']}/songs/{song_id}").status_code == 204
    assert authed.get(f"/api/playlists/{p2['id']}/songs").json() == []
    assert authed.delete(f"/api/playlists/{p1['id']}").status_code == 204
    assert [p["name"] for p in authed.get("/api/playlists").json()] == ["Late Night"]


def upload_song(authed, tmp_path, source_id="edit_1"):
    mp3 = make_mp3(tmp_path / f"{source_id}.mp3", seconds=5)
    params = {"title": "Old", "artist": "Band", "album": "LP", "source_id": source_id}
    song_id = authed.post("/api/songs", params=params, content=mp3.read_bytes()).json()["id"]
    return song_id, params, mp3


def get_song(authed, song_id):
    return next(s for s in authed.get("/api/library").json()["songs"] if s["id"] == song_id)


def audio_bytes(path):
    """The sound in an MP3, without its tags."""
    return path.read_bytes()[ID3(path).size :]


def test_edit_song(authed, music, tmp_path):
    song_id, params, mp3 = upload_song(authed, tmp_path)
    url = f"/api/songs/{song_id}"
    jpeg = b"\xff\xd8\xff" + b"art" * 10
    before = get_song(authed, song_id)
    authed.put(f"{url}/cover", content=jpeg)
    covered = get_song(authed, song_id)
    assert covered["version"] > before["version"]

    [path] = (music / "downloads").iterdir()
    audio = audio_bytes(path)
    edit = {"title": " Déjà ", "artist": "", "album": "", "trim_start": 1.5, "trim_end": 4}
    assert authed.patch(url, json=edit).status_code == 204
    # A scan must keep the edit, and must not mistake it for new audio.
    assert authed.post("/api/scan").json()["updated"] == 0
    song = get_song(authed, song_id)
    assert (song["title"], song["artist"], song["album"]) == ("Déjà", "Unknown artist", "")
    assert song["duration"] == before["duration"]
    assert (song["trim_start"], song["trim_end"]) == (1.5, 4)
    assert song["version"] > covered["version"]
    # The audio is untouched, so devices must not download it again.
    assert song["audio_version"] == before["audio_version"]
    assert audio_bytes(path) == audio
    assert authed.get(f"{url}/cover").content == jpeg

    # The trim can be undone.
    assert authed.patch(url, json=edit | {"trim_start": 0, "trim_end": None}).status_code == 204
    whole = get_song(authed, song_id)
    assert (whole["trim_start"], whole["trim_end"]) == (0, None)

    # The details are in the file itself, and no temporary copies are left behind.
    assert list((music / "downloads").iterdir()) == [path]
    path.touch()
    assert authed.post("/api/scan").json()["updated"] == 1
    song = get_song(authed, song_id)
    assert (song["title"], song["album"]) == ("Déjà", "")

    # Replaced audio is a new audio version.
    authed.post("/api/songs", params=params, content=mp3.read_bytes())
    replaced = get_song(authed, song_id)
    assert replaced["audio_version"] > song["audio_version"]
    assert replaced["duration"] == pytest.approx(5, abs=0.1)


def test_bad_edits_rejected(authed, tmp_path):
    song_id, _, _ = upload_song(authed, tmp_path)
    url = f"/api/songs/{song_id}"
    good = {"title": "T", "artist": "A", "album": "", "trim_start": 0, "trim_end": None}
    for bad in [{"title": " "}, {"trim_start": 4.5}, {"trim_end": 60}, {"trim_end": 0.5}]:
        assert authed.patch(url, json=good | bad).status_code == 400, bad
    assert authed.patch(url, json=good | {"trim_start": -1}).status_code == 422
    assert get_song(authed, song_id)["title"] == "Old"
    assert authed.patch("/api/songs/9999", json=good).status_code == 404

    # WAV files can be trimmed, but can't have their details changed.
    wav = next(s for s in authed.get("/api/songs").json() if s["title"] == "Some Song")
    same = {"title": wav["title"], "artist": wav["artist"], "album": "", "trim_end": None}
    url = f"/api/songs/{wav['id']}"
    assert authed.patch(url, json=same | {"trim_start": 0.5}).status_code == 204
    assert authed.patch(url, json=same | {"title": "X", "trim_start": 0}).status_code == 400
    assert authed.patch(url, json=same | {"trim_start": 0}).status_code == 204
    del authed.headers["Authorization"]
    assert authed.patch(url, json=good).status_code == 401
    assert authed.get("/api/library").status_code == 401


@pytest.mark.parametrize("suffix", [".flac", ".m4a", ".ogg", ".opus"])
def test_edit_other_formats(authed, music, suffix):
    path = music / f"x{suffix}"
    codec = {".ogg": ["-c:a", "libvorbis"], ".opus": ["-c:a", "libopus"]}.get(suffix, [])
    source = ["-f", "lavfi", "-i", "sine=duration=3"]
    subprocess.run(["ffmpeg", "-v", "error", *source, *codec, str(path)], check=True)
    authed.post("/api/scan")
    song = next(s for s in authed.get("/api/songs").json() if s["title"] == "x")
    url = f"/api/songs/{song['id']}"
    edit = {"title": "New", "artist": "A", "album": "LP", "trim_start": 0, "trim_end": None}
    assert authed.patch(url, json=edit).status_code == 204
    path.touch()
    authed.post("/api/scan")
    song = get_song(authed, song["id"])
    assert (song["title"], song["artist"], song["album"]) == ("New", "A", "LP")
    jpeg = b"\xff\xd8\xff" + b"art" * 10
    r = authed.put(f"{url}/cover", content=jpeg)
    if suffix in (".flac", ".m4a"):
        assert r.status_code == 204 and authed.get(f"{url}/cover").content == jpeg
    else:
        assert r.status_code == 400


def test_library_has_playlist_order(authed, tmp_path):
    song_id, _, _ = upload_song(authed, tmp_path)
    other = next(s["id"] for s in authed.get("/api/songs").json() if s["id"] != song_id)
    p = authed.post("/api/playlists", json={"name": "Mix"}).json()
    for s in (song_id, other):
        authed.post(f"/api/playlists/{p['id']}/songs", json={"song_id": s})
    assert authed.get("/api/library").json()["playlists"] == [
        {
            "id": p["id"],
            "name": "Mix",
            "cover_version": 0,
            "song_count": 2,
            "song_ids": [song_id, other],
        }
    ]
    assert (
        authed.put(
            f"/api/playlists/{p['id']}/order", json={"song_ids": [other, song_id]}
        ).status_code
        == 204
    )
    assert authed.get("/api/library").json()["playlists"][0]["song_ids"] == [other, song_id]
    assert [s["id"] for s in authed.get(f"/api/playlists/{p['id']}/songs").json()] == [
        other,
        song_id,
    ]


def test_playlist_cover(authed):
    p = authed.post("/api/playlists", json={"name": "Road Trip"}).json()
    pid = p["id"]
    assert p["cover_version"] == 0
    assert authed.get(f"/api/playlists/{pid}/cover").status_code == 404

    png = b"\x89PNG\r\n\x1a\n" + b"\x00" * 32
    assert authed.put(f"/api/playlists/{pid}/cover", content=png).status_code == 204
    res = authed.get(f"/api/playlists/{pid}/cover")
    assert res.status_code == 200
    assert res.headers["content-type"] == "image/png"
    assert res.content == png

    updated = authed.get("/api/library").json()["playlists"][0]
    assert updated["cover_version"] > 0

    assert authed.delete(f"/api/playlists/{pid}/cover").status_code == 204
    assert authed.get(f"/api/playlists/{pid}/cover").status_code == 404
    assert authed.get("/api/library").json()["playlists"][0]["cover_version"] == 0


def test_delete_song(authed, music, tmp_path):
    song_id, _, _ = upload_song(authed, tmp_path)
    p = authed.post("/api/playlists", json={"name": "Favs"}).json()
    authed.post(f"/api/playlists/{p['id']}/songs", json={"song_id": song_id})

    assert authed.delete(f"/api/songs/{song_id}").status_code == 204
    assert authed.delete(f"/api/songs/{song_id}").status_code == 404
    lib = authed.get("/api/library").json()
    assert all(s["id"] != song_id for s in lib["songs"])
    assert lib["playlists"][0]["song_ids"] == []
    assert not list((music / "downloads").glob("*"))


def test_deleted_ids_are_not_reused(authed, tmp_path):
    first, _, _ = upload_song(authed, tmp_path, source_id="ids_1")
    assert authed.delete(f"/api/songs/{first}").status_code == 204
    second, _, _ = upload_song(authed, tmp_path, source_id="ids_2")
    assert second > first

    old = authed.post("/api/playlists", json={"name": "A"}).json()["id"]
    assert authed.delete(f"/api/playlists/{old}").status_code == 204
    assert authed.post("/api/playlists", json={"name": "B"}).json()["id"] > old


def test_stale_reorder_keeps_songs_added_elsewhere(authed, tmp_path):
    a = authed.get("/api/songs").json()[0]["id"]
    b, _, _ = upload_song(authed, tmp_path, source_id="order_b")
    c, _, _ = upload_song(authed, tmp_path, source_id="order_c")
    p = authed.post("/api/playlists", json={"name": "Mix"}).json()["id"]
    for song in (a, b, c):
        authed.post(f"/api/playlists/{p}/songs", json={"song_id": song})
    # Sent by a device that doesn't know about c, and still lists a deleted song.
    order = {"song_ids": [b, 999, a]}
    assert authed.put(f"/api/playlists/{p}/order", json=order).status_code == 204
    assert authed.get("/api/library").json()["playlists"][0]["song_ids"] == [b, a, c]


def test_password_guessing_is_limited(client, monkeypatch):
    monkeypatch.setattr(server_app, "_failed_logins", {})
    right = {"username": "me", "password": "correct horse"}
    wrong = right | {"password": "guess"}
    for _ in range(server_app.LOGIN_TRIES - 1):
        assert client.post("/api/login", json=wrong).status_code == 401
    # Getting it right clears the count.
    assert client.post("/api/login", json=right).status_code == 200
    for _ in range(server_app.LOGIN_TRIES):
        assert client.post("/api/login", json=wrong).status_code == 401
    r = client.post("/api/login", json=right)
    assert r.status_code == 429 and "Too many" in r.json()["detail"]


def test_old_database_is_upgraded(music, tmp_path):
    (tmp_path / "data").mkdir()
    db = sqlite3.connect(tmp_path / "data" / "spot.db")
    db.execute(
        "CREATE TABLE songs (id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, "
        "title TEXT NOT NULL, artist TEXT NOT NULL, album TEXT NOT NULL, "
        "duration REAL NOT NULL, mtime REAL NOT NULL, size INTEGER NOT NULL)"
    )
    stat = next(music.iterdir()).stat()
    db.execute(
        "INSERT INTO songs VALUES (7, 'Some Artist - Some Song.wav', 'Kept', 'A', '', 2, ?, ?)",
        (stat.st_mtime, stat.st_size),
    )
    db.commit()
    db.close()
    for _ in range(2):
        with TestClient(app) as c:
            auth.set_user("me", "correct horse")
            token = c.post(
                "/api/login", json={"username": "me", "password": "correct horse"}
            ).json()["token"]
            [song] = c.get("/api/songs", headers={"Authorization": f"Bearer {token}"}).json()
            assert (song["id"], song["title"], song["version"]) == (7, "Kept", 1)


def test_loudness_is_measured(authed, tmp_path):
    from spot import library

    song_id, _, _ = upload_song(authed, tmp_path, source_id="loud_1")
    library.measure_missing_loudness()
    song = get_song(authed, song_id)
    assert isinstance(song["loudness"], float)
    assert -60 < song["loudness"] < 0

