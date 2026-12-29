# StreamDroid

Shows an Android phone in a native Mac window and lets you use it with the mouse,
trackpad and keyboard. Free, with nothing to install on the phone.

[Download for Mac](https://pomisoft.dev/streamdroid)

<img src="docs/window.webp" width="280" alt="A Pixel 8 in a StreamDroid window"> <img src="docs/menubar.webp" width="312" alt="The StreamDroid menu bar menu with three phones">

## What it does

- Scroll with two fingers and pinch to zoom, as on the phone itself.
- Type in any language, and copy and paste text both ways.
- Drop an APK on the window to install it, or any other file to put it in Downloads.
- Take full-resolution screenshots and record the screen to MP4.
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

- Pictures on the Mac clipboard cannot be pasted, only text and files.
- Files cannot be dragged from the phone to the Mac.
- Recordings have no sound.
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
- `TypingQueue.swift` pastes text the phone's virtual keyboard cannot type.
- `TestDriver.swift` (debug builds) plays input through a named pipe.

## Updating the phone side

`scrcpy-server` comes from https://github.com/Genymobile/scrcpy (Apache 2.0,
see `Resources/scrcpy-LICENSE.txt`). Its protocol changes between versions.
Replace the file, change `ServerLink.version`, and compare
`ControlMessageReader.java` and `Streamer.java` with `ControlMessage.swift` and
`StreamPacket`.
