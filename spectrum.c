/*
 * spectrum.c - Quick spectral analysis of raw IQ file
 * Prints power at each 25kHz channel across the captured bandwidth.
 *
 * Build: gcc -O2 -o spectrum spectrum.c -lm
 * Usage: ./spectrum <iq_file> <center_freq_hz> <sample_rate_hz>
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdint.h>

#define FFT_SIZE 8192

/* Simple DFT for a single bin (slow but works without library) */
/* Actually let's just compute average power in frequency bins using Goertzel or simple binning */

int main(int argc, char *argv[])
{
    if (argc < 4) {
        fprintf(stderr, "Usage: %s <iq_file> <center_freq_hz> <sample_rate_hz>\n", argv[0]);
        return 1;
    }

    const char *filename = argv[1];
    double center_freq = atof(argv[2]);
    double sample_rate = atof(argv[3]);

    FILE *f = fopen(filename, "rb");
    if (!f) { perror("fopen"); return 1; }

    fseek(f, 0, SEEK_END);
    long fsize = ftell(f);
    fseek(f, 0, SEEK_SET);

    int n_iq = (int)(fsize / 2);
    int8_t *raw = malloc(fsize);
    if (!raw) { perror("malloc"); return 1; }
    fread(raw, 1, fsize, f);
    fclose(f);

    /* Simple power spectral density via binning with DFT segments */
    int seg_size = FFT_SIZE;
    int n_segs = n_iq / seg_size;
    if (n_segs < 1) n_segs = 1;

    /* Accumulate power in bins */
    double *power = calloc(seg_size, sizeof(double));
    double *cosw  = malloc(seg_size * sizeof(double));
    double *sinw  = malloc(seg_size * sizeof(double));

    for (int seg = 0; seg < n_segs; seg++) {
        int base = seg * seg_size * 2;

        /* Compute DFT via accumulation */
        double real_sum[FFT_SIZE], imag_sum[FFT_SIZE];
        memset(real_sum, 0, sizeof(real_sum));
        memset(imag_sum, 0, sizeof(imag_sum));

        for (int k = 0; k < seg_size; k++) {
            double sr = 0, si = 0;
            /* Downsample: only compute every 32nd bin for speed */
            for (int n = 0; n < seg_size; n++) {
                double i_s = (double)(raw[base + n*2 + 0]) / 128.0;
                double q_s = (double)(raw[base + n*2 + 1]) / 128.0;
                double phase = -2.0 * M_PI * (double)k * (double)n / (double)seg_size;
                double c = cos(phase), s = sin(phase);
                sr += i_s * c - q_s * s;
                si += i_s * s + q_s * c;
            }
            power[k] += (sr*sr + si*si) / (double)(seg_size * seg_size);
        }
    }

    /* Print results binned to 25kHz channels */
    double bin_hz = sample_rate / (double)seg_size;
    double channel_bw = 25000.0;
    int bins_per_channel = (int)(channel_bw / bin_hz);
    if (bins_per_channel < 1) bins_per_channel = 1;

    printf("%-12s  %-8s\n", "Freq (MHz)", "Power(dB)");
    printf("%-12s  %-8s\n", "----------", "---------");

    for (int ch = 0; ch < seg_size; ch += bins_per_channel) {
        double ch_power = 0;
        for (int b = 0; b < bins_per_channel && (ch+b) < seg_size; b++) {
            /* FFT shift: remap bin index */
            int bin = (ch + b + seg_size/2) % seg_size;
            ch_power += power[bin] / (double)n_segs;
        }
        ch_power /= (double)bins_per_channel;

        /* Frequency of this channel */
        int shifted_ch = (ch + seg_size/2) % seg_size;
        /* Actually compute freq from the original ch index with shift */
        double freq_offset = ((double)ch - (double)(seg_size/2)) * bin_hz;
        double freq = center_freq + freq_offset;

        double db = 10.0 * log10(ch_power + 1e-20);
        printf("%12.6f  %8.1f", freq / 1e6, db);

        /* Bar chart */
        int bar = (int)(db + 60);  /* offset so -60dB = 0 */
        if (bar < 0) bar = 0;
        if (bar > 60) bar = 60;
        printf("  ");
        for (int i = 0; i < bar; i++) putchar('#');
        putchar('\n');
    }

    free(raw);
    free(power);
    free(cosw);
    free(sinw);
    return 0;
}
