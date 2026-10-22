// SyncCore — real-time audio + clock primitives for MacAudioSync.
//
// Everything called from an audio thread (sc_renderer_render*, sc_renderer_au_callback,
// sc_ring_write_abl) is lock-free and allocation-free. All other functions may block or allocate.
//
// Time: "local ns" = mach_absolute_time converted to nanoseconds, optionally perturbed by the
// process-wide fake clock (test hook, see sc_clock_set_fake). All APIs taking/returning ns use
// local ns unless stated otherwise.
//
// Stream: interleaved stereo Float32 frames addressed by a global, monotonically increasing
// int64 frame index ("stream frame").

#ifndef SYNCCORE_H
#define SYNCCORE_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <sys/socket.h>
#include <AudioToolbox/AudioToolbox.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: - Clock -------------------------------------------------------------------------------

/// Current local time in ns (mach_absolute_time based, fake clock applied).
int64_t sc_now_ns(void);
/// Convert a mach_absolute_time tick value to local ns (fake clock applied).
int64_t sc_ticks_to_ns(uint64_t ticks);
/// Real (unperturbed) conversion; for test instrumentation only.
int64_t sc_ticks_to_real_ns(uint64_t ticks);
int64_t sc_real_now_ns(void);
/// Map a real (unperturbed) ns value to this process' local ns (identity unless faked).
int64_t sc_real_ns_to_local_ns(int64_t realNs);
/// Test hook: makes this process' local clock read `real + offsetNs + (real - real_at_call) * skewPpm * 1e-6`.
/// Call once at startup before any other SyncCore use. Default: no perturbation.
void sc_clock_set_fake(int64_t offsetNs, double skewPpm);

// MARK: - Ring buffer -------------------------------------------------------------------------

typedef struct sc_ring sc_ring;

/// Stereo float ring with capacity 2^capacityLog2 frames. Returns NULL on allocation failure.
sc_ring *sc_ring_create(uint32_t capacityLog2);
void sc_ring_destroy(sc_ring *ring);
int64_t sc_ring_capacity(const sc_ring *ring);

/// Single writer. Writes must be contiguous: startFrame == writtenEnd. Rules:
///  - first write on an empty ring sets firstFrame = startFrame;
///  - startFrame <  writtenEnd: the overlapping prefix is skipped (duplicate data), rest appended;
///  - startFrame >  writtenEnd: a gap — the ring restarts at startFrame (firstFrame = startFrame).
/// Publication order: data, then firstFrame (if changed), then writtenEnd (release).
/// Returns number of frames actually appended.
uint32_t sc_ring_write_f32(sc_ring *ring, int64_t startFrame, const float *interleavedStereo, uint32_t frames);
uint32_t sc_ring_write_i16(sc_ring *ring, int64_t startFrame, const int16_t *interleavedStereo, uint32_t frames);
/// RT-safe write from a Core Audio buffer list (interleaved or planar Float32, any channel count:
/// mono is duplicated to both channels, >2 channels keeps the first two).
uint32_t sc_ring_write_abl(sc_ring *ring, int64_t startFrame, const AudioBufferList *abl, uint32_t frames);

/// Exclusive end of written frames (acquire). INT64_MIN when empty.
int64_t sc_ring_written_end(const sc_ring *ring);
/// First valid frame of the current contiguous run (INT64_MIN when empty). Frames older than
/// writtenEnd - capacity are overwritten and no longer valid.
int64_t sc_ring_first_frame(const sc_ring *ring);
/// Copy frames [startFrame, startFrame+frames) out as interleaved Int16 (rounded, clipped).
/// Returns frames copied: 0 if the range is not fully valid or got overwritten during the copy.
uint32_t sc_ring_read_i16(const sc_ring *ring, int64_t startFrame, int16_t *out, uint32_t frames);
uint32_t sc_ring_read_f32(const sc_ring *ring, int64_t startFrame, float *out, uint32_t frames);

// MARK: - Timeline ----------------------------------------------------------------------------

#define SC_MAX_SEGMENTS 8
#define SC_OPEN_END INT64_MAX

/// A contiguous run of stream frames mapped linearly onto the local clock:
///   frame(t) = anchorFrame + (t - anchorLocalNs) * framesPerNs
/// Valid frames: [startFrame, endFrame). endFrame == SC_OPEN_END while open.
typedef struct {
    uint64_t id;
    int64_t startFrame;
    int64_t endFrame;
    int64_t anchorLocalNs;
    double anchorFrame;
    double framesPerNs;
} sc_segment;

/// Segments sorted by startFrame ascending, non-overlapping in frames and time.
typedef struct {
    uint32_t count;
    sc_segment segments[SC_MAX_SEGMENTS];
} sc_timeline;

// MARK: - Renderer ----------------------------------------------------------------------------

typedef enum {
    SC_CHANNELS_STEREO = 0,
    SC_CHANNELS_LEFT = 1,   // left channel on both outputs
    SC_CHANNELS_RIGHT = 2,  // right channel on both outputs
    SC_CHANNELS_MONO = 3,   // (L+R)/2 on both outputs
    SC_CHANNELS_SWAP = 4,   // R on left, L on right
} sc_channel_mode;

typedef struct {
    double errorNs;          // target - actual read position, in ns. > 0: this device plays late.
    double correctionPpm;    // total rate correction vs nominal (measured device drift + servo)
    double positionFrame;    // current read position (stream frames); NAN when idle
    double peakLeft;         // post-gain peak-hold meter: holds 0.3 s, then falls 20 dB/s (0...1+)
    double peakRight;
    uint64_t segmentId;      // active segment id, 0 when idle
    uint64_t underruns;      // callbacks where an active segment lacked data
    uint64_t jumps;          // hard re-syncs (crossfaded)
    uint64_t callbacks;
    bool playing;            // currently emitting segment audio
} sc_render_stats;

