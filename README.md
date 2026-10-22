# Mac Audio Sync

Play the same music on two (or more) Macs at the same time, in sync, so they work as one
speaker system. Put one MacBook on **Left** and the other on **Right** and you have a stereo pair.

- **Host**: the Mac that has the music. It plays locally too (optional).
- **Speaker**: every other Mac. It finds the Host on the network and plays along.

Sources on the Host:

| Source | What it plays | Requirements |
|---|---|---|
| Music Files | Your own files: MP3, AAC/M4A, ALAC, FLAC, WAV, AIFF, CAF. Gapless playlist. | — |
| System Audio | Whatever apps play on this Mac's current output: Spotify, Apple Music, YouTube in a browser… The original output is muted and replayed in sync on every Mac. | macOS 14.2+, "System Audio Recording" permission |
| Sync Test | A click every half second, for calibrating by ear. | — |

DRM-protected files can't be read directly; use System Audio for streaming services.

## Build

Requires Xcode (or the Command Line Tools) with Swift 6.

```bash
make app
```

This produces `build/MacAudioSync.app` (ad-hoc signed). Open it with:

```bash
open build/MacAudioSync.app
```

Run the tests:

```bash
swift test
```

## Put it on the second Mac

Either build it there the same way, or copy the app:

```bash
make zip
```

Send `build/MacAudioSync.zip` to the other Mac (AirDrop works), unzip it, and move the app to
Applications. Because the app is not notarized, macOS blocks the first launch: open it once, then go to
**System Settings › Privacy & Security** and click **Open Anyway**. Alternatively, remove the
quarantine flag:

```bash
xattr -dr com.apple.quarantine /Applications/MacAudioSync.app
```

## Use it

1. Connect both Macs to the same Wi-Fi or wired network.
2. On the Mac with the music: choose **Host**, pick a source, click **Start Hosting**, then play.
3. On the other Mac: choose **Speaker** and click **Connect** next to the Host's name. If it doesn't
   show up, type the Host's IP address (System Settings › Wi-Fi › Details) in the address field.
4. Optional: set one Mac to **Left** and the other to **Right** under *Output*.

By default the Host asks before a new Mac can join: click **Allow** under *Waiting to Connect*
(each Mac is remembered; you can forget it later). Turn off "Ask before new Macs connect" to let
any Mac on the network join.

The first time, macOS asks for permission to find devices on the local network (allow it on both
Macs), and the Host may ask whether to accept incoming connections (allow). System Audio asks for
**System Audio Recording** permission on first use.

### Calibrating

Each Mac compensates for its own speaker latency automatically, but different models or Bluetooth
speakers can still be a few milliseconds apart. On the Host choose **Sync Test**, stand between the
Macs, and nudge **Trim** on one of them until the clicks sound like a single click. Positive trim
makes that Mac play later. Trim is remembered per Mac.

## How it works

- **Shared clock.** The Speaker measures the Host's clock with UDP request/response pairs stamped by
  the kernel when packets arrive. It keeps the lowest-delay third of 30 seconds of samples and fits
  offset + drift (least squares), which gives sub-millisecond agreement over Wi-Fi.
- **Timeline.** Audio is a numbered sequence of frames. The Host publishes *segments* that say
  "frame N plays at Host time T"; pause, seek and track changes end one segment and start another.
  File audio is sent up to 3 seconds ahead; system audio plays at capture time + latency (300 ms by
  default).
- **Playback.** Every Mac, including the Host, runs the same real-time renderer (C, no locks or
  allocation on the audio thread). For each audio callback it computes which frame should be
  coming out of the speaker at that instant — including the device's own output latency — and a
  small rate correction (≤ 0.1 %, inaudible) keeps it locked to the timeline. A 64-tap windowed-sinc
  resampler handles the correction and 44.1/48 kHz differences.
- **Network.** TCP (Bonjour `_macaudiosync._tcp`, port 52740) carries control messages and 16-bit
  PCM (about 1.4 Mbit/s); a separate UDP port carries clock sync.

See [DESIGN.md](DESIGN.md) for details.

## Command line

The same binary has headless modes for testing (`MacAudioSync --help`), for example a single-Mac
end-to-end sync measurement with a simulated clock difference:

```bash
B=build/MacAudioSync.app/Contents/MacOS/MacAudioSync
$B --host --click --virtual-output /tmp/host.wav --duration 40 --port 52800 &
$B --speaker 127.0.0.1:52800 --virtual-output /tmp/speaker.wav --duration 35 --fake-offset-ms 7000 --fake-skew-ppm 80
$B --analyze /tmp/host.wav /tmp/speaker.wav
```

## Troubleshooting

- **Speaker can't find the Host**: check both Macs allowed Local Network access (System Settings ›
  Privacy & Security › Local Network) and that the network doesn't isolate clients (guest networks
  often do). Try the IP address.
- **Echo or flam**: play the Sync Test and adjust Trim. Bluetooth outputs often misreport latency.
- **Dropouts on busy Wi-Fi**: move closer to the router, or use Ethernet on one Mac. With System
  Audio, raise the latency.

The audio travels unencrypted over your local network. "Ask before new Macs connect" controls who
receives it, but it is a consent prompt, not encryption.
