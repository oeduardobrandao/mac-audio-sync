// Real-time renderer: maps output time to stream frames through the published timeline, tracks the
// target position with a PI servo on the resampling ratio, and applies fades, volume and channel
// mapping. Everything reachable from sc_renderer_render / sc_renderer_au_callback is lock-free and
// allocation-free.
//
// Threading: exactly one render thread at a time (the AUHAL IO thread, the virtual output thread or a
// test). The swap/epoch protocol below relies on it, and a call that overlaps another one on the same
// renderer is turned away with silence (try-lock in render_begin) instead of corrupting the render
// state. Control functions run on any non-RT thread. Concurrent swap_ring calls stay memory-safe but
// may lose the fade-out of the detach handshake (OutputEngine serializes them under its lock).

#include "sc_internal.h"
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define JUMP_THRESHOLD_SEC 8e-3
#define CROSSFADE_FRAMES 256
#define EDGE_FADE_IN_SEC 5e-3
#define EDGE_FADE_OUT_SEC 10e-3
#define START_FADE_SEC 5e-3
// A segment that stops abruptly (removed from the timeline, replaced, or its ring being detached)
// keeps playing from the ring for this long with a linear fade-out instead of a hard cut.
#define TAIL_FADE_SEC 10e-3

// PI servo on the resampling ratio (relative to the measured device rate, see below).
#define SERVO_KP 0.3
#define SERVO_KI 0.02
#define SERVO_MAX_INTEGRAL_TERM 500e-6
#define SERVO_MAX_CORRECTION 1000e-6
// The integrator only learns from errors below this. Must stay >= SERVO_MAX_INTEGRAL_TERM/SERVO_KP:
// a smaller gate could lock the integrator out with a large unmodelled rate error.
#define SERVO_INTEGRATE_MAX_ERR_SEC 2e-3
// Phase step: the error moved this much further than the servo and the device-rate model predict
// (trim/latency change, re-anchor, output timestamp skip). The integrator then holds and the step is
// slewed out by the proportional term alone, which cannot overshoot; integrating it would (by e0/8).
#define SERVO_STEP_SEC 100e-6
#define SERVO_HOLD_RELEASE_SEC 50e-6
// Safety net: with an unmodelled rate error the P-only error never reaches the release threshold.
#define SERVO_HOLD_MAX_SEC 15.0
// Proportional gain while slewing out a phase step (held integrator). P-only cannot overshoot;
// 1.5/s (time constant ~0.67 s, Kp*dt ~0.015 per 10 ms callback) clears a clock-estimate step of a
// few hundred µs in ~2 s, staying within the ±1000 ppm (≈1.7 cent) correction clamp.
#define SERVO_SLEW_KP 1.5

// Device-rate estimator: local ns per output frame from output timestamps vs. device frames.
#define DR_MIN_SPAN_NS 250e6     // first estimate after 0.25 s of contiguous callbacks
#define DR_SLIDE_NS 20e9         // two-anchor sliding baseline: span in [20 s, 40 s) once it slides
#define DR_DISCONT_NS 500e3      // |dT - dF * nsPerFrame| above this: discontinuity, rebase
#define DR_MAX_DEV 1000e-6       // estimate clamp around the nominal rate
#define DR_TAU_NS 2e9            // one-pole smoothing of the estimate once the baseline stopped growing

// Peak meters: decaying peak-hold, so any number of pollers sees every peak.
#define METER_HOLD_SEC 0.3
#define METER_RELEASE_DB_PER_SEC 20.0

// swap_ring waits at most this long for the audio thread to fade out of the outgoing ring.
#define DETACH_MAX_WAIT_NS 200000000LL

// Volume and mute ramp linearly across each sub-block, but never faster than full scale over
// this time, so even a one-frame sub-block cannot produce a hard step.
#define GAIN_MIN_RAMP_SEC 2e-3
// A segment whose first frame is due less than this before an output frame starts on that frame,
// so ns rounding of output timestamps (~2e-5 frames) cannot delay a start by a whole frame.
#define START_EPSILON_FRAMES 1e-3

#define TL_WORDS (sizeof(sc_timeline) / sizeof(uint64_t))
_Static_assert(sizeof(sc_timeline) % sizeof(uint64_t) == 0, "timeline must be a whole number of words");

struct sc_renderer {
    double outRate;
    double nsPerOut;  // nominal
    uint32_t maxFrames;

    // Swapped by non-RT threads; freed only after the render epoch shows no callback can see them.
    _Atomic(sc_ring *) ring;
    _Atomic(sc_resampler *) resampler;
    _Atomic uint64_t epoch;  // odd while a render call is in flight
    _Atomic bool rendering;  // single-render-thread guard

    // Ring detach handshake (swap_ring): fade out of the outgoing ring before it is exchanged.
    _Atomic bool detaching;
    _Atomic bool detachAck;

    // Timeline seqlock; the payload is stored as relaxed atomic words.
    _Atomic uint32_t tlSeq;
    _Atomic uint64_t tlWords[TL_WORDS];

    _Atomic int64_t latencyNs;
    _Atomic int64_t trimNs;
    _Atomic uint32_t volumeBits;
    _Atomic int channelMode;
    _Atomic bool muted;
    _Atomic bool resetRequested;

    // Stats, written by the render thread with relaxed stores.
    _Atomic double statErrorNs;
    _Atomic double statCorrectionPpm;
    _Atomic double statPosition;
    _Atomic double statPeakLeft;
    _Atomic double statPeakRight;
    _Atomic uint64_t statSegmentId;
    _Atomic uint64_t statUnderruns;
    _Atomic uint64_t statJumps;
    _Atomic uint64_t statCallbacks;
    _Atomic bool statPlaying;
    _Atomic bool statAudible;         // playing or fading out
    _Atomic uint32_t statLastFrames;  // size of the last callback
    _Atomic int64_t statLastEndNs;    // local time the last callback finished

    // Render-thread private state.
    sc_timeline tl;
    uint32_t tlSeqSeen;
    bool playing;
    uint64_t activeId;
    sc_segment playSeg;          // definition of the active segment at the last rendered sub-block
    const sc_ring *playRing;     // ring it was read from (compared only, never dereferenced)
    double readPos;
    double lastRatio;
    double lastErrorNs;
    double lastCorrection;
    uint32_t startFadeTotal;
    uint32_t startFadeDone;  // >= startFadeTotal: no start fade in progress
    float volumeCur;
    float muteCur;
    uint64_t underruns;
    uint64_t jumps;
    uint64_t callbacks;
    bool underrunThisCallback;

