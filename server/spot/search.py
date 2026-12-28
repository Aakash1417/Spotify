"""Finds songs on YouTube Music. Only lookups happen here: the app downloads the audio,
because YouTube refuses downloads from cloud servers."""

import json
import re
from concurrent.futures import ThreadPoolExecutor
from functools import lru_cache

import requests
from ytmusicapi import YTMusic

MAX_TRACKS = 100

_YOUTUBE_LINK = re.compile(
    r"(?:youtu\.be/|youtube\.com/(?:watch\?(?:\S*&)?v=|shorts/|live/))([\w-]{11})"
)
_SPOTIFY_LINK = re.compile(r"https?://(?:open\.spotify\.com|spotify\.link)/\S+")
_SPOTIFY_ID = re.compile(r"open\.spotify\.com/(?:[\w-]+/)*(track|album|playlist)/(\w+)")
_NEXT_DATA = re.compile(r'<script id="__NEXT_DATA__"[^>]*>(.*?)</script>', re.S)


class SearchError(Exception):
    """The message is shown to the user."""


@lru_cache(maxsize=1)
def _ytmusic() -> YTMusic:
    return YTMusic()


def find(query: str) -> dict:
    """Look up a song name, a YouTube link, or a Spotify track, album or playlist link.

    `collection` is true when the songs are the tracks of an album or playlist,
    rather than alternatives to choose from.
    """
    try:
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

    page = session.get(f"https://open.spotify.com/embed/{kind}/{spotify_id}", timeout=15)
    data = _NEXT_DATA.search(page.content.decode())
    state = json.loads(data[1])["props"]["pageProps"].get("state") if data else None
    if not state:
        raise SearchError("Could not open that Spotify link. Is it private?")
    entity = state["data"]["entity"]

    if kind == "track":
        artist = ", ".join(a["name"] for a in entity["artists"])
        track = (entity["name"], artist, entity["duration"] / 1000)
        songs = _search(f"{artist} {entity['name']}", "songs")
        best = _closest(songs, track[2])
        # Best match first, then the alternatives.
        return {
            "collection": False,
            "songs": [best] + [s for s in songs if s is not best] if best else [],
        }

    tracks = [
        (t["title"], t["subtitle"].replace("\xa0", " "), t["duration"] / 1000)
        for t in entity["trackList"][:MAX_TRACKS]
    ]
    album = entity["name"] if kind == "album" else ""
    with ThreadPoolExecutor(max_workers=5) as pool:
        matches = pool.map(lambda t: _match(t, album), tracks)
    unique = {}
    for song in matches:
        if song:
            unique.setdefault(song["id"], song)
    return {"collection": True, "songs": list(unique.values())}


def _match(track: tuple[str, str, float], album: str) -> dict | None:
    title, artist, duration = track
    song = _closest(_search(f"{artist} {title}", "songs"), duration)
    if song is None:
        return None
    return song | {"title": title, "artist": artist, "album": album or song["album"]}


def _closest(songs: list[dict], duration: float) -> dict | None:
    """The highest-ranked song of about the right length, to avoid live versions and remixes."""
    for song in songs[:5]:
        if abs(song["duration"] - duration) <= 5:
            return song
    return songs[0] if songs else None
