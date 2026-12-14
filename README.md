# Speaker Sync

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

## Mac App Store build

The App Store edition is listed as **SpeakerSync** (shown as "Speaker Sync" on the Mac) (bundle ID `com.oeduardobrandao.speakersync`,
team 44NSTUX8J9). It's sandboxed (network client/server, user-selected files read-only) and
universal (Apple silicon + Intel). `make app` stays the unsandboxed development build.

It needs [XcodeGen](https://github.com/yonaskolb/XcodeGen) and an Apple account signed in at
Xcode › Settings › Accounts, which lets Xcode create the distribution certificates and profile.

```bash
make appstore-archive   # build/SpeakerSync.xcarchive, from AppStore/project.yml
open build/SpeakerSync.xcarchive
```

In the Organizer: **Distribute App › App Store Connect**, which signs with the team's
cloud-managed distribution certificate and uploads. `make appstore-upload` does the same from the
command line, but only if `xcodebuild` sees the Xcode account (with Xcode 27 it reports "No
Accounts", so use the Organizer).

Before each upload, raise `CURRENT_PROJECT_VERSION` (and `MARKETING_VERSION` for a new version)
in `AppStore/project.yml`. The app record has to exist in App Store Connect first.

The sandboxed app keeps its settings in its own container, so trim and other settings start over.
On a Mac that ran the development build, macOS may ask once whether Speaker Sync may use the
existing key in the keychain (click Always Allow).

## Put it on the second Mac

Both Macs need version 2.0 (or newer): it speaks a new, encrypted protocol. A 2.0 Host tells an
older Speaker to update, and a 2.0 Speaker says when the Host is older and needs updating.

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

By default the Host asks before a new Mac can join. When a Mac first connects, both Macs show the
same six-digit code: the Host under the Mac's name in *Waiting to Connect*, the Speaker while it
waits. Click **Allow** only if the codes match (otherwise **Deny**); the Host asks once more,
naming the code, so look at the Speaker again before you confirm. The Host remembers each allowed
Mac by its key, not its name, and lets it in without asking from then on; **Forget** it (under
"Ask before new Macs connect") to be asked again. Macs allowed by an earlier version have to be
allowed again. Turn off "Ask before new Macs connect" to let any Mac on the network join; the audio
is encrypted either way.

A Speaker waits at most 10 minutes for someone to click Allow, and gives up if pairing is
interrupted three times (each attempt shows a new code). It then says why; click **Connect** to
try again.

The first time, macOS asks for permission to find devices on the local network (allow it on both
Macs), and the Host may ask whether to accept incoming connections (allow). System Audio asks for
**System Audio Recording** permission on first use.

Each Mac keeps its key in the login keychain. After you install a new build, macOS may ask once,
when you start hosting or connect, whether MacAudioSync may use it: click **Always Allow**. With
Deny, that Mac uses a temporary key until you quit, so a Host asks to allow it again. The key
belongs to that Mac: a keychain or user folder moved to another Mac (Migration Assistant, a
restored backup) doesn't bring it along, so the other Mac makes its own and Hosts ask to allow it.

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
  PCM (about 1.4 Mbit/s), encrypted and authenticated (Noise XX handshake, then ChaCha20-Poly1305);
  a separate UDP port carries clock sync, which is not.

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

Audio and control messages are encrypted and authenticated, and with "Ask before new Macs connect"
on, only Macs you allowed receive the audio. The clock-sync packets (UDP) are not: someone on your
network could throw a Speaker out of sync, but not listen in or change what it plays. The code
protects the Host, which only lets in the Mac you compared it with: with the limits above, a device
relaying between the two Macs gets matching codes about once in 10,000 to 20,000 Connect clicks. A
Speaker plays whatever Host it connects to. Details in [DESIGN.md](DESIGN.md#security).
