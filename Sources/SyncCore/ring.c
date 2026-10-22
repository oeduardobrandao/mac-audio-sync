// Stereo Float32 ring buffer indexed by global stream frame. See sc_internal.h for the
// concurrency scheme (single writer, lock-free validated readers).

#include "sc_internal.h"
#include <stdlib.h>
#include <string.h>

sc_ring *sc_ring_create(uint32_t capacityLog2) {
    if (capacityLog2 < 1 || capacityLog2 > 30) return NULL;
    sc_ring *ring = calloc(1, sizeof(*ring));
    if (!ring) return NULL;
    ring->capacity = (int64_t)1 << capacityLog2;
    ring->mask = (uint64_t)ring->capacity - 1;
    size_t bytes = (size_t)ring->capacity * 2 * sizeof(float);
    void *data = NULL;
    if (posix_memalign(&data, 64, bytes) != 0) {
        free(ring);
        return NULL;
    }
    memset(data, 0, bytes);
    ring->data = data;
    atomic_init(&ring->writtenEnd, INT64_MIN);
    atomic_init(&ring->firstFrame, INT64_MIN);
    atomic_init(&ring->reserveEnd, INT64_MIN);
    return ring;
}

void sc_ring_destroy(sc_ring *ring) {
    if (!ring) return;
    free(ring->data);
    free(ring);
}

int64_t sc_ring_capacity(const sc_ring *ring) {
    return ring ? ring->capacity : 0;
}

int64_t sc_ring_written_end(const sc_ring *ring) {
    return ring ? atomic_load_explicit(&ring->writtenEnd, memory_order_acquire) : INT64_MIN;
}

int64_t sc_ring_first_frame(const sc_ring *ring) {
    if (!ring) return INT64_MIN;
    // Same order as every reader: writtenEnd first, then firstFrame.
    (void)atomic_load_explicit(&ring->writtenEnd, memory_order_acquire);
    return atomic_load_explicit(&ring->firstFrame, memory_order_acquire);
}

// MARK: - Writing

// Source of `frames` input frames: L sample of input frame i is l[i * lStride], R is r[i * rStride].
typedef enum { SRC_F32, SRC_I16 } src_kind;

typedef struct {
    src_kind kind;
    const void *l;
    const void *r;
    size_t lStride;
    size_t rStride;
} ring_source;

static inline float src_sample(const ring_source *src, const void *base, size_t index) {
    if (src->kind == SRC_I16) return (float)((const int16_t *)base)[index] * (1.0f / 32768.0f);
    return ((const float *)base)[index];
}

// Copies input frames [inOffset, inOffset + count) to stream frames [frame, frame + count).
static void copy_in(sc_ring *ring, int64_t frame, const ring_source *src, size_t inOffset, size_t count) {
    while (count > 0) {
        uint64_t slot = (uint64_t)frame & ring->mask;
        size_t run = (size_t)sc_min_i64((int64_t)count, ring->capacity - (int64_t)slot);
        float *dst = ring->data + 2 * slot;
        if (src->kind == SRC_F32 && src->lStride == 2 && src->rStride == 2
            && (const float *)src->r == (const float *)src->l + 1) {
            memcpy(dst, (const float *)src->l + 2 * inOffset, run * 2 * sizeof(float));
        } else {
            for (size_t i = 0; i < run; i++) {
                size_t in = inOffset + i;
                dst[2 * i] = src_sample(src, src->l, in * src->lStride);
                dst[2 * i + 1] = src_sample(src, src->r, in * src->rStride);
            }
        }
        frame += (int64_t)run;
        inOffset += run;
        count -= run;
    }
}

