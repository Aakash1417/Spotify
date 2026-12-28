"""Reads a whole Spotify playlist from its web page, in a browser without a window.

The embed page that `search` reads for songs and albums only lists 100 songs.
"""

import threading
import time

from playwright.sync_api import sync_playwright

_ROWS = '[data-testid="playlist-tracklist"] [aria-rowindex]'
_READ_ROWS = """rows => rows.map(row => {
  const cell = row.querySelector('[aria-colindex="2"]');
  const link = cell?.querySelector('a[href*="/track/"]');
  const times = row.innerText.match(/(?:\\d+:)?\\d+:\\d\\d|-:--/g);
  return {
    index: Number(row.getAttribute('aria-rowindex')),
    title: (link ?? cell)?.innerText.trim().split('\\n')[0] ?? '',
    artist: [...(cell?.querySelectorAll('a[href*="/artist/"]') ?? [])]
      .map(a => a.innerText.trim()).join(', '),
    time: times ? times.at(-1) : null,
  };
})"""
_ROW_COUNT = """() => Number(document.querySelector(
  '[data-testid="playlist-tracklist"] [aria-rowcount], ' +
  '[data-testid="playlist-tracklist"][aria-rowcount]')?.getAttribute('aria-rowcount') ?? 0)"""
_STALLED = 15  # seconds without a new row

# Each browser needs a few hundred MB, so only one runs at a time.
_lock = threading.Lock()


def playlist_tracks(playlist_id: str) -> list[tuple[str, str, float]]:
    """The title, artist and seconds of every song. Raises if some could not be read."""
    rows = {}
    with _lock, sync_playwright() as p:
        browser = p.chromium.launch()
        try:
            page = browser.new_page(viewport={"width": 1280, "height": 1600}, locale="en-US")
            page.route(
                "**/*",
                lambda route: route.abort()
                if route.request.resource_type in ("image", "media", "font")
                else route.continue_(),
            )
            page.goto(
                f"https://open.spotify.com/playlist/{playlist_id}",
                wait_until="domcontentloaded",
                timeout=30_000,
            )
            page.wait_for_selector(f'{_ROWS} a[href*="/track/"]', timeout=30_000)
            total = page.evaluate(_ROW_COUNT)
            progress = time.monotonic()
            # The page only holds the rows near the screen, so collect them while scrolling.
            while len(rows) < total and time.monotonic() - progress < _STALLED:
                before = len(rows)
                # Rows are empty for a moment after they appear. The first is the header.
                for row in page.eval_on_selector_all(_ROWS, _READ_ROWS):
                    if row["index"] == 1 or row["time"]:
                        rows[row["index"]] = row
                if len(rows) > before:
                    progress = time.monotonic()
                # Up to the first gap, so a row that was still empty is read again.
                last = next(n for n in range(1, total + 2) if n not in rows)
                page.eval_on_selector_all(
                    _ROWS,
                    "(rows, last) => rows.findLast("
                    "r => Number(r.getAttribute('aria-rowindex')) <= last)?.scrollIntoView()",
                    last,
                )
                page.wait_for_timeout(200)
        finally:
            browser.close()
    if not total or len(rows) < total:
        unread = [n for n in range(1, total + 1) if n not in rows]
        raise RuntimeError(f"Could not read rows {unread[:20]} of {total}")
    return [
        (row["title"], row["artist"], _seconds(row["time"]))
        for index, row in sorted(rows.items())
        if index > 1 and row["title"]  # songs removed from Spotify have no title
    ]


def _seconds(text: str) -> float:
    if text == "-:--":
        return 0.0
    total = 0
    for part in text.split(":"):
        total = total * 60 + int(part)
    return float(total)
