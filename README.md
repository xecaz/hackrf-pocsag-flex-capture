# claude.sdr - POCSAG/FLEX Pager Decoder for HackRF

Receive and decode POCSAG and FLEX pager messages (e.g., Dutch P2000 emergency services) using a HackRF SDR. Written in C and Bash -- no Python in the signal path.

## Architecture

The decoding pipeline has four stages, connected via Unix pipes so everything streams in real time with no intermediate files:

```
hackrf_transfer  ->  fm_demod  ->  sox  ->  multimon-ng
   (RF capture)     (FM demod)   (resample)  (decode)
```

### What each stage does

1. **hackrf_transfer** -- Tunes the HackRF to the target frequency and streams raw 8-bit signed IQ samples at 2 MHz to stdout. Each sample pair is two bytes: I (in-phase) then Q (quadrature). This is raw RF -- it contains everything within a 2 MHz window centered on your frequency.

2. **fm_demod** (this project) -- Takes the raw IQ stream and performs FM demodulation with two-stage decimation. The 2 MHz IQ stream is far too wide for a 25 kHz pager channel, so fm_demod low-pass filters and decimates it down to 50 kHz, then extracts the audio via arctangent phase differentiation. Output is 16-bit signed PCM at 50 kHz.

3. **sox** -- Resamples the 50 kHz PCM audio down to 22050 Hz. multimon-ng expects audio at this standard rate. sox handles the fractional resampling ratio cleanly with its polyphase filter.

4. **multimon-ng** -- Decodes POCSAG (512/1200/2400 baud) and FLEX digital paging protocols from the audio stream. Outputs decoded messages with addresses, message types, and text content.

### Why two-stage decimation in fm_demod?

Going from 2 MHz to 50 kHz in one step (40x decimation) would require a single FIR filter with ~640 taps -- expensive per sample at the full 2 MHz rate. Instead:

- **Stage 1**: 2 MHz -> 200 kHz (10x). 161-tap FIR, cutoff 50 kHz. Runs at the full 2 MHz rate but only computes output every 10th sample.
- **Stage 2**: 200 kHz -> 50 kHz (4x). 65-tap FIR, cutoff 12.5 kHz. Runs at only 200 kHz.

Total computational cost is far lower, and each filter's job is easier (less steep rolloff required).

## Building

### Dependencies

```bash
# Debian/Ubuntu (hackrf package includes hackrf_transfer, hackrf_sweep, hackrf_info)
sudo apt install hackrf libhackrf-dev sox multimon-ng bc

# Arch
sudo pacman -S hackrf sox multimon-ng bc
```

### Compile

```bash
# fm_demod (the capture script auto-builds this if missing)
gcc -O2 -o fm_demod fm_demod.c -lm

# spectrum analyzer
gcc -O2 -o spectrum spectrum.c -lm
```

No external DSP libraries needed -- both tools implement their own signal processing using only the C standard library and `libm`.

## Tools

### pocsag_capture.sh

Main capture-and-decode script. Wires together the full pipeline and handles configuration, dependency checks, and auto-compilation of fm_demod.

```
Usage: pocsag_capture.sh [OPTIONS]

Options:
  -f FREQ    Frequency in MHz (default: 169.650)
  -d SEC     Duration in seconds, 0 = infinite (default: 0)
  -i         Invert signal polarity
  -a         Enable RF amplifier (+14dB)
  -v         Verbose output
  -l GAIN    LNA gain 0-40 dB, 8dB steps (default: 16)
  -g GAIN    VGA gain 0-62 dB, 2dB steps (default: 20)
  -h         Show help
```

#### Examples

```bash
# Basic P2000 monitoring (runs until Ctrl+C)
./pocsag_capture.sh -f 169.650

# 60-second capture with verbose output
./pocsag_capture.sh -f 169.650 -d 60 -v

# Weak signal: crank up gains and enable RF amp
./pocsag_capture.sh -f 169.650 -l 32 -g 40 -a

# Try inverted polarity if you see POCSAG sync but garbled text
./pocsag_capture.sh -f 169.650 -i
```

#### Parameter guidance

**-f FREQ (frequency)**
The center frequency to tune to in MHz. Must match the pager transmitter you want to receive. See the frequency table below.

**-l GAIN (LNA gain, 0-40 dB in 8 dB steps)**
Low Noise Amplifier gain -- this is the first amplification stage, right at the antenna input. Higher values amplify weak signals but also amplify noise. Start at 16 dB (the default). Increase if your signal is too weak (you see POCSAG sync but few decodes, or nothing at all). Decrease if you see ADC clipping artifacts -- the HackRF's 8-bit ADC saturates easily, and a clipped signal is worse than a weak one. Valid values: 0, 8, 16, 24, 32, 40.

**-g GAIN (VGA gain, 0-62 dB in 2 dB steps)**
Variable Gain Amplifier -- second amplification stage after the mixer. Works together with LNA gain to set overall signal level. Same tradeoff as LNA: too high clips the ADC. If you need more gain, increase LNA first (better noise figure), then VGA. Default of 20 dB is conservative and works well with a decent antenna.

