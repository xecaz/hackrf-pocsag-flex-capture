/*
 * fm_demod.c - FM demodulator for POCSAG/FLEX decoding
 *
 * Reads raw 8-bit signed IQ from stdin (hackrf_transfer format),
 * FM demodulates with proper multi-stage decimation, outputs 16-bit
 * PCM audio at 50kHz suitable for sox resampling -> multimon-ng.
 *
 * Multi-stage decimation:
 *   Stage 1: 2 MHz -> 200 kHz  (decimate by 10, LPF ~50 kHz)
 *   Stage 2: 200 kHz -> 50 kHz (decimate by 4, LPF ~12.5 kHz)
 *   FM demod at 50 kHz, output 50 kHz audio
 *
 * Build: gcc -O2 -o fm_demod fm_demod.c -lm
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>
#include <unistd.h>

/* ---- Configuration ---- */
#define SAMPLE_RATE     2000000
#define STAGE1_DEC      10          /* 2 MHz -> 200 kHz */
#define STAGE1_RATE     (SAMPLE_RATE / STAGE1_DEC)  /* 200000 */
#define STAGE2_DEC      4           /* 200 kHz -> 50 kHz */
#define OUTPUT_RATE     (STAGE1_RATE / STAGE2_DEC)  /* 50000 */

/* Stage 1 LPF: cutoff ~50 kHz at 2 MHz = 0.025 normalized
 * Need taps >= 4 * fs / transition_bw ≈ 4 * 2e6 / 50e3 = 160 */
#define STAGE1_TAPS     161
#define STAGE1_CUTOFF   (50000.0f / (float)SAMPLE_RATE)  /* 0.025 */

/* Stage 2 LPF: cutoff ~12.5 kHz at 200 kHz = 0.0625 normalized
 * Need taps >= 4 * 200e3 / 12.5e3 = 64 */
#define STAGE2_TAPS     65
#define STAGE2_CUTOFF   (12500.0f / (float)STAGE1_RATE)  /* 0.0625 */

/* ---- FIR filter structure ---- */
typedef struct {
    float *coeffs;
    float *buf_i;
    float *buf_q;
    int    ntaps;
    int    pos;
} fir_t;

static void fir_init(fir_t *f, int ntaps, float cutoff_norm)
{
    f->ntaps = ntaps;
    f->coeffs = calloc(ntaps, sizeof(float));
    f->buf_i  = calloc(ntaps, sizeof(float));
    f->buf_q  = calloc(ntaps, sizeof(float));
    f->pos    = 0;

    int M = ntaps - 1;
    float sum = 0.0f;
    for (int i = 0; i < ntaps; i++) {
        float n = (float)(i - M / 2);
        if (fabsf(n) < 1e-6f)
            f->coeffs[i] = 2.0f * cutoff_norm;
        else
            f->coeffs[i] = sinf(2.0f * M_PI * cutoff_norm * n) / (M_PI * n);
        /* Blackman window - better stopband than Hamming */
        float w = 2.0f * M_PI * (float)i / (float)M;
        f->coeffs[i] *= 0.42f - 0.5f * cosf(w) + 0.08f * cosf(2.0f * w);
        sum += f->coeffs[i];
    }
    for (int i = 0; i < ntaps; i++)
        f->coeffs[i] /= sum;
}

static void fir_free(fir_t *f)
{
    free(f->coeffs);
    free(f->buf_i);
    free(f->buf_q);
}

static inline void fir_push(fir_t *f, float in_i, float in_q)
{
    f->buf_i[f->pos] = in_i;
    f->buf_q[f->pos] = in_q;
    f->pos = (f->pos + 1) % f->ntaps;
}

static inline void fir_get(fir_t *f, float *out_i, float *out_q)
{
    float si = 0.0f, sq = 0.0f;
    int idx = f->pos;
    for (int i = 0; i < f->ntaps; i++) {
        idx--;
        if (idx < 0) idx = f->ntaps - 1;
        si += f->coeffs[i] * f->buf_i[idx];
        sq += f->coeffs[i] * f->buf_q[idx];
    }
    *out_i = si;
    *out_q = sq;
}

