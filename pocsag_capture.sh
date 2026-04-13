#!/bin/bash
#
# pocsag_capture.sh - Capture and decode POCSAG pager messages
#
# Usage: ./pocsag_capture.sh [-f frequency_mhz] [-d duration_seconds] [-i] [-a] [-v]
#
# Examples:
#   ./pocsag_capture.sh -f 169.650              # P2000 NL, listen forever
#   ./pocsag_capture.sh -f 169.650 -d 60        # 60 second capture
#   ./pocsag_capture.sh -f 169.650 -i           # Inverted polarity
#   ./pocsag_capture.sh -f 169.650 -d 120 -a -v # 2min, RF amp, verbose
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEMOD="$SCRIPT_DIR/fm_demod"

# Defaults
FREQ_MHZ="169.650"
DURATION=0          # 0 = infinite
INVERT=0
AMP=0
VERBOSE=0

# Parse -v, -vv, -vvv before getopts (getopts can't handle combined flags like -vvv)
for arg in "$@"; do
    case "$arg" in
        -vvv) VERBOSE=3 ;;
        -vv)  [ "$VERBOSE" -lt 3 ] && VERBOSE=2 ;;
        -v)   [ "$VERBOSE" -lt 2 ] && VERBOSE=1 ;;
    esac
done
LNA_GAIN=32
VGA_GAIN=36
SAMPLE_RATE=2000000
INTER_RATE=50000    # Must match fm_demod output rate

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Capture and decode POCSAG pager messages using HackRF + multimon-ng.

Options:
  -f FREQ    Frequency in MHz (default: 169.650 - P2000 NL)
  -d SEC     Duration in seconds, 0 = infinite (default: 0)
  -i         Invert signal polarity (try if no decodes)
  -a         Enable RF amplifier (+14dB, auto-reduces gains to avoid clipping)
  -v         Verbose output (show all multimon-ng output + hackrf stats)
  -vv        Raw frames (multimon-ng -v 2)
  -vvv       Full packages (multimon-ng -v 3)
  -l GAIN    LNA gain 0-40 dB, 8dB steps (default: 32)
  -g GAIN    VGA gain 0-62 dB, 2dB steps (default: 36)
  -h         Show this help

Common P2000 (Netherlands) frequencies:
  169.650    Primary paging frequency
  172.450    Secondary paging frequency

Example:
  $(basename "$0") -f 169.650 -v
EOF
    exit 0
}

while getopts "f:d:l:g:iavh" opt; do
    case "$opt" in
        f) FREQ_MHZ="$OPTARG" ;;
        d) DURATION="$OPTARG" ;;
        l) LNA_GAIN="$OPTARG" ;;
        g) VGA_GAIN="$OPTARG" ;;
        i) INVERT=1 ;;
        a) AMP=1 ;;
        v) ;; # already handled by pre-parse above
        h) usage ;;
        *) usage ;;
    esac
done

# Build demod if needed
if [ ! -x "$DEMOD" ]; then
    echo "[*] Compiling FM demodulator..."
    gcc -O2 -o "$DEMOD" "$SCRIPT_DIR/fm_demod.c" -lm
fi

# Check dependencies
for cmd in hackrf_transfer sox multimon-ng; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "[!] Missing: $cmd" >&2
        exit 1
    fi
done

# Convert MHz to Hz
FREQ_HZ=$(echo "$FREQ_MHZ * 1000000" | bc | cut -d. -f1)

# Build hackrf_transfer command
HACKRF_CMD="hackrf_transfer -r - -f $FREQ_HZ -s $SAMPLE_RATE -l $LNA_GAIN -g $VGA_GAIN"
if [ "$AMP" -eq 1 ]; then
    HACKRF_CMD="$HACKRF_CMD -a 1"
fi
if [ "$DURATION" -gt 0 ]; then
    NUM_SAMPLES=$((DURATION * SAMPLE_RATE))
    HACKRF_CMD="$HACKRF_CMD -n $NUM_SAMPLES"
fi

# Build multimon-ng command  (-p = show partial, -f auto = auto detect encoding)
# Don't use -e (hide empty) so user sees all activity including address-only pages
# Include FLEX and POCSAG decoders for P2000 compatibility
MULTIMON_CMD="multimon-ng -t raw -a POCSAG512 -a POCSAG1200 -a POCSAG2400 -a FLEX -a FLEX_NEXT -u -p -f auto"
if [ "$INVERT" -eq 1 ]; then
    MULTIMON_CMD="$MULTIMON_CMD -i"
fi
if [ "$VERBOSE" -ge 1 ]; then
    MULTIMON_CMD="$MULTIMON_CMD -v $VERBOSE"
fi
MULTIMON_CMD="$MULTIMON_CMD -"

# Print config
echo "========================================"
echo " POCSAG Capture"
echo "========================================"
echo " Frequency:  $FREQ_MHZ MHz ($FREQ_HZ Hz)"
echo " Duration:   $([ "$DURATION" -eq 0 ] && echo "infinite (Ctrl+C to stop)" || echo "${DURATION}s")"
echo " LNA gain:   $LNA_GAIN dB"
echo " VGA gain:   $VGA_GAIN dB"
echo " RF amp:     $([ "$AMP" -eq 1 ] && echo "ON" || echo "OFF")"
echo " Polarity:   $([ "$INVERT" -eq 1 ] && echo "INVERTED" || echo "NORMAL")"
echo " Verbosity:  $([ "$VERBOSE" -eq 0 ] && echo "normal" || echo "-$(printf 'v%.0s' $(seq 1 $VERBOSE)) (multimon-ng -v $VERBOSE)")"
echo "========================================"
echo ""
echo "[*] Starting capture... $(date)"
echo "[*] hackrf: $HACKRF_CMD"
echo "[*] decoder: $MULTIMON_CMD"
echo ""

# Cleanup on exit
cleanup() {
    echo ""
    echo "[*] Stopped. $(date)"
}
trap cleanup EXIT

# Redirect hackrf stderr based on verbosity
if [ "$VERBOSE" -ge 1 ]; then
    HACKRF_STDERR="/dev/stderr"
    DEMOD_STDERR="/dev/stderr"
else
    HACKRF_STDERR="/dev/null"
    DEMOD_STDERR="/dev/null"
fi

# Run the pipeline:
# hackrf_transfer -> fm_demod -> sox (resample 50kHz -> 22050Hz) -> multimon-ng
# All output from multimon-ng is shown with timestamps
$HACKRF_CMD 2>"$HACKRF_STDERR" \
    | "$DEMOD" 2>"$DEMOD_STDERR" \
    | sox -t raw -r "$INTER_RATE" -e signed -b 16 -c 1 - \
          -t raw -r 22050 -e signed -b 16 -c 1 - 2>/dev/null \
    | $MULTIMON_CMD 2>&1 \
    | while IFS= read -r line; do
        echo "[$(date '+%H:%M:%S')] $line"
    done
