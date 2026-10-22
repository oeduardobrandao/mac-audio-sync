// Local clock: mach_absolute_time in ns, optionally perturbed by the process-wide fake clock.

#include "SyncCore.h"

#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>

static mach_timebase_info_data_t g_timebase = { 1, 1 };
static pthread_once_t g_timebase_once = PTHREAD_ONCE_INIT;

static void timebase_init(void) {
    mach_timebase_info_data_t info;
    if (mach_timebase_info(&info) == KERN_SUCCESS && info.numer != 0 && info.denom != 0) {
        g_timebase = info;
    }
}

// Runs at image load so the first conversion never happens on a real-time thread; after that,
// pthread_once is a single atomic load (no lock).
__attribute__((constructor)) static void timebase_init_at_load(void) {
    pthread_once(&g_timebase_once, timebase_init);
}

// Fake clock (test hook). Written once by sc_clock_set_fake at process startup, before any other
// thread exists or any other SyncCore call, and only read afterwards — so plain globals suffice.
static bool g_fake_enabled = false;
static int64_t g_fake_offset_ns = 0;
static double g_fake_skew_ppm = 0;
static int64_t g_fake_real_at_call_ns = 0;

int64_t sc_ticks_to_real_ns(uint64_t ticks) {
    pthread_once(&g_timebase_once, timebase_init);
    if (g_timebase.numer == g_timebase.denom) {
        return (int64_t)ticks;
    }
    // 128-bit intermediate: one exact integer division, no overflow for any timebase.
    __uint128_t ns = (__uint128_t)ticks * g_timebase.numer / g_timebase.denom;
    return (int64_t)ns;
}

int64_t sc_real_now_ns(void) {
    return sc_ticks_to_real_ns(mach_absolute_time());
}

int64_t sc_real_ns_to_local_ns(int64_t realNs) {
    if (!g_fake_enabled) {
        return realNs;
    }
    // Only the skew term goes through double (|real - realAtCall| * ppm stays far below 2^53).
    double skewNs = (double)(realNs - g_fake_real_at_call_ns) * g_fake_skew_ppm * 1e-6;
    return realNs + g_fake_offset_ns + (int64_t)llround(skewNs);
}

int64_t sc_now_ns(void) {
    return sc_real_ns_to_local_ns(sc_real_now_ns());
}

int64_t sc_ticks_to_ns(uint64_t ticks) {
    return sc_real_ns_to_local_ns(sc_ticks_to_real_ns(ticks));
}

void sc_clock_set_fake(int64_t offsetNs, double skewPpm) {
    g_fake_real_at_call_ns = sc_real_now_ns();
    g_fake_offset_ns = offsetNs;
    g_fake_skew_ppm = skewPpm;
    g_fake_enabled = (offsetNs != 0 || skewPpm != 0);
}