    // Servo. The integral holds the rate error the feed-forward does not model; it belongs to the
    // device and clocks, not to a segment, so only sc_renderer_reset_state clears it.
    double integral;
    bool servoHold;
    double servoHoldSec;
    bool servoPredValid;
    double servoPredErr;  // error (stream frames) expected at the next sub-block
    double servoPredDt;   // duration (s) of the sub-block that prediction spans

    // Device-rate estimator (see device_rate_update).
    double nsPerFrame;  // measured local ns per output frame; nsPerOut until known
    bool drValid;
    bool drHaveEst;
    double drEstSpanNs;
    double drCounter;
    int64_t drBaseNs, drMidNs, drLastNs, drFirstNs;
    double drBaseF, drMidF, drLastF;

    // Fade-out tail of a segment that stopped abruptly.
    bool tailActive;
    sc_segment tailSeg;
    const sc_ring *tailRing;  // must still be the attached ring to be read
    double tailPos;
    double tailRatio;
    uint32_t tailTotal;
    uint32_t tailLeft;
    float tailGain;

    // Meters.
    float blockPeakL, blockPeakR;
    double meterL, meterR;
    double meterHoldL, meterHoldR;

    // 4 * maxFrames floats: [0, 2*max) old path of a crossfade / fade-out tail, [2*max, 4*max)
    // interleave staging.
    float *scratch;
};

// Per-callback snapshot of everything shared with other threads.
typedef struct {
    sc_ring *ring;
    const sc_resampler *rs;
    bool detaching;
    float volumeTarget;
    float muteTarget;
    sc_channel_mode mode;
    float gainMaxStep;
} render_ctx;

static inline float float_from_bits(uint32_t bits) {
    float f;
    memcpy(&f, &bits, sizeof f);
    return f;
}

static inline uint32_t bits_from_float(float f) {
    uint32_t bits;
    memcpy(&bits, &f, sizeof bits);
    return bits;
}

// MARK: - Segments

static inline bool segment_usable(const sc_segment *s) {
    return s->framesPerNs > 0 && isfinite(s->framesPerNs) && isfinite(s->anchorFrame)
        && s->endFrame > s->startFrame;
}

/// Stream frame the segment maps to content time (base + offsetNs). False on overflow.
static inline bool segment_target(const sc_segment *s, int64_t base, double offsetNs, double *target) {
    int64_t delta;
    if (__builtin_sub_overflow(base, s->anchorLocalNs, &delta)) return false;
    *target = s->anchorFrame + ((double)delta + offsetNs) * s->framesPerNs;
    return true;
}

/// Output frames from the current position until segment `s` (not yet started) plays its first
/// frame; HUGE_VAL if it never starts (already started or unusable).
static double frames_until_start(const sc_renderer *r, const sc_segment *s, int64_t base, double offsetNs) {
    double target;
    if (!segment_usable(s) || !segment_target(s, base, offsetNs, &target)) return HUGE_VAL;
    if (target >= (double)s->startFrame - START_EPSILON_FRAMES) return HUGE_VAL;
    return ceil(((double)s->startFrame - target) / (s->framesPerNs * r->nsPerFrame));
}

// MARK: - Device rate

/// Measures the local ns per output frame the device really consumes, from the output timestamps
/// against the device's frame count (AUHAL mSampleTime when valid, else the frames rendered), so
/// the feed-forward ratio follows the DAC clock instead of the servo integrator having to learn it.
/// Baseline: the slope over the whole contiguous run while it grows (first estimate after
/// DR_MIN_SPAN_NS), then two sliding anchors (span 20-40 s) smoothed over DR_TAU_NS. A discontinuity
/// (overload skip, sample-time reset, clock step) rebases the baseline but keeps the estimate, which
/// is replaced again only by one measured over a longer span. Runs on every callback, silent ones
/// included, so it has converged long before playback normally starts.
static void device_rate_update(sc_renderer *r, bool timeValid, int64_t tNs, double sampleTime, uint32_t frames) {
    double f = isnan(sampleTime) ? r->drCounter : sampleTime;
    r->drCounter += (double)frames;
    if (!timeValid) {  // the "now" fallback is not an output time
        r->drValid = false;
        return;
    }
    if (r->drValid) {
        double dF = f - r->drLastF;
        double dT = (double)(tNs - r->drLastNs);
        if (dF > 0 && fabs(dT - dF * r->nsPerFrame) <= DR_DISCONT_NS) {
            r->drLastNs = tNs;
            r->drLastF = f;
            double span = (double)(tNs - r->drBaseNs);
            if (span >= DR_MIN_SPAN_NS && f > r->drBaseF) {
                double raw = span / (f - r->drBaseF);
                raw = fmin(fmax(raw, r->nsPerOut * (1.0 - DR_MAX_DEV)), r->nsPerOut * (1.0 + DR_MAX_DEV));
                bool growing = r->drBaseNs == r->drFirstNs;
                if (!r->drHaveEst || (growing && span >= r->drEstSpanNs)) {
                    r->nsPerFrame = raw;
                    r->drEstSpanNs = span;
                    r->drHaveEst = true;
                } else if (span >= 0.5 * DR_SLIDE_NS) {
                    r->nsPerFrame += dT / (DR_TAU_NS + dT) * (raw - r->nsPerFrame);
                }
            }
            if ((double)(tNs - r->drMidNs) >= DR_SLIDE_NS) {
                r->drBaseNs = r->drMidNs;
                r->drBaseF = r->drMidF;
                r->drMidNs = tNs;
                r->drMidF = f;
            }
            return;
        }
    }
    r->drValid = true;
    r->drBaseNs = r->drMidNs = r->drLastNs = r->drFirstNs = tNs;
    r->drBaseF = r->drMidF = r->drLastF = f;
}

// MARK: - Gain stage

static inline float approach(float current, float target, float maxDelta) {
    float d = target - current;
    if (d > maxDelta) return current + maxDelta;
    if (d < -maxDelta) return current - maxDelta;
    return target;
}

static inline void map_channels(sc_channel_mode mode, float l, float r, float *outL, float *outR) {
    switch (mode) {
        case SC_CHANNELS_LEFT: *outL = l; *outR = l; break;
        case SC_CHANNELS_RIGHT: *outL = r; *outR = r; break;
        case SC_CHANNELS_MONO: *outL = *outR = 0.5f * (l + r); break;
        case SC_CHANNELS_SWAP: *outL = r; *outR = l; break;
        case SC_CHANNELS_STEREO:
        default: *outL = l; *outR = r; break;
    }
}

