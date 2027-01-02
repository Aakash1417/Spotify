import logging
import threading
import time
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Annotated

from fastapi import Depends, FastAPI, HTTPException, Query, Request
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import FileResponse, Response
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from pydantic import BaseModel, Field

from . import auth, library, search
from .db import connect, data_dir, init_db, music_dir, next_id

log = logging.getLogger("spot")


@asynccontextmanager
async def lifespan(_: FastAPI):
    init_db()
    library.scan()
    library.start_loudness_worker()
    try:
        yield
    finally:
        library.stop_loudness_worker()


app = FastAPI(title="Spot", lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None)
bearer = HTTPBearer(auto_error=False)


def require_token(
    credentials: Annotated[HTTPAuthorizationCredentials | None, Depends(bearer)],
) -> str:
    if credentials is None or not auth.is_valid_token(credentials.credentials):
        raise HTTPException(401, "Not logged in")
    return credentials.credentials


Token = Annotated[str, Depends(require_token)]


MAX_UPLOAD_BYTES = 300 * 1024 * 1024
SONG_FIELDS = (
    "s.id, s.title, s.artist, s.album, s.duration, s.size, "
    "s.version, s.audio_version, s.trim_start, s.trim_end, s.loudness, s.added_at"
)
SONG_ORDER = "s.added_at ASC, s.id ASC"


class LoginRequest(BaseModel):
    username: str
    password: str


class PlaylistRequest(BaseModel):
    name: str


class PlaylistSongRequest(BaseModel):
    song_id: int


class MoveSongRequest(BaseModel):
    to_playlist_id: int


class EditSongRequest(BaseModel):
    title: str = Field(max_length=300)
    artist: str = Field(max_length=300)
    album: str = Field(max_length=300)
    trim_start: float = Field(ge=0, allow_inf_nan=False)
    trim_end: float | None = Field(ge=0, allow_inf_nan=False)


@app.get("/api/health")
def health():
    return {"status": "ok"}


LOGIN_TRIES = 10
LOGIN_WINDOW = 15 * 60  # seconds
# When each address last got a password wrong. Forgotten on restart.
_failed_logins: dict[str, list[float]] = {}
_failed_logins_lock = threading.Lock()


def _count_login(address: str) -> None:
    """Count an attempt before checking it, so parallel guesses can't slip past."""
    now = time.monotonic()
    with _failed_logins_lock:
        for key, times in list(_failed_logins.items()):
            if now - times[-1] >= LOGIN_WINDOW:
                del _failed_logins[key]
        recent = [t for t in _failed_logins.get(address, []) if now - t < LOGIN_WINDOW]
        if len(recent) >= LOGIN_TRIES:
            raise HTTPException(429, "Too many wrong passwords. Try again in 15 minutes.")
        _failed_logins[address] = [*recent, now]


@app.post("/api/login")
def login(body: LoginRequest, request: Request):
    # Behind Caddy, uvicorn fills this in from X-Forwarded-For.
    address = request.client.host if request.client else ""
    _count_login(address)
    token = auth.login(body.username.strip(), body.password)
    if token is None:
        raise HTTPException(401, "Wrong username or password")
    with _failed_logins_lock:
        _failed_logins.pop(address, None)
    return {"token": token}


@app.post("/api/signup")
def signup(body: LoginRequest):
    username = body.username.strip()
    if not username:
        raise HTTPException(400, "Choose a username")
    if len(body.password) < 8:
        raise HTTPException(400, "Password must be at least 8 characters")
    # The server is on the public internet, so only its owner may sign up.
    if not auth.create_first_user(username, body.password):
        raise HTTPException(403, "This server already has an account. Log in instead.")
    return {"token": auth.login(username, body.password)}


@app.post("/api/logout", status_code=204)
def logout(token: Token):
    auth.logout(token)


@app.get("/api/songs")
def songs(_: Token):
    with connect() as db:
        rows = db.execute(f"SELECT {SONG_FIELDS} FROM songs s ORDER BY {SONG_ORDER}")
        return [dict(r) for r in rows]


