# StreamDroid

Shows an Android phone in a native Mac window and lets you use it with the mouse,
trackpad and keyboard. Free, with nothing to install on the phone.

[Download for Mac](https://pomisoft.dev/streamdroid)

<img src="docs/window.webp" width="280" alt="A Pixel 8 in a StreamDroid window"> <img src="docs/menubar.webp" width="312" alt="The StreamDroid menu bar menu with three phones">

## What it does

- Scroll with two fingers and pinch to zoom, as on the phone itself.
- Type in any language, and copy and paste text both ways.
- Drop an APK on the window to install it, or any other file to put it in Downloads.
- Open Files (the folder button) and drag the phone's photos and downloads to the Mac.
- Paste a picture copied on the Mac. It is saved in the phone's gallery.
- Take full-resolution screenshots and record the screen to MP4, with sound.
- Play the phone's sound on the Mac (Android 11 and later).
- Open several phones at once, over USB or Wi-Fi.

## Install

It needs macOS 15 or later and `adb`. You already have `adb` if you use Android
Studio. Otherwise:

```sh
brew install --cask android-platform-tools
```

Turn on USB debugging on the phone, open StreamDroid and pick the phone.

The app is not notarized by Apple yet, so macOS blocks it the first time. Open
System Settings > Privacy & Security and click Open Anyway.

## Limits

- A pasted picture goes to the gallery, not straight into a chat.
- Files are dragged from the Files window, not off the phone's screen.
- Recordings have sound from Android 11. On Android 11 and 12 the phone is silent
  meanwhile. Some apps do not let their sound be recorded.
- A Wi-Fi phone has to be paired once with `adb pair` and `adb connect`.

## Build

```sh
brew install xcodegen
./scripts/build.sh
```

This needs Xcode. It writes `build/StreamDroid.app` and `build/StreamDroid.zip`,
for Apple Silicon and Intel.

## How it works

- `Adb.swift` talks to the running adb server directly. It never restarts the
  server, because other tools share it.
- `ServerLink.swift` copies `Resources/scrcpy-server` to the phone and runs it.
  The phone sends H.264 video and takes touches back over adb sockets.
- `VideoDecoder.swift` decodes in hardware, one frame in and one frame out.
- `ScreenView.swift` turns Mac input into touches. A two-finger scroll is one
  finger on the glass, so the phone does its own fling.
- `Recorder.swift` writes the phone's video as it is, with its sound next to it.
  Both carry times from the phone's own clock, so they stay together.
- `PhoneFiles.swift` lists photos from Android's own index and downloads from the
  folder. `FilesWindow.swift` shows them and copies one when it is dropped.
  For large photos without a gallery preview, the Mac runs `preview.dex` on
  the phone to get a small JPEG. It requires no installation. The helper exits
  when the Files window closes.
- `TypingQueue.swift` pastes text the phone's virtual keyboard cannot type.
- `TestDriver.swift` (debug builds) plays input through a named pipe.

## Checking performance

With Xcode and ffmpeg installed, run `./scripts/test_performance.sh`. It replays
1080 × 1920 video at 60 fps, checks the saved tracks and tests both recording
queue limits. The silent test jumps the timestamps forward by 30 minutes.
CPU, peak memory and decode times cover the decoder and recorder on the Mac.
Pass an emulator serial to also check photo previews, for example
`./scripts/test_performance.sh emulator-5554`.

## Updating the phone side

After editing `Android/Preview.java`, run `./scripts/build_preview.sh` with
JDK 17, Android SDK Platform 36 and Build Tools 36.0.0. The regular Mac build
uses the bundled `Resources/preview.dex` and needs no Android SDK.

`scrcpy-server` comes from https://github.com/Genymobile/scrcpy (Apache 2.0,
see `Resources/scrcpy-LICENSE.txt`). Its protocol changes between versions.
Replace the file, change `ServerLink.version`, and compare
`ControlMessageReader.java` and `Streamer.java` with `ControlMessage.swift` and
`StreamPacket`.
