<div align="center">

# Music Notch

**Your music, right where you can see it.**

A small native macOS player that brings the current track and playback controls to your MacBook's notch.

[Download Music Notch](https://github.com/sodik4647-hub/music-notch/raw/refs/heads/main/Music-Notch.zip) · [Installation](#installation) · [Build from source](#build-from-source)

</div>

## What it does

- Shows the current track, artwork, and an animated equalizer beside the notch.
- Expands into a player with play/pause, previous and next controls, and a seekable timeline.
- Works with Yandex Music by default; turn off **Yandex Music only** in the menu bar to use other compatible system players.
- Can show or hide itself when Yandex Music starts or quits, and optionally sync likes with a Yandex Music account.
- Lives in the menu bar and can start automatically when you sign in.

## Requirements

- macOS 13 or later. A MacBook with a camera notch is recommended.
- A compatible music player. The Yandex-specific features require the Yandex Music desktop app.
- The downloadable build is for Apple silicon. Intel users can build from source on their own Mac.

## Installation

1. Download [Music-Notch.zip](https://github.com/sodik4647-hub/music-notch/raw/refs/heads/main/Music-Notch.zip), unzip it, and move **Music Notch.app** to your Applications folder.
2. Open the app. It appears as a music note in the menu bar. If Yandex Music is not running, the island may be hidden until you start it. Use the menu bar icon to show it or change the player filter.
3. The app is ad-hoc signed, not notarized by Apple. macOS may block its first launch. If you trust the download, open **System Settings → Privacy & Security** and use **Open Anyway**, then confirm.
4. **Launch at login is enabled by default.** You can turn it off from the music-note menu. Quit the app from the same menu.

The equalizer may ask for permission to record system audio. Audio is analyzed locally for the visualization.

## Yandex Music likes

Choose **Connect Yandex Music (likes)…** from the menu bar and follow the prompts. This optional feature asks you to paste an OAuth token or redirect URL; treat it like a password and do not share it. The token is stored in a local file at `~/Library/Application Support/MusicNotch/yandex_token`, with permissions restricted to your user account. Disconnecting the account removes that file. The app contacts Yandex services to authenticate, look up tracks, and synchronize likes.

## Build from source

Install Apple's Command Line Tools (`xcode-select --install`), then run:

```sh
git clone https://github.com/sodik4647-hub/music-notch.git
cd music-notch
./build.sh
```

The bundled `adapter.zip` is unpacked automatically on the first build. The script builds and ad-hoc signs `Music Notch.app` for the current Mac's architecture. Move the app to Applications before launching it so that launch at login points to its permanent location.

## How it works

Music Notch is written in Swift and SwiftUI. It uses [MediaRemote Adapter](https://github.com/ungive/mediaremote-adapter) to read system Now Playing information and send playback commands. The adapter uses private macOS APIs; playback support can change with macOS updates or differ between players.

## License

Music Notch is available under the [MIT License](LICENSE). The bundled MediaRemote Adapter is separately licensed under the [BSD 3-Clause License](ADAPTER-LICENSE.txt).
