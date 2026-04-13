#!/bin/bash
#
# pager_scan.sh - Scan for active pager frequencies using HackRF
#
# Phase 1: Wideband sweep with hackrf_sweep to find RF energy in pager bands
# Phase 2: Dwell on candidates and attempt POCSAG/FLEX decode
#
# Usage: ./pager_scan.sh [-s] [-d dwell_seconds] [-t threshold_db] [-v|-vv|-vvv]
#
# Examples:
#   ./pager_scan.sh                # Full scan: sweep + decode candidates
#   ./pager_scan.sh -s             # Sweep only (skip decode phase)
#   ./pager_scan.sh -d 30          # Dwell 30s per candidate (default: 20)
#   ./pager_scan.sh -t -40         # Lower threshold = more candidates (default: -30)
#   ./pager_scan.sh -vv            # Show raw frames
#   ./pager_scan.sh -vvv           # Show full packages
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEMOD="$SCRIPT_DIR/fm_demod"
TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

# Defaults
SWEEP_ONLY=0
DWELL_SEC=20
THRESHOLD=-30       # dB above noise to consider a candidate
VERBOSE=0
LNA_GAIN=32
VGA_GAIN=36

# Known European pager bands (MHz ranges)
# We scan these specific ranges rather than the full spectrum
BANDS=(
    "148:175"       # VHF paging (P2000, emergency services, misc)
    "440:470"       # UHF paging (commercial/industrial POCSAG)
)

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Scan for active pager frequencies using HackRF sweep + decode.

Phase 1 - Sweep: scans known pager bands with hackrf_sweep to find RF energy.
Phase 2 - Decode: dwells on each candidate frequency and attempts POCSAG/FLEX decode.

Options:
  -s         Sweep only, skip decode phase
  -d SEC     Dwell time per candidate in decode phase (default: 20)
  -t DB      Power threshold for candidates, in dB (default: -30)
  -l GAIN    LNA gain 0-40 dB (default: 32)
  -g GAIN    VGA gain 0-62 dB (default: 36)
  -v         Verbose: show all multimon-ng output
  -vv        Raw frames: show raw frame data (multimon-ng -v 2)
  -vvv       Full packages: show complete package dumps (multimon-ng -v 3)
  -h         Show this help

Scanned bands:
  148-175 MHz   VHF paging (P2000, emergency services)
  440-470 MHz   UHF paging (commercial/industrial POCSAG)

EOF
    exit 0
}

# Parse -v, -vv, -vvv before getopts (getopts can't handle combined flags like -vvv)
for arg in "$@"; do
    case "$arg" in
        -vvv) VERBOSE=3 ;;
        -vv)  [ "$VERBOSE" -lt 3 ] && VERBOSE=2 ;;
        -v)   [ "$VERBOSE" -lt 2 ] && VERBOSE=1 ;;
    esac
done

while getopts "sd:t:l:g:vh" opt; do
    case "$opt" in
        s) SWEEP_ONLY=1 ;;
        d) DWELL_SEC="$OPTARG" ;;
        t) THRESHOLD="$OPTARG" ;;
        l) LNA_GAIN="$OPTARG" ;;
        g) VGA_GAIN="$OPTARG" ;;
        v) ;; # already handled above
        h) usage ;;
        *) usage ;;
    esac
done

# Check dependencies
for cmd in hackrf_sweep hackrf_transfer sox multimon-ng bc; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "[!] Missing: $cmd" >&2
        exit 1
    fi
done

# Build demod if needed
if [ ! -x "$DEMOD" ]; then
    echo "[*] Compiling FM demodulator..."
    gcc -O2 -o "$DEMOD" "$SCRIPT_DIR/fm_demod.c" -lm
fi

# ── Phase 1: Wideband sweep ──────────────────────────────────────────────────

VERBOSE_LABEL="OFF"
[ "$VERBOSE" -eq 1 ] && VERBOSE_LABEL="-v (decoded messages)"
[ "$VERBOSE" -eq 2 ] && VERBOSE_LABEL="-vv (raw frames)"
[ "$VERBOSE" -eq 3 ] && VERBOSE_LABEL="-vvv (full packages)"

echo "========================================"
echo " Pager Frequency Scanner"
echo "========================================"
echo " Threshold:  ${THRESHOLD} dB"
echo " Dwell:      ${DWELL_SEC}s per candidate"
echo " LNA gain:   ${LNA_GAIN} dB"
echo " VGA gain:   ${VGA_GAIN} dB"
echo " Verbosity:  ${VERBOSE_LABEL}"
echo "========================================"
echo ""

SWEEP_FILE="$TMPDIR/sweep.csv"
CANDIDATES_FILE="$TMPDIR/candidates.txt"

