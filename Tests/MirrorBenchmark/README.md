# Measuring StreamDroid over USB

This test follows a click from StreamDroid’s Mac input handler to the first
decoded frame that shows the corresponding change on Android. It also counts
distinct updates during a drag. The results describe one phone, connection,
Mac and workload together. They cannot establish a speed advantage over
another client.

## Pixel 8 results, 29 December 2026

[Raw samples from three sessions](pixel-8-usb.txt) using StreamDroid
[1.1.1 source](https://github.com/Pomis/streamdroid/commit/cfd5802cb8b2c6394c6e77b223ee74a0fd5d5f5a),
scrcpy server 5.2, a Pixel 8 on Android 16 over USB and an M4 Max Mac Studio
on macOS 26.7.1. The stream was 1080 × 2400 H.264 at a configured 16 Mbps,
with audio and recording off.

| Measurement | Samples | Median | Range |
| --- | ---: | ---: | ---: |
| Click to matching decoded frame | 90 clicks | 71.61 ms | 53.67–83.80 ms |
| Distinct decoded updates during a drag | 15 four-second intervals | 105 fps | 98.25–108 fps |

The medians pool all individual samples across the three complete sessions.
The 95th percentile of click response was 78.55 ms (86th of 90 sorted
values). A fourth session lost the test pattern when another app came to
the foreground. The runner stopped and we excluded that entire session.

## How to reproduce it

Use a dedicated Android 11+ test phone with USB debugging authorized. Build
with Xcode, JDK 17, Android SDK Platform 36 and Build Tools 36.0.0. Select
the phone explicitly by setting `SERIAL` to its identifier from `adb devices`.

```sh
./scripts/build_benchmark.sh
adb -s "$SERIAL" install build/StreamDroidBenchmark.apk
```

Open **StreamDroid benchmark** on the phone. Keep its pattern visible in
portrait and leave the device alone during the run. The temporary test app
requires no permissions. The signing key is disposable, so remove any previous
test installation before installing a fresh build.

```sh
./scripts/benchmark_mirror.sh "$SERIAL"
```

Each invocation compiles an optimized Swift runner, opens a new connection,
and runs for about a minute. To repeat the measurement, leave the same test app
in the foreground and run the command again. Remove the fixture when finished.

```sh
adb -s "$SERIAL" uninstall dev.pomisoft.streamdroid.benchmark
```

## What counts

The runner uses the app’s actual ScreenView, PhoneSession, ADB transport,
bundled scrcpy server and VideoToolbox decoder. It feeds synthetic events to
the mouse handlers in an offscreen Mac window. The Android app moves a bar
and draws a counter with a fixed signature and an inverted second row. Only
input advances the counter. The runner checks the pattern on every decoded
frame and aborts if it loses the target.

- **Click response.** Both timestamps use the Mac’s monotonic clock. Start
  immediately before mouse-down and stop at decoded frame delivery, before
  sampling the marker. Accept only the next counter value. Fail the run on
  a mismatch or a one-second timeout. Discard three warm-up clicks and keep
  30 per session, waiting 600 ms between trials.
- **Drag updates.** Send a five-second sinusoidal drag at a target of 120
  moves per second. Skip the first second, count changes in the following
  four seconds and divide by four. Repeated frames with the same counter
  contribute nothing. Repeat five times per session.

The clock excludes physical mouse latency, macOS compositing and monitor
refresh. Frames that arrive at the decoder can outnumber frames a monitor
shows. The test uses a simple pattern and adds a small amount of work to
inspect each frame. Real apps, other hardware and Wi-Fi can behave differently.

## Checking the benchmark without a phone

Run `./scripts/benchmark_mirror.sh --check` to exercise marker detection on
synthetic frames. This checks counter values at both ends of the byte range,
a mixed pattern, incorrect signatures, reversed rows and a blank image.
