# Vibify

A personal music streamer: `server/` (Python, FastAPI, SQLite) and `app/` (Flutter, for Android and Windows).

## Features

- **Login:** a username and password. The first account is created in the app, and sign-up closes after that. The app stays logged in until you log out.
- **Home tab:** **All songs** (searchable full library) and your **playlists**. Create, rename or delete playlists from here.
- **Search tab:** find songs by name, or paste a YouTube link or a Spotify song, album or playlist link. Pick a target playlist, and downloads go straight into it.
- **Playlist management:** on any song, use the `⋮` menu to add it to a playlist. Inside a playlist, you can move a song to another playlist, add it to another, or remove it.
- **Editing:** **Edit** in the `⋮` menu changes the title, artist, album and cover, and trims the start or end. Details are saved in the song file on the server. Saving a trim cuts the MP3 on the server, re-encoded at its original bitrate. This can't be undone. Only MP3 files can be trimmed.
- **Sync:** **Sync** on the Settings tab keeps everything, or chosen playlists, on this device for offline playback. It fetches only what is new or changed, and removes what was deleted from the server or is no longer chosen. Songs that aren't synced are streamed.
- **Playback:** streaming with seeking, a mini-player at the bottom, a Now Playing screen with shuffle, and background playback with notification controls.
- **Cover art:** embedded in each MP3 and shown in lists, the player, and search results. A playlist shows the covers of its first four songs that have one, or your own image.
- **Opening the app:** the song list, playlists and all covers are saved on the device, so they show at once. Changes made on another device show when you open or return to the app, pull down on a list, tap the **Home** tab, or (on Windows) click **Refresh**.
- **Settings tab:** the server address, **Sync**, and a **Log out** button.

## Put the server on Oracle Cloud

1. In the Oracle console, open the instance's subnet security list and add ingress
   rules for TCP ports **80** and **443** from `0.0.0.0/0`.
2. Copy the server over and install it. The SSH user is `ubuntu` on Ubuntu and `opc`
   on Oracle Linux.

   ```sh
   rsync -av --exclude .venv --exclude data --exclude music server/ ubuntu@SERVER_IP:spot-server/
   ssh -t ubuntu@SERVER_IP sudo bash spot-server/deploy/install.sh
   ```

   It prints the `https://` address to use in the app. To use your own domain, point it
   at the server and add it to the end of the install command.
3. Open the app and tap **Create an account**. Only the first account can be made this
   way. To add another, or reset a password:

   ```sh
   ssh -t ubuntu@SERVER_IP sudo spot-manage set-user NAME
   ```

Run step 2 again to update. `rsync` isn't included with Windows; there, run it from WSL. Logs: `sudo journalctl -u spot -u spot-caddy`.

## Add songs

Open the **Search** tab and type a song name, or paste a YouTube link or a Spotify song,
album or playlist link. Several Spotify song links can be pasted together. The server reads a
whole playlist by opening its page in a browser without a window
(`server/spot/spotify_page.py`), so the playlist must be public.

1. The server finds matching songs on YouTube Music. Spotify is only used for song names.
2. The phone downloads the song with yt-dlp and converts it to MP3. This runs on the phone
   because YouTube refuses downloads from cloud servers.
3. The phone uploads the MP3 and its cover art to the server, which saves the file in
   `/srv/music/downloads` and adds it to the chosen playlist, if one was selected.

To copy files you already have:

```sh
rsync -rtpv --ignore-existing --chmod=D2775,F664 ~/Music/ ubuntu@SERVER_IP:/srv/music/
```

`--ignore-existing` stops a repeat copy from undoing edits made in the app.

Then pull down on the song list in the app. Subfolders are fine. Supported files: mp3,
m4a, flac, ogg, opus, wav. Titles and artists come from the file's tags, or from an
`Artist - Title.mp3` file name.

## How sync works

The server has the master copy. `GET /api/library` returns every song and playlist. A song's
`version` changes with each edit, and `audio_version` only when its audio is replaced, so a
device can tell what to fetch again. A desktop app can use the same endpoint. The app's side
of this is in `app/lib/library_store.dart`.

## Build the app

```sh
cd app
flutter build apk --release --split-per-abi
# Most phones: build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
```

The default server address is `defaultServer` in `lib/main.dart`. Release builds only accept `https` servers. Debug builds also accept `http`, for testing.

## Install on Windows

Run these in PowerShell, once per PC.

1. Install Git, the C++ build tools, and the programs used for downloads. Accept the
   administrator prompts.

   ```powershell
   winget install Git.Git
   winget install Microsoft.VisualStudio.2022.BuildTools --override "--passive --wait --add Microsoft.VisualStudio.Workload.VCTools --add Microsoft.VisualStudio.Component.VC.ATL --includeRecommended"
   winget install yt-dlp.yt-dlp   # also installs ffmpeg and deno
   ```

   If Visual Studio or its Build Tools are already installed, open the **Visual Studio
   Installer** instead and add **Desktop development with C++** and **C++ ATL**.

2. Turn on **Developer Mode** (`start ms-settings:developers`).
3. Close PowerShell, open it again, and install Flutter (3.50 or newer):

   ```powershell
   git clone -b stable https://github.com/flutter/flutter.git C:\Development\flutter-stable
   ```

4. In this project's folder, build Vibify and put a shortcut on the desktop:

   ```powershell
   cd app
   powershell -ExecutionPolicy Bypass -File build_windows.ps1 -Shortcut
   ```

The app is `app\build\windows\x64\runner\Release\vibify.exe`; keep the whole `Release` folder
together. To update, pull the latest code, close Vibify and repeat step 4.

The script links the plugins with junctions, because Windows can refuse Flutter's symlinks. Run it
with `-LinksOnly` before `flutter run`. To run the app's tests: `flutter test`, and on real
audio `flutter test integration_test -d windows`.

## Run the server locally

```sh
cd server
echo 'some-password' | uv run manage.py set-user me
uv run playwright install --only-shell chromium   # for Spotify playlists
uv run uvicorn spot.app:app --host 0.0.0.0   # reads songs from server/music/
uv run pytest
```
