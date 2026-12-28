import logging
import os
import re
import shutil
import threading
import time
import uuid
from collections.abc import Callable
from pathlib import Path

import lameenc
import miniaudio
import mutagen
from mutagen.flac import FLAC, Picture
from mutagen.id3 import APIC, ID3, ID3NoHeaderError
from mutagen.mp3 import MP3, EasyMP3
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


def _cut_mp3(path: Path, start: float, end: float | None) -> None:
    """Keep only the seconds from [start] to [end] of an MP3, re-encoded at its bitrate.

    The tags are copied over, so the title and cover survive the cut.
    """
    try:
        tags = ID3(path)
    except ID3NoHeaderError:
        tags = None
    try:
        bitrate = MP3(path).info.bitrate
        sound = miniaudio.mp3_read_file_s16(str(path))
    except (mutagen.MutagenError, miniaudio.DecodeError) as e:
        raise ValueError("That song could not be read, so it can't be cut") from e
    channels, rate = sound.nchannels, sound.sample_rate
    frames = len(sound.samples) // channels
    first = min(frames, round(start * rate))
    last = frames if end is None else min(frames, round(end * rate))
    if last - first < rate:
        raise ValueError("The trimmed song must be at least 1 second long")

    encoder = lameenc.Encoder()
    encoder.set_bit_rate(min(320, max(64, round(bitrate / 1000))))
    encoder.set_in_sample_rate(rate)
    encoder.set_channels(channels)
    encoder.set_quality(2)
    pcm = sound.samples[first * channels : last * channels]
    data = encoder.encode(pcm.tobytes()) + encoder.flush()

    out = path.with_name(f".{uuid.uuid4().hex}.mp3")
    try:
        out.write_bytes(data)
        if tags is not None:
            tags.save(out, v2_version=3)
        out.replace(path)
    finally:
        out.unlink(missing_ok=True)


def edit_song(
    song_id: int, title: str, artist: str, album: str, trim_start: float, trim_end: float | None
) -> None:
    """Save the details of a song. A trim is cut into the file, which can't be undone."""
    with _scan_lock, connect() as db:
        row, path = _find(db, song_id)
        duration = row["duration"]
        end = duration if trim_end is None else trim_end
        # Half a second of slack, because players measure the length differently.
        if end > duration + 0.5 or end - trim_start < 1:
            raise ValueError("The trimmed song must be at least 1 second long")
        cut = trim_start > 0 or (trim_end is not None and trim_end < duration)
        if cut and path.suffix.lower() != ".mp3":
            raise ValueError("Trimming can only be saved in MP3 files")
        artist = artist or "Unknown artist"
        tags = {"title": title, "artist": artist, "album": album}
        changed = {name: value for name, value in tags.items() if value != row[name]}

        if changed or cut:

            def apply(copy: Path) -> None:
                if changed:
                    _write_tags(copy, changed)
                if cut:
                    _cut_mp3(copy, trim_start, trim_end)

            _rewrite(path, apply)
        stat = path.stat()
        length = MP3(path).info.length if cut and path.suffix.lower() == ".mp3" else duration
        # The trim is now part of the file, so there is nothing left to trim.
        db.execute(
            "UPDATE songs SET title = ?, artist = ?, album = ?, duration = ?, mtime = ?, "
            "size = ?, version = ?, audio_version = audio_version + ?, "
            "trim_start = 0, trim_end = NULL WHERE id = ?",
            (
                title,
                artist,
                album,
                length,
                stat.st_mtime,
                stat.st_size,
                new_version(),
                1 if cut else 0,
                song_id,
            ),
        )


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
                "trim_start = 0, trim_end = NULL",
                changed,
            )
            db.executemany("DELETE FROM songs WHERE path = ?", [(p,) for p in removed])
        return {"total": len(seen), "updated": len(changed), "removed": len(removed)}
