#!/bin/bash
#
# gain_test.sh - Test different gain settings for FLEX/POCSAG reception quality
#
# Runs multiple 45-second captures with different LNA/VGA/amp settings
# and reports signal quality metrics for each.
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEMOD="$SCRIPT_DIR/fm_demod"
FREQ_HZ=169650000
SAMPLE_RATE=2000000
DURATION=45
NUM_SAMPLES=$((DURATION * SAMPLE_RATE))
RESULTS_FILE="$SCRIPT_DIR/gain_test_results.txt"

# Test configurations: "LNA VGA AMP description"
TESTS=(
    "16 20 0 Low-gain-no-amp"
    "24 30 0 Mid-gain-no-amp"
    "32 36 0 High-gain-no-amp"
    "40 40 0 Max-gain-no-amp"
    "16 20 1 Low-gain-with-amp"
    "24 30 1 Mid-gain-with-amp"
    "32 36 1 High-gain-with-amp"
)

echo "========================================" | tee "$RESULTS_FILE"
echo " Gain Calibration Test - 169.650 MHz" | tee -a "$RESULTS_FILE"
echo " $(date)" | tee -a "$RESULTS_FILE"
echo " Duration per test: ${DURATION}s" | tee -a "$RESULTS_FILE"
echo "========================================" | tee -a "$RESULTS_FILE"
echo "" | tee -a "$RESULTS_FILE"

for test_cfg in "${TESTS[@]}"; do
    read -r LNA VGA AMP DESC <<< "$test_cfg"

    echo "--- Test: $DESC (LNA=$LNA VGA=$VGA AMP=$AMP) ---" | tee -a "$RESULTS_FILE"

    # Build hackrf command
    HACKRF_CMD="hackrf_transfer -r - -f $FREQ_HZ -s $SAMPLE_RATE -l $LNA -g $VGA -n $NUM_SAMPLES"
    if [ "$AMP" -eq 1 ]; then
        HACKRF_CMD="$HACKRF_CMD -a 1"
    fi

    # Capture and decode, count results
    TMPOUT=$(mktemp)
    TMPERR=$(mktemp)

    $HACKRF_CMD 2>"$TMPERR" \
        | "$DEMOD" 2>/dev/null \
        | sox -t raw -r 50000 -e signed -b 16 -c 1 - \
              -t raw -r 22050 -e signed -b 16 -c 1 - 2>/dev/null \
        | multimon-ng -t raw -a POCSAG512 -a POCSAG1200 -a POCSAG2400 -a FLEX -a FLEX_NEXT -e -u -p -f auto - 2>&1 \
        | tee "$TMPOUT" > /dev/null

    # Extract metrics
    AVG_POWER=$(grep "average power" "$TMPERR" | head -5 | awk '{print $(NF-1)}' | sort -n | head -1)
    FLEX_MSGS=$(grep -c "^FLEX|" "$TMPOUT" 2>/dev/null || echo "0")
    FLEX_LOCKS=$(grep -c "FLEX: Locked" "$TMPOUT" 2>/dev/null || echo "0")
    POCSAG_MSGS=$(grep -c "^POCSAG" "$TMPOUT" 2>/dev/null || echo "0")
    BAD_CHECKSUMS=$(grep -c "Bad Checksum" "$TMPOUT" 2>/dev/null || echo "0")

    echo "  Avg Power:      $AVG_POWER dBfs" | tee -a "$RESULTS_FILE"
    echo "  FLEX Locks:     $FLEX_LOCKS" | tee -a "$RESULTS_FILE"
    echo "  FLEX Messages:  $FLEX_MSGS" | tee -a "$RESULTS_FILE"
    echo "  POCSAG Messages: $POCSAG_MSGS" | tee -a "$RESULTS_FILE"
    echo "  Bad Checksums:  $BAD_CHECKSUMS" | tee -a "$RESULTS_FILE"
    echo "" | tee -a "$RESULTS_FILE"

    # Show decoded messages
    if [ "$FLEX_MSGS" -gt 0 ] || [ "$POCSAG_MSGS" -gt 0 ]; then
        echo "  Decoded:" | tee -a "$RESULTS_FILE"
        grep -E "^FLEX\||^POCSAG" "$TMPOUT" | head -10 | while IFS= read -r line; do
            echo "    $line" | tee -a "$RESULTS_FILE"
        done
        echo "" | tee -a "$RESULTS_FILE"
    fi

    rm -f "$TMPOUT" "$TMPERR"

    echo "  Waiting 2s for HackRF reset..."
    sleep 1
done

echo "========================================" | tee -a "$RESULTS_FILE"
echo " Test complete. Results in: $RESULTS_FILE" | tee -a "$RESULTS_FILE"
echo "========================================" | tee -a "$RESULTS_FILE"
