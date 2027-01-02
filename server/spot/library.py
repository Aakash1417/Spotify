import logging
import math
import os
import re
import shutil
import subprocess
import threading
import time
import uuid
from collections.abc import Callable
from pathlib import Path

import mutagen
from mutagen.flac import FLAC, Picture
from mutagen.id3 import APIC, ID3, ID3NoHeaderError
from mutagen.mp3 import EasyMP3
from mutagen.mp4 import MP4, MP4Cover

from .db import connect, music_dir, next_id

log = logging.getLogger("spot")

MEDIA_TYPES = {
    ".mp3": "audio/mpeg",
    ".m4a": "audio/mp4",
    ".flac": "audio/flac",
    ".ogg": "audio/ogg",
    ".opus": "audio/ogg",
    ".wav": "audio/wav",
}

_scan_lock = threading.Lock()


class NotAnMp3(Exception):
    pass


class SongNotFound(Exception):
    pass


def _downloads_dir() -> Path:
    path = music_dir() / "downloads"
    path.mkdir(exist_ok=True)
    return path


def new_upload_path() -> Path:
    """A temporary file that scans ignore because its name starts with a dot."""
    return _downloads_dir() / f".{uuid.uuid4().hex}.part"


MAX_COVER_BYTES = 2 * 1024 * 1024


def image_type(data: bytes) -> str | None:
    if data.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    return None


def read_cover(path: Path) -> tuple[bytes, str] | None:
    """The front cover embedded in a song file, if it has one."""
    try:
        audio = mutagen.File(path)
    except Exception:
        return None
    if audio is None:
        return None
    data = None
    if isinstance(audio, FLAC):
        data = audio.pictures[0].data if audio.pictures else None
    elif audio.tags is not None and "covr" in audio.tags:  # M4A
        data = bytes(audio.tags["covr"][0])
    elif audio.tags is not None and hasattr(audio.tags, "getall"):  # MP3
        frames = audio.tags.getall("APIC")
        data = frames[0].data if frames else None
    mime = image_type(data) if data else None
    return (data, mime) if mime else None


def new_version() -> int:
    """A number that is never reused, even if a deleted song's ID is."""
    return time.time_ns() // 1000


def _write_cover(path: Path, data: bytes) -> None:
    mime = image_type(data)
    if mime is None:
        raise ValueError("That is not a JPEG or PNG image")
    suffix = path.suffix.lower()
    if suffix == ".mp3":
        try:
            tags = ID3(path)
        except ID3NoHeaderError:
            tags = ID3()
        tags.delall("APIC")
        tags.add(APIC(encoding=3, mime=mime, type=3, desc="Cover", data=data))
        tags.save(path, v2_version=3)
    elif suffix == ".flac":
        audio = FLAC(path)
        picture = Picture()
        picture.type, picture.mime, picture.data = 3, mime, data
        audio.clear_pictures()
        audio.add_picture(picture)
        audio.save()
    elif suffix == ".m4a":
        audio = MP4(path)
        kind = MP4Cover.FORMAT_PNG if mime == "image/png" else MP4Cover.FORMAT_JPEG
        if audio.tags is None:
            audio.add_tags()
        audio["covr"] = [MP4Cover(data, imageformat=kind)]
        audio.save()
    else:
        raise ValueError("Covers can only be saved in MP3, FLAC and M4A files")


def _write_tags(path: Path, tags: dict[str, str]) -> None:
    audio = mutagen.File(path, easy=True)
    if audio is None or path.suffix.lower() == ".wav":
        raise ValueError("The details of this kind of file can't be changed")
    if audio.tags is None:
        audio.add_tags()
    for name, value in tags.items():
        if value:
            audio[name] = value
        elif name in audio:
            del audio[name]
    audio.save()


def _rewrite(path: Path, change: Callable[[Path], None]) -> None:
    """Change a copy, then swap it in, so anyone streaming the song is not disturbed."""
    copy = path.with_name(f".{uuid.uuid4().hex}{path.suffix}")
    try:
        shutil.copy2(path, copy)
        change(copy)
        copy.replace(path)
    except mutagen.MutagenError as e:
        raise ValueError("That song file could not be changed") from e
    except PermissionError as e:
        raise ValueError("The server is not allowed to change that file") from e
    finally:
        copy.unlink(missing_ok=True)


def _saved(db, song_id: int, path: Path) -> None:
    """Record our own change to a file, so the next scan doesn't see it as new audio."""
    stat = path.stat()
    db.execute(
        "UPDATE songs SET mtime = ?, size = ?, version = ? WHERE id = ?",
        (stat.st_mtime, stat.st_size, new_version(), song_id),
    )


