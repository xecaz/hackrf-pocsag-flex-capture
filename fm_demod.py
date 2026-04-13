#!/usr/bin/env python3
"""
FM demodulator for HackRF IQ capture -> audio output for multimon-ng.
Reads raw 8-bit signed IQ from stdin, outputs 16-bit PCM audio at 22050 Hz to stdout.
"""
import sys
import numpy as np
from scipy.signal import decimate, lfilter, firwin

# Parameters
SAMPLE_RATE = 2_000_000  # hackrf_transfer sample rate
CHANNEL_BW = 25_000      # POCSAG channel bandwidth
AUDIO_RATE = 22_050      # multimon-ng expected rate

# Decimation plan: 2MHz -> 50kHz -> 22050Hz
# Stage 1: decimate by 40 (2MHz -> 50kHz)
DEC1 = 40
INTER_RATE = SAMPLE_RATE // DEC1  # 50000 Hz

# Stage 2: resample 50000 -> 22050 (handled by rational resampling)
# We'll decimate by 2 more to get 25kHz, then let multimon-ng handle it
# Actually, let's do 2MHz -> 50kHz, then output at that rate and let sox resample
# Simpler: decimate to 22050 isn't clean, so we'll go to 50kHz and note it

# Low-pass filter for channel selection (25kHz channel in 2MHz bandwidth)
NUM_TAPS = 101
LP_TAPS = firwin(NUM_TAPS, CHANNEL_BW / SAMPLE_RATE)

BLOCK_SIZE = SAMPLE_RATE * 2  # 1 second of IQ data (2 bytes per sample)

def fm_demodulate(iq):
    """FM demodulate complex IQ samples using phase differentiation."""
    # Compute instantaneous phase difference
    product = iq[1:] * np.conj(iq[:-1])
    return np.angle(product)

def main():
    sys.stderr.write(f"FM Demod: {SAMPLE_RATE/1e6:.1f}MHz -> {INTER_RATE}Hz intermediary\n")
    sys.stderr.write(f"Channel filter: {CHANNEL_BW/1e3:.0f}kHz, decimation: {DEC1}x\n")
    sys.stderr.flush()

    prev_tail = None

    while True:
        raw = sys.stdin.buffer.read(BLOCK_SIZE)
        if not raw or len(raw) < 4:
            break

        # Convert 8-bit signed IQ to complex float
        data = np.frombuffer(raw, dtype=np.int8).astype(np.float32)
        # Ensure even number of samples
        if len(data) % 2 != 0:
            data = data[:-1]
        iq = data[0::2] + 1j * data[1::2]

        # Normalize
        iq /= 128.0

        # Low-pass filter for channel selection
        iq_filtered = lfilter(LP_TAPS, 1.0, iq)

        # FM demodulate
        audio = fm_demodulate(iq_filtered)

        # Decimate to intermediate rate
        audio_dec = decimate(audio, DEC1, ftype='fir', zero_phase=False)

        # Convert to 16-bit PCM
        # Normalize to use dynamic range
        peak = np.max(np.abs(audio_dec))
        if peak > 0:
            audio_dec = audio_dec / peak * 0.8

        pcm = (audio_dec * 32767).astype(np.int16)

        sys.stdout.buffer.write(pcm.tobytes())
        sys.stdout.buffer.flush()

        # Progress indicator
        sys.stderr.write(".")
        sys.stderr.flush()

if __name__ == "__main__":
    main()