@app.get("/api/library")
def whole_library(_: Token):
    """Everything a device needs to know to show the library and sync it."""
    with connect() as db:
        db.execute("BEGIN")  # so songs and playlists come from the same moment
        songs = db.execute(f"SELECT {SONG_FIELDS} FROM songs s ORDER BY {SONG_ORDER}").fetchall()
        playlists = {
            r["id"]: dict(r) | {"song_ids": []}
            for r in db.execute(
                "SELECT id, name, cover_version FROM playlists ORDER BY name COLLATE NOCASE"
            )
        }
        for r in db.execute(
            "SELECT playlist_id, song_id FROM playlist_songs ORDER BY position ASC, song_id ASC"
        ):
            playlists[r["playlist_id"]]["song_ids"].append(r["song_id"])
    for p in playlists.values():
        p["song_count"] = len(p["song_ids"])
    return {"songs": [dict(r) for r in songs], "playlists": list(playlists.values())}


@app.patch("/api/songs/{song_id}", status_code=204)
def edit_song(song_id: int, body: EditSongRequest, _: Token):
    title = body.title.strip()
    if not title:
        raise HTTPException(400, "Enter a title")
    try:
        library.edit_song(
            song_id, title, body.artist.strip(), body.album.strip(), body.trim_start, body.trim_end
        )
    except library.SongNotFound:
        raise HTTPException(404, "Song not found") from None
    except ValueError as e:
        raise HTTPException(400, str(e)) from None


@app.delete("/api/songs/{song_id}", status_code=204)
def delete_song(song_id: int, _: Token):
    try:
        library.delete_song(song_id)
    except library.SongNotFound:
        raise HTTPException(404, "Song not found") from None


@app.post("/api/songs", status_code=201)
async def upload(
    request: Request,
    _: Token,
    title: Annotated[str, Query(min_length=1, max_length=300)],
    source_id: Annotated[str, Query(pattern=r"^[A-Za-z0-9_-]{1,64}$")],
    artist: Annotated[str, Query(max_length=300)] = "",
    album: Annotated[str, Query(max_length=300)] = "",
):
    """Add an MP3, sent as the raw request body."""
    part = library.new_upload_path()
    try:
        size = 0
        with part.open("wb") as f:
            async for chunk in request.stream():
                size += len(chunk)
                if size > MAX_UPLOAD_BYTES:
                    raise HTTPException(413, "That song is too large")
                f.write(chunk)
        song_id = await run_in_threadpool(library.add_mp3, part, title, artist, album, source_id)
    except library.NotAnMp3:
        raise HTTPException(400, "That file is not an MP3") from None
    finally:
        part.unlink(missing_ok=True)
    return {"id": song_id}


@app.post("/api/scan")
def scan(_: Token):
    return library.scan()


class SearchRequest(BaseModel):
    q: str = Field(min_length=1, max_length=1_000_000)


@app.post("/api/search")
def find_songs_by_post(body: SearchRequest, _: Token):
    """Like GET, but with room for any number of pasted links."""
    return find_songs(_, body.q)


@app.get("/api/search")
def find_songs(_: Token, q: Annotated[str, Query(min_length=1, max_length=40_000)]):
    try:
        return search.find(q.strip())
    except search.SearchError as e:
        log.warning("Search for %r failed", q[:200], exc_info=e.__cause__)
        raise HTTPException(502, str(e)) from e


def _song_file(song_id: int) -> Path:
    with connect() as db:
        row = db.execute("SELECT path FROM songs WHERE id = ?", (song_id,)).fetchone()
    if row is None:
        raise HTTPException(404, "Song not found")
    return music_dir() / row["path"]


async def _read_limited(request: Request, limit: int) -> bytes:
    data = bytearray()
    async for chunk in request.stream():
        data.extend(chunk)
        if len(data) > limit:
            raise HTTPException(413, "That file is too large")
    return bytes(data)


@app.get("/api/songs/{song_id}/cover")
def cover(song_id: int, _: Token):
    found = library.read_cover(_song_file(song_id))
    if found is None:
        raise HTTPException(404, "No cover")
    data, mime = found
    return Response(data, media_type=mime, headers={"Cache-Control": "private, max-age=86400"})


