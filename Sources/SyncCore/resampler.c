// Kaiser-windowed sinc interpolator: 64 taps, 512 phases with linear interpolation between
// adjacent phase rows. Zero-phase: out(p) = sum_k x[floor(p) + k] * h(k - frac(p)), k = -31...32.

#include "sc_internal.h"
#include <stdlib.h>

#define SC_RS_KAISER_BETA 9.0

// Modified Bessel function of the first kind, order 0 (power series).
static double bessel_i0(double x) {
    double sum = 1.0, term = 1.0, q = x * x / 4.0;
    for (int k = 1; k < 200; k++) {
        term *= q / ((double)k * (double)k);
        sum += term;
        if (term < sum * 1e-17) break;
    }
    return sum;
}

sc_resampler *sc_resampler_create(double inRate, double outRate) {
    if (!(inRate > 0) || !(outRate > 0)) return NULL;
    sc_resampler *rs = calloc(1, sizeof(*rs));
    if (!rs) return NULL;
    void *table = NULL;
    if (posix_memalign(&table, 64, (size_t)(SC_RS_PHASES + 1) * SC_RS_TAPS * sizeof(float)) != 0) {
        free(rs);
        return NULL;
    }
    rs->table = table;
    rs->inRate = inRate;
    rs->outRate = outRate;
    rs->cutoff = 0.96 * 0.5 * fmin(1.0, outRate / inRate);

    const double fc2 = 2.0 * rs->cutoff;
    const double i0Beta = bessel_i0(SC_RS_KAISER_BETA);
    double row[SC_RS_TAPS];
    for (int j = 0; j <= SC_RS_PHASES; j++) {
        double frac = (double)j / SC_RS_PHASES;
        double sum = 0.0;
        for (int m = 0; m < SC_RS_TAPS; m++) {
            double t = (double)(m - (SC_RS_HALF - 1)) - frac;  // in [-HALF, HALF]
            double u = t / SC_RS_HALF;
            double window = fabs(u) < 1.0 ? bessel_i0(SC_RS_KAISER_BETA * sqrt(1.0 - u * u)) / i0Beta : 0.0;
            double x = fc2 * t;
            double sinc = x == 0.0 ? 1.0 : sin(M_PI * x) / (M_PI * x);
            row[m] = fc2 * sinc * window;
            sum += row[m];
        }
        float *dst = rs->table + (size_t)j * SC_RS_TAPS;
        for (int m = 0; m < SC_RS_TAPS; m++) dst[m] = (float)(row[m] / sum);  // unit DC gain per phase
    }
    return rs;
}

void sc_resampler_destroy(sc_resampler *rs) {
    if (!rs) return;
    free(rs->table);
    free(rs);
}

int sc_resampler_half_taps(void) {
    return SC_RS_HALF;
}

void sc_resampler_interpolate(const sc_resampler *rs, const float *src, int64_t srcFrames,
                              double pos, float *outLeft, float *outRight) {
    float l = 0.0f, r = 0.0f;
    if (rs && src && fabs(pos) < 4e18) {
        double base = floor(pos);
        float coef[SC_RS_TAPS];
        sc_rs_coefficients(rs, pos - base, coef);
        int64_t first = (int64_t)base - (SC_RS_HALF - 1);
        for (int m = 0; m < SC_RS_TAPS; m++) {
            int64_t f = first + m;
            if (f < 0 || f >= srcFrames) continue;
            l += coef[m] * src[2 * f];
            r += coef[m] * src[2 * f + 1];
        }
    }
    if (outLeft) *outLeft = l;
    if (outRight) *outRight = r;
}
