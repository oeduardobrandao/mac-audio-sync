# Mac Audio Sync — design

Two (or more) Macs on the same LAN play the same audio in sample-level sync, acting as one
dual-speaker system. One Mac is the **Host** (owns the music + the master clock), the others
are **Speakers**. The Host can also play locally (default on).

## Goals
- Audible sync between Macs: target < 1 ms steady-state on Wi-Fi, no drift over hours.
- Two sources: (1) local music files / playlist (gapless), (2) "System audio" — anything any app
  plays (Spotify, Music, browser) via Core Audio process taps (macOS 14.2+).
- Per-device channel mode (Stereo / Left / Right / Mono) so two MacBooks can be a stereo pair,
  per-device volume, per-device latency trim (ms) for fine calibration, calibration click track.
- No external dependencies. SwiftPM project, `make app` produces `MacAudioSync.app`.

## Time model
- Every machine has its own monotonic clock = `mach_absolute_time` converted to ns ("local ns").
- The Host's local ns is the **shared timeline**. Speakers estimate `hostNs = localNs + offset + skew*(localNs - ref)`.
- Clock sync: UDP request/response, NTP 4-timestamp exchange. BSD sockets with
  `SO_TIMESTAMP_MONOTONIC` → kernel receive timestamps in mach ticks (t1 on host, t3 on client).
  Client polls every 50 ms for the first 2 s, then every 250 ms. Estimator keeps a ~30 s window,
  selects the lowest-RTT third of samples, fits offset(t) by least squares (offset + skew).
  Speaker stays silent until the estimator has converged.

## Stream model
- Audio stream = Float32 stereo frames with a **global frame counter** that never resets during
  a session and is contiguous (host sends every frame exactly once, in order, no gaps).
- Stream sample rate fixed per session: 48 kHz in file/click mode; tap rate in system-audio mode.
- A **segment** maps a range of stream frames onto the timeline:
  `{id, startFrame, endFrame (open = nil), anchorHostNs, anchorFrame, framesPerSecond}` —
  frame f is heard at `anchorHostNs + (f - anchorFrame) / framesPerSecond`.
  Pause / seek / track change = end current segment at a future frame E, start a new segment at
  the next unproduced frame with a future anchor time. Frames between E and the new start are
  never played. Live (tap) mode periodically re-anchors the open segment (capture clock drift).
- Host sends the full list of live segments (`timeline` message) on every change — idempotent.
- File mode produces up to 3 s ahead of playback; system-audio mode plays at capture + L (default 300 ms).

## Playback (every device incl. Host)
- AUHAL default output unit, render callback in C (no Swift/ARC/locks on the audio thread).
- Ring buffer (2^21 frames ≈ 43 s) indexed by global frame; writer publishes `writtenEnd` with
  release semantics; reader validates `[firstFrame, writtenEnd)` and the ring window.
- Timeline published to the audio thread via a seqlock, already converted to *local* ns.
- Per callback: heard time `t = outputHostTime + deviceLatency + streamLatency - trim`;
  pick segment covering t; `target = anchorFrame + (t - anchorLocalNs) * framesPerNs`.
  PI servo adjusts the resampling ratio (feed-forward `framesPerNs*1e9/outRate`, clamp ±1000 ppm)
  so `readPos` tracks `target`; |error| > 8 ms or segment change → jump with crossfade.
- Resampler: 64-tap Kaiser windowed sinc, 512-phase polyphase table with linear phase interpolation,
  cutoff 0.96·min(1, outRate/inRate). Handles drift and 44.1↔48 k.
- Gain: segment-edge fades (5 ms in / 10 ms out), smoothed volume, channel mode mapping.

## Network
- TCP control+audio over Network.framework, Bonjour `_macaudiosync._tcp`; manual IP fallback.
- Framing: 4-byte big-endian length + 1-byte type + payload. Control = JSON, audio = binary
  `{startFrame i64, frameCount u32}` + Int16 interleaved stereo (1.5 Mbit/s).
- Late joiners receive the current segments plus a backlog from the Host's own ring.
- Speaker → Host status every 1 s (sync error, offset quality, buffer, underruns) shown on Host.

## Source: system audio
- `CATapDescription(stereoGlobalTapButExcludeProcesses: [own process])`, `muteBehavior = .mutedWhenTapped`
  → originals are muted and re-played in sync by every device (incl. the Host). Private aggregate
  device with the tap, IOProc writes into the Host ring; capture timestamps drive the segment anchor.
- Refuses to start if the own process object can't be resolved (would cause a feedback loop).