/* ---- Main ---- */
#define READ_BUF_SIZE (SAMPLE_RATE * 2)  /* 1 second of IQ */

int main(void)
{
    fprintf(stderr, "fm_demod: %d Hz IQ -> FM demod -> %d Hz PCM audio\n",
            SAMPLE_RATE, OUTPUT_RATE);
    fprintf(stderr, "Stage 1: %dx dec, %d taps, cutoff %.0f Hz\n",
            STAGE1_DEC, STAGE1_TAPS, STAGE1_CUTOFF * SAMPLE_RATE);
    fprintf(stderr, "Stage 2: %dx dec, %d taps, cutoff %.0f Hz\n",
            STAGE2_DEC, STAGE2_TAPS, STAGE2_CUTOFF * STAGE1_RATE);

    fir_t fir1, fir2;
    fir_init(&fir1, STAGE1_TAPS, STAGE1_CUTOFF);
    fir_init(&fir2, STAGE2_TAPS, STAGE2_CUTOFF);

    uint8_t *raw_buf = malloc(READ_BUF_SIZE);
    /* Max output samples per read: READ_BUF_SIZE/2 / (STAGE1_DEC*STAGE2_DEC) + 1 */
    int max_out = READ_BUF_SIZE / (2 * STAGE1_DEC * STAGE2_DEC) + 16;
    int16_t *out_buf = malloc(max_out * sizeof(int16_t));
    if (!raw_buf || !out_buf) {
        fprintf(stderr, "malloc failed\n");
        return 1;
    }

    int s1_count = 0;  /* Stage 1 decimation counter */
    int s2_count = 0;  /* Stage 2 decimation counter */
    float prev_i = 0.0f, prev_q = 0.0f;
    ssize_t nread;
    long total_out = 0;

    while ((nread = read(STDIN_FILENO, raw_buf, READ_BUF_SIZE)) > 0) {
        int n_iq = (int)(nread / 2);
        int out_count = 0;

        for (int s = 0; s < n_iq; s++) {
            float ri = (float)((int8_t)raw_buf[s * 2 + 0]) / 128.0f;
            float rq = (float)((int8_t)raw_buf[s * 2 + 1]) / 128.0f;

            /* Stage 1: filter and decimate 2MHz -> 200kHz */
            fir_push(&fir1, ri, rq);
            s1_count++;
            if (s1_count < STAGE1_DEC)
                continue;
            s1_count = 0;

            float f1i, f1q;
            fir_get(&fir1, &f1i, &f1q);

            /* Stage 2: filter and decimate 200kHz -> 50kHz */
            fir_push(&fir2, f1i, f1q);
            s2_count++;
            if (s2_count < STAGE2_DEC)
                continue;
            s2_count = 0;

            float f2i, f2q;
            fir_get(&fir2, &f2i, &f2q);

            /* FM demodulate: atan2(Im(z * conj(z_prev)), Re(z * conj(z_prev))) */
            float dr = f2i * prev_i + f2q * prev_q;
            float di = f2q * prev_i - f2i * prev_q;
            float audio = atan2f(di, dr);

            prev_i = f2i;
            prev_q = f2q;

            /* Scale: atan2 returns [-pi, pi]
             * POCSAG FSK deviation is ±4.5 kHz in 50 kHz sample rate
             * Normalize to ~80% of 16-bit range */
            float scaled = audio * (32767.0f / M_PI) * 0.8f;
            if (scaled > 32767.0f) scaled = 32767.0f;
            if (scaled < -32767.0f) scaled = -32767.0f;

            out_buf[out_count++] = (int16_t)scaled;
        }

        if (out_count > 0) {
            write(STDOUT_FILENO, out_buf, out_count * sizeof(int16_t));
            total_out += out_count;
        }

        /* Progress: one dot per second of input */
        fputc('.', stderr);
        fflush(stderr);
    }

    fprintf(stderr, "\nTotal output: %ld samples (%.1f seconds at %d Hz)\n",
            total_out, (float)total_out / OUTPUT_RATE, OUTPUT_RATE);

    fir_free(&fir1);
    fir_free(&fir2);
    free(raw_buf);
    free(out_buf);
    return 0;
}
