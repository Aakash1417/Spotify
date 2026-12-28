import os
import sqlite3
from contextlib import contextmanager
from pathlib import Path

SCHEMA = """
CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY,
    username TEXT NOT NULL UNIQUE COLLATE NOCASE,
    password_hash TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS sessions (
    token_hash TEXT PRIMARY KEY,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE IF NOT EXISTS songs (
    id INTEGER PRIMARY KEY,
    path TEXT NOT NULL UNIQUE,
    title TEXT NOT NULL,
    artist TEXT NOT NULL,
    album TEXT NOT NULL,
    duration REAL NOT NULL,
    mtime REAL NOT NULL,
    size INTEGER NOT NULL,
    -- Devices compare these to find out what changed since their last sync.
    version INTEGER NOT NULL DEFAULT 1,
    audio_version INTEGER NOT NULL DEFAULT 1,
    -- Seconds. The player skips what is outside; the file keeps all its audio.
    trim_start REAL NOT NULL DEFAULT 0,
    trim_end REAL,
    added_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE IF NOT EXISTS playlists (
    id INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    cover_version INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE IF NOT EXISTS playlist_songs (
    playlist_id INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
    song_id INTEGER NOT NULL REFERENCES songs(id) ON DELETE CASCADE,
    position INTEGER NOT NULL,
    added_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (playlist_id, song_id)
);
"""


# Columns added after the first release, for databases that already exist.
SONG_COLUMNS_ADDED = {
    "version": "INTEGER NOT NULL DEFAULT 1",
    "audio_version": "INTEGER NOT NULL DEFAULT 1",
    "trim_start": "REAL NOT NULL DEFAULT 0",
    "trim_end": "REAL",
    "added_at": "TEXT NOT NULL DEFAULT ''",
}

PLAYLIST_COLUMNS_ADDED = {
    "cover_version": "INTEGER NOT NULL DEFAULT 0",
}

PLAYLIST_SONG_COLUMNS_ADDED = {
    "added_at": "TEXT NOT NULL DEFAULT ''",
}


def data_dir() -> Path:
    return Path(os.environ.get("SPOT_DATA_DIR", "data")).resolve()


def music_dir() -> Path:
    return Path(os.environ.get("SPOT_MUSIC_DIR", "music")).resolve()


def init_db() -> None:
    data_dir().mkdir(parents=True, exist_ok=True)
    music_dir().mkdir(parents=True, exist_ok=True)
    with connect() as db:
        db.execute("PRAGMA journal_mode = WAL")
        db.executescript(SCHEMA)
        existing = {r["name"] for r in db.execute("PRAGMA table_info(songs)")}
        for name, kind in SONG_COLUMNS_ADDED.items():
            if name not in existing:
                db.execute(f"ALTER TABLE songs ADD COLUMN {name} {kind}")
        db.execute("UPDATE songs SET added_at = CURRENT_TIMESTAMP WHERE added_at = ''")
        ps_existing = {r["name"] for r in db.execute("PRAGMA table_info(playlist_songs)")}
        for name, kind in PLAYLIST_SONG_COLUMNS_ADDED.items():
            if name not in ps_existing:
                db.execute(f"ALTER TABLE playlist_songs ADD COLUMN {name} {kind}")
        db.execute("UPDATE playlist_songs SET added_at = CURRENT_TIMESTAMP WHERE added_at = ''")
        p_existing = {r["name"] for r in db.execute("PRAGMA table_info(playlists)")}
        for name, kind in PLAYLIST_COLUMNS_ADDED.items():
            if name not in p_existing:
                db.execute(f"ALTER TABLE playlists ADD COLUMN {name} {kind}")


@contextmanager
def connect():
    """Open a connection that commits on success and always closes."""
    db = sqlite3.connect(data_dir() / "spot.db", timeout=10)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA foreign_keys = ON")
    try:
        with db:
            yield db
    finally:
        db.close()