/// Advances volume/mute ramps over `m` frames of silence.
static void advance_gains(sc_renderer *r, const render_ctx *ctx, uint32_t m) {
    float maxDelta = ctx->gainMaxStep * (float)m;
    r->volumeCur = approach(r->volumeCur, ctx->volumeTarget, maxDelta);
    r->muteCur = approach(r->muteCur, ctx->muteTarget, maxDelta);
}

/// Start fade, volume and mute ramps, channel mapping and peak metering, in place.
static void apply_gain(sc_renderer *r, const render_ctx *ctx, float *left, float *right, uint32_t m) {
    float maxDelta = ctx->gainMaxStep * (float)m;
    float v0 = r->volumeCur, v1 = approach(v0, ctx->volumeTarget, maxDelta);
    float u0 = r->muteCur, u1 = approach(u0, ctx->muteTarget, maxDelta);
    float dv = (v1 - v0) / (float)m, du = (u1 - u0) / (float)m;
    float peakL = r->blockPeakL, peakR = r->blockPeakR;

    for (uint32_t i = 0; i < m; i++) {
        float g = (v0 + dv * (float)(i + 1)) * (u0 + du * (float)(i + 1));
        if (r->startFadeDone < r->startFadeTotal) {
            r->startFadeDone++;
            g *= (float)r->startFadeDone / (float)r->startFadeTotal;
        }
        float outL, outR;
        map_channels(ctx->mode, left[i] * g, right[i] * g, &outL, &outR);
        left[i] = outL;
        right[i] = outR;
        if (fabsf(outL) > peakL) peakL = fabsf(outL);
        if (fabsf(outR) > peakR) peakR = fabsf(outR);
    }
    r->volumeCur = v1;
    r->muteCur = u1;
    r->blockPeakL = peakL;
    r->blockPeakR = peakR;
}

/// Peak-hold for METER_HOLD_SEC, then an exponential release; `dt` seconds of audio had `blockPeak`.
static void update_meter(double *meter, double *hold, float blockPeak, double dt) {
    if ((double)blockPeak >= *meter) {
        *meter = blockPeak;
        *hold = METER_HOLD_SEC;
        return;
    }
    if (*hold > 0.0) {
        *hold -= dt;
        return;
    }
    double decay = exp(-dt * METER_RELEASE_DB_PER_SEC * M_LN10 / 20.0);
    *meter = fmax((double)blockPeak, *meter * decay);
}

// MARK: - Sample production

/// Resamples segment `s` at positions pos0 + i*ratio, i < m, including segment-edge fades.
/// Frames outside the segment read as zero. Returns false (output zeroed) when frames the segment
/// needs are missing from the ring: not arrived yet, lost, or overwritten during the read.
static bool produce(const render_ctx *ctx, const sc_segment *s, double pos0, double ratio, uint32_t m,
                    float *restrict outL, float *restrict outR) {
    const sc_ring *ring = ctx->ring;
    const sc_resampler *rs = ctx->rs;
    double lastPos = pos0 + (double)(m - 1) * ratio;
    int64_t first = (int64_t)floor(pos0) - (SC_RS_HALF - 1);
    int64_t last = (int64_t)floor(lastPos) + SC_RS_HALF;  // inclusive
    int64_t needLo = sc_max_i64(first, s->startFrame);
    int64_t needHi = sc_min_i64(last + 1, s->endFrame);

    int64_t ringLo = 0, ringHi = 0;
    bool have = sc_ring_valid_range(ring, &ringLo, &ringHi);
    if (needLo < needHi && (!have || needLo < ringLo || needHi > ringHi)) {
        memset(outL, 0, m * sizeof(float));
        memset(outR, 0, m * sizeof(float));
        return false;
    }
    if (needLo >= needHi) {
        memset(outL, 0, m * sizeof(float));
        memset(outR, 0, m * sizeof(float));
        return true;
    }

    const bool fast = first >= s->startFrame && last < s->endFrame;
    const int64_t validLo = sc_max_i64(ringLo, s->startFrame);
    const int64_t validHi = sc_min_i64(ringHi, s->endFrame);
    const double fps = s->framesPerNs * 1e9;
    const double fadeIn = EDGE_FADE_IN_SEC * fps;
    const double fadeOut = EDGE_FADE_OUT_SEC * fps;
    const double fadeInEnd = (double)s->startFrame + fadeIn;
    const double fadeOutStart = s->endFrame == SC_OPEN_END ? HUGE_VAL : (double)s->endFrame - fadeOut;
    const int64_t capacity = ring->capacity;
    const uint64_t mask = ring->mask;
    const float *data = ring->data;
    float coef[SC_RS_TAPS];

    for (uint32_t i = 0; i < m; i++) {
        double p = pos0 + (double)i * ratio;
        double base = floor(p);
        sc_rs_coefficients(rs, p - base, coef);
        int64_t f0 = (int64_t)base - (SC_RS_HALF - 1);
        float sumL = 0.0f, sumR = 0.0f;
        if (fast) {
            uint64_t slot = (uint64_t)f0 & mask;
            if ((int64_t)slot + SC_RS_TAPS <= capacity) {
                const float *x = data + 2 * slot;
                for (int k = 0; k < SC_RS_TAPS; k++) {
                    sumL += coef[k] * x[2 * k];
                    sumR += coef[k] * x[2 * k + 1];
                }
            } else {
                for (int k = 0; k < SC_RS_TAPS; k++) {
                    const float *x = data + 2 * ((slot + (uint64_t)k) & mask);
                    sumL += coef[k] * x[0];
                    sumR += coef[k] * x[1];
                }
            }
        } else {
            for (int k = 0; k < SC_RS_TAPS; k++) {
                int64_t f = f0 + k;
                if (f < validLo || f >= validHi) continue;
                const float *x = sc_ring_frame_ptr(ring, f);
                sumL += coef[k] * x[0];
                sumR += coef[k] * x[1];
            }
        }
        if (p < fadeInEnd || p > fadeOutStart) {
            double g = 1.0;
            if (p < fadeInEnd) g = fmin(g, (p - (double)s->startFrame) / fadeIn);
            if (p > fadeOutStart) g = fmin(g, ((double)s->endFrame - p) / fadeOut);
            if (g < 0.0) g = 0.0;
            sumL *= (float)g;
            sumR *= (float)g;
        }
        outL[i] = sumL;
        outR[i] = sumR;
    }

    if (!sc_ring_unclobbered(ring, needLo)) {
        memset(outL, 0, m * sizeof(float));
        memset(outR, 0, m * sizeof(float));
        return false;
    }
    return true;
}

