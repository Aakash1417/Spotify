"""Finds songs on YouTube Music. Only lookups happen here: the app downloads the audio,
because YouTube refuses downloads from cloud servers."""

import json
import logging
import re
from concurrent.futures import ThreadPoolExecutor
from functools import lru_cache

import requests
from ytmusicapi import YTMusic

from . import spotify_page

log = logging.getLogger("spot")

_YOUTUBE_LINK = re.compile(
    r"(?:youtu\.be/|youtube\.com/(?:watch\?(?:\S*&)?v=|shorts/|live/))([\w-]{11})"
)
_SPOTIFY_LINK = re.compile(r"https?://(?:open\.spotify\.com|spotify\.link)/\S+")
_SPOTIFY_ID = re.compile(r"open\.spotify\.com/(?:[\w-]+/)*(track|album|playlist)/(\w+)")
_SPOTIFY_TRACK = re.compile(r"open\.spotify\.com/(?:[\w-]+/)*track/(\w{22})")
_NEXT_DATA = re.compile(r'<script id="__NEXT_DATA__"[^>]*>(.*?)</script>', re.S)


class SearchError(Exception):
    """The message is shown to the user."""


@lru_cache(maxsize=1)
def _ytmusic() -> YTMusic:
    return YTMusic()


def find(query: str) -> dict:
    """Look up a song name, a YouTube link, a Spotify track, album or playlist link,
    or several Spotify track links.

    `collection` is true when the songs are the tracks of an album or playlist,
    rather than alternatives to choose from. `missing` names the tracks that were
    not found. `best_match` is true when the first song is the one a link is for.
    `partial` is true when only the first 100 songs of a playlist could be read.
    """
    try:
        # Pasting into a one-line field can join links, so they may have no space between.
        track_ids = list(dict.fromkeys(_SPOTIFY_TRACK.findall(query)))
        if len(track_ids) > 1:
            return _from_track_links(track_ids)
        if link := _SPOTIFY_LINK.search(query):
            return _from_spotify(link[0])
        if link := _YOUTUBE_LINK.search(query):
            return {"collection": False, "songs": [_video(link[1])]}
        songs = _search(query, "songs") + _search(query, "videos")
        unique = {song["id"]: song for song in reversed(songs)}
        return {"collection": False, "songs": list(reversed(unique.values()))}
    except SearchError:
        raise
    except Exception as e:
        # Neither site has a stable public API, so any parsing step can break.
        raise SearchError("Search failed. Try again in a moment.") from e


def _best_thumbnail(thumbnails: list[dict] | None) -> str | None:
    if not thumbnails:
        return None
    url = max(thumbnails, key=lambda t: t.get("width", 0) * t.get("height", 0))["url"]
    # Google serves album art at any size, so ask for a sharp one.
    return re.sub(r"=w\d+-h\d+", "=w544-h544", url)


def _search(query: str, kind: str) -> list[dict]:
    return [
        {
            "id": r["videoId"],
            "title": r["title"],
            "artist": ", ".join(a["name"] for a in r.get("artists") or []),
            "album": (r.get("album") or {}).get("name") or "",
            "duration": r["duration_seconds"],
            "cover": _best_thumbnail(r.get("thumbnails")),
        }
        for r in _ytmusic().search(query, filter=kind, limit=10)[:10]
        if r.get("videoId") and r.get("duration_seconds")
    ]


def _video(video_id: str) -> dict:
    details = _ytmusic().get_song(video_id).get("videoDetails")
    if not details:
        raise SearchError("That YouTube video is not available")
    return {
        "id": video_id,
        "title": details["title"],
        "artist": details["author"].removesuffix(" - Topic"),
        "album": "",
        "duration": int(details["lengthSeconds"]),
        "cover": _best_thumbnail((details.get("thumbnail") or {}).get("thumbnails")),
    }


