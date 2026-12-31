# StreamDroid

StreamDroid is a free, native Mac wrapper for [Android Debug Bridge (ADB)](https://developer.android.com/tools/adb)
and [scrcpy](https://github.com/Genymobile/scrcpy). Mirror and control your
Android phone with your Mac’s mouse, trackpad and keyboard.

ADB connects your Mac to the phone. StreamDroid runs the bundled scrcpy server
on Android to stream video and audio and handle input. StreamDroid provides the
Mac client, including the menu bar, trackpad gestures, file browser and recording
controls. You need `adb` on your Mac. The scrcpy desktop app is optional.

[Download for Mac](https://pomisoft.dev/streamdroid)

<img src="docs/window.webp" width="280" alt="A Pixel 8 in a StreamDroid window"> <img src="docs/menubar.webp" width="312" alt="The StreamDroid menu bar menu with three phones">

## What it does

- Scroll with two fingers and pinch to zoom, as on the phone itself.
- Type in any language, and copy and paste text both ways.
- Drop an APK on the window to install it, or any other file to put it in Downloads.
- Open Files (the folder button) and drag the phone's photos and downloads to the Mac.
- Paste a picture copied on the Mac. It is saved in the phone's gallery.
- Press ⌘S or click the camera to copy and save a screenshot. The phone
  window flashes and a thumbnail appears in the lower left. Drag it to
  Finder or another app to copy the full PNG, or click it to reveal the file.
  Hover to keep the thumbnail visible past five seconds. If the phone can’t
  provide a full-resolution screenshot, StreamDroid saves the mirrored frame
  and tells you.
- Press ⌘R to start or stop recording. Choose **Record Sound Too** before you
  start. That choice stays with the recording even if another phone changes it.
- Play the phone's sound on the Mac (Android 11 and later).
- Open several phones at once, over USB or Wi-Fi.
- Keep a separate Mac window size and position for each phone screen and orientation.

Screenshots and MP4s go to `~/Pictures/StreamDroid`. Changing video size
or switching displays starts a new MP4 part. Quitting waits for all parts to
finish saving. Captures and **Save to Downloads** add a number if the name is
already taken. A drag to an occupied destination fails without replacing it.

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

## Foldable phones

When Android resizes the main display, StreamDroid follows the new picture.
If a fold changes the active built-in display ID, StreamDroid reconnects the
video and controls while keeping the window open. The Mac remembers each
display and video size separately. Start a fresh gesture after a transition.

On Android 10 and later, a temporary helper watches display changes. It
prefers the main display while it is on, and switches when exactly one other
non-private built-in screen is on. External monitors and virtual displays
are ignored. If a device restricts display detection, mirroring falls back
to the default display. Android still decides which apps can run on a
closed phone. On a secondary display, screenshots use the mirrored frame.

## Build

```sh
brew install xcodegen
./scripts/build.sh
```

This needs Xcode with Swift 6. It writes `build/StreamDroid.app` and `build/StreamDroid.zip`,
for Apple Silicon and Intel.

## How it works

- `AdbSocket.swift` talks to the running adb server directly. `Adb.swift` runs
  individual commands with time limits. Neither stops the shared adb daemon.
- `DisplayObserver.swift` runs `displays.dex` over a dedicated ADB socket.
  The phone sends events when the active panel changes. Closing the socket
  stops the helper. Initial detection has a three-second timeout.
- `MirrorConnection.swift` owns the video and control channels for one connection.
  Startup has a 12-second deadline through the first decoded frame. A live
  phone can stay still indefinitely.
- `ServerLink.swift` copies `Resources/scrcpy-server` to the phone and runs it.
  The phone sends H.264 video and takes touches back over adb sockets.
- `VideoDecoder.swift` decodes in hardware, one frame in and one frame out.
- `ScreenView.swift` turns Mac input into touches. A two-finger scroll is one
  finger on the glass, so the phone does its own fling.
- `Recorder.swift` writes the phone's video as it is, with its sound next to it.
  Both carry times from the phone's own clock, so they stay together.
- `StagedFile.swift` keeps incomplete files private and moves them into place
  with an exclusive rename on the destination volume.
- `PhoneFiles.swift` lists photos from Android's own index and downloads from the
  folder. `FilesWindow.swift` shows them and copies one when it is dropped.
  When a preview is missing, `preview.dex` can shrink a photo or extract
  a video frame on the phone and send a small JPEG to the Mac. The helper
  requires no installation and exits when the Files window closes.
- `TypingQueue.swift` pastes text the phone's virtual keyboard cannot type.
- `TestDriver.swift` (debug builds) plays input through a named pipe.

## Tests

Run `./scripts/test_reliability.sh` for concurrent saves, failed pulls,
subprocess and socket timeouts, protocol framing and keyboard input. It uses
temporary files and local sockets. No phone or adb installation is needed.

With Xcode and ffmpeg installed, run `./scripts/test_performance.sh`. It replays
1080 × 1920 video at 60 fps, checks the saved tracks and tests both recording
queue limits. It also checks rotation, quitting during two simultaneous saves,
and screenshot fallback. The silent test jumps the timestamps forward by 30 minutes.
CPU, peak memory and decode times cover the decoder and recorder on the Mac.
Pass an emulator serial to also check reconnects, downloads and media previews, for example
`./scripts/test_performance.sh emulator-5554`.

Run `./scripts/test_screenshot_preview.sh` to check the thumbnail, rotation,
hover, dismissal, clipboard and drag contents. Pass an emulator serial to
test a live screenshot instead. Both modes use temporary files and private
pasteboards.

Run `./scripts/test_foldables.sh` for offline decoder, window placement,
and reopen tests. The test replays Fold and Flip screen sizes, including
rotation near the edge of the desktop. For a live run on a dedicated Pixel
Fold emulator, build the [test pattern](Tests/MirrorBenchmark/README.md)
and install it on the emulator. Start unfolded with the pattern open and
run `./scripts/test_foldables.sh emulator-5556` using your emulator’s serial.
Follow the terminal prompts to fold, unfold and rotate. The test holds a
gesture across each transition, then checks that a new click changes the
decoded pattern. Restore automatic rotation when finished.

The Pixel Fold emulator uses display ID 0 for both panels. To exercise a
second ID the test creates a temporary virtual display, checks that the
observer ignores it, and explicitly switches the mirror there and back.
The Android helper tests check selection using synthetic display lists.
Physical dual-ID foldables still need hardware verification.

For USB input response and drag frame rates, see the
[physical phone benchmark](Tests/MirrorBenchmark/README.md). It checks
the actual change in each decoded frame and includes the raw results.

## Updating the phone side

The regular Mac build uses bundled helpers and needs no Android SDK.
After changing a helper, use JDK 17, Android SDK Platform 36 and Build
Tools 36.0.0 to regenerate it.

```sh
./scripts/build_phone_helper.sh Preview
./scripts/build_phone_helper.sh DisplayObserver
```

Append `--check` to compare against the bundled dex without overwriting
it. This also runs the display selection tests for DisplayObserver.

`scrcpy-server` comes from https://github.com/Genymobile/scrcpy (Apache 2.0,
see `Resources/scrcpy-LICENSE.txt`). Its protocol changes between versions.
Replace the file, change `ServerLink.version`, update `scripts/scrcpy-server.sha256`
after checking the new release, and compare
`ControlMessageReader.java` and `Streamer.java` with `ControlMessage.swift` and
`StreamPacket`.
