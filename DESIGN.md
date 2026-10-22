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
  Speaker stays silent until the estimator has converged: >= 12 samples and either a trustworthy
  estimate (jitter <= 1 ms and minRtt/2 + jitter <= 4 ms) or 3 s of samples. A forged reply can't
  trap (bounded host times, saturating conversions). The Host answers from the exact address it
  was asked on (IPV6_PKTINFO), so multi-homed Hosts work. After sleep/wake (or an estimate jump
  > 20 ms) the Speaker restarts clock sync and stays silent until re-converged.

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
  PI servo adjusts the resampling ratio. Feed-forward = `framesPerNs` × the *measured* local ns per
  output frame (device-rate estimator over a 20–40 s sliding baseline of callback timestamps /
  mSampleTime), so device-vs-mach-clock drift never has to be learned by the integrator; the
  integrator survives segment changes and only resets via `sc_renderer_reset_state` (output
  restart); anti-windup pauses integration while saturated or after phase steps. Clamp ±1000 ppm.
  so `readPos` tracks `target`; |error| > 8 ms or segment change → jump with crossfade.
- Resampler: 64-tap Kaiser windowed sinc, 512-phase polyphase table with linear phase interpolation,
  cutoff 0.96·min(1, outRate/inRate). Handles drift and 44.1↔48 k.
- Gain: segment-edge fades (5 ms in / 10 ms out), smoothed volume, channel mode mapping.

## Network
- TCP control+audio over Network.framework, Bonjour `_macaudiosync._tcp`; manual IP fallback.
- Message = 1-byte type + payload. Control = JSON, audio = binary `{startFrame i64, frameCount u32}`
  + Int16 interleaved stereo (1.5 Mbit/s). After a Noise XX handshake every message travels as one
  encrypted record in a frame of 4-byte big-endian length + 1-byte kind + body (see Security); only
  a `bye` refusing a connection before the handshake is sent in plaintext, in the v1 format.
- Late joiners receive the current segments plus a backlog from the Host's own ring.
- Speaker → Host status every 1 s (sync error, offset quality, buffer, underruns) shown on Host
  (at most one per 250 ms per Speaker is acted on; see Security).

## Source: system audio
- Tap scoped to the current default output device (`CATapDescription(excludingProcesses: [own],
  deviceUID:, stream:)`, mixdown stereo), `muteBehavior = .mutedWhenTapped`; only the tap's stream
  is enabled on the aggregate (the device's own inputs/microphone never run).
  → originals are muted and re-played in sync by every device (incl. the Host). Private aggregate
  device with the tap, IOProc writes into the Host ring; capture timestamps drive the segment anchor.
- Refuses to start if the own process object can't be resolved (would cause a feedback loop).

## Security
- Identity: one X25519 key pair per Mac (CryptoKit). The app stores the private key as a
  generic-password item in the login keychain, not synchronizable, with a 0600 file in Application
  Support (in a 0700 folder) as the fallback when the keychain won't store it; the file is never
  read or written through a symlink, and only a 32-byte file counts. Order: keychain → file →
  create. If the item exists but can't be read (the user clicked Deny) the file is used if present,
  else a key for this run only — never a new stored key that would replace the old identity.
  Each Mac must have its own key, but a login keychain or an Application Support folder can be
  copied to another Mac (Migration Assistant, a restored backup), and keychain `ThisDeviceOnly` has
  no effect on the file-based login keychain. So both names carry the Mac's hardware UUID (IOKit
  `IOPlatformUUID`): account `device-key-<UUID>`, file `identity-<UUID>.key` (`device-key` and
  `identity.key` without one). A copy is not found on another Mac, which creates its own key (and
  its Hosts ask to allow it again). Loaded once per launch, when hosting or a connection first
  starts, never when the window opens. `--host`/`--speaker` and the tests use a new key per run
  (EphemeralIdentityStore); only the opt-in tests (MAS_KEYCHAIN_TESTS=1) touch the keychain.
  Fingerprint = lowercase hex SHA-256 of the public key; the UI shows its first 16 digits
  ("This Mac's key", "Host key", Allowed Macs).
- Why Noise and not TLS: Network.framework's TLS needs a SecIdentity (certificate + key), and macOS
  has no API to create a self-signed X.509 certificate; CryptoKit's Curve25519 keys can't become
  SecKeys; TLS-PSK would still need a key exchange at first contact. Instead:
  `Noise_XX_25519_ChaChaPoly_SHA256`, a small, well-analysed pattern (mutual authentication of
  static keys, forward-secret transport keys) built from CryptoKit primitives, written from the
  spec (rev. 34) and checked against the cacophony test vector. The Speaker initiates, the Host
  responds; handshake payloads are empty; the prologue "MacAudioSync wire protocol 2" is bound
  into the handshake hash.