// MARK: - Fade-out tail

/// Stops playback of the active segment. If that is abrupt (not at its endFrame), the segment keeps
/// playing from where it was for TAIL_FADE_SEC, fading out linearly under whatever follows.
static void start_tail(sc_renderer *r, const render_ctx *ctx) {
    if (!r->playing) return;
    r->playing = false;
    // Latest definition of the segment: an endFrame published meanwhile is still honoured.
    sc_segment seg = r->playSeg;
    for (uint32_t i = 0; i < r->tl.count; i++) {
        if (r->tl.segments[i].id == r->activeId) {
            seg = r->tl.segments[i];
            break;
        }
    }
    // A natural end already faded to zero (produce's edge fade); a vanished ring has nothing to read.
    if (!ctx->ring || ctx->ring != r->playRing || !segment_usable(&seg)
        || r->readPos >= (double)seg.endFrame - 1.0) {
        return;
    }
    r->tailActive = true;
    r->tailSeg = seg;
    r->tailRing = ctx->ring;
    r->tailPos = r->readPos;
    r->tailRatio = r->lastRatio;
    r->tailLeft = r->tailTotal;
    r->tailGain = r->startFadeDone < r->startFadeTotal ? (float)r->startFadeDone / (float)r->startFadeTotal : 1.0f;
}

/// Adds the next `m` frames of the fade-out tail, if any, to left/right (already rendered).
/// g0/g1: volume * mute at the start/end of these frames.
static void mix_tail(sc_renderer *r, const render_ctx *ctx, float *left, float *right, uint32_t m,
                     float g0, float g1) {
    if (!r->tailActive) return;
    uint32_t k = m < r->tailLeft ? m : r->tailLeft;
    float *tailL = r->scratch, *tailR = r->scratch + r->maxFrames;
    if (!ctx->ring || ctx->ring != r->tailRing || !ctx->rs
        || !produce(ctx, &r->tailSeg, r->tailPos, r->tailRatio, k, tailL, tailR)) {
        r->tailActive = false;  // its frames are gone: nothing left to fade
        return;
    }
    r->tailPos += (double)k * r->tailRatio;
    float dg = (g1 - g0) / (float)m;
    float peakL = r->blockPeakL, peakR = r->blockPeakR;
    for (uint32_t i = 0; i < k; i++) {
        r->tailLeft--;
        float g = (g0 + dg * (float)(i + 1)) * r->tailGain * (float)r->tailLeft / (float)r->tailTotal;
        float outL, outR;
        map_channels(ctx->mode, tailL[i] * g, tailR[i] * g, &outL, &outR);
        left[i] += outL;
        right[i] += outR;
        if (fabsf(left[i]) > peakL) peakL = fabsf(left[i]);
        if (fabsf(right[i]) > peakR) peakR = fabsf(right[i]);
    }
    r->blockPeakL = peakL;
    r->blockPeakR = peakR;
    if (r->tailLeft == 0) r->tailActive = false;
}

static void emit_silence(sc_renderer *r, const render_ctx *ctx, float *left, float *right, uint32_t m) {
    float g0 = r->volumeCur * r->muteCur;
    memset(left, 0, m * sizeof(float));
    memset(right, 0, m * sizeof(float));
    advance_gains(r, ctx, m);
    mix_tail(r, ctx, left, right, m, g0, r->volumeCur * r->muteCur);
}

// MARK: - Segment rendering

/// Renders `m` output frames of the active segment `s`, whose target at the first frame is `target`.
static void render_segment(sc_renderer *r, const render_ctx *ctx, const sc_segment *s, double target,
                           uint32_t m, float *left, float *right) {
    const double fps = s->framesPerNs * 1e9;
    const double ratioFF = s->framesPerNs * r->nsPerFrame;  // stream frames per (measured) output frame
    const double dt = (double)m * r->nsPerFrame * 1e-9;     // local seconds these frames cover

    bool crossfade = false;
    double oldPos = 0.0;
    bool sameSegment = r->playing && r->activeId == s->id;
    if (!sameSegment || fabs(target - r->readPos) > JUMP_THRESHOLD_SEC * fps) {
        if (sameSegment) {
            crossfade = true;
            oldPos = r->readPos;
            r->jumps++;
        } else {
            start_tail(r, ctx);  // another segment was playing: it fades out underneath
            // Joining mid-segment (late join, after an underrun or reset): fade in from silence.
            r->startFadeDone = target - (double)s->startFrame > 1.0 ? 0 : r->startFadeTotal;
        }
        // Position state only; the integrator keeps the learned rate.
        r->readPos = target;
        r->activeId = s->id;
        r->playing = true;
        r->servoPredValid = false;
    }

    // PI servo on the resampling ratio.
    double err = target - r->readPos;
    double errSec = err / fps;
    if (r->servoPredValid && fabs(err - r->servoPredErr) / fps > SERVO_STEP_SEC + DR_MAX_DEV * r->servoPredDt) {
        r->servoHold = true;
        r->servoHoldSec = 0.0;
    }
    if (r->servoHold) {
        if (fabs(errSec) < SERVO_HOLD_RELEASE_SEC || r->servoHoldSec >= SERVO_HOLD_MAX_SEC) {
            r->servoHold = false;
        } else {
            r->servoHoldSec += dt;
        }
    }
    double kp = r->servoHold ? SERVO_SLEW_KP : SERVO_KP;
    double corr = kp * errSec + SERVO_KI * r->integral;
    // Anti-windup: no integration while held, while saturated in the error's direction, or on errors
    // too large to be rate tracking.
    bool saturated = (corr >= SERVO_MAX_CORRECTION && errSec > 0) || (corr <= -SERVO_MAX_CORRECTION && errSec < 0);
    if (!r->servoHold && !saturated && fabs(errSec) < SERVO_INTEGRATE_MAX_ERR_SEC) {
        r->integral += errSec * dt;
        const double integralMax = SERVO_MAX_INTEGRAL_TERM / SERVO_KI;
        if (r->integral > integralMax) r->integral = integralMax;
        if (r->integral < -integralMax) r->integral = -integralMax;
        corr = SERVO_KP * errSec + SERVO_KI * r->integral;
    }
    if (corr > SERVO_MAX_CORRECTION) corr = SERVO_MAX_CORRECTION;
    if (corr < -SERVO_MAX_CORRECTION) corr = -SERVO_MAX_CORRECTION;
    double ratio = ratioFF * (1.0 + corr);

    if (!produce(ctx, s, r->readPos, ratio, m, left, right)) {
        r->underrunThisCallback = true;
        r->playing = false;
        r->servoPredValid = false;
        advance_gains(r, ctx, m);
        return;
    }
    if (crossfade) {
        uint32_t xf = m < CROSSFADE_FRAMES ? m : CROSSFADE_FRAMES;
        float *oldL = r->scratch, *oldR = r->scratch + r->maxFrames;
        (void)produce(ctx, s, oldPos, ratioFF, xf, oldL, oldR);  // missing data simply fades from zero
        for (uint32_t i = 0; i < xf; i++) {
            float w = ((float)i + 0.5f) / (float)xf;
            left[i] = oldL[i] + w * (left[i] - oldL[i]);
            right[i] = oldR[i] + w * (right[i] - oldR[i]);
        }
    }
    r->readPos += (double)m * ratio;
    // Where the error will be at the next sub-block if the timestamps follow the device-rate model.
    r->servoPredErr = err - (double)m * ratioFF * corr;
    r->servoPredDt = dt;
    r->servoPredValid = true;
    r->lastErrorNs = err / s->framesPerNs;
    r->lastCorrection = corr;
    r->lastRatio = ratio;
    r->playSeg = *s;
    r->playRing = ctx->ring;
    apply_gain(r, ctx, left, right, m);
}