typedef struct sc_renderer sc_renderer;

/// outputSampleRate: device rate (fixed for the renderer's lifetime — recreate on change).
/// streamSampleRate: nominal stream rate, sets the resampler's anti-alias cutoff.
/// maxFramesPerCallback: larger requests are rendered in internal chunks.
sc_renderer *sc_renderer_create(double outputSampleRate, double streamSampleRate, uint32_t maxFramesPerCallback);
/// The caller must have stopped the audio unit first.
void sc_renderer_destroy(sc_renderer *r);

/// Attach a ring (or NULL). Returns the previously attached ring once the audio thread is
/// guaranteed not to touch it any more (waits for an in-flight callback). If the outgoing ring is
/// audible, first lets the audio thread fade it out (~10 ms; waits at most 200 ms).
/// Non-RT threads only.
sc_ring *sc_renderer_swap_ring(sc_renderer *r, sc_ring *ring);
/// Rebuild the resampler for a new nominal stream rate (non-RT; swaps tables safely).
void sc_renderer_set_stream_rate(sc_renderer *r, double streamSampleRate);
/// Publish a timeline (seqlock). Callers must serialize calls to this function.
void sc_renderer_set_timeline(sc_renderer *r, const sc_timeline *timeline);
/// Hardware latency between the output timestamp and the sound leaving the speaker.
void sc_renderer_set_output_latency_ns(sc_renderer *r, int64_t ns);
/// User calibration. Positive = this device plays later.
void sc_renderer_set_trim_ns(sc_renderer *r, int64_t ns);
void sc_renderer_set_volume(sc_renderer *r, float linearGain);
void sc_renderer_set_channel_mode(sc_renderer *r, sc_channel_mode mode);
void sc_renderer_set_muted(sc_renderer *r, bool muted);
/// Snapshot stats. Peak meters are a decaying peak-hold published by the audio thread; reading
/// them is non-destructive, so several pollers may call this.
void sc_renderer_get_stats(sc_renderer *r, sc_render_stats *out);
/// Non-RT. Makes the next render callback start from scratch: not playing (so audio resumes with
/// a fade-in), servo integrator and device-rate estimate cleared. Call after (re)starting the
/// output unit or switching devices. Lock-free: sets a flag the audio thread consumes.
void sc_renderer_reset_state(sc_renderer *r);

/// RT entry. Must never run concurrently with itself or sc_renderer_au_callback on the same
/// renderer (one render thread at a time). outputTimeNs = local ns at which the first frame reaches the hardware
/// (output latency and trim are added internally). Writes `frames` frames to left/right.
void sc_renderer_render(sc_renderer *r, int64_t outputTimeNs, uint32_t frames, float *left, float *right);
/// AURenderCallback for an AUHAL output unit configured with non-interleaved stereo Float32.
/// inRefCon = sc_renderer*. Uses inTimeStamp->mHostTime (falls back to "now" if invalid).
OSStatus sc_renderer_au_callback(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags,
                                 const AudioTimeStamp *inTimeStamp, UInt32 inBusNumber,
                                 UInt32 inNumberFrames, AudioBufferList *ioData);

// MARK: - Resampler (exposed for tests) --------------------------------------------------------

/// Windowed-sinc interpolation of a stereo interleaved signal `src` (srcFrames long) at
/// fractional position `pos` (frame units). Samples outside [0, srcFrames) read as 0.
/// Uses the same filter as the renderer for the given rates.
typedef struct sc_resampler sc_resampler;
sc_resampler *sc_resampler_create(double inRate, double outRate);
void sc_resampler_destroy(sc_resampler *rs);
void sc_resampler_interpolate(const sc_resampler *rs, const float *src, int64_t srcFrames,
                              double pos, float *outLeft, float *outRight);
/// Half-width of the filter in frames (needs this many frames before/after pos).
int sc_resampler_half_taps(void);

// MARK: - UDP time sync -------------------------------------------------------------------------

/// One NTP-style exchange. All in ns: t0 client send (client local), t1 host receive (host local,
/// kernel timestamp), t2 host send (host local), t3 client receive (client local, kernel timestamp).
typedef struct {
    int64_t t0, t1, t2, t3;
} sc_time_sample;

/// Dual-stack UDP server socket with kernel receive timestamps. port 0 = ephemeral.
/// Returns fd (>= 0) and the bound port, or -1.
int sc_timesync_server_open(uint16_t port, uint16_t *boundPort);
/// Blocking loop answering requests until *stopFlag becomes non-zero (checked every <=100 ms).
void sc_timesync_server_run(int fd, volatile int32_t *stopFlag);
/// Atomically sets *stopFlag (release) so a running sc_timesync_server_run exits.
void sc_timesync_server_request_stop(volatile int32_t *stopFlag);
/// Connected UDP client socket with kernel receive timestamps. Returns fd or -1.
int sc_timesync_client_open(const struct sockaddr *host, socklen_t hostLen);
/// One request/response. Ignores stale/malformed replies. 0 = ok, -1 = timeout/error.
int sc_timesync_client_query(int fd, uint32_t seq, int timeoutMs, sc_time_sample *out);
void sc_timesync_close(int fd);

#ifdef __cplusplus
}
#endif

#endif