def _from_spotify(link: str) -> dict:
    session = requests.Session()
    session.headers["User-Agent"] = "Mozilla/5.0"
    if "spotify.link/" in link:  # short links redirect to the real one
        link = session.get(link, timeout=15).url
    match = _SPOTIFY_ID.search(link)
    if not match:
        raise SearchError("Only Spotify song, album and playlist links work")
    kind, spotify_id = match.groups()

    if kind == "playlist":
        try:
            return _collection(spotify_page.playlist_tracks(spotify_id))
        except SearchError:
            raise
        except Exception:
            # The page's layout may have changed. The embed page still has some songs.
            log.warning("Could not read the whole Spotify playlist", exc_info=True)

    state = _embed(session, kind, spotify_id)
    if not state:
        raise SearchError("Could not open that Spotify link. Is it private?")
    entity = state["data"]["entity"]

    if kind == "track":
        title, artist, duration = _track(entity)
        songs = _search(f"{artist} {title}", "songs")
        best = _closest(songs, duration)
        # Best match first, then the alternatives.
        return {
            "collection": False,
            "best_match": best is not None,
            "songs": [best] + [s for s in songs if s is not best] if best else [],
        }

    tracks = [
        (t["title"], t["subtitle"].replace("\xa0", " "), t["duration"] / 1000)
        for t in entity["trackList"]
    ]
    # Songs removed from Spotify stay in playlists without a name.
    tracks = [t for t in tracks if t[0].strip()]
    found = _collection(tracks, album=entity["name"] if kind == "album" else "")
    return found | {"partial": kind == "playlist"}


def _from_track_links(ids: list[str]) -> dict:
    session = requests.Session()
    session.headers["User-Agent"] = "Mozilla/5.0"

    def details(track_id: str) -> tuple[str, str, float] | None:
        try:
            state = _embed(session, "track", track_id)
            return _track(state["data"]["entity"]) if state else None
        except (requests.RequestException, KeyError, ValueError):
            return None

    with ThreadPoolExecutor(max_workers=5) as pool:
        tracks = list(pool.map(details, ids))
    found = _collection([t for t in tracks if t])
    unknown = [f"link {n}" for n, t in enumerate(tracks, 1) if t is None]
    return found | {"missing": found["missing"] + unknown}


def _collection(tracks: list[tuple[str, str, float]], album: str = "") -> dict:
    with ThreadPoolExecutor(max_workers=5) as pool:
        matches = list(pool.map(lambda t: _match(t, album), tracks))
    if tracks and not any(matches):
        raise SearchError("Search failed. Try again in a moment.")
    unique = {}
    for song in matches:
        if song:
            unique.setdefault(song["id"], song)
    missing = [t[0] for t, song in zip(tracks, matches, strict=True) if song is None]
    return {"collection": True, "songs": list(unique.values()), "missing": missing}


def _embed(session: requests.Session, kind: str, spotify_id: str) -> dict | None:
    page = session.get(f"https://open.spotify.com/embed/{kind}/{spotify_id}", timeout=15)
    data = _NEXT_DATA.search(page.content.decode())
    return json.loads(data[1])["props"]["pageProps"].get("state") if data else None


def _track(entity: dict) -> tuple[str, str, float]:
    artist = ", ".join(a["name"] for a in entity["artists"])
    return entity["name"], artist, entity["duration"] / 1000


def _match(track: tuple[str, str, float], album: str) -> dict | None:
    title, artist, duration = track
    query = f"{artist} {title}".strip()
    try:
        song = _closest(_search(query, "songs") or _search(query, "videos"), duration)
    except Exception:
        # One song that can't be searched for must not lose the rest.
        log.warning("Search failed for %r", query, exc_info=True)
        return None
    if song is None:
        return None
    return song | {"title": title, "artist": artist, "album": album or song["album"]}


def _closest(songs: list[dict], duration: float) -> dict | None:
    """The highest-ranked song of about the right length, to avoid live versions and remixes."""
    for song in songs[:5]:
        if abs(song["duration"] - duration) <= 5:
            return song
    return songs[0] if songs else None