/// Renders one chunk (n <= maxFrames). contentNs: content time of the chunk's first frame.
static void render_chunk(sc_renderer *r, const render_ctx *ctx, int64_t contentNs, uint32_t n,
                         float *left, float *right) {
    const sc_timeline *tl = &r->tl;
    if (!ctx->ring || !ctx->rs || tl->count == 0 || ctx->detaching) {
        start_tail(r, ctx);
        emit_silence(r, ctx, left, right, n);
        return;
    }

    uint32_t pos = 0;
    int forced = -1;  // segment whose exact first output frame is `pos`
    for (int guard = 0; pos < n; guard++) {
        uint32_t remaining = n - pos;
        if (guard > 4 * SC_MAX_SEGMENTS + 8) {  // cannot happen; bounds the loop regardless
            start_tail(r, ctx);
            emit_silence(r, ctx, left + pos, right + pos, remaining);
            return;
        }
        double offsetNs = (double)pos * r->nsPerFrame;

        // Active segment at this frame: newest first.
        int active = -1;
        double target = 0.0;
        if (forced >= 0) {
            const sc_segment *s = &tl->segments[forced];
            if (segment_target(s, contentNs, offsetNs, &target)) {
                if (target < (double)s->startFrame) target = (double)s->startFrame;
                if (target < (double)s->endFrame) active = forced;
            }
            forced = -1;
        } else {
            for (int i = (int)tl->count - 1; i >= 0; i--) {
                const sc_segment *s = &tl->segments[i];
                double t;
                if (!segment_usable(s) || !segment_target(s, contentNs, offsetNs, &t)) continue;
                if (t >= (double)s->startFrame - START_EPSILON_FRAMES && t < (double)s->endFrame) {
                    active = i;
                    target = fmax(t, (double)s->startFrame);
                    break;
                }
            }
        }

        if (active < 0) {
            // Silence until the earliest segment starting inside this chunk, at its exact first frame.
            double until = (double)remaining;
            int next = -1;
            for (int i = 0; i < (int)tl->count; i++) {
                double k = frames_until_start(r, &tl->segments[i], contentNs, offsetNs);
                if (k < until) {
                    until = k;
                    next = i;
                }
            }
            uint32_t m = until < 1.0 ? 1 : (uint32_t)until;
            start_tail(r, ctx);  // no-op after a natural end
            emit_silence(r, ctx, left + pos, right + pos, m);
            pos += m;
            forced = next;
            continue;
        }

        // Sub-block ends where the active segment ends or another segment starts.
        const sc_segment *s = &tl->segments[active];
        double limit = (double)remaining;
        int next = -1;
        if (s->endFrame != SC_OPEN_END) {
            double toEnd = ceil(((double)s->endFrame - target) / (s->framesPerNs * r->nsPerFrame));
            if (toEnd < limit) limit = toEnd;
        }
        for (int i = 0; i < (int)tl->count; i++) {
            if (i == active) continue;
            double k = frames_until_start(r, &tl->segments[i], contentNs, offsetNs);
            if (k <= limit && k < (double)remaining) {
                limit = k;
                next = i;
            }
        }
        uint32_t m = limit < 1.0 ? 1 : (uint32_t)limit;
        float g0 = r->volumeCur * r->muteCur;
        render_segment(r, ctx, s, target, m, left + pos, right + pos);
        mix_tail(r, ctx, left + pos, right + pos, m, g0, r->volumeCur * r->muteCur);
        pos += m;
        forced = next;
    }
}

// MARK: - Render entry points

static void refresh_timeline(sc_renderer *r) {
    for (int attempt = 0; attempt < 4; attempt++) {
        uint32_t s1 = atomic_load_explicit(&r->tlSeq, memory_order_acquire);
        if (s1 & 1u) continue;
        if (s1 == r->tlSeqSeen) return;
        uint64_t words[TL_WORDS];
        for (size_t i = 0; i < TL_WORDS; i++) words[i] = atomic_load_explicit(&r->tlWords[i], memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&r->tlSeq, memory_order_relaxed) != s1) continue;
        memcpy(&r->tl, words, sizeof r->tl);
        if (r->tl.count > SC_MAX_SEGMENTS) r->tl.count = 0;
        r->tlSeqSeen = s1;
        return;
    }
    // Writer busy: keep the last good copy.
}

/// sc_renderer_reset_state, applied on the render thread.
static void reset_render_state(sc_renderer *r) {
    r->playing = false;
    r->activeId = 0;
    r->lastErrorNs = 0.0;
    r->lastCorrection = 0.0;
    r->startFadeDone = r->startFadeTotal;
    r->tailActive = false;
    r->integral = 0.0;
    r->servoHold = false;
    r->servoPredValid = false;
    r->nsPerFrame = r->nsPerOut;
    r->drValid = false;
    r->drHaveEst = false;
    r->drEstSpanNs = 0.0;
    r->drCounter = 0.0;
}