**-a (RF amplifier)**
Enables the HackRF's built-in RF amplifier, which adds roughly 14 dB of gain before the LNA. Use this as a last resort for very weak signals -- it amplifies everything including out-of-band interference, and combined with high LNA/VGA settings will almost certainly clip the ADC. The script does not auto-reduce other gains when you enable this, so lower LNA/VGA manually if you turn it on.

**-i (invert polarity)**
POCSAG can be transmitted with either polarity. If you see `POCSAG` sync messages in verbose mode but the decoded text is garbage or empty, the transmitter is using inverted polarity. This flag tells multimon-ng to flip the signal. P2000 in the Netherlands typically does not need inversion, but other networks may.

**-d SEC (duration)**
How long to capture in seconds. The script tells hackrf_transfer how many samples to grab based on the sample rate. Default 0 means run indefinitely until Ctrl+C. Useful for unattended recording.

**-v / -vv / -vvv (verbosity levels)**
Controls how much diagnostic output you see. All levels show hackrf_transfer stats and fm_demod progress on stderr. The difference is what multimon-ng reports:

- `-v` -- Decoded messages plus basic multimon-ng diagnostics (verbosity 1). Shows sync detection and decode attempts.
- `-vv` -- Raw frames (verbosity 2). Shows the raw frame data even when multimon-ng can't fully decode the protocol. Useful for spotting activity that isn't clean enough for a full decode.
- `-vvv` -- Full packages (verbosity 3). Dumps everything: sync words, headers, raw bit patterns, and complete package data. Maximum detail for protocol debugging.

Without any `-v` flag, only successfully decoded messages are shown.

### fm_demod

Standalone FM demodulator. Reads raw 8-bit signed IQ from stdin, outputs 16-bit signed PCM at 50 kHz on stdout. Normally called by pocsag_capture.sh, but can be used independently.

```bash
# Direct usage (pipe from hackrf_transfer)
hackrf_transfer -r - -f 169650000 -s 2000000 -l 16 -g 20 | ./fm_demod > audio.raw

# Play the demodulated audio
./fm_demod < capture.iq | sox -t raw -r 50000 -e signed -b 16 -c 1 - -d
```

**Input format**: Interleaved 8-bit signed I/Q pairs at 2 MHz. This is the native hackrf_transfer output format.

**Output format**: 16-bit signed little-endian mono PCM at 50 kHz.

**Internals**: Uses windowed-sinc FIR filters with Blackman windows (better stopband rejection than Hamming, which matters when you are decimating by 10x and need to suppress aliases). FM demodulation uses the standard `atan2(Im(z * conj(z_prev)), Re(z * conj(z_prev)))` method, which gives the instantaneous phase difference between consecutive samples -- this is the demodulated audio.

The output is scaled to ~80% of the 16-bit range. This leaves headroom to avoid clipping on signal peaks while keeping the signal well above the noise floor for multimon-ng.

### spectrum

Offline spectrum analyzer for raw IQ capture files. Computes power spectral density and displays it as an ASCII bar chart with 25 kHz channel resolution. Useful for finding active frequencies or verifying your HackRF is tuned correctly.

```
Usage: ./spectrum <iq_file> <center_freq_hz> <sample_rate_hz>
```

#### Example

```bash
# First, capture a few seconds of raw IQ to a file
hackrf_transfer -r capture.iq -f 169650000 -s 2000000 -n 4000000

# Analyze it
./spectrum capture.iq 169650000 2000000
```

Output looks like:

```
Freq (MHz)    Power(dB)
----------    ---------
  169.400000     -45.2  ###############
  169.425000     -43.8  ################
  ...
  169.650000     -18.3  #########################################
  ...
```

A strong signal will show a clear peak at the expected frequency. The 25 kHz channel spacing matches the standard pager channel bandwidth.

#### Parameters

**iq_file** -- Path to a raw IQ file captured with `hackrf_transfer -r <file>`. The file must be 8-bit signed IQ format (hackrf_transfer default).

**center_freq_hz** -- The center frequency used during capture, in Hz. This is needed to label the frequency axis correctly. Must match the `-f` value you passed to hackrf_transfer.

**sample_rate_hz** -- The sample rate used during capture, in Hz. Determines the total bandwidth displayed (sample_rate / 2 on each side of center). Must match the `-s` value you passed to hackrf_transfer.

**Internals**: Computes a brute-force DFT over 8192-sample segments and averages the results. This is O(N^2) per segment and intentionally simple -- it avoids pulling in an FFT library. Fine for diagnostic use on short captures; do not run it on gigabyte-sized files unless you enjoy waiting.

### pager_scan.sh

Wideband pager frequency scanner. Discovers active pager frequencies by sweeping known bands with `hackrf_sweep`, then dwells on each candidate to attempt decoding.