for band in "${BANDS[@]}"; do
    BAND_LOW="${band%%:*}"
    BAND_HIGH="${band##*:}"

    echo "[*] Sweeping ${BAND_LOW}-${BAND_HIGH} MHz..."

    # hackrf_sweep: -f start:stop in MHz, -l lna, -g vga, -w bin_width_hz
    # Use 25kHz bin width (matches pager channel spacing)
    # -N num_sweeps: do a few sweeps to average out noise
    hackrf_sweep \
        -f "${BAND_LOW}:${BAND_HIGH}" \
        -l "$LNA_GAIN" \
        -g "$VGA_GAIN" \
        -w 25000 \
        -N 4 \
        2>/dev/null >> "$SWEEP_FILE" || {
            echo "[!] hackrf_sweep failed for ${BAND_LOW}-${BAND_HIGH} MHz" >&2
            echo "[!] HackRF may be busy or disconnected. Try replugging USB." >&2
            exit 1
        }
done

echo "[*] Sweep complete. Analyzing..."

# Parse sweep CSV and find frequencies with power above threshold.
# hackrf_sweep CSV format:
#   date, time, hz_low, hz_high, hz_bin_width, num_samples, dB, dB, dB, ...
#
# For each row, hz_low is the start freq, hz_bin_width is the step.
# Each subsequent dB value is for hz_low + n*hz_bin_width.
# We average across sweeps, then find peaks above threshold.
awk -F', ' -v thresh="$THRESHOLD" '
/^[0-9]/ {
    hz_low = $3 + 0
    bin_width = $5 + 0

    for (i = 7; i <= NF; i++) {
        freq = hz_low + (i - 7) * bin_width
        db = $i + 0
        power[freq] += db
        count[freq]++
    }
}
END {
    for (freq in power) {
        avg = power[freq] / count[freq]
        if (avg > thresh) {
            printf "%.6f %.1f\n", freq / 1e6, avg
        }
    }
}
' "$SWEEP_FILE" | sort -t' ' -k1 -n > "$CANDIDATES_FILE"

# Cluster nearby candidates into single frequencies (within 50 kHz)
# Pick the strongest in each cluster
CLUSTERED_FILE="$TMPDIR/clustered.txt"
sort -t' ' -k2 -rn "$CANDIDATES_FILE" | awk '
{
    freq_mhz = $1 + 0
    db = $2 + 0
    # Check if this frequency is within 0.05 MHz of any already-selected frequency
    dominated = 0
    for (i = 0; i < n_sel; i++) {
        diff = freq_mhz - selected[i]
        if (diff < 0) diff = -diff
        if (diff < 0.05) {
            dominated = 1
            break
        }
    }
    if (!dominated) {
        selected[n_sel++] = freq_mhz
        printf "%s %s\n", $1, $2
    }
}
' | sort -t' ' -k1 -n > "$CLUSTERED_FILE"

N_CANDIDATES=$(wc -l < "$CLUSTERED_FILE")

echo ""
echo "──────────────────────────────────────"
echo " Active frequencies (above ${THRESHOLD} dB)"
echo "──────────────────────────────────────"
if [ "$N_CANDIDATES" -eq 0 ]; then
    echo "  No candidates found. Try lowering threshold with -t"
    exit 0
fi

printf "  %-14s  %s\n" "Freq (MHz)" "Power (dB)"
while read -r freq db; do
    printf "  %-14s  %s\n" "$freq" "$db"
done < "$CLUSTERED_FILE"
echo ""
echo "  Found $N_CANDIDATES candidate(s)"
echo "──────────────────────────────────────"
echo ""

if [ "$SWEEP_ONLY" -eq 1 ]; then
    echo "[*] Sweep-only mode. Done."
    exit 0
fi

# ── Phase 2: Dwell and decode ────────────────────────────────────────────────

# Disable strict error handling for decode phase — pipelines return non-zero
# when hackrf_transfer finishes its sample count, which is normal behavior
set +e +o pipefail

echo "[*] Phase 2: Attempting decode on each candidate (${DWELL_SEC}s per freq)..."
echo "[*] All multimon-ng decoders enabled for maximum discovery"
echo ""

RESULTS_FILE="$TMPDIR/results.txt"
INTER_RATE=50000

# Enable all relevant decoders — we're scanning, cast a wide net
MULTIMON_DECODERS="-a POCSAG512 -a POCSAG1200 -a POCSAG2400 -a FLEX -a FLEX_NEXT -a EAS -a UFSK1200 -a CLIPFSK -a FMSFSK -a AFSK1200 -a AFSK2400 -a AFSK2400_2 -a AFSK2400_3 -a HAPN4800 -a FSK9600 -a DTMF"