/// False when another render call is in flight on this renderer (contract violation): the caller
/// must output silence and touch nothing.
static bool render_begin(sc_renderer *r, render_ctx *ctx) {
    if (atomic_exchange_explicit(&r->rendering, true, memory_order_acquire)) return false;
    // Epoch first, pointers second: pairs with exchange-then-read-epoch in the swappers. `detaching`
    // before `ring`: seeing it cleared implies seeing the ring swap_ring exchanged before clearing it.
    atomic_fetch_add_explicit(&r->epoch, 1, memory_order_seq_cst);
    ctx->detaching = atomic_load_explicit(&r->detaching, memory_order_seq_cst);
    ctx->ring = atomic_load_explicit(&r->ring, memory_order_seq_cst);
    ctx->rs = atomic_load_explicit(&r->resampler, memory_order_seq_cst);
    if (atomic_exchange_explicit(&r->resetRequested, false, memory_order_acquire)) reset_render_state(r);
    refresh_timeline(r);

    ctx->volumeTarget = float_from_bits(atomic_load_explicit(&r->volumeBits, memory_order_relaxed));
    ctx->muteTarget = atomic_load_explicit(&r->muted, memory_order_relaxed) ? 0.0f : 1.0f;
    ctx->mode = (sc_channel_mode)atomic_load_explicit(&r->channelMode, memory_order_relaxed);
    ctx->gainMaxStep = (float)(1.0 / (GAIN_MIN_RAMP_SEC * r->outRate));

    r->blockPeakL = 0.0f;
    r->blockPeakR = 0.0f;
    r->underrunThisCallback = false;

    // The ring was exchanged under a playing segment or tail without the fade-out handshake (it
    // timed out): those frames are gone. Playback restarts (with a fade-in) from the new ring.
    if (r->playing && ctx->ring != r->playRing) r->playing = false;
    if (r->tailActive && ctx->ring != r->tailRing) r->tailActive = false;
    return true;
}

static void render_end(sc_renderer *r, const render_ctx *ctx, uint32_t frames) {
    if (r->underrunThisCallback) r->underruns++;
    r->callbacks++;

    double dt = (double)frames * r->nsPerOut * 1e-9;
    update_meter(&r->meterL, &r->meterHoldL, r->blockPeakL, dt);
    update_meter(&r->meterR, &r->meterHoldR, r->blockPeakR, dt);

    bool playing = r->playing;
    double totalCorrection = (r->nsPerFrame / r->nsPerOut) * (1.0 + r->lastCorrection) - 1.0;
    atomic_store_explicit(&r->statErrorNs, playing ? r->lastErrorNs : 0.0, memory_order_relaxed);
    atomic_store_explicit(&r->statCorrectionPpm, playing ? totalCorrection * 1e6 : 0.0, memory_order_relaxed);
    atomic_store_explicit(&r->statPosition, playing ? r->readPos : NAN, memory_order_relaxed);
    atomic_store_explicit(&r->statSegmentId, playing ? r->activeId : 0, memory_order_relaxed);
    atomic_store_explicit(&r->statPlaying, playing, memory_order_relaxed);
    atomic_store_explicit(&r->statUnderruns, r->underruns, memory_order_relaxed);
    atomic_store_explicit(&r->statJumps, r->jumps, memory_order_relaxed);
    atomic_store_explicit(&r->statCallbacks, r->callbacks, memory_order_relaxed);
    atomic_store_explicit(&r->statPeakLeft, r->meterL, memory_order_relaxed);
    atomic_store_explicit(&r->statPeakRight, r->meterR, memory_order_relaxed);
    atomic_store_explicit(&r->statAudible, playing || r->tailActive, memory_order_relaxed);
    atomic_store_explicit(&r->statLastFrames, frames, memory_order_relaxed);
    atomic_store_explicit(&r->statLastEndNs, sc_now_ns(), memory_order_relaxed);
    // Faded out of the ring swap_ring is about to exchange (render_chunk stays silent meanwhile).
    if (ctx->detaching && !playing && !r->tailActive) atomic_store_explicit(&r->detachAck, true, memory_order_release);

    atomic_fetch_add_explicit(&r->epoch, 1, memory_order_seq_cst);
    atomic_store_explicit(&r->rendering, false, memory_order_release);
}

/// Renders `frames` frames into planar left/right, or, when `interleaved` is non-NULL, into that
/// buffer with `channels` channels (1: (L+R)/2, 2+: L, R, then zeros). The device consumed
/// `deviceFrames` frames at `outputTimeNs` (valid when `timeValid`); `sampleTime` is its own frame
/// counter, NAN when unknown.
static void render_frames(sc_renderer *r, int64_t outputTimeNs, bool timeValid, double sampleTime,
                          uint32_t deviceFrames, uint32_t frames, float *left, float *right,
                          float *interleaved, uint32_t channels) {
    render_ctx ctx;
    if (!render_begin(r, &ctx)) {
        if (interleaved) {
            memset(interleaved, 0, (size_t)frames * channels * sizeof(float));
        } else {
            memset(left, 0, frames * sizeof(float));
            memset(right, 0, frames * sizeof(float));
        }
        return;
    }
    device_rate_update(r, timeValid, outputTimeNs, sampleTime, deviceFrames);
    int64_t offsetNs = atomic_load_explicit(&r->latencyNs, memory_order_relaxed)
                     - atomic_load_explicit(&r->trimNs, memory_order_relaxed);

    uint32_t done = 0;
    while (done < frames) {
        uint32_t n = frames - done < r->maxFrames ? frames - done : r->maxFrames;
        int64_t contentNs = outputTimeNs + (int64_t)llround((double)done * r->nsPerFrame) + offsetNs;
        if (interleaved) {
            float *l = r->scratch + 2 * (size_t)r->maxFrames, *rr = l + r->maxFrames;
            render_chunk(r, &ctx, contentNs, n, l, rr);
            float *dst = interleaved + (size_t)done * channels;
            for (uint32_t i = 0; i < n; i++, dst += channels) {
                if (channels == 1) {
                    dst[0] = 0.5f * (l[i] + rr[i]);
                } else {
                    dst[0] = l[i];
                    dst[1] = rr[i];
                    for (uint32_t c = 2; c < channels; c++) dst[c] = 0.0f;
                }
            }
        } else {
            render_chunk(r, &ctx, contentNs, n, left + done, right + done);
        }
        done += n;
    }
    render_end(r, &ctx, frames);
}

