// Internal shared definitions of the SyncCore real-time core (ring, resampler, renderer).
// Not part of the public API: only included by SyncCore's own .c files.

#ifndef SC_INTERNAL_H
#define SC_INTERNAL_H

#include "SyncCore.h"
#include <stdatomic.h>
#include <math.h>

// MARK: - Ring

// Valid frames: [max(firstFrame, writtenEnd - capacity), writtenEnd). Frame f lives in slot
// (f & mask), samples data[2*slot] (L) and data[2*slot + 1] (R). Stream frames are >= 0 (writes at
// negative frames are rejected), so `x - capacity` below cannot overflow.
//
// Concurrency: one writer, any number of readers, no locks. Before copying, the writer announces
// the end of the frames it is about to store in `reserveEnd` (followed by a release fence), so a
// reader that observed any of the new samples is guaranteed to also observe the new reserveEnd
// after an acquire fence. Readers validate the range before reading and re-validate against
// reserveEnd afterwards. Overwrites of frames still being read are therefore *detected*, never
// prevented: the capacity (~47 s) is huge relative to the playback lead (<= ~5 s), so in practice
// the post-check never fires.
struct sc_ring {
    float *data;
    int64_t capacity;
    uint64_t mask;
    _Atomic int64_t writtenEnd;  // INT64_MIN when empty
    _Atomic int64_t firstFrame;  // INT64_MIN when empty
    _Atomic int64_t reserveEnd;  // >= writtenEnd; INT64_MIN when empty
};

static inline int64_t sc_max_i64(int64_t a, int64_t b) { return a > b ? a : b; }
static inline int64_t sc_min_i64(int64_t a, int64_t b) { return a < b ? a : b; }

/// Snapshot the valid range [*lo, *hi). Returns false when the ring is empty.
/// writtenEnd is loaded first so the matching firstFrame of a restarted run is visible.
static inline bool sc_ring_valid_range(const sc_ring *ring, int64_t *lo, int64_t *hi) {
    int64_t we = atomic_load_explicit(&ring->writtenEnd, memory_order_acquire);
    int64_t ff = atomic_load_explicit(&ring->firstFrame, memory_order_acquire);
    if (we == INT64_MIN || ff == INT64_MIN) return false;
    *lo = sc_max_i64(ff, we - ring->capacity);
    *hi = we;
    return *lo < *hi;
}

/// After reading frames >= `firstRead`: true if none of them can have been overwritten meanwhile.
static inline bool sc_ring_unclobbered(const sc_ring *ring, int64_t firstRead) {
    atomic_thread_fence(memory_order_acquire);
    int64_t reserve = atomic_load_explicit(&ring->reserveEnd, memory_order_relaxed);
    if (reserve == INT64_MIN) return false;
    return firstRead >= reserve - ring->capacity;
}

static inline const float *sc_ring_frame_ptr(const sc_ring *ring, int64_t frame) {
    return ring->data + 2 * ((uint64_t)frame & ring->mask);
}

// MARK: - Resampler

#define SC_RS_HALF 32
#define SC_RS_TAPS (2 * SC_RS_HALF)
#define SC_RS_PHASES 512

// Row j (0...SC_RS_PHASES) holds h(k - j/PHASES) for k = -(HALF-1)...HALF, i.e. tap m <-> k = m - (HALF-1).
// Row PHASES is the guard row for interpolating fractions in the last phase interval.
struct sc_resampler {
    double inRate;
    double outRate;
    double cutoff;  // cycles per input sample
    float *table;   // (SC_RS_PHASES + 1) * SC_RS_TAPS
};

/// Interpolated 64-tap coefficient vector for fractional offset frac in [0, 1).
/// out(p) = sum_m x[floor(p) - (HALF-1) + m] * coef[m].
static inline void sc_rs_coefficients(const sc_resampler *rs, double frac, float *restrict coef) {
    double phase = frac * SC_RS_PHASES;
    int j = (int)phase;
    if (j < 0) j = 0;
    if (j > SC_RS_PHASES - 1) j = SC_RS_PHASES - 1;
    float a = (float)(phase - j);
    const float *restrict r0 = rs->table + (size_t)j * SC_RS_TAPS;
    const float *restrict r1 = r0 + SC_RS_TAPS;
    for (int m = 0; m < SC_RS_TAPS; m++) coef[m] = r0[m] + a * (r1[m] - r0[m]);
}

#endif
