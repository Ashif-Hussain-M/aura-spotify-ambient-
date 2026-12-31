<<<<<<< HEAD
# Aura

A lightweight, native macOS menu bar app that turns whatever is playing in Spotify into a kinetic, ambient "now playing" display adapted to every song's album art.

- **Zero dependencies**: Pure AppKit, Core Animation, Core Image, IOKit, and Carbon.
- **No Spotify API keys or login**: Uses Spotify's local `PlaybackStateChanged` distributed notifications and Apple Events.
- **Ultra-low power**: Pre-renders blurred/textured backgrounds at `0.5×` resolution once per track change, sleeps between word transitions using a single `DispatchSourceTimer`, pauses animations on pause/sleep/lock/occlusion, and disables background drift & breathing on battery or Low Power Mode.

## One-Time Build & Install

Requires only **Xcode Command Line Tools** (`xcode-select --install`).

```bash
chmod +x build.sh
./build.sh
```

This builds the release `x86_64` binary, generates the app icon, bundles `Aura.app`, ad-hoc signs it, copies it to `/Applications/Aura.app`, and opens it once. After this, you never need a terminal again.

## Permissions (One-Time)

1. The first time Aura reads or controls Spotify, macOS will ask:
   > *"Aura" wants access to control "Spotify".*
2. Click **Allow**.
3. If you ever denied it by mistake, enable it at:
   **System Settings → Privacy & Security → Automation → Aura → Spotify**.

*(Note: Because `build.sh` uses ad-hoc signing, macOS may ask once again if you re-run `build.sh` and replace the binary.)*

## Controls

- **Left-click menu bar icon** or press **`Option + Space`** anywhere: Toggle the fullscreen display.
- **While open**:
  - **Kinetic Lyrics mode (default)**: Word-by-word hero typography over the track's adapted glow & textured artwork. Move the mouse to reveal the bottom mini-player (auto-hides after 3s).
  - Press **`L`**: Switch between Kinetic Lyrics and the classic Album Card + Mini-Player layout.
  - Press **`Esc`**, **`Option + Space`**, or click the background to dismiss.
- **Right-click menu bar icon**:
  - **Show / Hide Ambient**
  - **Mini Mode** (`Option + M`): Toggle the compact floating desktop card.
  - **Kinetic Lyrics**: Toggle kinetic word-by-word mode while the overlay is open.
  - **All Displays**: Render across all monitors (off by default to save power).
  - **Open when music starts**: Automatically fade in the non-intrusive overlay after 1.5s when Spotify starts playing (default ON).
  - **Screen saver after idle**: `Off`, `1 min`, `3 min`, `5 min` (default), or `10 min` while music plays.
  - **Only on power adapter**: Restrict the idle screen saver to AC power (default ON).
  - **Launch at Login**
  - **Quit Aura**
=======
# aura-spotify-ambient-
Lightweight native macOS menu bar app that turns your Spotify playback into an adaptive ambient display with album-art lighting, glass mini-player, and synced constellation lyrics.
>>>>>>> f41a63372e33e0d60753679109d0354a090a5184