void sc_renderer_render(sc_renderer *r, int64_t outputTimeNs, uint32_t frames, float *left, float *right) {
    if (!r || frames == 0 || !left || !right) return;
    render_frames(r, outputTimeNs, true, NAN, frames, frames, left, right, NULL, 0);
}

OSStatus sc_renderer_au_callback(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags,
                                 const AudioTimeStamp *inTimeStamp, UInt32 inBusNumber,
                                 UInt32 inNumberFrames, AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inBusNumber;
    sc_renderer *r = inRefCon;
    if (!r || !ioData || ioData->mNumberBuffers == 0 || inNumberFrames == 0) return noErr;
    bool timeValid = inTimeStamp && (inTimeStamp->mFlags & kAudioTimeStampHostTimeValid);
    int64_t timeNs = timeValid ? sc_ticks_to_ns(inTimeStamp->mHostTime) : sc_now_ns();
    double sampleTime = (inTimeStamp && (inTimeStamp->mFlags & kAudioTimeStampSampleTimeValid))
        ? inTimeStamp->mSampleTime
        : NAN;

    if (ioData->mNumberBuffers >= 2) {
        AudioBuffer *b0 = &ioData->mBuffers[0], *b1 = &ioData->mBuffers[1];
        for (UInt32 i = 2; i < ioData->mNumberBuffers; i++) {
            if (ioData->mBuffers[i].mData) memset(ioData->mBuffers[i].mData, 0, ioData->mBuffers[i].mDataByteSize);
        }
        if (!b0->mData || !b1->mData) return noErr;
        uint32_t frames = inNumberFrames;
        if (frames > b0->mDataByteSize / sizeof(float)) frames = b0->mDataByteSize / sizeof(float);
        if (frames > b1->mDataByteSize / sizeof(float)) frames = b1->mDataByteSize / sizeof(float);
        if (frames > 0) {
            render_frames(r, timeNs, timeValid, sampleTime, inNumberFrames, frames, b0->mData, b1->mData, NULL, 0);
        }
    } else {
        AudioBuffer *b = &ioData->mBuffers[0];
        if (!b->mData) return noErr;
        uint32_t channels = b->mNumberChannels ? b->mNumberChannels : 1;
        uint32_t frames = inNumberFrames;
        uint32_t capacity = b->mDataByteSize / (channels * (uint32_t)sizeof(float));
        if (frames > capacity) frames = capacity;
        if (frames > 0) {
            render_frames(r, timeNs, timeValid, sampleTime, inNumberFrames, frames, NULL, NULL, b->mData, channels);
        }
    }
    return noErr;
}

// MARK: - Lifecycle and control (non-RT)

sc_renderer *sc_renderer_create(double outputSampleRate, double streamSampleRate, uint32_t maxFramesPerCallback) {
    if (!(outputSampleRate > 0) || !isfinite(outputSampleRate)) return NULL;
    if (!(streamSampleRate > 0) || !isfinite(streamSampleRate)) streamSampleRate = outputSampleRate;
    if (maxFramesPerCallback == 0) maxFramesPerCallback = 4096;

    sc_renderer *r = NULL;
    if (posix_memalign((void **)&r, 64, sizeof(*r)) != 0) return NULL;
    memset(r, 0, sizeof(*r));
    r->outRate = outputSampleRate;
    r->nsPerOut = 1e9 / outputSampleRate;
    r->maxFrames = maxFramesPerCallback;
    r->scratch = calloc(4 * (size_t)maxFramesPerCallback, sizeof(float));
    sc_resampler *rs = sc_resampler_create(streamSampleRate, outputSampleRate);
    if (!r->scratch || !rs) {
        sc_resampler_destroy(rs);
        free(r->scratch);
        free(r);
        return NULL;
    }

    atomic_init(&r->ring, NULL);
    atomic_init(&r->resampler, rs);
    atomic_init(&r->epoch, 0);
    atomic_init(&r->rendering, false);
    atomic_init(&r->detaching, false);
    atomic_init(&r->detachAck, false);
    atomic_init(&r->tlSeq, 0);
    for (size_t i = 0; i < TL_WORDS; i++) atomic_init(&r->tlWords[i], 0);
    atomic_init(&r->latencyNs, 0);
    atomic_init(&r->trimNs, 0);
    atomic_init(&r->volumeBits, bits_from_float(1.0f));
    atomic_init(&r->channelMode, SC_CHANNELS_STEREO);
    atomic_init(&r->muted, false);
    atomic_init(&r->resetRequested, false);
    atomic_init(&r->statErrorNs, 0.0);
    atomic_init(&r->statCorrectionPpm, 0.0);
    atomic_init(&r->statPosition, NAN);
    atomic_init(&r->statPeakLeft, 0.0);
    atomic_init(&r->statPeakRight, 0.0);
    atomic_init(&r->statSegmentId, 0);
    atomic_init(&r->statUnderruns, 0);
    atomic_init(&r->statJumps, 0);
    atomic_init(&r->statCallbacks, 0);
    atomic_init(&r->statPlaying, false);
    atomic_init(&r->statAudible, false);
    atomic_init(&r->statLastFrames, 0);
    atomic_init(&r->statLastEndNs, INT64_MIN / 2);

    r->startFadeTotal = (uint32_t)fmax(1.0, round(START_FADE_SEC * outputSampleRate));
    r->startFadeDone = r->startFadeTotal;
    r->tailTotal = (uint32_t)fmax(1.0, round(TAIL_FADE_SEC * outputSampleRate));
    r->nsPerFrame = r->nsPerOut;
    r->volumeCur = 1.0f;
    r->muteCur = 1.0f;
    return r;
}

void sc_renderer_destroy(sc_renderer *r) {
    if (!r) return;
    sc_resampler_destroy(atomic_load_explicit(&r->resampler, memory_order_acquire));
    free(r->scratch);
    free(r);
}

/// Returns once no render call can still be using a pointer that was replaced before this call.
/// Relies on a single render thread: render_begin/render_end each bump the epoch once.
static void wait_for_render_exit(sc_renderer *r) {
    uint64_t e = atomic_load_explicit(&r->epoch, memory_order_seq_cst);
    if ((e & 1u) == 0) return;
    while (atomic_load_explicit(&r->epoch, memory_order_seq_cst) == e) usleep(100);
}