@app.put("/api/songs/{song_id}/cover", status_code=204)
async def set_cover(song_id: int, request: Request, _: Token):
    data = await _read_limited(request, library.MAX_COVER_BYTES)
    try:
        await run_in_threadpool(library.set_cover, song_id, data)
    except library.SongNotFound:
        raise HTTPException(404, "Song not found") from None
    except ValueError as e:
        raise HTTPException(400, str(e)) from None


@app.get("/api/songs/{song_id}/stream")
def stream(song_id: int, _: Token):
    with connect() as db:
        row = db.execute("SELECT path FROM songs WHERE id = ?", (song_id,)).fetchone()
    path = music_dir() / row["path"] if row else None
    if path is None or not path.is_file():
        raise HTTPException(404, "Song not found")
    # FileResponse handles Range requests, which is what makes seeking work.
    return FileResponse(path, media_type=library.MEDIA_TYPES[path.suffix.lower()])


def _playlist_cover_path(playlist_id: int) -> Path:
    return data_dir() / "playlist_covers" / str(playlist_id)


@app.get("/api/playlists")
def list_playlists(_: Token):
    with connect() as db:
        rows = db.execute(
            "SELECT p.id, p.name, p.cover_version, COUNT(ps.song_id) AS song_count "
            "FROM playlists p LEFT JOIN playlist_songs ps ON ps.playlist_id = p.id "
            "GROUP BY p.id ORDER BY p.name COLLATE NOCASE"
        )
        return [dict(r) for r in rows]


@app.post("/api/playlists", status_code=201)
def create_playlist(body: PlaylistRequest, _: Token):
    name = body.name.strip()
    if not name:
        raise HTTPException(400, "Enter a playlist name")
    with connect() as db:
        cur = db.execute(
            f"INSERT INTO playlists (id, name) VALUES ({next_id('playlists')}, ?)", (name,)
        )
        return {"id": cur.lastrowid, "name": name, "cover_version": 0, "song_count": 0}


@app.patch("/api/playlists/{playlist_id}")
def rename_playlist(playlist_id: int, body: PlaylistRequest, _: Token):
    name = body.name.strip()
    if not name:
        raise HTTPException(400, "Enter a playlist name")
    with connect() as db:
        cur = db.execute("UPDATE playlists SET name = ? WHERE id = ?", (name, playlist_id))
        if cur.rowcount == 0:
            raise HTTPException(404, "Playlist not found")
        row = db.execute(
            "SELECT cover_version FROM playlists WHERE id = ?", (playlist_id,)
        ).fetchone()
        count = db.execute(
            "SELECT COUNT(*) FROM playlist_songs WHERE playlist_id = ?", (playlist_id,)
        ).fetchone()[0]
        return {
            "id": playlist_id,
            "name": name,
            "cover_version": row["cover_version"],
            "song_count": count,
        }


@app.delete("/api/playlists/{playlist_id}", status_code=204)
def delete_playlist(playlist_id: int, _: Token):
    with connect() as db:
        cur = db.execute("DELETE FROM playlists WHERE id = ?", (playlist_id,))
        if cur.rowcount == 0:
            raise HTTPException(404, "Playlist not found")
    _playlist_cover_path(playlist_id).unlink(missing_ok=True)


@app.get("/api/playlists/{playlist_id}/cover")
def playlist_cover(playlist_id: int, _: Token):
    path = _playlist_cover_path(playlist_id)
    if not path.is_file():
        raise HTTPException(404, "No cover")
    data = path.read_bytes()
    mime = library.image_type(data) or "image/jpeg"
    return Response(data, media_type=mime, headers={"Cache-Control": "private, max-age=86400"})


@app.put("/api/playlists/{playlist_id}/cover", status_code=204)
async def set_playlist_cover(playlist_id: int, request: Request, _: Token):
    data = await _read_limited(request, library.MAX_COVER_BYTES)
    if library.image_type(data) is None:
        raise HTTPException(400, "Cover must be a JPEG or PNG image")
    with connect() as db:
        if not db.execute("SELECT 1 FROM playlists WHERE id = ?", (playlist_id,)).fetchone():
            raise HTTPException(404, "Playlist not found")
        path = _playlist_cover_path(playlist_id)
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(".tmp")
        tmp.write_bytes(data)
        tmp.replace(path)
        db.execute(
            "UPDATE playlists SET cover_version = ? WHERE id = ?",
            (library.new_version(), playlist_id),
        )