def _find(db, song_id: int):
    row = db.execute("SELECT * FROM songs WHERE id = ?", (song_id,)).fetchone()
    if row is None or not (music_dir() / row["path"]).is_file():
        raise SongNotFound
    return row, music_dir() / row["path"]


def set_cover(song_id: int, data: bytes) -> None:
    """Embed [data] as the front cover of a song, replacing any existing one."""
    with _scan_lock, connect() as db:
        _, path = _find(db, song_id)
        _rewrite(path, lambda copy: _write_cover(copy, data))
        _saved(db, song_id, path)


def delete_song(song_id: int) -> None:
    """Delete a song from the database and remove its file from disk."""
    with _scan_lock, connect() as db:
        row = db.execute("SELECT path FROM songs WHERE id = ?", (song_id,)).fetchone()
        if row is None:
            raise SongNotFound
        path = music_dir() / row["path"]
        db.execute("DELETE FROM songs WHERE id = ?", (song_id,))
    path.unlink(missing_ok=True)


def edit_song(
    song_id: int, title: str, artist: str, album: str, trim_start: float, trim_end: float | None
) -> None:
    """Save the details of a song, and where players start and stop it.

    The trim is only stored in the database. The audio in the file is never cut.
    """
    with _scan_lock, connect() as db:
        row, path = _find(db, song_id)
        duration = row["duration"]
        end = duration if trim_end is None else trim_end
        # Half a second of slack, because players measure the length differently.
        if end > duration + 0.5 or end - trim_start < 1:
            raise ValueError("The trimmed song must be at least 1 second long")
        if trim_end is not None and trim_end >= duration:
            trim_end = None
        artist = artist or "Unknown artist"
        tags = {"title": title, "artist": artist, "album": album}
        changed = {name: value for name, value in tags.items() if value != row[name]}
        if changed:
            _rewrite(path, lambda copy: _write_tags(copy, changed))
        db.execute(
            "UPDATE songs SET title = ?, artist = ?, album = ?, trim_start = ?, trim_end = ? "
            "WHERE id = ?",
            (title, artist, album, trim_start, trim_end, song_id),
        )
        _saved(db, song_id, path)


def add_mp3(part: Path, title: str, artist: str, album: str, source_id: str) -> int:
    """Tag an uploaded MP3 and add it, replacing any earlier copy of the same source."""
    try:
        audio = EasyMP3(part)
        if audio.tags is None:
            audio.add_tags()
        audio["title"] = title
        audio["artist"] = artist or "Unknown artist"
        if album:
            audio["album"] = album
        audio.save()
    except mutagen.MutagenError as e:
        raise NotAnMp3 from e

    name = f"{artist} - {title}" if artist else title
    name = re.sub(r'[\x00-\x1f/\\:*?"<>|]', "_", name).lstrip(".")
    # File names are limited to 255 bytes, and one character can take four.
    name = name.encode()[:160].decode(errors="ignore")
    suffix = f"[{source_id}].mp3"
    target = part.with_name(f"{name} {suffix}")
    for old in part.parent.iterdir():
        if old.name.endswith(suffix) and old != target:
            old.unlink()
    part.replace(target)
    scan()
    rel = target.relative_to(music_dir()).as_posix()
    with connect() as db:
        return db.execute("SELECT id FROM songs WHERE path = ?", (rel,)).fetchone()["id"]


def _read_tags(path: Path) -> dict:
    try:
        audio = mutagen.File(path, easy=True)
    except Exception as e:
        log.warning("Could not read tags from %s: %s", path, e)
        audio = None

    def tag(name: str) -> str:
        try:
            return str(audio[name][0]).strip()
        except (KeyError, IndexError, TypeError, ValueError):
            return ""

    title, artist = tag("title"), tag("artist")
    if not title:
        # Untagged files are commonly named "Artist - Title.mp3".
        left, sep, right = path.stem.partition(" - ")
        if sep and not artist:
            artist, title = left.strip(), right.strip()
        title = title or path.stem
    return {
        "title": title,
        "artist": artist or "Unknown artist",
        "album": tag("album"),
        "duration": float(getattr(getattr(audio, "info", None), "length", 0) or 0),
    }