/// Waits until the audio thread acknowledged `detaching` (faded out), or gives up: no render call in
/// flight and none for two callback periods (output stopped: nobody will answer), or
/// DETACH_MAX_WAIT_NS overall.
static void wait_for_detach_ack(sc_renderer *r) {
    const int64_t start = sc_now_ns();
    while (!atomic_load_explicit(&r->detachAck, memory_order_acquire)) {
        int64_t now = sc_now_ns();
        bool inFlight = atomic_load_explicit(&r->epoch, memory_order_seq_cst) & 1u;
        double periodNs = (double)atomic_load_explicit(&r->statLastFrames, memory_order_relaxed) * r->nsPerOut;
        int64_t lastEnd = atomic_load_explicit(&r->statLastEndNs, memory_order_relaxed);
        if (!inFlight && (double)(now - lastEnd) > 2.0 * periodNs + 2e6) return;
        if (now - start > DETACH_MAX_WAIT_NS) return;
        usleep(200);
    }
}

/// Detaching a ring the audio thread is playing from first lets it fade out (TAIL_FADE_SEC) and go
/// silent; only then is the ring exchanged. That can block for up to about two callback periods
/// (bounded by DETACH_MAX_WAIT_NS); re-attaching the same ring or swapping while silent never waits.
sc_ring *sc_renderer_swap_ring(sc_renderer *r, sc_ring *ring) {
    if (!r) return NULL;
    sc_ring *current = atomic_load_explicit(&r->ring, memory_order_seq_cst);
    bool fade = current && current != ring && atomic_load_explicit(&r->statAudible, memory_order_relaxed);
    if (fade) {
        atomic_store_explicit(&r->detachAck, false, memory_order_seq_cst);
        atomic_store_explicit(&r->detaching, true, memory_order_seq_cst);
        wait_for_detach_ack(r);
    }
    sc_ring *old = atomic_exchange_explicit(&r->ring, ring, memory_order_seq_cst);
    if (fade) atomic_store_explicit(&r->detaching, false, memory_order_seq_cst);
    wait_for_render_exit(r);
    return old;
}

void sc_renderer_set_stream_rate(sc_renderer *r, double streamSampleRate) {
    if (!r || !(streamSampleRate > 0) || !isfinite(streamSampleRate)) return;
    sc_resampler *rs = sc_resampler_create(streamSampleRate, r->outRate);
    if (!rs) return;
    sc_resampler *old = atomic_exchange_explicit(&r->resampler, rs, memory_order_seq_cst);
    wait_for_render_exit(r);
    sc_resampler_destroy(old);
}

void sc_renderer_set_timeline(sc_renderer *r, const sc_timeline *timeline) {
    if (!r) return;
    sc_timeline copy;
    memset(&copy, 0, sizeof copy);
    if (timeline) {
        copy.count = timeline->count > SC_MAX_SEGMENTS ? SC_MAX_SEGMENTS : timeline->count;
        for (uint32_t i = 0; i < copy.count; i++) copy.segments[i] = timeline->segments[i];
    }
    uint64_t words[TL_WORDS];
    memcpy(words, &copy, sizeof copy);

    uint32_t seq = atomic_load_explicit(&r->tlSeq, memory_order_relaxed);
    atomic_store_explicit(&r->tlSeq, seq + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    for (size_t i = 0; i < TL_WORDS; i++) atomic_store_explicit(&r->tlWords[i], words[i], memory_order_relaxed);
    atomic_store_explicit(&r->tlSeq, seq + 2, memory_order_release);
}

void sc_renderer_set_output_latency_ns(sc_renderer *r, int64_t ns) {
    if (r) atomic_store_explicit(&r->latencyNs, ns, memory_order_relaxed);
}

void sc_renderer_set_trim_ns(sc_renderer *r, int64_t ns) {
    if (r) atomic_store_explicit(&r->trimNs, ns, memory_order_relaxed);
}

void sc_renderer_set_volume(sc_renderer *r, float linearGain) {
    if (!r) return;
    if (!(linearGain >= 0.0f) || !isfinite(linearGain)) linearGain = 0.0f;
    atomic_store_explicit(&r->volumeBits, bits_from_float(linearGain), memory_order_relaxed);
}

void sc_renderer_set_channel_mode(sc_renderer *r, sc_channel_mode mode) {
    if (!r) return;
    if ((int)mode < SC_CHANNELS_STEREO || (int)mode > SC_CHANNELS_SWAP) mode = SC_CHANNELS_STEREO;
    atomic_store_explicit(&r->channelMode, (int)mode, memory_order_relaxed);
}

void sc_renderer_set_muted(sc_renderer *r, bool muted) {
    if (r) atomic_store_explicit(&r->muted, muted, memory_order_relaxed);
}

void sc_renderer_reset_state(sc_renderer *r) {
    if (r) atomic_store_explicit(&r->resetRequested, true, memory_order_release);
}

/// Non-destructive: the peaks are a decaying peak-hold maintained by the audio thread.
/// correctionPpm is the total rate correction against the nominal ratio: measured device rate
/// (feed-forward) plus the servo.
void sc_renderer_get_stats(sc_renderer *r, sc_render_stats *out) {
    if (!out) return;
    memset(out, 0, sizeof *out);
    if (!r) {
        out->positionFrame = (double)NAN;
        return;
    }
    out->errorNs = atomic_load_explicit(&r->statErrorNs, memory_order_relaxed);
    out->correctionPpm = atomic_load_explicit(&r->statCorrectionPpm, memory_order_relaxed);
    out->positionFrame = atomic_load_explicit(&r->statPosition, memory_order_relaxed);
    out->peakLeft = atomic_load_explicit(&r->statPeakLeft, memory_order_relaxed);
    out->peakRight = atomic_load_explicit(&r->statPeakRight, memory_order_relaxed);
    out->segmentId = atomic_load_explicit(&r->statSegmentId, memory_order_relaxed);
    out->underruns = atomic_load_explicit(&r->statUnderruns, memory_order_relaxed);
    out->jumps = atomic_load_explicit(&r->statJumps, memory_order_relaxed);
    out->callbacks = atomic_load_explicit(&r->statCallbacks, memory_order_relaxed);
    out->playing = atomic_load_explicit(&r->statPlaying, memory_order_relaxed);
}