@app.delete("/api/playlists/{playlist_id}/cover", status_code=204)
def delete_playlist_cover(playlist_id: int, _: Token):
    with connect() as db:
        cur = db.execute(
            "UPDATE playlists SET cover_version = 0 WHERE id = ?", (playlist_id,)
        )
        if cur.rowcount == 0:
            raise HTTPException(404, "Playlist not found")
    _playlist_cover_path(playlist_id).unlink(missing_ok=True)


@app.get("/api/playlists/{playlist_id}/songs")
def playlist_songs(playlist_id: int, _: Token):
    with connect() as db:
        if not db.execute("SELECT 1 FROM playlists WHERE id = ?", (playlist_id,)).fetchone():
            raise HTTPException(404, "Playlist not found")
        rows = db.execute(
            f"SELECT {SONG_FIELDS} "
            "FROM playlist_songs ps JOIN songs s ON s.id = ps.song_id "
            "WHERE ps.playlist_id = ? ORDER BY ps.position ASC, s.id ASC",
            (playlist_id,),
        )
        return [dict(r) for r in rows]


def _append_song(db, playlist_id: int, song_id: int) -> None:
    if not db.execute("SELECT 1 FROM playlists WHERE id = ?", (playlist_id,)).fetchone():
        raise HTTPException(404, "Playlist not found")
    if not db.execute("SELECT 1 FROM songs WHERE id = ?", (song_id,)).fetchone():
        raise HTTPException(404, "Song not found")
    pos = db.execute(
        "SELECT COALESCE(MAX(position), -1) + 1 FROM playlist_songs WHERE playlist_id = ?",
        (playlist_id,),
    ).fetchone()[0]
    db.execute(
        "INSERT OR IGNORE INTO playlist_songs (playlist_id, song_id, position, added_at) "
        "VALUES (?, ?, ?, CURRENT_TIMESTAMP)",
        (playlist_id, song_id, pos),
    )


class ReorderRequest(BaseModel):
    song_ids: list[int]


@app.put("/api/playlists/{playlist_id}/order", status_code=204)
def reorder_playlist(playlist_id: int, body: ReorderRequest, _: Token):
    with connect() as db:
        if not db.execute("SELECT 1 FROM playlists WHERE id = ?", (playlist_id,)).fetchone():
            raise HTTPException(404, "Playlist not found")
        current = [
            r["song_id"]
            for r in db.execute(
                "SELECT song_id FROM playlist_songs WHERE playlist_id = ? "
                "ORDER BY position, song_id",
                (playlist_id,),
            )
        ]
        # A device that hasn't refreshed may not list songs added elsewhere.
        # Those keep their order, after the ones it does list.
        listed = [s for s in dict.fromkeys(body.song_ids) if s in current]
        order = listed + [s for s in current if s not in listed]
        db.executemany(
            "UPDATE playlist_songs SET position = ? WHERE playlist_id = ? AND song_id = ?",
            [(pos, playlist_id, song_id) for pos, song_id in enumerate(order)],
        )


@app.post("/api/playlists/{playlist_id}/songs", status_code=204)
def add_to_playlist(playlist_id: int, body: PlaylistSongRequest, _: Token):
    with connect() as db:
        _append_song(db, playlist_id, body.song_id)


@app.delete("/api/playlists/{playlist_id}/songs/{song_id}", status_code=204)
def remove_from_playlist(playlist_id: int, song_id: int, _: Token):
    with connect() as db:
        db.execute(
            "DELETE FROM playlist_songs WHERE playlist_id = ? AND song_id = ?",
            (playlist_id, song_id),
        )


@app.post("/api/playlists/{playlist_id}/songs/{song_id}/move", status_code=204)
def move_song(playlist_id: int, song_id: int, body: MoveSongRequest, _: Token):
    if body.to_playlist_id == playlist_id:
        return
    with connect() as db:
        _append_song(db, body.to_playlist_id, song_id)
        db.execute(
            "DELETE FROM playlist_songs WHERE playlist_id = ? AND song_id = ?",
            (playlist_id, song_id),
        )