```
Usage: pager_scan.sh [OPTIONS]

Options:
  -s         Sweep only, skip decode phase
  -d SEC     Dwell time per candidate in decode phase (default: 20)
  -t DB      Power threshold for candidates, in dB (default: -30)
  -l GAIN    LNA gain 0-40 dB (default: 32)
  -g GAIN    VGA gain 0-62 dB (default: 36)
  -v         Verbose: show all multimon-ng output
  -vv        Raw frames (multimon-ng -v 2)
  -vvv       Full packages (multimon-ng -v 3)
  -h         Show help
```

#### How it works

**Phase 1 -- Sweep**: Uses `hackrf_sweep` to scan two known pager frequency bands:
- 148-175 MHz (VHF: P2000, emergency services, misc paging)
- 440-470 MHz (UHF: commercial/industrial POCSAG)

The sweep identifies frequencies with RF energy above the power threshold, clusters nearby hits (within 50 kHz), and ranks them by signal strength.

**Phase 2 -- Decode**: Dwells on each candidate frequency and runs the full decode pipeline (fm_demod -> sox -> multimon-ng) with all available decoders enabled: POCSAG (512/1200/2400), FLEX, EAS, AFSK, FSK9600, DTMF, and more. Reports decode counts and shows a preview of messages found.

#### Examples

```bash
# Full scan: sweep + try decoding each candidate
./pager_scan.sh

# Quick survey -- sweep only, skip decode
./pager_scan.sh -s

# Longer dwell per frequency, lower threshold for weak signals
./pager_scan.sh -d 60 -t -40

# Full packages output for protocol analysis
./pager_scan.sh -vvv

# Combine options: long dwell, raw frames, sensitive threshold
./pager_scan.sh -d 30 -t -40 -vv
```

#### Parameter guidance

**-t DB (threshold)**
Power level in dB above which a frequency is considered a candidate. The default of -30 dB catches strong signals; lower it (e.g., `-t -40`) to pick up weaker transmitters at the cost of more false candidates and longer scan time.

**-d SEC (dwell time)**
How long to listen on each candidate frequency during the decode phase. Pager traffic is bursty -- a 20-second dwell might miss infrequent transmissions. For thorough scanning, use 60 seconds or more.

**-s (sweep only)**
Skip the decode phase entirely. Useful for a quick survey of what frequencies have RF energy before committing to the longer decode phase.

## Common P2000 Frequencies (Netherlands)

| Frequency (MHz) | Usage |
|---|---|
| 169.650 | Primary P2000 paging (fire, ambulance, police dispatch) |
| 172.450 | Secondary P2000 paging |

P2000 uses POCSAG 1200 and FLEX protocols. The primary frequency at 169.650 MHz carries the most traffic and is the best starting point.

## Troubleshooting

### No output at all / HackRF not responding

- Run `hackrf_info` to verify the device is connected and recognized.
- Only one process can use the HackRF at a time. If you get "HackRF busy" or "failed to open", kill any other process using it (`pkill hackrf_transfer`, check for running instances of gqrx, SDR++, etc.).
- Try unplugging and replugging the HackRF. USB resets fix many issues.

### Signal too weak / no decodes

Work through these in order:

1. **Check your antenna.** A tuned antenna for the 169 MHz band makes an enormous difference. A telescopic whip extended to ~44 cm (quarter wavelength at 169 MHz) works well. The HackRF's stock ANT500 is mediocre at VHF.
2. **Increase LNA gain** first (e.g., `-l 24` or `-l 32`), since LNA has a better noise figure than VGA.
3. **Increase VGA gain** if LNA alone is not enough (`-g 30` or `-g 40`).
4. **Enable the RF amplifier** (`-a`) as a last resort, and reduce LNA/VGA to compensate.
5. **Use the spectrum tool** to verify you can actually see a signal at the expected frequency. If there is no peak at 169.650 MHz, the problem is RF (antenna, distance, obstructions) not software.

### Getting POCSAG sync but garbled/empty messages

- **Try inverted polarity** (`-i`). This is the most common cause.
- Check verbose output (`-v`) for bit error counts. High error rates suggest the signal is too weak or too strong (clipped).
- FLEX messages may appear as partial decodes -- this is normal for FLEX_NEXT frames.

### ADC clipping / distorted audio

The HackRF has only 8 bits of ADC resolution, so it clips easily:

- Reduce gains. Start with `-l 8 -g 16` and work up.
- If you enabled `-a`, try without it first.
- Strong nearby transmitters (FM broadcast, cellular towers) can overload the frontend even if they are on different frequencies. An FM bandstop filter on the antenna input helps in urban environments.

### High CPU usage

- fm_demod is designed to be lightweight (FIR filters with integer decimation). If it is using excessive CPU, something is wrong -- check that you are running the `-O2` compiled binary, not an accidentally unoptimized build.
- The spectrum tool is O(N^2) and genuinely slow on large files. Only use it on short captures (a few seconds).

### sox errors

- If sox complains about format, make sure the pipeline parameters match: fm_demod outputs 50 kHz 16-bit signed mono. The capture script handles this automatically, but if you are assembling the pipeline manually, the sox input format must be `-t raw -r 50000 -e signed -b 16 -c 1`.