def scan() -> dict:
    """Make the songs table match the music folder. Unchanged files are skipped."""
    with _scan_lock:
        root = music_dir()
        with connect() as db:
            known = {r["path"]: (r["mtime"], r["size"]) for r in db.execute("SELECT * FROM songs")}

        seen, changed = set(), []
        for folder, _, names in os.walk(root):
            for name in names:
                path = Path(folder, name)
                if name.startswith(".") or path.suffix.lower() not in MEDIA_TYPES:
                    continue
                try:
                    stat = path.stat()
                except OSError:
                    continue  # removed during the scan
                rel = path.relative_to(root).as_posix()
                seen.add(rel)
                if known.get(rel) != (stat.st_mtime, stat.st_size):
                    changed.append(
                        {"path": rel, "mtime": stat.st_mtime, "size": stat.st_size}
                        | _read_tags(path)
                    )

        removed = known.keys() - seen
        for song in changed:
            song["version"] = new_version()
        with connect() as db:
            db.executemany(
                "INSERT INTO songs (id, path, title, artist, album, duration, mtime, size, version, audio_version, added_at) "
                f"VALUES ({next_id('songs')}, :path, :title, :artist, :album, :duration, :mtime, :size, :version, :version, CURRENT_TIMESTAMP) "
                "ON CONFLICT(path) DO UPDATE SET title = excluded.title, "
                "artist = excluded.artist, album = excluded.album, "
                "duration = excluded.duration, mtime = excluded.mtime, size = excluded.size, "
                "version = excluded.version, audio_version = excluded.audio_version, "
                # A trim made for the old audio may not fit the new audio.
                "trim_start = 0, trim_end = NULL, loudness = NULL",
                changed,
            )
            db.executemany("DELETE FROM songs WHERE path = ?", [(p,) for p in removed])
        if changed:
            wake_loudness_worker()
        return {"total": len(seen), "updated": len(changed), "removed": len(removed)}


_LUFS = re.compile(r"I:\s+(-?\d+(?:\.\d+)?)\s+LUFS")
_loudness_stop = threading.Event()
_loudness_wake = threading.Event()
_loudness_thread: threading.Thread | None = None
_loudness_lock = threading.Lock()


def measure_loudness(path: Path) -> float | None:
    """Measure integrated loudness (ITU-R BS.1770 / EBU R128) in LUFS using ffmpeg."""
    try:
        res = subprocess.run(
            [
                "ffmpeg",
                "-hide_banner",
                "-nostats",
                "-i",
                str(path),
                "-map",
                "0:a",
                "-af",
                "ebur128=peak=none",
                "-f",
                "null",
                "-",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
    except FileNotFoundError:
        log.warning("ffmpeg not found; skipping loudness measurement")
        return None
    idx = res.stderr.rfind("Summary:")
    if idx < 0:
        return None
    m = _LUFS.search(res.stderr[idx:])
    if not m:
        return None
    val = float(m.group(1))
    return round(val, 2) if math.isfinite(val) else None


def measure_missing_loudness(stop: threading.Event | None = None) -> int:
    """Measure any songs that do not have a loudness value yet."""
    measured = 0
    with connect() as db:
        rows = db.execute(
            "SELECT id, path, mtime, size FROM songs WHERE loudness IS NULL ORDER BY id ASC"
        ).fetchall()
    for row in rows:
        if stop is not None and stop.is_set():
            break
        path = music_dir() / row["path"]
        if not path.is_file():
            continue
        lufs = measure_loudness(path)
        if lufs is None:
            continue
        with _scan_lock, connect() as db:
            cur = db.execute(
                "UPDATE songs SET loudness = ? "
                "WHERE id = ? AND mtime = ? AND size = ? AND loudness IS NULL",
                (lufs, row["id"], row["mtime"], row["size"]),
            )
            if cur.rowcount:
                measured += 1
    return measured


def _loudness_loop() -> None:
    while not _loudness_stop.is_set():
        _loudness_wake.clear()
        try:
            measure_missing_loudness(_loudness_stop)
        except Exception:
            log.exception("Loudness worker failed")
        _loudness_wake.wait()


def start_loudness_worker() -> None:
    global _loudness_thread
    with _loudness_lock:
        if _loudness_thread is not None and _loudness_thread.is_alive():
            _loudness_wake.set()
            return
        _loudness_stop.clear()
        _loudness_wake.set()
        _loudness_thread = threading.Thread(
            target=_loudness_loop, name="spot-loudness", daemon=True
        )
        _loudness_thread.start()


def wake_loudness_worker() -> None:
    _loudness_wake.set()


def stop_loudness_worker() -> None:
    global _loudness_thread
    with _loudness_lock:
        _loudness_stop.set()
        _loudness_wake.set()
        t = _loudness_thread
        _loudness_thread = None
    if t is not None:
        t.join(timeout=5)

