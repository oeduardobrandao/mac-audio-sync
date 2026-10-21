// TEMPORARY weak stubs so the package links while modules are implemented in parallel.
// Real definitions (strong symbols) override these. Delete this file after integration.
#include "SyncCore.h"
#include <stdlib.h>
#define W __attribute__((weak))
W int64_t sc_now_ns(void) { abort(); }
W int64_t sc_ticks_to_ns(uint64_t t) { (void)t; abort(); }
W int64_t sc_ticks_to_real_ns(uint64_t t) { (void)t; abort(); }
W int64_t sc_real_now_ns(void) { abort(); }
W int64_t sc_real_ns_to_local_ns(int64_t n) { (void)n; abort(); }
W void sc_clock_set_fake(int64_t o, double s) { (void)o; (void)s; abort(); }
W sc_ring *sc_ring_create(uint32_t c) { (void)c; abort(); }
W void sc_ring_destroy(sc_ring *r) { (void)r; abort(); }
W int64_t sc_ring_capacity(const sc_ring *r) { (void)r; abort(); }
W uint32_t sc_ring_write_f32(sc_ring *r, int64_t s, const float *p, uint32_t n) { (void)r; (void)s; (void)p; (void)n; abort(); }
W uint32_t sc_ring_write_i16(sc_ring *r, int64_t s, const int16_t *p, uint32_t n) { (void)r; (void)s; (void)p; (void)n; abort(); }
W uint32_t sc_ring_write_abl(sc_ring *r, int64_t s, const AudioBufferList *a, uint32_t n) { (void)r; (void)s; (void)a; (void)n; abort(); }
W int64_t sc_ring_written_end(const sc_ring *r) { (void)r; abort(); }
W int64_t sc_ring_first_frame(const sc_ring *r) { (void)r; abort(); }
W uint32_t sc_ring_read_i16(const sc_ring *r, int64_t s, int16_t *o, uint32_t n) { (void)r; (void)s; (void)o; (void)n; abort(); }
W uint32_t sc_ring_read_f32(const sc_ring *r, int64_t s, float *o, uint32_t n) { (void)r; (void)s; (void)o; (void)n; abort(); }
W sc_renderer *sc_renderer_create(double a, double b, uint32_t c) { (void)a; (void)b; (void)c; abort(); }
W void sc_renderer_destroy(sc_renderer *r) { (void)r; abort(); }
W sc_ring *sc_renderer_swap_ring(sc_renderer *r, sc_ring *g) { (void)r; (void)g; abort(); }
W void sc_renderer_set_stream_rate(sc_renderer *r, double s) { (void)r; (void)s; abort(); }
W void sc_renderer_set_timeline(sc_renderer *r, const sc_timeline *t) { (void)r; (void)t; abort(); }
W void sc_renderer_set_output_latency_ns(sc_renderer *r, int64_t n) { (void)r; (void)n; abort(); }
W void sc_renderer_set_trim_ns(sc_renderer *r, int64_t n) { (void)r; (void)n; abort(); }
W void sc_renderer_set_volume(sc_renderer *r, float g) { (void)r; (void)g; abort(); }
W void sc_renderer_set_channel_mode(sc_renderer *r, sc_channel_mode m) { (void)r; (void)m; abort(); }
W void sc_renderer_set_muted(sc_renderer *r, bool m) { (void)r; (void)m; abort(); }
W void sc_renderer_get_stats(sc_renderer *r, sc_render_stats *o) { (void)r; (void)o; abort(); }
W void sc_renderer_render(sc_renderer *r, int64_t t, uint32_t n, float *l, float *rr) { (void)r; (void)t; (void)n; (void)l; (void)rr; abort(); }
W OSStatus sc_renderer_au_callback(void *c, AudioUnitRenderActionFlags *f, const AudioTimeStamp *t, UInt32 b, UInt32 n, AudioBufferList *d) { (void)c; (void)f; (void)t; (void)b; (void)n; (void)d; abort(); }
W sc_resampler *sc_resampler_create(double a, double b) { (void)a; (void)b; abort(); }
W void sc_resampler_destroy(sc_resampler *r) { (void)r; abort(); }
W void sc_resampler_interpolate(const sc_resampler *r, const float *s, int64_t n, double p, float *l, float *rr) { (void)r; (void)s; (void)n; (void)p; (void)l; (void)rr; abort(); }
W int sc_resampler_half_taps(void) { abort(); }
W int sc_timesync_server_open(uint16_t p, uint16_t *b) { (void)p; (void)b; abort(); }
W void sc_timesync_server_run(int fd, volatile int32_t *s) { (void)fd; (void)s; abort(); }
W int sc_timesync_client_open(const struct sockaddr *h, socklen_t l) { (void)h; (void)l; abort(); }
W int sc_timesync_client_query(int fd, uint32_t s, int t, sc_time_sample *o) { (void)fd; (void)s; (void)t; (void)o; abort(); }
W void sc_timesync_close(int fd) { (void)fd; abort(); }