- Frames keep the v1 shape `[u32 BE length of kind + body][kind][body]`, so different versions
  recognise each other instead of failing on garbage:
  `0x40` handshake: `[version 2][Noise message]`.
  `0x41` record: ChaChaPoly(type byte + payload of one message) + 16-byte tag; the 5 header bytes
  are the associated data; nonce = per-direction 64-bit counter (TCP keeps order, nothing on the
  wire). Every sealed record must be sent, in sealing order: the Host seals right before sending,
  on its queue; a broadcast is encoded once and sealed per Speaker.
  Before the handshake completes, frames are bounded to 8 KB and only two plaintext v1 frames are
  recognised: a v1 `hello` as the first frame (Host answers with a plaintext `bye("this Host needs
  Mac Audio Sync 2.0 or newer")`) and a `bye` (Speaker fails with "refused by host: …"; a v1
  Host's answer to the handshake, "protocol error: unknownType(64)", becomes "the Host runs an
  older version of Mac Audio Sync").
  After it, anything but a valid record closes the connection. A record's length is checked as
  soon as its 4 bytes arrive: at most 64 KB from a Speaker (it only sends small control messages),
  1 + 4 MiB + 16 from the Host. The Host reads at most 16 KB per receive, which bounds the work one
  connection puts on the queue that every connection and the audio pump share.
- Approval (Host option "Ask before new Macs connect", default on in the app, always off in the
  CLI host): a Speaker is admitted only if the key fingerprint its handshake proved is in the
  Host's approved keys — never by anything in `hello` (proto, name, app version), which must be the
  first record; handshake + `hello` within 5 s. At most 16 connections (more get a plaintext `bye`
  before any handshake) and 8 held Speakers (pending or mid-pairing); one mid-pairing that hasn't
  sent its nonce 5 s after the commitment is closed (`bye("pairing timed out")`).
  A newer connection with the same key replaces the old one from any address (a Speaker
  reconnecting before its old socket timed out). If it needs approval, the held cap (counting only
  other keys) and the pairing budget are checked first, and the old connection is closed only once
  the newcomer is held: a refused newcomer leaves the listed row and its code alone.
  The waiting list has one row per key, in the order the keys were first held: a Speaker that
  reconnects keeps its place, new keys go to the bottom. Its row is gone while the new connection's
  exchange runs (until its nonce, at most 5 s), so the rows below it move up meanwhile; a click
  that lands on the wrong row is caught by the confirmation, which names that row's Mac and code.
- Text from the other Mac, or from anyone on the LAN, is only a label, cleaned before it is shown
  or logged (WireText): every whitespace run becomes one space; control, format (bidi overrides
  and isolates, zero-width characters, tags), private-use, surrogate and unassigned characters are
  dropped, and so are the other default-ignorable ones (Hangul fillers, the combining grapheme
  joiner; variation selectors stay); a character keeps at most 4 nonspacing or enclosing marks;
  the result is trimmed and cut to whole characters. Speaker names (on the Host), the Host name in
  `welcome` and Bonjour service names (on the Speaker, which shows the latter until `welcome`, so
  while it shows the pairing code too): 64 characters, "Unnamed Mac" if nothing is left. Output
  device in `status`: 128; track titles and artists: 256; a lost connection's reason as the
  Speaker shows it ("Connection lost: …", a sealed `bye`'s text included): 200 (a plaintext `bye`
  is cut to printable ASCII). A message that fails to decode is reported by the kind of error and
  the field, never the value. A waiting Speaker's name has a line of its own, never part of an
  instruction (only the confirmation's title quotes it); on the Speaker's one-line status, cut at
  its end, the code comes before the Host's name.
- Pairing, for a key the Host doesn't know (PairingCode, as in Bluetooth numeric comparison):
  Host → Speaker `pairCommit` C = SHA-256(label ‖ h ‖ Nh); Speaker → Host `pairNonce` Ns;
  Host → Speaker `pairReveal` Nh, then `pending`. h = handshake hash, Nh / Ns = 32 random bytes.
  The Speaker checks C (mismatch → disconnect, "pairing failed"); both sides compute
  code = SHA-256(label ‖ h ‖ Nh ‖ Ns) → 64 bits mod 10^6 ("123 456"). Only then does the Host list
  the Speaker (name, address, code); the user compares the two screens. Allow asks once more,
  "Allow “<name>”? Only if that Mac shows <code>.", with the code the row showed when it was
  clicked, and approves only if the row still shows that code (a Speaker that reconnected in the
  meantime has a new one, not compared yet). Then the fingerprint is remembered (UserDefaults
  `pairedSpeakers`, fingerprint → name) and the Speaker joins. Deny → sealed `bye("not accepted")`,
  the Speaker stops retrying; nothing is remembered.
  Why commit-reveal: a relay in the middle runs one handshake with each side, so h differs. A code
  derived from h alone would let it re-roll its own keys until the two codes agree — about 10^6
  handshakes, seconds of CPU. With the commitment, whoever sits in the middle must fix one side's
  nonce before seeing the other's, so a code from its exchange with the Host matches one from its
  exchange with the Speaker with probability 10^-6. Keys cost nothing, so what is bounded is
  exchanges, on both sides:
  - Speaker, per Connect click (SpeakerSession; automatic reconnects count towards it): at most 3
    exchanges are answered — the 4th commitment is refused before any nonce goes out
    ("Pairing with <host> was interrupted too often") — and approval is waited for at most 10
    minutes from the first `pending` (reconnects don't restart the clock; then a `bye`, "<host>
    didn't accept this Mac within 10 minutes"). Either way the Speaker stops retrying until the
    user clicks Connect again. Neither counts as a decline. `--speaker` prints each code, and a
    line when it stops showing it ("no longer valid"), since the old line stays in the terminal.
  - Host, for all Speakers together: at most 8 exchanges at once, then one every 30 s; beyond that
    a sealed `bye("too many pairing attempts")` before any commitment (the Speaker retries). In
    10 minutes that is at most 8 + 20 = 28. The budget (PairingBudget) belongs to the app, not to
    one Start Hosting: stopping and starting hosting or switching roles doesn't refill it, only
    quitting and reopening the app does.
  A relay wins only if a code the Speaker shows equals a code the Host lists at the same time. Each
  of the Speaker's ≤ 3 codes, when it appears, meets at most the 8 rows the Host lists then; each
  code the Host lists later — ≤ 28 in those 10 minutes — meets the one code the Speaker shows. So
  at most 3 × 8 + 28 = 52 chances of 10^-6: about 5 × 10^-5 per Connect click. (A `welcome` also
  restarts the 10 minutes, and a fake Host can send one in between; every new code still costs one
  of the 3 exchanges, so even then it is at most 3 × 8 + 3 × 28 chances, ≈ 10^-4.)
- Protected: audio and every control message, both ways, are confidential and authenticated;
  an altered, injected, replayed or reordered record fails to decrypt and closes that connection.
  With asking on, only paired keys receive audio (a held Speaker gets the pairing messages,
  `pending` and ping echoes, nothing else). A copied name or ID can't join or take over an approved
  Speaker's place: that needs its private key. Only a sealed `bye("not accepted")` stops a Speaker
  retrying as a decline; a plaintext refusal is shown as "refused by host" (any "declined" / "not
  accepted" text dropped) and retried every 2 s. Per connection the Host echoes at most one ping
  and acts on at most one `status` per 250 ms (extras are dropped; normal Speakers send one every
  2 s and 1 s), so a flood costs it little.
- Not protected:
  - UDP clock sync is unauthenticated but bounded: the Speaker's socket is connected to the Host's
    address and drops other sources, a reply must echo the request's seq and t0, and RTT / host
    time bounds and saturating conversions apply (Time model). Someone on the LAN who sees the
    requests can still forge replies and throw a Speaker out of sync or silence it, but not read,
    inject or alter audio.
  - The Speaker trusts whichever Host it connects to: it shows the Host's key but doesn't pin it,
    so a fake Host (a spoofed Bonjour name) or a relay with its own key can play its own audio on
    it or decline it with a sealed `bye`. The code protects the Host side: who receives its audio.
  - Sizes and timing of the traffic (e.g. whether audio is playing) and addresses are visible; the
    Bonjour advertisement carries the Host's name.
  - Anyone on the network can still disrupt: take up the 16 connection slots, use up the pairing
    budget (new Speakers then wait for a turn), make a waiting Speaker give up (by interrupting its
    pairing or keeping it waiting; the user then clicks Connect again), inject a plaintext `bye`
    before a handshake, reset TCP.
  - With "Ask before new Macs connect" off, any Mac that can reach the Host joins and receives the
    audio — still encrypted on the wire.
  - A key is only as safe as the login keychain (or the fallback file): whoever copies it out can
    connect as that Mac. (The hardware UUID in its name only keeps a copied keychain from being
    picked up by the app on another Mac.)

## Stopping
- Stopping hosting, switching sources, or quitting ends the open segment at now + 250 ms so every
  device fades out, waits for that to play, then tears down. A Speaker that disconnects publishes
  an empty timeline (renderer fades the vanished segment) before detaching its ring.