static uint32_t ring_write(sc_ring *ring, int64_t startFrame, const ring_source *src, uint32_t frames) {
    if (!ring || frames == 0) return 0;
    // Stream frames count up from 0. Rejecting negative ones keeps every frame difference below
    // (writtenEnd - startFrame, writtenEnd - capacity, ...) free of signed overflow and keeps the
    // INT64_MIN "empty" sentinel out of firstFrame.
    if (startFrame < 0 || startFrame > INT64_MAX - (int64_t)frames) return 0;

    int64_t we = atomic_load_explicit(&ring->writtenEnd, memory_order_relaxed);  // single writer
    bool restart = (we == INT64_MIN) || startFrame > we;
    uint32_t skip = 0;
    if (!restart && startFrame < we) {
        int64_t overlap = we - startFrame;
        if (overlap >= (int64_t)frames) return 0;
        skip = (uint32_t)overlap;
    }
    int64_t first = startFrame + skip;
    uint32_t count = frames - skip;
    int64_t newEnd = first + count;

    // Only the last `capacity` frames of an oversized write survive; writtenEnd still advances by
    // the full count and the valid-range formula takes care of the rest.
    uint32_t stored = (uint32_t)sc_min_i64(count, ring->capacity);
    uint32_t dropped = count - stored;

    atomic_store_explicit(&ring->reserveEnd, newEnd, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    copy_in(ring, first + dropped, src, skip + dropped, stored);

    if (restart) atomic_store_explicit(&ring->firstFrame, first, memory_order_release);
    atomic_store_explicit(&ring->writtenEnd, newEnd, memory_order_release);
    return count;
}

uint32_t sc_ring_write_f32(sc_ring *ring, int64_t startFrame, const float *interleavedStereo, uint32_t frames) {
    if (!interleavedStereo) return 0;
    ring_source src = { SRC_F32, interleavedStereo, interleavedStereo + 1, 2, 2 };
    return ring_write(ring, startFrame, &src, frames);
}

uint32_t sc_ring_write_i16(sc_ring *ring, int64_t startFrame, const int16_t *interleavedStereo, uint32_t frames) {
    if (!interleavedStereo) return 0;
    ring_source src = { SRC_I16, interleavedStereo, interleavedStereo + 1, 2, 2 };
    return ring_write(ring, startFrame, &src, frames);
}

uint32_t sc_ring_write_abl(sc_ring *ring, int64_t startFrame, const AudioBufferList *abl, uint32_t frames) {
    if (!abl || abl->mNumberBuffers == 0) return 0;
    const AudioBuffer *b0 = &abl->mBuffers[0];
    if (!b0->mData) return 0;
    uint32_t ch0 = b0->mNumberChannels ? b0->mNumberChannels : 1;
    uint32_t avail = b0->mDataByteSize / (ch0 * (uint32_t)sizeof(float));
    ring_source src = { SRC_F32, b0->mData, b0->mData, ch0, ch0 };

    if (abl->mNumberBuffers == 1) {
        // Interleaved: first two channels, mono duplicated.
        if (ch0 >= 2) src.r = (const float *)b0->mData + 1;
    } else {
        // Planar: channel 0 of the first two buffers.
        const AudioBuffer *b1 = &abl->mBuffers[1];
        if (!b1->mData) return 0;
        uint32_t ch1 = b1->mNumberChannels ? b1->mNumberChannels : 1;
        uint32_t avail1 = b1->mDataByteSize / (ch1 * (uint32_t)sizeof(float));
        if (avail1 < avail) avail = avail1;
        src.r = b1->mData;
        src.rStride = ch1;
    }
    if (frames > avail) frames = avail;
    return ring_write(ring, startFrame, &src, frames);
}

// MARK: - Reading

// x * 32768 rounded to nearest and clipped, so i16 -> float -> i16 is bit-exact.
static inline int16_t float_to_i16(float x) {
    float s = x * 32768.0f;
    if (s >= 32767.0f) return 32767;
    if (s <= -32768.0f) return -32768;
    if (s != s) return 0;  // NaN
    return (int16_t)lrintf(s);
}

// Copies [startFrame, startFrame + frames) into `out` (interleaved stereo, float or int16).
static uint32_t ring_read(const sc_ring *ring, int64_t startFrame, void *out, bool asI16, uint32_t frames) {
    if (!ring || !out || frames == 0) return 0;
    int64_t lo, hi;
    if (!sc_ring_valid_range(ring, &lo, &hi)) return 0;
    if (startFrame < lo || startFrame > hi || hi - startFrame < (int64_t)frames) return 0;

    int64_t frame = startFrame;
    size_t done = 0;
    while (done < frames) {
        uint64_t slot = (uint64_t)frame & ring->mask;
        size_t run = (size_t)sc_min_i64((int64_t)(frames - done), ring->capacity - (int64_t)slot);
        const float *src = ring->data + 2 * slot;
        if (asI16) {
            int16_t *dst = (int16_t *)out + 2 * done;
            for (size_t i = 0; i < 2 * run; i++) dst[i] = float_to_i16(src[i]);
        } else {
            memcpy((float *)out + 2 * done, src, run * 2 * sizeof(float));
        }
        frame += (int64_t)run;
        done += run;
    }
    return sc_ring_unclobbered(ring, startFrame) ? frames : 0;
}

uint32_t sc_ring_read_i16(const sc_ring *ring, int64_t startFrame, int16_t *out, uint32_t frames) {
    return ring_read(ring, startFrame, out, true, frames);
}

uint32_t sc_ring_read_f32(const sc_ring *ring, int64_t startFrame, float *out, uint32_t frames) {
    return ring_read(ring, startFrame, out, false, frames);
}