# Build multimon-ng verbosity flag
# -v 1 = decoded messages, -v 2 = raw frames, -v 3 = full packages
MULTIMON_VERBOSE=""
if [ "$VERBOSE" -ge 1 ]; then
    MULTIMON_VERBOSE="-v $VERBOSE"
fi

while read -r freq_mhz db; do
    freq_hz=$(echo "$freq_mhz * 1000000" | bc | cut -d. -f1)
    num_samples=$((DWELL_SEC * 2000000))

    echo "──────────────────────────────────────"
    echo " Trying $freq_mhz MHz (${db} dB) for ${DWELL_SEC}s..."
    echo "──────────────────────────────────────"

    DECODE_FILE="$TMPDIR/decode_${freq_mhz}.txt"
    : > "$DECODE_FILE"

    # Run the full pipeline for DWELL_SEC seconds
    hackrf_transfer -r - -f "$freq_hz" -s 2000000 \
        -l "$LNA_GAIN" -g "$VGA_GAIN" -n "$num_samples" 2>/dev/null \
        | "$DEMOD" 2>/dev/null \
        | sox -t raw -r "$INTER_RATE" -e signed -b 16 -c 1 - \
              -t raw -r 22050 -e signed -b 16 -c 1 - 2>/dev/null \
        | multimon-ng -t raw $MULTIMON_DECODERS $MULTIMON_VERBOSE -u -p -f auto - \
        > "$DECODE_FILE" 2>&1

    # Show verbose output
    if [ "$VERBOSE" -ge 1 ]; then
        while IFS= read -r line; do
            echo "  $line"
        done < "$DECODE_FILE"
    fi

    # Count decoded messages — match any decoder output line
    # POCSAG lines start with "POCSAG512:", "POCSAG1200:", "POCSAG2400:"
    # FLEX lines start with "FLEX|"
    # Other decoders: EAS, AFSK, DTMF, FSK, etc.
    POCSAG_COUNT=$(grep "^POCSAG[0-9]" "$DECODE_FILE" | wc -l)
    FLEX_COUNT=$(grep "^FLEX" "$DECODE_FILE" | wc -l)
    OTHER_COUNT=$(grep -E "^(EAS|AFSK|DTMF|FSK|UFSK|CLIPFSK|FMSFSK|HAPN)" "$DECODE_FILE" | wc -l)
    TOTAL=$((POCSAG_COUNT + FLEX_COUNT + OTHER_COUNT))

    if [ "$TOTAL" -gt 0 ]; then
        echo "  >> FOUND: $TOTAL message(s) (POCSAG:$POCSAG_COUNT FLEX:$FLEX_COUNT Other:$OTHER_COUNT)"
        echo "$freq_mhz $db $POCSAG_COUNT $FLEX_COUNT $OTHER_COUNT" >> "$RESULTS_FILE"

        # Show first few decoded messages as preview
        if [ "$VERBOSE" -eq 0 ]; then
            echo "  Preview:"
            grep -E "^(POCSAG|FLEX|EAS|AFSK|DTMF|FSK|UFSK|CLIPFSK|FMSFSK|HAPN)" "$DECODE_FILE" \
                | head -5 | while IFS= read -r line; do
                echo "    $line"
            done
            if [ "$TOTAL" -gt 5 ]; then
                echo "    ... and $((TOTAL - 5)) more"
            fi
        fi
    else
        echo "  >> No decodes"
    fi
    echo ""

done < "$CLUSTERED_FILE"

set -eo pipefail

# ── Summary ──────────────────────────────────────────────────────────────────

echo ""
echo "========================================"
echo " Scan Results"
echo "========================================"

if [ ! -f "$RESULTS_FILE" ] || [ ! -s "$RESULTS_FILE" ]; then
    echo "  No pager signals decoded on any frequency."
    echo ""
    echo "  Tips:"
    echo "  - Try a longer dwell time: -d 60"
    echo "  - Lower the power threshold: -t -40"
    echo "  - Check antenna connection (quarter-wave whip helps)"
    echo "  - Some pager traffic is bursty, try again later"
else
    printf "  %-14s  %-10s  %-8s  %-8s  %-8s\n" "Freq (MHz)" "Power (dB)" "POCSAG" "FLEX" "Other"
    printf "  %-14s  %-10s  %-8s  %-8s  %-8s\n" "──────────" "─────────" "──────" "────" "─────"
    while read -r freq db pocsag flex other; do
        printf "  %-14s  %-10s  %-8s  %-8s  %-8s\n" "$freq" "$db" "$pocsag" "$flex" "${other:-0}"
    done < "$RESULTS_FILE"
    echo ""
    echo "  To monitor a frequency:"
    echo "    ./pocsag_capture.sh -f <freq_mhz> -v"
fi
echo "========================================"
